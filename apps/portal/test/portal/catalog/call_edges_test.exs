defmodule Portal.Catalog.CallEdgesTest do
  # Spec #108: a toolchain build that passed only because its call edges
  # scoped a closure dependency's host taint is published under
  # `builds_with_edges` alone, while `publish_call_edges` is on; no list an
  # earlier client reads ever holds it.
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures
  import PortalWeb.ApiSpecAssertions

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, ToolchainBuild}

  defp name, do: "ce_tc_#{System.unique_integer([:positive])}"

  @strict %{
    "v" => 1,
    "complete" => true,
    "reached" => ["decimal"],
    "names" => [],
    "loud" => [],
    "scoped" => []
  }
  @scoped %{@strict | "reached" => [], "scoped" => ["decimal"]}
  @incomplete %{"v" => 1, "complete" => false, "reason" => "no edge files", "scoped" => []}

  setup do
    on_exit(fn -> Portal.Settings.save(%{publish_call_edges: false}) end)
    :ok
  end

  defp publish(on), do: {:ok, _} = Portal.Settings.save(%{publish_call_edges: on})

  test "a strict pass with call edges stays under builds" do
    name = name()
    tb = ingest_toolchain_build(name, "0.1.0", judge_revision: 21, call_edges: @strict)
    assert tb.call_edges["scoped"] == []
    refute ToolchainBuild.scoped?(tb)

    v = Catalog.precompiled_manifest_v2(name)["versions"]["0.1.0"]
    assert [_] = v["builds"]
    refute Map.has_key?(v, "builds_with_edges")
  end

  test "a complete build carries its edges while the switch is on, and only then" do
    name = name()
    edges = Map.put(@strict, "apps", %{"decimal" => "decimal"})
    ingest_toolchain_build(name, "0.1.0", judge_revision: 21, call_edges: edges)

    [off] = Catalog.precompiled_manifest_v2(name)["versions"]["0.1.0"]["builds"]
    refute Map.has_key?(off["build"], "edges")

    publish(true)
    manifest = Catalog.precompiled_manifest_v2(name)
    [on] = manifest["versions"]["0.1.0"]["builds"]

    assert on["build"]["edges"] == %{
             "v" => 1,
             "reached" => ["decimal"],
             "names" => [],
             "apps" => %{"decimal" => "decimal"}
           }

    assert_api_schema(manifest, "ManifestV2")
  end

  test "edges that reached everything are never published" do
    name = name()
    publish(true)

    ingest_toolchain_build(name, "0.1.0",
      judge_revision: 21,
      call_edges: %{@strict | "reached" => "all"}
    )

    [build] = Catalog.precompiled_manifest_v2(name)["versions"]["0.1.0"]["builds"]
    refute Map.has_key?(build["build"], "edges")
  end

  test "a scoped pass is published nowhere while the switch is off" do
    name = name()
    tb = ingest_toolchain_build(name, "0.1.0", judge_revision: 21, call_edges: @scoped)
    assert ToolchainBuild.scoped?(tb)
    publish(false)

    v = Catalog.precompiled_manifest_v2(name)["versions"]["0.1.0"]
    assert v == nil or (v["builds"] == [] and not Map.has_key?(v, "builds_with_edges"))
  end

  test "a scoped pass is listed under builds_with_edges only, while the switch is on" do
    name = name()
    ingest_toolchain_build(name, "0.1.0", judge_revision: 21, call_edges: @scoped)
    publish(true)

    manifest = Catalog.precompiled_manifest_v2(name)
    v = manifest["versions"]["0.1.0"]
    assert %{"builds" => [], "builds_with_edges" => [build]} = v
    refute Map.has_key?(v, "builds_with_inputs")
    refute Map.has_key?(v, "builds_closure")
    assert build["target"] == "pure_elixir"
    assert_api_schema(manifest, "ManifestV2")
    # Format 1 never lists a toolchain build.
    assert Catalog.precompiled_manifest(name) == nil
  end

  test "a revision 21 pass without usable edges is published nowhere" do
    name = name()
    publish(true)
    tb = ingest_toolchain_build(name, "0.1.0", judge_revision: 21, call_edges: %{"v" => 2})
    assert tb.call_edges == nil
    assert ToolchainBuild.scoped?(tb)

    v = Catalog.precompiled_manifest_v2(name)["versions"]["0.1.0"]
    assert v == nil or (v["builds"] == [] and not Map.has_key?(v, "builds_with_edges"))
  end

  test "incomplete edges are a strict pass, a pass before revision 21 needs none" do
    for {opts, scoped?} <- [
          {[judge_revision: 21, call_edges: @incomplete], false},
          {[judge_revision: 15], false}
        ] do
      name = name()
      tb = ingest_toolchain_build(name, "0.1.0", opts)
      assert ToolchainBuild.scoped?(tb) == scoped?
      assert [_] = Catalog.precompiled_manifest_v2(name)["versions"]["0.1.0"]["builds"]
    end
  end

  test "a pass whose observations name a taint is scoped whatever its edges say" do
    name = name()

    tb =
      ingest_toolchain_build(name, "0.1.0",
        judge_revision: 21,
        call_edges: @strict,
        compile_observations: %{"taint" => %{"fine" => "bakes the build path: x"}}
      )

    assert tb.call_edges["scoped"] == ["fine"]
    assert ToolchainBuild.scoped?(tb)
    assert Catalog.precompiled_manifest_v2(name) == nil
  end

  test "the switch is part of every fingerprint" do
    name = name()
    ingest_toolchain_build(name, "0.1.0", judge_revision: 21, call_edges: @scoped)
    publish(false)
    off = Catalog.precompiled_fingerprints()[name]
    publish(true)
    on = Catalog.precompiled_fingerprints()[name]
    assert off != on
  end

  describe "call_edges/1" do
    test "keeps a well-formed record and drops anything else" do
      assert Ingestion.call_edges(%{"call_edges" => @scoped}) == @scoped
      assert Ingestion.call_edges(%{"call_edges" => @incomplete}) == @incomplete

      for bad <- [
            %{@scoped | "scoped" => "decimal"},
            %{@scoped | "reached" => nil},
            %{@scoped | "names" => [1]},
            Map.delete(@scoped, "scoped"),
            %{@scoped | "v" => 2},
            "all"
          ] do
        assert Ingestion.call_edges(%{"call_edges" => bad}) == nil, inspect(bad)
      end

      assert Ingestion.call_edges(%{}) == nil
    end
  end
end
