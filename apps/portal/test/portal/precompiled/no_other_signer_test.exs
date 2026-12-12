defmodule Portal.Precompiled.NoOtherSignerTest do
  use ExUnit.Case, async: true

  @lib Path.expand("../../../lib", __DIR__)

  @signer "portal/precompiled/signer.ex"
  @backends ["portal/precompiled/signer/kms.ex", "portal/precompiled/signer/local.ex"]
  # An offline tool run off every host; it signs offline documents by design.
  @offline_tool "mix/tasks/portal.precompiled.sign_offline.ex"
  # Raw signing allowed only here: the legacy file-key batch entries (`Envelope.sign_legacy/2`),
  # the existing root co-signature of the legacy era, the local backend, and the KMS
  # backend's RS256 token request (the service-account JWT, never a document).
  @raw_signers [
    "portal/precompiled/envelope.ex",
    "portal/precompiled/root_cosign.ex",
    "portal/precompiled/signer/local.ex",
    "portal/precompiled/signer/kms.ex",
    @offline_tool
  ]

  defp sources do
    for f <- Path.wildcard(Path.join(@lib, "**/*.ex")),
        do: {Path.relative_to(f, @lib), File.read!(f)}
  end

  test "only Portal.Precompiled.Signer calls a signer backend, and only it builds a signing message" do
    offenders =
      for {rel, text} <- sources(),
          rel not in [@signer, @offline_tool],
          text =~ ~r/(Kms|Local)\.sign\(/ or
            text =~ ~r/Envelope\.prefix\(:(root|signing_keys|offline)\)\s*<>/,
          do: rel

    assert offenders == []
  end

  test "a module naming a signer backend calls no sign function and nothing dynamic" do
    offenders =
      for {rel, text} <- sources(),
          rel not in [@signer | @backends],
          text =~ ~r/Signer\.(Kms|Local|\{)/ or text =~ ~r/alias\s+Portal\.Precompiled\.Signer\b/,
          text =~ ~r/\.sign\(|\bapply\(|&\w+\.sign\/|:sign\b/,
          do: rel

    assert offenders == []
  end

  test ":crypto.sign appears only where raw signing is allowed" do
    offenders =
      for {rel, text} <- sources(),
          rel not in @raw_signers,
          text =~ ~r/:crypto\.sign\b|:public_key\.sign\b/,
          do: rel

    assert offenders == []
  end

  test "the scan sees the files it is meant to" do
    for rel <- [@signer, @offline_tool | @backends ++ @raw_signers],
        do: assert(File.exists?(Path.join(@lib, rel)), rel)
  end
end
