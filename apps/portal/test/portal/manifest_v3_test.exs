defmodule Portal.ManifestV3Test do
  # The converter of the manifest format 3 design (3.3) and the golden
  # check every render of the suite goes through (`Portal.ManifestGolden`).
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures

  alias Portal.{Catalog, ManifestGolden, ManifestV3}

  defp entry(id), do: %{"target" => "pure_elixir", "build" => %{"run_id" => id}}
  defp closure(id), do: Map.put(entry(id), "closure_only", true)

  test "every format-2 list lands in one list, in the order of design 3.3" do
    lists = fn prefix ->
      %{
        "builds" => [entry("#{prefix}1")],
        "builds_with_inputs" => [entry("#{prefix}2")],
        "builds_closure" => [entry("#{prefix}3")]
      }
    end

    v2 = %{
      "format" => 2,
      "updated_at" => "2026-12-08T10:00:00Z",
      "versions" => %{
        "1.0.0" =>
          Map.merge(lists.("r"), %{
            "builds_host_native" => [entry("h1"), entry("h2")],
            "foreign_priv" => lists.("f"),
            "relocated" => lists.("x"),
            "deterministic" => Map.put(lists.("d"), "foreign_priv", lists.("df"))
          }),
        "2.0.0" => %{"builds" => []}
      }
    }

    assert ManifestV3.from_v2(v2) == %{
             "format" => 3,
             "updated_at" => "2026-12-08T10:00:00Z",
             "versions" => %{
               "1.0.0" => %{
                 "builds" => [
                   entry("r1"),
                   entry("r2"),
                   closure("r3"),
                   entry("h1"),
                   entry("h2"),
                   entry("f1"),
                   entry("f2"),
                   closure("f3"),
                   entry("x1"),
                   entry("x2"),
                   closure("x3"),
                   entry("d1"),
                   entry("d2"),
                   closure("d3"),
                   entry("df1"),
                   entry("df2"),
                   closure("df3")
                 ]
               },
               "2.0.0" => %{"builds" => []}
             }
           }

    assert ManifestV3.from_v2(nil) == nil
  end

  test "a key the converter does not know raises, so no list is lost" do
    base = %{"format" => 2, "updated_at" => nil}

    for version <- [
          %{"builds" => [], "builds_other" => []},
          %{"builds" => [], "foreign_priv" => %{"builds" => [], "x" => []}},
          %{"builds" => [], "deterministic" => %{"builds" => [], "relocated" => %{}}}
        ] do
      assert_raise ArgumentError, fn ->
        ManifestV3.from_v2(Map.put(base, "versions", %{"1.0.0" => version}))
      end
    end

    assert_raise ArgumentError, fn -> ManifestV3.from_v2(%{base | "format" => 3}) end

    assert_raise ArgumentError, fn ->
      ManifestV3.from_v2(
        Map.put(base, "versions", %{"1.0.0" => %{"builds_closure" => [closure("c")]}})
      )
    end
  end

  test "every render goes past the golden check" do
    name = "golden_#{System.unique_integer([:positive])}"
    ingest_toolchain_build(name, "1.0.0")
    before = ManifestGolden.stats()

    manifest = Catalog.precompiled_manifest(name)

    after_render = ManifestGolden.stats()
    assert manifest["format"] in [2, 3]
    assert after_render.renders == before.renders + 1
    assert after_render.mismatches == before.mismatches
  end
end
