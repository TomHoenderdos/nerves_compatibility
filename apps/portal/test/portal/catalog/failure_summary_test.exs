defmodule Portal.Catalog.FailureSummaryTest do
  use ExUnit.Case, async: true

  alias Portal.Catalog

  describe "failure_summary/2" do
    test "names the target's architecture for a missing precompiled NIF" do
      assert Catalog.failure_summary("Precompiled NIF missing for target", "arm32") == %{
               title: "Precompiled NIF missing for this target",
               hint:
                 "The package ships a precompiled NIF but no build exists for the Nerves target triple. The package vendor would need to add the triple to their release.",
               short: "No prebuilt NIF for 32-bit ARM"
             }
    end

    test "maps every known architecture to its words" do
      for {arch, words} <- [
            {"arm32", "32-bit ARM"},
            {"arm64", "64-bit ARM"},
            {"riscv64", "64-bit RISC-V"},
            {"x86_64", "x86_64"}
          ] do
        assert %{short: "No prebuilt NIF for " <> ^words} =
                 Catalog.failure_summary("Precompiled NIF missing for target", arch)
      end
    end

    test "an architecture the map doesn't name reads as this board" do
      assert %{short: "No prebuilt NIF for this board"} =
               Catalog.failure_summary("Precompiled NIF missing for target", "host")

      assert %{short: "No prebuilt NIF for this board"} =
               Catalog.failure_summary("Precompiled NIF missing for target", "forced")
    end

    # `arch` is `String.t() | nil`: a target this table has no architecture
    # for (nothing crashes, nothing special-cased) reads the same as an
    # architecture the map just doesn't name.
    test "a nil architecture also reads as this board" do
      assert %{short: "No prebuilt NIF for this board"} =
               Catalog.failure_summary("Precompiled NIF missing for target", nil)
    end

    test "any other category's short is the first sentence of its hint" do
      assert Catalog.failure_summary("Build timeout", "arm64") == %{
               title: "Build timeout",
               hint:
                 "The build was still running when it hit the wall-clock limit and was stopped. Usually a package that compiles a large native library from source for every target.",
               short:
                 "The build was still running when it hit the wall-clock limit and was stopped."
             }
    end

    test "a hint that is already one sentence is used whole" do
      assert %{short: short} = Catalog.failure_summary("Compilation error", "arm32")

      assert short ==
               "The package's own source failed to compile — often a syntax issue triggered by a newer Elixir, or a missing macro dependency."
    end

    test "an unknown or nil category falls back to Other / unclassified" do
      fallback = %{
        title: "Other / unclassified",
        hint:
          "Build failures that don't match a known pattern. See the representative log for the specific cause.",
        short: "Build failures that don't match a known pattern."
      }

      assert Catalog.failure_summary("Some new category nobody classified", "arm32") == fallback
      assert Catalog.failure_summary(nil, "arm32") == fallback
    end
  end
end
