defmodule Portal.Catalog.CompileInputsTest do
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures
  import PortalWeb.ApiSpecAssertions

  alias Portal.Catalog
  alias Portal.Repo

  @fixture Path.join([__DIR__, "..", "..", "support", "fixtures", "result.json"])
  @unset :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
  @host [%{"kind" => "env", "name" => "GITHUB_ACTIONS", "value" => @unset, "set_by" => "host"}]
  @own [
    %{
      "kind" => "env",
      "name" => "B",
      "value" => @unset,
      "set_by" => "build",
      "inputs" => "recorded"
    }
  ]

  defp name, do: "ci_tc_#{System.unique_integer([:positive])}"

  # A regular entry whose inputs a client must check: in format 3 it is one
  # of the version's `builds` like any other, its inputs on it.
  defp assert_checked(entry) do
    assert Portal.Precompiled.ManifestEntry.kind(entry) == :regular
    refute Map.has_key?(entry, "closure_only")
    assert Compatibility.CompileInputs.needs_check?(entry["build"]["compile_inputs"])
  end

  # The fixture run with the deps lock and package checksum a manifest build
  # requires.
  defp result_fixture do
    @fixture
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("deps_lock", %{"decimal" => %{"version" => "2.1.1", "checksum" => "abc"}})
    |> Map.put("package_checksum", "outer")
  end

  test "a build that needs a check is stored and published with its inputs" do
    name = name()
    tb = ingest_toolchain_build(name, "0.3.0", compile_inputs: @host)
    assert tb.compile_inputs == @host

    manifest = Catalog.precompiled_manifest(name)
    assert %{"builds" => [build]} = manifest["versions"]["0.3.0"]
    assert_checked(build)
    assert build["build"]["compile_inputs"] == @host
    assert_api_schema(manifest, "Manifest")
  end

  test "a build with a config_order item is published with its inputs" do
    name = name()

    order = [
      %{
        "kind" => "config_order",
        "app" => "fx",
        "path" => ["k"],
        "reader" => "r",
        "default" => @unset,
        "seen" => @unset
      }
    ]

    tb = ingest_toolchain_build(name, "0.3.0", compile_inputs: order)
    assert tb.compile_inputs == order
    manifest = Catalog.precompiled_manifest(name)
    assert %{"builds" => [build]} = manifest["versions"]["0.3.0"]
    assert_checked(build)
    assert_api_schema(manifest, "Manifest")
  end

  test "a build with a platform_define item is published with its inputs" do
    name = name()
    define = [%{"kind" => "platform_define", "regex" => "R14", "matched" => false}]

    tb = ingest_toolchain_build(name, "0.3.0", compile_inputs: define)
    assert tb.compile_inputs == define
    manifest = Catalog.precompiled_manifest(name)
    assert %{"builds" => [build]} = manifest["versions"]["0.3.0"]
    assert_checked(build)
    assert build["build"]["compile_inputs"] == define
    assert_api_schema(manifest, "Manifest")
  end

  test "a build with an endian item is published with its inputs" do
    name = name()
    endian = [%{"kind" => "endian", "value" => "little"}]

    tb = ingest_toolchain_build(name, "0.3.0", compile_inputs: endian)
    assert tb.compile_inputs == endian
    manifest = Catalog.precompiled_manifest(name)
    assert %{"builds" => [build]} = manifest["versions"]["0.3.0"]
    assert_checked(build)
    assert build["build"]["compile_inputs"] == endian
    assert_api_schema(manifest, "Manifest")
  end

  test "a build with an os_type item, with or without the name, is published with its inputs" do
    for {version, os_type} <- [
          {"0.3.0", %{"kind" => "os_type", "family" => "unix", "name" => "linux"}},
          {"0.3.1", %{"kind" => "os_type", "family" => "unix"}}
        ] do
      name = name()
      tb = ingest_toolchain_build(name, version, compile_inputs: [os_type])
      assert tb.compile_inputs == [os_type]
      manifest = Catalog.precompiled_manifest(name)
      assert %{"builds" => [build]} = manifest["versions"][version]
      assert_checked(build)
      assert build["build"]["compile_inputs"] == [os_type]
      assert_api_schema(manifest, "Manifest")
    end
  end

  # Review S5 N6: a build whose only input is `config_all` carries it, so a
  # client compares it.
  test "a build whose only input is config_all is published with its inputs" do
    name = name()
    all = [%{"kind" => "config_all", "app" => "tz", "entries" => []}]
    tb = ingest_toolchain_build(name, "0.3.0", compile_inputs: all)
    assert tb.compile_inputs == all

    manifest = Catalog.precompiled_manifest(name)
    assert %{"builds" => [build]} = manifest["versions"]["0.3.0"]
    assert_checked(build)
    assert build["build"]["compile_inputs"] == all
    assert_api_schema(manifest, "Manifest")
  end

  test "a build whose inputs need no check is listed with the field" do
    name = name()
    ingest_toolchain_build(name, "0.3.0", compile_inputs: @own)
    version = Catalog.precompiled_manifest(name)["versions"]["0.3.0"]
    assert [%{"build" => %{"compile_inputs" => @own}} = entry] = version["builds"]
    refute Map.has_key?(entry, "closure_only")
  end

  test "a build made before the field renders exactly as before" do
    name = name()
    ingest_toolchain_build(name, "0.3.0")
    [build] = Catalog.precompiled_manifest(name)["versions"]["0.3.0"]["builds"]
    refute Map.has_key?(build["build"], "compile_inputs")
  end

  # A list the shared shape rejects still says the compile read something:
  # it is stored as config_unrecorded, which needs a check, never as none.
  test "malformed inputs store config_unrecorded and drop compile_env, so nothing publishes" do
    bad_order = %{
      "kind" => "config_order",
      "app" => "a=b",
      "path" => ["k"],
      "reader" => "r",
      "default" => @unset,
      "seen" => @unset
    }

    for bad <- [
          [%{"kind" => "teleport"}],
          [%{"kind" => "env", "name" => "X"}],
          @host ++ [bad_order],
          "nope"
        ] do
      name = name()
      tb = ingest_toolchain_build(name, "0.3.0", compile_env: [], compile_inputs: bad)
      assert tb.compile_inputs == [%{"kind" => "config_unrecorded"}]
      assert tb.compile_env == nil
      assert Catalog.precompiled_manifest(name) == nil
    end
  end

  test "the manifest's builds never list a run result with malformed inputs" do
    bad = @host ++ [%{"kind" => "config_order", "app" => "", "path" => ["k"]}]

    result =
      result_fixture()
      |> put_in(["systems", "nerves_system_rpi4", "compile_inputs"], bad)
      |> put_in(["systems", "nerves_system_rpi4", "compile_env"], [])

    ingest_with_artifact(result)
    name = result["package"]["name"]
    version = result["package"]["version"]
    manifest = Catalog.precompiled_manifest(name)

    builds = (manifest && manifest["versions"][version]["builds"]) || []
    refute Enum.any?(builds, &(&1["target"] == "nerves_system_rpi4"))
  end

  test "an unrecordable compile_env value is kept" do
    name = name()
    env = [%{"app" => "fx", "path" => ["k"], "value" => "unrecordable"}]
    tb = ingest_toolchain_build(name, "0.3.0", compile_env: env, compile_inputs: [])
    assert tb.compile_env == env
  end

  test "a run result that needs a check is listed with its inputs" do
    result =
      result_fixture()
      |> put_in(["systems", "nerves_system_rpi4", "compile_inputs"], [%{"kind" => "env_all"}])
      |> put_in(["systems", "nerves_system_rpi4", "compile_env"], [])

    ingest_with_artifact(result)
    name = result["package"]["name"]
    version = result["package"]["version"]
    manifest = Catalog.precompiled_manifest(name)

    assert [rpi4] =
             Enum.filter(
               manifest["versions"][version]["builds"],
               &(&1["target"] == "nerves_system_rpi4")
             )

    assert_checked(rpi4)
  end

  test "a change to compile_inputs changes the package's fingerprint" do
    name = name()
    tb = ingest_toolchain_build(name, "0.3.0", compile_inputs: [])
    before = Catalog.precompiled_fingerprints()[name]

    Repo.query!(
      ~s(UPDATE catalog_toolchain_builds SET compile_inputs = ARRAY['{"kind":"env_all"}'::jsonb] WHERE id = $1),
      [Ecto.UUID.dump!(tb.id)]
    )

    refute Catalog.precompiled_fingerprints()[name] == before
  end

  test "a newer build that needs a check never hides an older plain one of the same key" do
    name = name()

    ingest_toolchain_build(name, "0.3.0",
      builder_version: 1,
      finished_at: "2026-10-24T10:00:00Z",
      compile_inputs: []
    )

    ingest_toolchain_build(name, "0.3.0",
      builder_version: 2,
      finished_at: "2026-11-13T10:00:00Z",
      compile_inputs: @host
    )

    # Newest per key within each place, so both stay: the plain one first.
    version = Catalog.precompiled_manifest(name)["versions"]["0.3.0"]
    assert [%{"build" => plain}, %{"build" => checked}] = version["builds"]
    assert plain["compile_inputs"] == []
    assert checked["compile_inputs"] == @host
  end

  test "a rebuild replaces the stored inputs" do
    name = name()
    ingest_toolchain_build(name, "0.3.0", compile_inputs: @host)
    tb = ingest_toolchain_build(name, "0.3.0", compile_inputs: @own)
    assert tb.compile_inputs == @own
    assert Repo.reload!(tb).compile_inputs == @own
  end
end
