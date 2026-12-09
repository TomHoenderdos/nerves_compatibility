if Code.ensure_loaded?(:hex_registry) do
  defmodule Compatibility.Test.HexRepo do
    @moduledoc """
    A local hex.pm key hierarchy for tests of `Compatibility.HexRootKeys` and
    the modules that read the registry through it: P-256 root, intermediate,
    signing and (optionally) freshness keys, with the key list files and
    registry files built by hex_core's own `:hex_registry` builders, so the
    bytes are what `repo.hex.pm` serves.

    `options/1` gives the options that make a reader trust this root key
    (threshold 1, lowest key list version 0) instead of hex.pm's. Each
    hierarchy has its own root key, so its kept key lists never meet
    another test's. A hierarchy fixes its clock when it is made: the
    default expiries derive from it, so a list built again in a later
    second is the same list, not one with the same version and other bytes
    (which a reader refuses as a conflict).
    """

    @day 24 * 60 * 60

    @doc """
    A new hierarchy. `freshness: true` adds a freshness key, which makes
    every registry response need an `x-hex-freshness` header.
    """
    def new(opts \\ []) do
      %{
        root: key(),
        intermediate: key(),
        signing: key(),
        freshness: if(Keyword.get(opts, :freshness, false), do: key()),
        now: now()
      }
    end

    @doc "Reader options that trust this hierarchy's root key."
    def options(repo),
      do: [root_keys: [pem(repo.root)], root_threshold: 1, min_key_list_version: 0]

    @doc "A new P-256 private key."
    def key, do: :public_key.generate_key({:namedCurve, :secp256r1})

    @doc "The PEM of a private key's public key."
    def pem(key),
      do:
        :public_key.pem_encode([
          {:SubjectPublicKeyInfo, :hex_registry.public_key_der(key), :not_encrypted}
        ])

    @doc """
    `keys/intermediate` and `keys/signing` by path. Options:
    `:intermediate` and `:signing`, each a keyword list for
    `intermediate_list/2` and `signing_list/2`.
    """
    def key_lists(repo, opts \\ []) do
      %{
        "/keys/intermediate" => intermediate_list(repo, Keyword.get(opts, :intermediate, [])),
        "/keys/signing" => signing_list(repo, Keyword.get(opts, :signing, []))
      }
    end

    @doc """
    The intermediate key list, signed by the root key. Options: `:version`
    (1), `:expires_at` (300 days ahead), `:signed_by` (the root key).
    """
    def intermediate_list(repo, opts \\ []) do
      list = %{
        version: Keyword.get(opts, :version, 1),
        expires_at: Keyword.get_lazy(opts, :expires_at, fn -> repo.now + 300 * @day end),
        intermediate_keys: [entry(repo.intermediate)],
        root_keys: [entry(repo.root)]
      }

      :hex_registry.build_intermediate_keys(list, Keyword.get(opts, :signed_by, [repo.root]))
    end

    @doc """
    The signing key list, signed by the intermediate key. Options:
    `:version` (1), `:expires_at` (30 days ahead), `:signing_keys` (the
    hierarchy's signing key) and `:revoked` (keys listed as revoked).
    """
    def signing_list(repo, opts \\ []) do
      list = %{
        version: Keyword.get(opts, :version, 1),
        expires_at: Keyword.get_lazy(opts, :expires_at, fn -> repo.now + 30 * @day end),
        signing_keys:
          Enum.map(Keyword.get(opts, :signing_keys, [repo.signing]), &entry/1) ++
            Enum.map(Keyword.get(opts, :revoked, []), &entry(&1, :KEY_REVOKED)),
        freshness_keys: if(repo.freshness, do: [entry(repo.freshness)], else: [])
      }

      :hex_registry.build_signing_keys(list, [repo.intermediate])
    end

    @doc """
    A registry file of `resource` (`:names`, `:versions` or `:package`),
    signed by the hierarchy's signing key or by the keys in `:signed_by`.
    `:rsa` signs it with an RSA key only, as hex.pm's old single key did.
    """
    def file(repo, resource, message, opts \\ []) do
      case Keyword.get(opts, :rsa) do
        nil ->
          build(resource).(message, :none, Keyword.get(opts, :signed_by, [repo.signing]))

        rsa ->
          build(resource).(message, rsa, [])
      end
    end

    @doc "A package file signed by the signing key, with the arguments of `:hex_registry.build_package/2`."
    def build_package(message, repo), do: file(repo, :package, message)

    @doc """
    The `x-hex-freshness` header for `message` of `resource`, valid until
    `expires_at` (23 hours ahead), as Req gives headers.
    """
    def headers(repo, resource, message, expires_at \\ nil) do
      expires_at = expires_at || now() + 23 * 60 * 60
      hash = :crypto.hash(:sha256, encode(resource).(message))
      %{"x-hex-freshness" => [:hex_registry.build_freshness(hash, expires_at, [repo.freshness])]}
    end

    def now, do: System.system_time(:second)

    defp entry(key, status \\ :KEY_ACTIVE) do
      %{
        algorithm: :KEY_ALGORITHM_ECDSA_P256_SHA256,
        public_key: :hex_registry.public_key_der(key),
        status: status
      }
    end

    defp build(:names), do: &:hex_registry.build_names/3
    defp build(:versions), do: &:hex_registry.build_versions/3
    defp build(:package), do: &:hex_registry.build_package/3

    defp encode(:names), do: &:hex_registry.encode_names/1
    defp encode(:versions), do: &:hex_registry.encode_versions/1
    defp encode(:package), do: &:hex_registry.encode_package/1
  end
end
