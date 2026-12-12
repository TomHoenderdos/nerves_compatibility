defmodule Portal.Precompiled.PublicKey do
  @moduledoc """
  The public keys a trust document names: Ed25519 (`"type": "ed25519"`, 32
  raw bytes, keyid the SHA-256 of those bytes) and ECDSA P-256 with SHA-256
  (`"type": "ecdsa-p256-sha256"`, the 91-byte DER SubjectPublicKeyInfo,
  keyid the SHA-256 of those bytes), as the client reads them. A key of any
  other type, length or prefix is refused. Every function is total.
  """

  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

  @type t :: {:ed25519, binary()} | {:p256, binary()}

  @doc "Lowercase hex SHA-256 of the key bytes (raw Ed25519 or P-256 DER)."
  @spec keyid(binary()) :: String.t()
  def keyid(bytes) when is_binary(bytes),
    do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  @doc "A document's key entry under `id`; `:error` unless type, bytes and keyid all match."
  @spec from_entry(term(), term()) :: {:ok, t()} | :error
  def from_entry(%{"type" => "ed25519", "public" => pub}, id)
      when is_binary(pub) and is_binary(id) do
    with {:ok, raw} <- Base.url_decode64(pub, padding: false),
         32 <- byte_size(raw),
         ^id <- keyid(raw) do
      {:ok, {:ed25519, raw}}
    else
      _ -> :error
    end
  end

  def from_entry(%{"type" => "ecdsa-p256-sha256", "public" => pub}, id)
      when is_binary(pub) and is_binary(id) do
    with {:ok, der} <- Base.url_decode64(pub, padding: false),
         <<@spki_header::binary, 4, _::binary-size(64)>> <- der,
         ^id <- keyid(der) do
      {:ok, {:p256, binary_part(der, 26, 65)}}
    else
      _ -> :error
    end
  end

  def from_entry(_entry, _id), do: :error

  @doc "The valid keys among `ids` in a document's `keys` map; anything else is dropped."
  @spec resolve(term(), term()) :: %{String.t() => t()}
  def resolve(keys, ids) when is_map(keys) and is_list(ids) do
    if proper_list?(ids) do
      for id <- ids,
          is_binary(id),
          {:ok, k} <- [from_entry(Map.get(keys, id), id)],
          into: %{},
          do: {id, k}
    else
      %{}
    end
  end

  def resolve(_keys, _ids), do: %{}

  @doc "A P-256 public key PEM (as Cloud KMS `getPublicKey` returns it)."
  @spec from_pem(term()) :: {:ok, %{keyid: String.t(), der: binary(), entry: map()}} | :error
  def from_pem(pem) when is_binary(pem) do
    with [{:SubjectPublicKeyInfo, der, :not_encrypted}] <- :public_key.pem_decode(pem),
         <<@spki_header::binary, 4, _::binary-size(64)>> <- der do
      entry = %{"type" => "ecdsa-p256-sha256", "public" => Base.url_encode64(der, padding: false)}
      {:ok, %{keyid: keyid(der), der: der, entry: entry}}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def from_pem(_), do: :error

  @doc "Whether `sig` is `key`'s signature over `message`; false for anything malformed."
  @spec verify(t(), binary(), binary()) :: boolean()
  def verify({:ed25519, pub}, message, sig)
      when is_binary(pub) and is_binary(message) and byte_size(sig) == 64,
      do: safe(fn -> :crypto.verify(:eddsa, :none, message, sig, [pub, :ed25519]) end)

  # Every DER length up to 72 must pass: about 3 in 4 KMS signatures are shorter.
  def verify({:p256, point}, message, sig)
      when is_binary(point) and is_binary(message) and is_binary(sig) and
             byte_size(sig) in 8..72,
      do: safe(fn -> :crypto.verify(:ecdsa, :sha256, message, sig, [point, :secp256r1]) end)

  def verify(_key, _message, _sig), do: false

  defp safe(fun) do
    fun.() == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp proper_list?([]), do: true
  defp proper_list?([_ | t]), do: proper_list?(t)
  defp proper_list?(_), do: false
end
