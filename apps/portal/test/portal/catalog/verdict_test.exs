defmodule Portal.Catalog.VerdictTest do
  use ExUnit.Case, async: true

  alias Portal.Catalog.Verdict

  describe "of/2" do
    test "no results is :none, whatever the basis" do
      assert Verdict.of([], nil) == :none
      assert Verdict.of([], "pure_elixir") == :none
    end

    test "every result skipped is :not_checked, even for an assumed basis" do
      assert Verdict.of(["skipped"], "nerves_tooling") == :not_checked
      assert Verdict.of(["skipped", "skipped"], nil) == :not_checked
      assert Verdict.of(["skipped"], "pure_elixir") == :not_checked
    end

    test "a pure_elixir or registry_deps basis is :assumed, whatever passed" do
      assert Verdict.of(["pass"], "pure_elixir") == :assumed
      assert Verdict.of(["pass"], "registry_deps") == :assumed
      assert Verdict.of(["pass", "fail"], "pure_elixir") == :assumed
    end

    test "every result passing is :compatible" do
      assert Verdict.of(["pass", "pass"], "firmware") == :compatible
      assert Verdict.of(["pass"], nil) == :compatible
    end

    test "a fail or an error is :issues" do
      assert Verdict.of(["pass", "fail"], "firmware") == :issues
      assert Verdict.of(["error"], nil) == :issues
    end

    # The badge says "compatibility issues" for a partial run: only a fully
    # clean run is compatible.
    test "some boards passing and the rest skipped is :issues" do
      assert Verdict.of(["pass", "skipped"], "firmware") == :issues
    end

    test "an unknown status is :issues" do
      assert Verdict.of(["pass", "unknown"], nil) == :issues
    end

    test "atom statuses read the same as strings" do
      assert Verdict.of([:pass, :pass], nil) == :compatible
      assert Verdict.of([:skipped], nil) == :not_checked
      assert Verdict.of([:pass, :skipped], nil) == :issues
    end
  end

  describe "basis/1" do
    test "reads compatibility_basis from a native_components map" do
      assert Verdict.basis(%{"compatibility_basis" => "registry_deps"}) == "registry_deps"
      assert Verdict.basis(%{"nif_language" => "c"}) == nil
      assert Verdict.basis(nil) == nil
    end
  end

  describe "assumed_basis?/1" do
    test "pure_elixir and registry_deps only" do
      assert Verdict.assumed_basis?("pure_elixir")
      assert Verdict.assumed_basis?("registry_deps")
      refute Verdict.assumed_basis?("firmware")
      refute Verdict.assumed_basis?("nerves_tooling")
      refute Verdict.assumed_basis?(nil)
    end
  end
end
