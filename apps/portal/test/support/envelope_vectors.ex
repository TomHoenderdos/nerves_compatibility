defmodule Portal.Test.EnvelopeVectors do
  @moduledoc """
  Writes `test/fixtures/precompiled/envelope_vectors.json`: signatures the
  portal and the client must judge alike. Regenerate only when a rule
  changes, and copy the file to the client (`test/fixtures/envelope_vectors.json`).

      MIX_ENV=test mix run --no-start -e 'Portal.Test.EnvelopeVectors.write!()'
  """
  import Bitwise
  import Portal.PrecompiledTrust

  @path "apps/portal/test/fixtures/precompiled/envelope_vectors.json"
  @payload ~s({"version":1,"sequence":42})
  # The order of the P-256 group.
  @n 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551

  def write!(path \\ @path) do
    File.write!(path, JSON.encode!(%{"vectors" => vectors()}) <> "\n")
  end

  def vectors do
    e = key()
    p = p256_key()
    kinds = [:root, :signing_keys, :batch, :offline]

    diagonal =
      for k <- [e, p],
          kind <- kinds,
          do: v("#{type(k)}-#{kind}", kind, k, sign_kind(@payload, [k], kind), true)

    {low, high} = low_and_high_s(p)

    [
      v("ed25519-unprefixed", :batch, e, sign_kind(@payload, [e], :none), false),
      v("p256-unprefixed", :batch, p, sign_kind(@payload, [p], :none), false),
      v("batch-as-signing-keys", :signing_keys, p, sign_kind(@payload, [p], :batch), false),
      v("signing-keys-as-batch", :batch, p, sign_kind(@payload, [p], :signing_keys), false),
      v("root-as-offline", :offline, e, sign_kind(@payload, [e], :root), false),
      v("offline-as-root", :root, p, sign_kind(@payload, [p], :offline), false),
      v("p256-raw-rs", :batch, p, raw_rs(sign_kind(@payload, [p], :batch)), false),
      v("seventeen-entries", :batch, e, seventeen(sign_kind(@payload, [e], :batch)), false),
      v("sixteen-entries", :batch, e, sixteen(sign_kind(@payload, [e], :batch)), true),
      v("p256-batch-low-s", :batch, p, low, true),
      v("p256-batch-high-s", :batch, p, high, true)
    ] ++
      diagonal ++
      for len <- [70, 71, 72], do: v("p256-batch-der#{len}", :batch, p, der_of_len(p, len), true)
  end

  defp v(name, kind, k, env, valid),
    do: %{
      "name" => name,
      "kind" => Atom.to_string(kind),
      "key" => Map.put(entry(k), "keyid", k.keyid),
      "envelope" => env,
      "valid" => valid
    }

  defp type(%{type: "ecdsa-p256-sha256"}), do: "p256"
  defp type(_), do: "ed25519"

  defp der_of_len(p, len) do
    Stream.repeatedly(fn -> sign_kind(@payload, [p], :batch) end)
    |> Enum.find(fn %{"signatures" => [%{"sig" => s}]} ->
      byte_size(Base.url_decode64!(s, padding: false)) == len
    end)
  end

  # One signature in both forms (s and n - s): neither side normalises S.
  defp low_and_high_s(p) do
    env = sign_kind(@payload, [p], :batch)
    {r, s} = env |> sig() |> decode_der()
    low = min(s, @n - s)
    {put_sig(env, encode_der(r, low)), put_sig(env, encode_der(r, @n - low))}
  end

  defp raw_rs(env) do
    {r, s} = env |> sig() |> decode_der()
    put_sig(env, <<r::256, s::256>>)
  end

  defp sig(%{"signatures" => [%{"sig" => s}]}), do: Base.url_decode64!(s, padding: false)

  defp put_sig(%{"signatures" => [entry]} = env, raw),
    do: %{env | "signatures" => [%{entry | "sig" => Base.url_encode64(raw, padding: false)}]}

  defp decode_der(<<0x30, _, 0x02, rl, r::binary-size(rl), 0x02, sl, s::binary-size(sl)>>),
    do: {:binary.decode_unsigned(r), :binary.decode_unsigned(s)}

  defp encode_der(r, s) do
    body = der_int(r) <> der_int(s)
    <<0x30, byte_size(body)>> <> body
  end

  defp der_int(i) do
    bytes = :binary.encode_unsigned(i)
    bytes = if (:binary.first(bytes) &&& 0x80) != 0, do: <<0>> <> bytes, else: bytes
    <<0x02, byte_size(bytes)>> <> bytes
  end

  defp junk(n), do: for(i <- 1..n, do: %{"keyid" => "junk#{i}", "sig" => "AA"})

  defp seventeen(env), do: %{env | "signatures" => env["signatures"] ++ junk(16)}
  defp sixteen(env), do: %{env | "signatures" => env["signatures"] ++ junk(15)}
end
