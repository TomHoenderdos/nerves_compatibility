defmodule Portal.Precompiled.EnvelopeVectorsTest do
  use ExUnit.Case, async: true
  alias Portal.Precompiled.{Envelope, PublicKey}

  @path Path.expand("../../fixtures/precompiled/envelope_vectors.json", __DIR__)

  test "every committed vector gives the outcome it names" do
    %{"vectors" => vectors} = @path |> File.read!() |> JSON.decode!()
    assert length(vectors) >= 20
    names = Enum.map(vectors, & &1["name"])
    assert names == Enum.uniq(names)

    for %{"kind" => kind, "key" => key, "envelope" => env, "valid" => valid, "name" => name} <-
          vectors do
      keys = PublicKey.resolve(%{key["keyid"] => key}, [key["keyid"]])
      assert map_size(keys) == 1, name
      result = Envelope.verify(env, Envelope.prefix(String.to_existing_atom(kind)), keys, 1)
      assert match?({:ok, _, _}, result) == valid, "#{name}: #{inspect(result)}"
    end
  end

  test "the set covers each kind, each type, DER lengths 70 to 72 and the refusals" do
    %{"vectors" => vectors} = @path |> File.read!() |> JSON.decode!()
    names = MapSet.new(vectors, & &1["name"])

    for n <-
          ~w(p256-batch-der70 p256-batch-der71 p256-batch-der72 p256-raw-rs ed25519-unprefixed p256-unprefixed seventeen-entries batch-as-signing-keys p256-batch-high-s p256-batch-low-s) do
      assert MapSet.member?(names, n), n
    end

    for type <- ~w(ed25519 p256), kind <- ~w(root signing_keys batch offline) do
      assert MapSet.member?(names, "#{type}-#{kind}"), "#{type}-#{kind}"
    end
  end

  test "the committed vectors are what the generator would judge alike" do
    for v <- Portal.Test.EnvelopeVectors.vectors() do
      keys = PublicKey.resolve(%{v["key"]["keyid"] => v["key"]}, [v["key"]["keyid"]])

      result =
        Envelope.verify(
          v["envelope"],
          Envelope.prefix(String.to_existing_atom(v["kind"])),
          keys,
          1
        )

      assert match?({:ok, _, _}, result) == v["valid"], v["name"]
    end
  end
end
