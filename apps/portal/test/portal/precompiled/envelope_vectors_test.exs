defmodule Portal.Precompiled.EnvelopeVectorsTest do
  use ExUnit.Case, async: true
  alias Portal.Precompiled.{Envelope, PublicKey}

  @path Path.expand("../../fixtures/precompiled/envelope_vectors.json", __DIR__)

  # A row: `key` (and optional `extra_keys`) resolved under their keyids, the
  # prefix of `kind` (or the exact `prefix` bytes when given), `threshold`
  # (default 1); `valid` is whether that verifies.
  defp judge(v) do
    all = [v["key"] | Map.get(v, "extra_keys", [])]
    ids = Enum.map(all, & &1["keyid"])
    keys = PublicKey.resolve(Map.new(all, &{&1["keyid"], &1}), ids)
    prefix = Map.get(v, "prefix", Envelope.prefix(String.to_existing_atom(v["kind"])))
    Envelope.verify(v["envelope"], prefix, keys, Map.get(v, "threshold", 1))
  end

  defp committed do
    %{"vectors" => vectors} = @path |> File.read!() |> JSON.decode!()
    vectors
  end

  test "every committed vector gives the outcome it names" do
    vectors = committed()
    assert length(vectors) >= 40
    names = Enum.map(vectors, & &1["name"])
    assert names == Enum.uniq(names)

    for v <- vectors do
      result = judge(v)
      assert match?({:ok, _, _}, result) == v["valid"], "#{v["name"]}: #{inspect(result)}"
    end
  end

  test "the set covers each kind, each type, DER lengths 70 to 72 and the refusals" do
    names = MapSet.new(committed(), & &1["name"])

    for n <- ~w(
          p256-batch-der70 p256-batch-der71 p256-batch-der72 p256-raw-rs
          ed25519-unprefixed p256-unprefixed seventeen-entries batch-as-signing-keys
          p256-batch-high-s p256-batch-low-s
          p256-der-extra-zero p256-der-long-form p256-der-trailing-byte
          key-p256-typed-ed25519 key-ed25519-typed-p256 key-p256-wrong-length key-ed25519-wrong-length
          key-p256-wrong-spki-prefix key-p256-secp256k1 key-p256-point-prefix-02 key-p256-off-curve
          key-keyid-not-hash key-ed25519-identity key-ed25519-small-order key-ed25519-non-canonical
          key-ed25519-not-a-point
          threshold-2-two-keys threshold-2-same-keyid-twice empty-prefix prefix-without-newline
        ) do
      assert MapSet.member?(names, n), n
    end

    for type <- ~w(ed25519 p256), kind <- ~w(root signing_keys batch offline) do
      assert MapSet.member?(names, "#{type}-#{kind}"), "#{type}-#{kind}"
    end
  end

  test "every string in the set is canonical unpadded base64url" do
    for v <- committed(),
        key <- [v["key"] | Map.get(v, "extra_keys", [])],
        s <- [
          key["public"],
          v["envelope"]["payload"] | Enum.map(v["envelope"]["signatures"], & &1["sig"])
        ] do
      assert Base.url_encode64(Base.url_decode64!(s, padding: false), padding: false) == s,
             "#{v["name"]}: #{s}"
    end
  end

  test "the committed vectors are what the generator would judge alike" do
    for v <- Portal.Test.EnvelopeVectors.vectors() do
      assert match?({:ok, _, _}, judge(v)) == v["valid"], v["name"]
    end
  end
end
