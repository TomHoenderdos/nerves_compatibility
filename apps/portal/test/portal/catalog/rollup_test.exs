defmodule Portal.Catalog.RollupTest do
  use ExUnit.Case, async: true

  alias Portal.Catalog.{Architecture, Rollup}

  test "architecture label maps known systems and strips prefix otherwise" do
    assert Architecture.label("nerves_system_rpi4") == "arm64"
    assert Architecture.label("nerves_system_x86_64") == "x86_64"
    assert Architecture.label("host") == "host"
    assert Architecture.label("nerves_system_grisp2") == "arm32"
    assert Architecture.label("nerves_system_rpi") == "arm32"
    assert Architecture.label("nerves_system_rpi0_2") == "arm64"
    assert Architecture.label("nerves_system_trellis") == "arm32"
    assert Architecture.label("nerves_system_newthing") == "newthing"
    assert Architecture.label("forced@x") == "forced"
    assert Architecture.label("forcedxyz") == "forced"
    assert Architecture.label(nil) == ""
  end

  test "every system a full build builds has an architecture label" do
    # A target missing from the map falls back to its stripped name, which
    # puts it in an architecture of its own on the stats page.
    for system <- Portal.BulkRebuild.targets() do
      assert Architecture.label(system) in ~w(arm32 arm64 riscv64 x86_64), system
    end

    for system <- ~w(nerves_system_rpi2 nerves_system_rpi3 nerves_system_rpi3a) do
      assert Architecture.label(system) == "arm32"
    end
  end

  test "overall_status rolls per-system statuses to a package bucket" do
    assert Rollup.overall_status(["pass", "pass"]) == :pass
    assert Rollup.overall_status(["pass", "fail"]) == :fail
    assert Rollup.overall_status(["pass", "error"]) == :fail
    assert Rollup.overall_status(["pass", "skipped"]) == :partial
    assert Rollup.overall_status(["skipped", "skipped"]) == :skipped
    assert Rollup.overall_status([]) == :unknown
    assert Rollup.overall_status([:pass, :fail]) == :fail
    assert Rollup.overall_status(["pass", "unknown"]) == :partial
  end

  test "native_bucket classifies language / none / not scanned" do
    assert Rollup.native_bucket("rust", [], true) == "rust"
    assert Rollup.native_bucket(nil, ["c"], true) == "c"
    assert Rollup.native_bucket(nil, [], true) == "none"
    assert Rollup.native_bucket(nil, [], false) == "not scanned"
    assert Rollup.native_bucket("rust", ["c"], false) == "not scanned"
  end
end
