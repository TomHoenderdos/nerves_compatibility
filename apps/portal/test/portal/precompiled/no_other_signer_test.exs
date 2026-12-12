defmodule Portal.Precompiled.NoOtherSignerTest do
  use ExUnit.Case, async: true

  @lib Path.expand("../../../lib", __DIR__)

  # An offline tool run off every host; it signs offline documents by design.
  @offline_tool "mix/tasks/portal.precompiled.sign_offline.ex"

  test "only Portal.Precompiled.Signer calls a signer backend, and only it builds a signing message" do
    files = Path.wildcard(Path.join(@lib, "**/*.ex"))

    offenders =
      for f <- files,
          rel = Path.relative_to(f, @lib),
          rel not in ["portal/precompiled/signer.ex", @offline_tool],
          text = File.read!(f),
          text =~ ~r/(Kms|Local)\.sign\(/ or
            text =~ ~r/Envelope\.prefix\(:(root|signing_keys|offline)\)\s*<>/,
          do: rel

    assert offenders == []
  end

  test "the scan sees the files it is meant to" do
    assert File.exists?(Path.join(@lib, "portal/precompiled/signer.ex"))
    assert File.exists?(Path.join(@lib, @offline_tool))
  end
end
