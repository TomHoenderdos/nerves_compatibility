defmodule Portal.Catalog.TargetTriplesTest do
  use ExUnit.Case, async: true
  alias Portal.Catalog.TargetTriples

  test "reads rustler_precompiled's missing target, once per triple, in order" do
    log1 =
      ~s|** (RuntimeError) precompiled NIF is not available for this target: "arm-unknown-linux-gnueabihf".|

    log2 =
      ~s|** (RuntimeError) precompiled NIF is not available for this target: "riscv64gc-unknown-linux-gnu".|

    assert TargetTriples.missing([log1, nil, log2, log1]) == [
             "arm-unknown-linux-gnueabihf",
             "riscv64gc-unknown-linux-gnu"
           ]
  end

  test "other logs yield nothing" do
    assert TargetTriples.missing(["fwup: file size assertion failed", ""]) == []
  end
end
