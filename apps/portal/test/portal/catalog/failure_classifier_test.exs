defmodule Portal.Catalog.FailureClassifierTest do
  use ExUnit.Case, async: true

  alias Portal.Catalog.FailureClassifier, as: FC

  test "pass and skipped classify to nil" do
    assert FC.classify(%{"status" => "pass", "log_tail" => "anything"}) == nil
    assert FC.classify(%{"status" => "skipped"}) == nil
  end

  test "wrong-architecture NIF" do
    assert FC.classify(%{
             "status" => "fail",
             "log_tail" => "sh: cannot execute binary file: Exec format error"
           }) ==
             "NIF built for wrong architecture"
  end

  test "missing precompiled NIF" do
    assert FC.classify(%{
             "status" => "fail",
             "log_tail" => "could not find precompiled NIF for target rpi0"
           }) ==
             "Precompiled NIF missing for target"
  end

  test "dependency resolution failure" do
    assert FC.classify(%{
             "status" => "error",
             "log_tail" => "Failed to use \"foo\" because no matching version"
           }) ==
             "Dependency resolution failed"
  end

  test "compilation error" do
    assert FC.classify(%{
             "status" => "fail",
             "log_tail" => "** (CompileError) lib/foo.ex:3: undefined function bar/0"
           }) ==
             "Compilation error"
  end

  test "unmatched non-pass falls back to Other" do
    assert FC.classify(%{"status" => "fail", "log_tail" => "mysterious teapot failure"}) ==
             "Other / unclassified"
  end

  test "reads the error field too and tolerates missing keys" do
    assert FC.classify(%{"status" => "fail", "error" => "Exec format error"}) ==
             "NIF built for wrong architecture"
  end

  # The cut-off target's log is mid-compile and can match any rule below.
  test "a build timeout wins over whatever the log tail says" do
    message = Portal.Catalog.BuildTimeout.message(7200)

    assert FC.classify(%{
             "status" => "error",
             "log_tail" => message <> "\n== Compilation error in file lib/x.ex ==",
             "error" => message
           }) == Portal.Catalog.BuildTimeout.category()
  end

  test "fwup size assertion is its own class" do
    sys = %{
      "status" => "fail",
      "log_tail" =>
        "** (Mix) fwup failed (exit 1):\nfwup: file size assertion failed on '/work/proj/_build/qemu_aarch64/nerves/images/x.rootfs'. Size is 57475072 bytes. It must be <= 52428800 bytes (102400 blocks)"
    }

    assert FC.classify(sys) == "Too big for the root partition"
  end
end
