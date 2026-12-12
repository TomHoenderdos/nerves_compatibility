defmodule Portal.Precompiled.PublicKey do
  @moduledoc """
  The public keys a trust document names: Ed25519 (`"type": "ed25519"`, 32
  raw bytes, keyid the SHA-256 of those bytes) and ECDSA P-256 with SHA-256
  (`"type": "ecdsa-p256-sha256"`, the 91-byte DER SubjectPublicKeyInfo,
  keyid the SHA-256 of those bytes), as the client reads them. A key of any
  other type, length or prefix is refused, and so are weak or malformed
  points: an Ed25519 encoding with y at least p or of one of the eight
  small-order points, and a P-256 point off the curve. Every function is
  total.
  """
  import Bitwise

  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

  @ed_p (1 <<< 255) - 19
  # y of the order-8 points (libsodium's small-order blocklist); the others are 0, 1 and p - 1.
  @ed_y8 0x05FC536D880238B13933C6D305ACDFD5F098EFF289F4C345B027B2C28F95E826
  @ed_small_y [0, 1, @ed_p - 1, @ed_y8, @ed_p - @ed_y8]
  # Edwards d = -121665 / 121666 mod p.
  @ed_d 0x52036CEE2B6FFE738CC740797779E89800700A4D4141D8AB75EB4DCA135978A3

  @p256_p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @p256_b 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B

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
         {:ok, ^id} <- id({:ed25519, raw}) do
      {:ok, {:ed25519, raw}}
    else
      _ -> :error
    end
  end

  def from_entry(%{"type" => "ecdsa-p256-sha256", "public" => pub}, id)
      when is_binary(pub) and is_binary(id) do
    with {:ok, der} <- Base.url_decode64(pub, padding: false),
         <<@spki_header::binary, point::binary-size(65)>> <- der,
         {:ok, ^id} <- id({:p256, point}) do
      {:ok, {:p256, point}}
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
         <<@spki_header::binary, point::binary-size(65)>> <- der,
         {:ok, _} <- id({:p256, point}) do
      entry = %{"type" => "ecdsa-p256-sha256", "public" => Base.url_encode64(der, padding: false)}
      {:ok, %{keyid: keyid(der), der: der, entry: entry}}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def from_pem(_), do: :error

  @doc "The keyid of a key that `from_entry/2` would accept, or `:error`."
  @spec id(term()) :: {:ok, String.t()} | :error
  def id({:ed25519, <<n::little-256>> = raw}) do
    y = n &&& (1 <<< 255) - 1

    if y < @ed_p and y not in @ed_small_y and ed_decodes?(y),
      do: {:ok, keyid(raw)},
      else: :error
  end

  def id({:p256, <<4, x::256, y::256>> = point}) do
    if x < @p256_p and y < @p256_p and
         rem(y * y - (x * x * x - 3 * x + @p256_b), @p256_p) == 0,
       do: {:ok, keyid(@spki_header <> point)},
       else: :error
  end

  def id(_key), do: :error

  @doc "Whether `sig` is `key`'s signature over `message`; false for anything malformed."
  @spec verify(t(), binary(), binary()) :: boolean()
  def verify({:ed25519, pub} = key, message, sig)
      when is_binary(message) and byte_size(sig) == 64,
      do:
        id(key) != :error and
          safe(fn -> :crypto.verify(:eddsa, :none, message, sig, [pub, :ed25519]) end)

  # Every DER length up to 72 must pass: about 3 in 4 KMS signatures are shorter.
  def verify({:p256, point} = key, message, sig)
      when is_binary(message) and is_binary(sig) and byte_size(sig) in 8..72,
      do:
        id(key) != :error and
          safe(fn -> :crypto.verify(:ecdsa, :sha256, message, sig, [point, :secp256r1]) end)

  def verify(_key, _message, _sig), do: false

  # x^2 = (y^2 - 1) / (d y^2 + 1) must be a square mod p (Euler's criterion); x = 0 is
  # only y = 1 or p - 1, both small-order and refused before this.
  defp ed_decodes?(y) do
    y2 = rem(y * y, @ed_p)
    u = rem(rem(y2 - 1 + @ed_p, @ed_p) * mod_pow(rem(@ed_d * y2 + 1, @ed_p), @ed_p - 2), @ed_p)
    u == 0 or mod_pow(u, div(@ed_p - 1, 2)) == 1
  end

  defp mod_pow(base, exp) do
    case :crypto.mod_pow(base, exp, @ed_p) do
      bin when is_binary(bin) -> :binary.decode_unsigned(bin)
      _ -> -1
    end
  end

  defp safe(fun) do
    fun.() == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc false
  # Shared by Envelope and Root: an improper list from a hand-built map never raises.
  @spec proper_list?(term()) :: boolean()
  def proper_list?([]), do: true
  def proper_list?([_ | t]), do: proper_list?(t)
  def proper_list?(_), do: false
end
