defmodule Portal.ManifestPlacesTest do
  # Review L2 of the manifest format 3 writer: five places of the format-2
  # lists had no render from real rows in the suite (L6 a sibling with
  # inputs to check, L8 a plain foreign sibling, L10 a foreign closure
  # sibling, L15 a checked relocated build, L16 a closure relocated build).
  # Each test here ingests rows that make one of them, and every render goes
  # past the golden check (`Portal.ManifestGolden`) as in the rest of the
  # suite. The assertions name the entry a client sees: its kind, flag and
  # mode.
  use Portal.DataCase, async: false

  import Portal.PinnedFixtures

  alias Portal.Catalog
  alias Portal.Catalog.Ingestion
  alias Portal.Precompiled.ManifestEntry

  @unset :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
  @host [%{"kind" => "env", "name" => "GITHUB_ACTIONS", "value" => @unset, "set_by" => "host"}]
  @world_lock %{
    "decimal" => %{"version" => "2.1.1", "checksum" => "abc"},
    "jason" => %{"version" => "1.4.4", "checksum" => "j"}
  }

  defp on!(fields), do: {:ok, _} = Portal.Settings.save(Map.new(fields, &{&1, true}))

  defp entries(name, version \\ "1.0.0"),
    do: get_in(Catalog.precompiled_manifest(name), ["versions", version, "builds"]) || []

  # The entry's place as a client reads it.
  defp place(entry) do
    {ManifestEntry.kind(entry), Map.get(entry, "closure_only", false),
     ManifestEntry.sibling?(entry),
     Compatibility.CompileInputs.needs_check?(entry["build"]["compile_inputs"])}
  end

  # A toolchain build (not pinned) of `name` with its deterministic sibling,
  # both with `inputs` as their compile inputs.
  defp toolchain_with_sibling!(name, inputs) do
    pins = pins(name)
    {normal, det} = beam_pair(name)

    build =
      result(name, pins, beams: [normal])["toolchain_build"]
      |> Map.put("compile_inputs", inputs)

    sibling =
      Map.merge(build, %{
        "erl_compiler_options" => ["deterministic"],
        "file_manifest" => %{"ebin" => [entry("ebin/m0.beam", det)], "priv" => []}
      })

    result =
      name
      |> result(pins, beams: [normal])
      |> Map.put("toolchain_build", build)
      |> Map.put("deterministic_build", sibling)
      |> Map.put("requested_optional_deps", "include")

    job = name |> opts(pins, files([normal, det])) |> Map.drop([:pins, :pin_hash, :target])
    {:ok, _row} = Ingestion.ingest_toolchain(result, job)
    {normal, det}
  end

  defp ebin_sha(%{"ebin" => [%{"sha256" => sha} | _]}), do: sha

  test "L6: a sibling of a build with inputs to check is a checked regular sibling" do
    on!([:deterministic_builds_enabled])
    name = unique()
    {normal, det} = toolchain_with_sibling!(name, @host)

    assert [build, sibling] = entries(name)
    assert place(build) == {:regular, false, false, true}
    assert place(sibling) == {:regular, false, true, true}
    assert ebin_sha(build) == sha(normal) and ebin_sha(sibling) == sha(det)
  end

  test "L8: a sibling of kino's own toolchain build is a plain foreign sibling" do
    on!([:deterministic_builds_enabled, :foreign_priv_enabled])
    {normal, det} = toolchain_with_sibling!("kino", [])

    assert [build, sibling] = entries("kino")
    assert place(build) == {:foreign, false, false, false}
    assert place(sibling) == {:foreign, false, true, false}
    assert sibling["build"]["foreign_priv_target"] == "kino"
    assert ebin_sha(build) == sha(normal) and ebin_sha(sibling) == sha(det)
  end

  test "L10: a sibling of kino's own pinned build is a foreign closure sibling" do
    on!([:deterministic_builds_enabled, :foreign_priv_enabled])
    pins = pins("kino")
    {normal, det} = beam_pair("kino")

    sibling =
      result("kino", pins)["toolchain_build"]
      |> Map.merge(%{
        "erl_compiler_options" => ["deterministic"],
        "file_manifest" => %{"ebin" => [entry("ebin/m0.beam", det)], "priv" => []}
      })

    result = result("kino", pins, beams: [normal], sibling: sibling)
    {:ok, _row} = Ingestion.ingest_pinned(result, opts("kino", pins, files([normal, det])))

    assert [build, listed] = entries("kino")
    assert place(build) == {:foreign, true, false, false}
    assert place(listed) == {:foreign, true, true, false}
    assert ebin_sha(listed) == sha(det)
  end

  describe "relocated" do
    import Portal.PrecompiledFixtures, only: [ingest_toolchain_build: 3]

    defp record(name), do: Portal.Test.RelocationFixtures.record(name)

    test "L15: a relocated build with inputs to check is a checked relocated entry" do
      on!([:relocated_enabled])
      name = "fine_#{System.unique_integer([:positive])}"

      ingest_toolchain_build(name, "0.2.0",
        compile_env_rule: 1,
        relocation: record(name),
        compile_inputs: @host
      )

      assert [entry] = entries(name, "0.2.0")
      assert place(entry) == {:relocated, false, false, true}
      assert entry["relocation"] == record(name)
    end

    test "L16: a relocated world build is a closure relocated entry" do
      on!([:relocated_enabled])
      name = "fine_#{System.unique_integer([:positive])}"

      ingest_toolchain_build(name, "0.2.0",
        compile_env_rule: 1,
        relocation: record(name),
        variant: :world_phx,
        deps_lock: @world_lock
      )

      assert [entry] = entries(name, "0.2.0")
      assert place(entry) == {:relocated, true, false, false}
      assert entry["build"]["variant"] == "world_phx"
    end
  end

  # A run's passing `host` system (its host compile) is never a build: the
  # writer emits no entry with `target: "host"`, which a client reads as
  # malformed, so no real render loses a build to that rule.
  test "a run with a passing host system renders no host entry and drops nothing" do
    import Portal.PrecompiledFixtures, only: [ingest_with_artifact: 0]
    import ExUnit.CaptureLog

    {manifest, log} =
      with_log(fn ->
        result = ingest_with_artifact()
        assert result["systems"]["host"]["status"] == "pass"
        Catalog.precompiled_manifest(result["package"]["name"])
      end)

    entries = for {_v, v} <- manifest["versions"], e <- v["builds"], do: e
    assert entries != []
    refute Enum.any?(entries, &(&1["target"] == "host"))
    refute Enum.any?(entries, &(ManifestEntry.kind(&1) == :malformed))
    refute log =~ "manifest entry left out"
  end
end
