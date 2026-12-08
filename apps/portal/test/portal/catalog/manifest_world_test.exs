defmodule Portal.Catalog.ManifestWorldTest do
  # A world build (`Compatibility.Worlds`) is served only as a
  # `closure_only` entry, which only a client that checks the whole env
  # closure takes, and a device never. It is not in the signed batch beyond
  # the manifest's own hash.
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures
  import PortalWeb.ApiSpecAssertions

  alias Portal.{Catalog, ManifestView}

  @with_lock %{"jason" => %{"version" => "1.4.4", "checksum" => "j"}}
  @world_lock %{
    "jason" => %{"version" => "1.4.4", "checksum" => "j"},
    "decimal" => %{"version" => "2.3.0", "checksum" => "d"}
  }
  @unset :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
  @inputs [%{"kind" => "env", "name" => "GITHUB_ACTIONS", "value" => @unset, "set_by" => "host"}]

  defp name(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp revoke!(build),
    do: build |> Ash.Changeset.for_update(:revoke, %{}) |> Ash.update!(domain: Catalog)

  defp encode(manifest), do: Jason.encode!(manifest)

  test "a package with no world rows renders the bytes it always did" do
    name = name("plain")
    ingest_toolchain_build(name, "1.0.0", deps_lock: @with_lock)
    ingest_toolchain_build(name, "1.0.0", deps_lock: %{}, variant: :without)

    before = Catalog.precompiled_manifest(name)
    bytes = encode(before)

    assert Map.keys(before["versions"]["1.0.0"]) == ["builds"]
    refute bytes =~ "closure_only"
    refute bytes =~ ~s("variant")

    world = ingest_toolchain_build(name, "1.0.0", deps_lock: @world_lock, variant: :world_phx)
    assert world.status == :pass

    with_world = Catalog.precompiled_manifest(name)

    assert ManifestView.entries(with_world, "1.0.0", []) ==
             ManifestView.entries(before, "1.0.0", :all)

    revoke!(world)
    assert encode(Catalog.precompiled_manifest(name)) == bytes
  end

  test "a world build appears only closure-only, marked with its variant" do
    name = name("world")
    ingest_toolchain_build(name, "1.0.0", deps_lock: @with_lock)
    ingest_toolchain_build(name, "1.0.0", deps_lock: @world_lock, variant: :world_phx)

    manifest = Catalog.precompiled_manifest(name)
    assert_api_schema(manifest, "Manifest")
    %{"versions" => %{"1.0.0" => version}} = manifest

    assert [with_entry, world_entry] = version["builds"]
    assert %{"build" => with_build} = with_entry
    assert with_build["deps"] == @with_lock
    refute Map.has_key?(with_build, "variant")
    refute Map.has_key?(with_entry, "closure_only")

    assert %{"target" => "pure_elixir", "closure_only" => true, "build" => world_build} =
             world_entry

    assert world_build["deps"] == @world_lock
    assert world_build["variant"] == "world_phx"
  end

  test "a world build with inputs to check is still closure-only" do
    name = name("inputs")

    ingest_toolchain_build(name, "1.0.0",
      deps_lock: @world_lock,
      variant: :world_phx,
      compile_inputs: @inputs
    )

    version = Catalog.precompiled_manifest(name)["versions"]["1.0.0"]

    assert [%{"closure_only" => true, "build" => %{"compile_inputs" => [_]}}] = version["builds"]
  end

  test "a version with only world builds lists only closure-only builds" do
    name = name("only_world")
    ingest_toolchain_build(name, "1.0.0", deps_lock: @world_lock, variant: :world_phx)

    assert %{"versions" => %{"1.0.0" => %{"builds" => [%{"closure_only" => true}]}}} =
             Catalog.precompiled_manifest(name)
  end

  @tag :tmp_dir
  test "the signed batch carries a world row only in its manifest's hash", %{tmp_dir: dir} do
    Portal.PrecompiledTrust.signing_key!(dir)

    name = name("batch")
    ingest_toolchain_build(name, "1.0.0", deps_lock: @world_lock, variant: :world_phx)

    assert %{"versions" => %{"1.0.0" => %{"builds" => [%{"closure_only" => true}]}}} =
             Catalog.precompiled_manifest(name)

    {:ok, batch} = Portal.Precompiled.Batches.build_and_sign()

    refute batch.payload =~ "world_phx"
    refute batch.payload =~ "closure_only"
    sha = Portal.Precompiled.Batches.manifests(batch)[name]
    assert {:ok, bytes} = Portal.Precompiled.Manifests.read(sha)
    assert bytes =~ "world_phx"
  end

  test "the newest world build per closure is picked among the closure-only builds" do
    name = name("newest")

    ingest_toolchain_build(name, "1.0.0",
      deps_lock: @world_lock,
      variant: :world_phx,
      finished_at: "2026-10-24T10:00:00Z"
    )

    ingest_toolchain_build(name, "1.0.0",
      deps_lock: @world_lock,
      variant: :world_phx,
      builder_version: 2,
      finished_at: "2026-11-01T10:00:00Z"
    )

    assert [%{"closure_only" => true, "build" => build}] =
             Catalog.precompiled_manifest(name)["versions"]["1.0.0"]["builds"]

    assert build["run_id"] != nil
  end
end
