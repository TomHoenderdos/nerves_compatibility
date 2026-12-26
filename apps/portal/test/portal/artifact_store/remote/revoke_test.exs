defmodule Portal.ArtifactStore.Remote.RevokeTest do
  # Changes application env and holds a Postgres advisory lock.
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog
  import Portal.PrecompiledFixtures

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Revoke
  alias Portal.Catalog
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}
  alias Portal.Workers.ArtifactRemoteRevoke

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))
    File.mkdir_p!(Path.join(dir, "store"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:portal, :artifact_store, previous),
        else: Application.delete_env(:portal, :artifact_store)
    end)

    # The run's info line carries the purge advice.
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    builder = builder!("box-revoked")
    run = run!(builder.id)
    Repo.query!("UPDATE catalog_runs SET revoked_at = now() WHERE id = $1", [uuid(run.id)])

    %{s: ArtifactRemoteEnv.put(:upload), builder: builder, result_id: result_id(run.id)}
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)
  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp builder!(name) do
    Portal.Builders.Builder
    |> Ash.Changeset.for_create(:enrol, %{
      name: name,
      fingerprint: "fp-#{System.unique_integer([:positive])}",
      cert_pem: "p",
      cert_expires_at: DateTime.utc_now(),
      enrolled_at: DateTime.utc_now()
    })
    |> Ash.create!(domain: Portal.Builders)
  end

  defp run!(builder_id) do
    name = "rv_#{System.unique_integer([:positive])}"

    {:ok, run} =
      Portal.Catalog.Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0"},
          "finished_at" => "2026-10-10T10:00:00Z",
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          package: name,
          version: "1.0.0",
          run_id: "r-#{name}",
          image_digest: "sha256:x",
          files_dir: System.tmp_dir!(),
          builder_id: builder_id
        }
      )

    run
  end

  defp result_id(run_id) do
    %{rows: [[id]]} =
      Repo.query!("SELECT id FROM catalog_system_results WHERE run_id = $1", [uuid(run_id)])

    id
  end

  # A verified blob in the store, with no local copy, that the system result names.
  defp member!(s, result_id, bytes) do
    sha = sha(bytes)

    Repo.query!(
      "INSERT INTO catalog_artifacts (id, sha256, byte_size, disk_path, inserted_at, updated_at, " <>
        "remote_verified_at) VALUES (gen_random_uuid(), $1, $2, $3, now(), now(), now()) " <>
        "ON CONFLICT (sha256) DO UPDATE SET remote_verified_at = now()",
      [sha, byte_size(bytes), ArtifactStore.blob_path(sha)]
    )

    add_membership!(result_id, sha)
    ArtifactRemoteEnv.put_blob(s, bytes)
  end

  defp add_membership!(result_id, sha) do
    Repo.query!(
      "INSERT INTO catalog_artifact_memberships (id, sha256, system_result_id, inserted_at) " <>
        "VALUES (gen_random_uuid(), $1, $2, now())",
      [sha, result_id]
    )
  end

  defp verified_at(sha) do
    %{rows: [[at]]} =
      Repo.query!("SELECT remote_verified_at FROM catalog_artifacts WHERE sha256 = $1", [sha])

    at
  end

  defp object?(s, sha), do: match?({:ok, _}, FakeS3.get_object(s, "files/" <> sha))

  defp revoke!(builder_id) do
    {result, log} =
      with_log(fn ->
        Remote.with_writer_lock(fn ->
          Revoke.run(builder_id, max_rps: 400, sleep: fn _ -> :ok end)
        end)
      end)

    {:ok, summary} = result
    assert log =~ "; purge the CDN when failed=0"
    summary
  end

  test "an unpublished verified blob of the revoked builder is restored locally, cleared, then deleted",
       %{s: s, builder: builder, result_id: result_id} do
    sha = member!(s, result_id, "revoked bytes")
    refute Catalog.published_sha256?(sha)
    refute ArtifactStore.local?(sha)
    test = self()

    FakeS3.on_delete(s, fn _key ->
      send(test, {:deleting, verified_at(sha), ArtifactStore.local?(sha)})
    end)

    assert %{candidates: 1, kept_published: 0, restored: 1, deleted: 1, failed: 0} =
             revoke!(builder.id)

    # The DELETE came after the local copy and the committed clear.
    assert_received {:deleting, nil, true}

    assert File.read!(ArtifactStore.blob_path(sha)) == "revoked bytes"
    assert verified_at(sha) == nil
    refute object?(s, sha)
  end

  test "a result carried from the builder's run and its pinned builds are candidates too",
       %{s: s, builder: builder} do
    other = run!(nil)

    Repo.query!(
      "UPDATE catalog_system_results SET carried_from_run_id = r.id FROM catalog_runs r " <>
        "WHERE r.builder_id = $1 AND catalog_system_results.run_id = $2",
      [uuid(builder.id), uuid(other.id)]
    )

    carried = member!(s, result_id(other.id), "carried bytes")

    name = Portal.PinnedFixtures.unique()
    pins = Portal.PinnedFixtures.pins(name)

    opts =
      name
      |> Portal.PinnedFixtures.opts(pins, Portal.PinnedFixtures.files(["beam-" <> name]))
      |> Map.put(:builder_id, builder.id)

    {:ok, pinned} =
      Portal.Catalog.Ingestion.ingest_pinned(Portal.PinnedFixtures.result(name, pins), opts)

    Repo.query!("UPDATE catalog_pinned_builds SET revoked_at = now() WHERE id = $1", [
      uuid(pinned.id)
    ])

    pinned_sha = sha("beam-" <> name)
    ArtifactRemoteEnv.mark_verified(pinned_sha)
    ArtifactRemoteEnv.put_blob(s, "beam-" <> name)
    refute Catalog.published_sha256?(carried) or Catalog.published_sha256?(pinned_sha)

    assert %{candidates: 2, deleted: 2, failed: 0} = revoke!(builder.id)
    refute object?(s, carried) or object?(s, pinned_sha)
    assert ArtifactStore.local?(carried) and ArtifactStore.local?(pinned_sha)
  end

  test "a sha another published build serves stays in the bucket",
       %{s: s, builder: builder, result_id: result_id} do
    build = ingest_toolchain_build("rv_pub_#{System.unique_integer([:positive])}", "0.1.0")
    sha = hd(build.file_manifest["ebin"])["sha256"]
    assert Catalog.published_sha256?(sha)
    ArtifactRemoteEnv.mark_verified(sha)
    FakeS3.put_object(s, "files/" <> sha, "published bytes")
    add_membership!(result_id, sha)

    assert %{candidates: 1, kept_published: 1, deleted: 0, failed: 0} = revoke!(builder.id)
    assert object?(s, sha)
    assert %NaiveDateTime{} = verified_at(sha)
  end

  test "a failed restore keeps the object and the row and counts failed",
       %{s: s, builder: builder, result_id: result_id} do
    sha = member!(s, result_id, "unreachable bytes")
    FakeS3.set_fault(s, {:get, :status, 500})

    assert %{candidates: 1, restored: 0, deleted: 0, failed: 1} = revoke!(builder.id)
    FakeS3.set_fault(s, nil)
    assert object?(s, sha)
    assert %NaiveDateTime{} = verified_at(sha)
    refute ArtifactStore.local?(sha)
  end

  test "a failed DELETE in one pass is deleted by the next",
       %{s: s, builder: builder, result_id: result_id} do
    sha = member!(s, result_id, "delete refused once")
    FakeS3.set_fault(s, {:delete, :status, 500})

    assert %{candidates: 1, deleted: 0, failed: 1} = revoke!(builder.id)
    assert verified_at(sha) == nil
    assert object?(s, sha)

    FakeS3.set_fault(s, nil)
    assert %{candidates: 1, restored: 0, deleted: 1, failed: 0} = revoke!(builder.id)
    refute object?(s, sha)
  end

  test "an unverified member object is deleted without a restore",
       %{s: s, builder: builder, result_id: result_id} do
    sha = member!(s, result_id, "never verified")
    Repo.query!("UPDATE catalog_artifacts SET remote_verified_at = NULL WHERE sha256 = $1", [sha])

    assert %{candidates: 1, restored: 0, deleted: 1, failed: 0} = revoke!(builder.id)
    refute object?(s, sha)
    refute ArtifactStore.local?(sha)
  end

  test "a sha of another builder is not a candidate", %{s: s, builder: builder} do
    other = builder!("box-other")
    other_run = run!(other.id)
    sha = member!(s, result_id(other_run.id), "another builder's bytes")

    assert %{candidates: 0, deleted: 0} = revoke!(builder.id)
    assert object?(s, sha)
    assert %NaiveDateTime{} = verified_at(sha)
  end

  test "a run outside the writer lock raises", %{builder: builder} do
    assert_raise ArgumentError, ~r/with_writer_lock/, fn -> Revoke.run(builder.id) end
  end

  describe "the worker" do
    test "is off while the store is off", %{builder: builder} do
      ArtifactRemoteEnv.put(:off)
      job = %Oban.Job{args: %{"builder_id" => builder.id, "pass" => 1}}
      {result, log} = with_log(fn -> ArtifactRemoteRevoke.perform(job) end)
      assert {:ok, :off} = result
      assert log =~ "builder=#{builder.id} skipped"
    end

    test "runs a pass under the lock", %{s: s, builder: builder, result_id: result_id} do
      sha = member!(s, result_id, "worker bytes")
      job = %Oban.Job{args: %{"builder_id" => builder.id, "pass" => 1}}

      {result, _log} = with_log(fn -> ArtifactRemoteRevoke.perform(job) end)

      assert {:ok, %{deleted: 1}} = result
      refute object?(s, sha)
    end

    test "errors when a pass has failures, so Oban tries again",
         %{s: s, builder: builder, result_id: result_id} do
      member!(s, result_id, "worker refused")
      FakeS3.set_fault(s, {:delete, :status, 500})
      job = %Oban.Job{args: %{"builder_id" => builder.id, "pass" => 1}}

      {result, _log} = with_log(fn -> ArtifactRemoteRevoke.perform(job) end)

      assert {:error, {:incomplete, %{failed: 1}}} = result
    end
  end
end
