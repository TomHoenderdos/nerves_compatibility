defmodule Portal.Precompiled.ManifestFormatSwitchTest do
  # The manifest format is config (`Portal.Precompiled.Manifests.format/0`):
  # 2 in production until client 1.0 is published, then 3. A switch must
  # render every package again at the next batch, which then names
  # documents of the new format only, and the manifest routes serve those
  # bytes. Client 0.10.6 reads a batch's `manifests` and fetches
  # `manifests/by-sha/<sha>.json` or `manifests/<package>.json`.
  #
  # Sets the format with `Application.put_env/3`, restored on exit: async: false.
  use PortalWeb.ConnCase, async: false
  @moduletag :tmp_dir

  import Portal.PrecompiledFixtures

  alias Portal.Catalog
  alias Portal.Precompiled.{Batches, Envelope, Keys, ManifestRefs, Manifests, Offline}

  @key Portal.Precompiled.Manifests
  @fixed "28.5.0.10"
  @unset :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
  @host_input [
    %{"kind" => "env", "name" => "GITHUB_ACTIONS", "value" => @unset, "set_by" => "host"}
  ]

  setup %{tmp_dir: dir} do
    Portal.PrecompiledTrust.signing_key!(dir)
    previous = Application.fetch_env(:portal, @key)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:portal, @key, value)
        :error -> Application.delete_env(:portal, @key)
      end
    end)
  end

  defp format!(format), do: Application.put_env(:portal, @key, format: format)

  defp documents(batch) do
    Map.new(Batches.manifests(batch), fn {name, sha} ->
      {:ok, bytes} = Manifests.read_intact(sha)
      {name, JSON.decode!(bytes)}
    end)
  end

  defp packages! do
    tc_a = "tc_switch_a_#{System.unique_integer([:positive])}"
    tc_b = "tc_switch_b_#{System.unique_integer([:positive])}"
    ingest_toolchain_build(tc_a, "0.1.0", otp_full: @fixed)
    ingest_toolchain_build(tc_b, "0.2.0", otp_full: @fixed)
    # A firmware run on OTP 26, a major without a floor.
    run = ingest_with_artifact()
    [tc_a, tc_b, run["package"]["name"]]
  end

  test "a batch after a switch to format 2 names format-2 documents for every package, and back",
       %{conn: conn} do
    names = packages!()

    format!(3)
    {:ok, b3} = Portal.BatchHooks.build_and_sign()
    docs3 = documents(b3)
    assert Enum.sort(Map.keys(docs3)) == Enum.sort(names)
    assert Enum.all?(docs3, fn {_name, doc} -> doc["format"] == 3 end)

    format!(2)
    {:ok, b2} = Portal.BatchHooks.build_and_sign()
    docs2 = documents(b2)
    assert Enum.sort(Map.keys(docs2)) == Enum.sort(names)

    for name <- names do
      sha2 = Batches.manifests(b2)[name]
      sha3 = Batches.manifests(b3)[name]
      refute sha2 == sha3, name

      doc = docs2[name]
      assert doc["format"] == 2, name
      assert [_ | _] = doc["versions"] |> Map.values() |> Enum.flat_map(& &1["builds"]), name

      # Recorded under format 2, so the by-sha route serves it, and no
      # longer the format-3 document of the batch before.
      assert ManifestRefs.named?(sha2), name
      refute ManifestRefs.named?(sha3), name

      {:ok, bytes} = Manifests.read_intact(sha2)

      by_sha = get(conn, "/api/precompiled/manifests/by-sha/#{sha2}.json")
      assert by_sha.status == 200
      assert by_sha.resp_body == bytes

      assert get(conn, "/api/precompiled/manifests/by-sha/#{sha3}.json").status == 404

      by_name = get(conn, "/api/precompiled/manifests/#{name}.json")
      assert by_name.status == 200
      assert by_name.resp_body == bytes
      assert Manifests.render(name) == {:ok, bytes}
    end

    format!(3)
    {:ok, b3_again} = Portal.BatchHooks.build_and_sign()
    assert Batches.manifests(b3_again) == Batches.manifests(b3)
    assert Enum.all?(documents(b3_again), fn {_name, doc} -> doc["format"] == 3 end)

    for {_name, sha} <- Batches.manifests(b3_again) do
      assert ManifestRefs.named?(sha)
    end
  end

  test "without a switch the next batch reuses every package's manifest" do
    names = packages!()
    format!(2)
    {:ok, b1} = Portal.BatchHooks.build_and_sign()
    {:ok, b2} = Portal.BatchHooks.build_and_sign()
    assert Batches.manifests(b2) == Batches.manifests(b1)
    assert Enum.sort(Map.keys(Batches.manifests(b2))) == Enum.sort(names)
  end

  # Client 0.10.6 knows no compiler floor and takes a build by OTP major
  # alone. Format 2 still lists every build: below the floor, of unknown
  # side, and with no `otp_compiler` at all, as format 3 does.
  test "format 2 lists every build, whatever its compiler's side of the floor" do
    name = "tc_floor_#{System.unique_integer([:positive])}"
    ingest_toolchain_build(name, "0.1.0", otp_full: @fixed)
    ingest_toolchain_build(name, "0.2.0", otp_full: "28.4.1")
    ingest_toolchain_build(name, "0.3.0")
    ingest_toolchain_build(name, "0.4.0", otp_full: "28.5.1")

    format!(3)
    doc3 = Catalog.precompiled_manifest(name)

    format!(2)
    doc2 = Catalog.precompiled_manifest(name)
    assert doc2["format"] == 2

    compilers =
      for version <- ~w(0.1.0 0.2.0 0.3.0 0.4.0) do
        assert [entry] = doc2["versions"][version]["builds"], version
        assert doc3["versions"][version]["builds"] == [entry], version
        Map.get(entry["build"], "otp_compiler", :absent)
      end

    assert compilers == [@fixed, "28.4.1", :absent, "28.5.1"]
  end

  # The OpenAPI Manifest schema documents both formats: a format-2
  # response conforms to it, every list and object of a version included.
  test "a format-2 manifest response conforms to the documented schema", %{conn: conn} do
    name = "tc_schema_#{System.unique_integer([:positive])}"
    ingest_toolchain_build(name, "0.1.0", otp_full: @fixed)

    ingest_toolchain_build(name, "0.1.0",
      otp_full: @fixed,
      deps_lock: %{"jason" => %{"version" => "1.4.4", "checksum" => "j"}},
      variant: :world_phx
    )

    ingest_toolchain_build(name, "0.2.0", otp_full: @fixed, compile_inputs: @host_input)

    format!(2)
    conn = get(conn, "/api/precompiled/manifests/#{name}.json")
    body = PortalWeb.ApiSpecAssertions.assert_documented_response(conn, "getManifest")
    assert body["format"] == 2
    assert Map.keys(body["versions"]["0.1.0"]) |> Enum.sort() == ~w(builds builds_closure)
    assert Map.keys(body["versions"]["0.2.0"]) |> Enum.sort() == ~w(builds builds_with_inputs)
  end

  describe "an offline bundle" do
    @manifest2 ~s({"format":2,"versions":{}})
    @manifest3 ~s({"format":3,"versions":{}})

    test "holds documents of the current format only", %{tmp_dir: dir} do
      key = Keys.generate()
      root = signed_root([key])
      File.write!(Path.join(dir, "root.json"), root)
      File.mkdir_p!(Path.join(dir, "manifests"))

      for {format, good, bad} <- [{2, @manifest2, @manifest3}, {3, @manifest3, @manifest2}] do
        format!(format)

        File.write!(Path.join(dir, "manifests/recon.json"), good)
        write_batch!(dir, key, %{"recon" => sha256(good)})
        assert {:ok, _} = Offline.check_bundle(dir, root), inspect(format)

        File.write!(Path.join(dir, "manifests/recon.json"), bad)
        write_batch!(dir, key, %{"recon" => sha256(bad)})

        assert {:error, "manifest recon is not a manifest of format #{format}"} ==
                 Offline.check_bundle(dir, root)
      end
    end
  end

  defp signed_root(keys) do
    ids = Enum.map(keys, & &1.keyid)

    payload =
      Portal.PrecompiledTrust.payload(%{
        version: 1,
        expires: ~U[2030-01-01 00:00:00Z],
        keys: Enum.map(keys, &{&1.keyid, &1.public}),
        roles: %{"root" => {ids, 1}, "batch" => {ids, 1}}
      })

    JSON.encode!(Envelope.sign_legacy(payload, Enum.map(keys, &{&1.keyid, &1.private})))
  end

  defp write_batch!(dir, key, manifests) do
    batch =
      JSON.encode!(%{
        "version" => 1,
        "sequence" => 7,
        "issued" => "2026-11-09T00:00:00Z",
        "expires" => "2026-11-16T00:00:00Z",
        "manifests" => manifests
      })

    File.write!(
      Path.join(dir, "batch.json"),
      JSON.encode!(Envelope.sign_legacy(batch, [{key.keyid, key.private}]))
    )
  end

  defp sha256(b), do: Base.encode16(:crypto.hash(:sha256, b), case: :lower)
end
