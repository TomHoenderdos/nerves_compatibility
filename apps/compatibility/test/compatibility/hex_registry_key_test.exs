defmodule Compatibility.HexRegistryKeyTest do
  use ExUnit.Case, async: true

  alias Compatibility.HexRegistryKey

  # The SHA-256 of the key's DER SubjectPublicKeyInfo: hex_core 0.21's
  # default `repo_public_key`, the key production verified with until
  # hex_core 0.22 dropped it from its defaults.
  @fingerprint "f137a9cdf0665cc355cfe330013760e55fbe0544072b6d4ef29169fd4141da73"

  test "the pinned key is hex.pm's RSA registry key" do
    assert [{:SubjectPublicKeyInfo, der, :not_encrypted}] =
             :public_key.pem_decode(HexRegistryKey.pem())

    assert Base.encode16(:crypto.hash(:sha256, der), case: :lower) == @fingerprint
  end

  test "hex_core's registry reader accepts it as a key" do
    # hex_core 0.22's default is `:undefined`, which its reader refuses
    # with a FunctionClauseError; the pinned key must not be.
    refute :hex_core.default_config()[:repo_public_key] == HexRegistryKey.pem()

    assert {:error, _} =
             :hex_registry.unpack_names(:zlib.gzip("not signed"), "hexpm", HexRegistryKey.pem())
  end
end
