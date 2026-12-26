defmodule Portal.Builders.RevokeTest do
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  alias Portal.Builders
  alias Portal.Builders.{CA, Lease}
  alias Portal.Catalog.Run

  setup do
    dir = Path.join(System.tmp_dir!(), "ncc-ca-#{System.unique_integer([:positive])}")
    key_path = Path.join(dir, "ca-key.pem")
    previous = Application.get_env(:portal, CA, [])
    Application.put_env(:portal, CA, Keyword.put(previous, :key_path, key_path))
    {:ok, _} = CA.init(key_path)

    on_exit(fn ->
      Application.put_env(:portal, CA, previous)
      File.rm_rf(dir)
    end)

    {:ok, %{token: token}} = Builders.create_token("box-r", "admin")
    csr = X509.CSR.new(X509.PrivateKey.new_ec(:secp256r1), "/CN=x") |> X509.CSR.to_pem()
    {:ok, %{builder: builder}} = Builders.enrol(token, csr, %{})
    %{builder: builder}
  end

  defp ingest!(name, version, builder_id) do
    {:ok, run} =
      Portal.Catalog.Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => version},
          "finished_at" => "2026-10-10T10:00:00Z",
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          package: name,
          version: version,
          run_id: "r-#{name}-#{System.unique_integer([:positive])}",
          image_digest: "sha256:x",
          files_dir: System.tmp_dir!(),
          builder_id: builder_id
        }
      )

    run
  end

  defp other_builder! do
    Portal.Builders.Builder
    |> Ash.Changeset.for_create(:enrol, %{
      name: "box-other",
      fingerprint: "fp-other-#{System.unique_integer([:positive])}",
      cert_pem: "p",
      cert_expires_at: DateTime.utc_now(),
      enrolled_at: DateTime.utc_now()
    })
    |> Ash.create!(domain: Builders)
  end

  defp lease!(builder, package, attrs \\ %{}) do
    Lease
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          package: package,
          version: "1.0.0",
          image_name: "i",
          image_digest: "sha256:d",
          args: %{},
          state: :leased,
          builder_id: builder.id,
          attempt: 1
        },
        attrs
      )
    )
    |> Ash.create!(domain: Builders)
  end

  test "revoke queues the two remote cleanup passes", %{builder: builder} do
    assert {:ok, _} = Builders.revoke(builder)

    assert_enqueued(
      worker: Portal.Workers.ArtifactRemoteRevoke,
      args: %{builder_id: builder.id, pass: 1}
    )

    assert_enqueued(
      worker: Portal.Workers.ArtifactRemoteRevoke,
      args: %{builder_id: builder.id, pass: 2},
      scheduled_at: {DateTime.add(DateTime.utc_now(), 3_600), delta: 60}
    )
  end

  test "revoking a builder revokes the pinned builds it made", %{builder: builder} do
    name = Portal.PinnedFixtures.unique()
    pins = Portal.PinnedFixtures.pins(name)

    opts =
      name
      |> Portal.PinnedFixtures.opts(pins, Portal.PinnedFixtures.files(["beam-" <> name]))
      |> Map.put(:builder_id, builder.id)

    {:ok, row} =
      Portal.Catalog.Ingestion.ingest_pinned(Portal.PinnedFixtures.result(name, pins), opts)

    assert row.builder_id == builder.id
    assert {:ok, _} = Builders.revoke(builder)

    assert %{revoked_at: %DateTime{}, revoked_reason: "builder revoked"} =
             Ash.get!(Portal.Catalog.PinnedBuild, row.id, domain: Portal.Catalog)
  end

  # S12 fix round 3, K1: a builder's revocation never makes the catalog
  # hold less. Its wide pinned refusal still holds every other firmware
  # target of the version, also one built for the first time after it.
  test "a wide pinned refusal of a revoked builder still holds another target",
       %{builder: builder} do
    import Portal.PinnedFixtures

    name = unique()
    probe = %{"status" => "skipped", "reason" => "compile-time probe", "classes" => ["probe"]}

    assert {:ok, refusal} =
             ingest_firmware(name, pins(name), judge: probe, job: [builder_id: builder.id])

    assert {:ok, _} = Builders.revoke(builder)

    assert %{revoked_reason: "builder revoked"} =
             Ash.get!(Portal.Catalog.PinnedBuild, refusal.id, domain: Portal.Catalog)

    rpi3 = "nerves_system_rpi3"
    judge_refusal = Portal.Catalog.SystemResult.judge_refusal()

    assert %{^rpi3 => [{_at, ^judge_refusal}]} =
             Portal.Precompiled.Holds.for_targets(refusal.package_id, "1.0.0", %{rpi3 => nil})

    assert {:ok, row} = ingest_firmware(name, pins(name), target: rpi3, job: [target: rpi3])
    assert row.target == rpi3 and row.status == :pass
    assert row.unpublished_reason == judge_refusal
  end

  test "revoking a builder revokes its runs, requeues its leases and pins the rebuilds locally",
       %{builder: builder} do
    _other = other_builder!()
    mine = ingest!("jason", "1.4.4", builder.id)
    other = ingest!("decimal", "2.1.1", nil)

    lease = lease!(builder, "plug")

    assert %{runs: 1, packages: ["jason"]} = Builders.revoke_preview(builder)

    assert {:ok, %{runs_revoked: 1, packages: ["jason"], sweep_id: sweep_id}} =
             Builders.revoke(builder)

    assert is_binary(sweep_id)

    assert %Run{revoked_at: %DateTime{}} = Ash.get!(Run, mine.id, domain: Portal.Catalog)
    assert %Run{revoked_at: nil} = Ash.get!(Run, other.id, domain: Portal.Catalog)

    assert %Lease{state: :queued, builder_id: nil, attempt: 1} =
             Ash.get!(Lease, lease.id, domain: Builders)

    assert [job] = all_enqueued(worker: Portal.Workers.Backfill)

    assert job.args["package"] == "jason" and job.args["pin_local"] == true and
             job.args["force"] == true

    assert job.meta["sweep_id"] == sweep_id
  end

  test "a revoke retried after only the status was written still revokes and rebuilds", %{
    builder: builder
  } do
    mine = ingest!("jason", "1.4.4", builder.id)

    revoked =
      builder |> Ash.Changeset.for_update(:revoke, %{}) |> Ash.update!(domain: Builders)

    assert {:ok, %{runs_revoked: 1, packages: ["jason"], sweep_id: sweep_id, builder: again}} =
             Builders.revoke(revoked)

    assert is_binary(sweep_id)
    assert again.revoked_at == revoked.revoked_at
    assert %Run{revoked_at: %DateTime{}} = Ash.get!(Run, mine.id, domain: Portal.Catalog)
    assert [job] = all_enqueued(worker: Portal.Workers.Backfill)
    assert job.args["pin_local"] == true
  end

  # With nobody left to claim them, requeued leases would sit `queued` for
  # good and their open requests block every later request for the package.
  test "revoking the only enrolled builder fails its leases and rebuilds their packages locally",
       %{builder: builder} do
    {:ok, request} =
      Portal.ScanRequests.create_once(%{
        package_name: "plug",
        version: "1.0.0",
        source: :hex_owner,
        status: :accepted
      })

    lease = lease!(builder, "plug", %{scan_request_id: request.id, state: :uploading})
    upload_dir = Portal.Builders.Upload.lease_dir(lease.id)
    File.mkdir_p!(upload_dir)

    {:ok, queued_request} =
      Portal.ScanRequests.create_once(%{
        package_name: "decimal",
        version: "2.1.1",
        source: :hex_owner,
        status: :accepted
      })

    # Queued before the revoke, held by nobody: with no builder left nothing
    # would ever claim it.
    queued =
      lease!(builder, "decimal", %{
        scan_request_id: queued_request.id,
        state: :queued,
        builder_id: nil,
        attempt: 0
      })

    assert {:ok, %{runs_revoked: 0, packages: ["decimal", "plug"], sweep_id: sweep_id} = result} =
             Builders.revoke(builder)

    assert %Lease{state: :failed, error: "no enrolled builder"} =
             Ash.get!(Lease, queued.id, domain: Builders)

    {:ok, queued_request} = Portal.ScanRequests.get_request(queued_request.id)
    assert queued_request.status == :error

    refute Map.has_key?(result, :failed_lease_ids)
    assert is_binary(sweep_id)

    assert %Lease{state: :failed, error: "builder revoked"} =
             Ash.get!(Lease, lease.id, domain: Builders)

    {:ok, request} = Portal.ScanRequests.get_request(request.id)
    assert request.status == :error
    assert request.error_reason == "builder revoked"
    refute File.exists?(upload_dir)

    jobs = all_enqueued(worker: Portal.Workers.Backfill)
    assert jobs |> Enum.map(& &1.args["package"]) |> Enum.sort() == ["decimal", "plug"]
    assert Enum.all?(jobs, &(&1.args["pin_local"] == true))
  end
end
