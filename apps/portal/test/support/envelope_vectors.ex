defmodule Portal.Test.EnvelopeVectors do
  @moduledoc """
  Writes `test/fixtures/precompiled/envelope_vectors.json`: signatures the
  portal and the client must judge alike. Regenerate only when a rule
  changes, and copy the file to the client (`test/fixtures/envelope_vectors.json`).

      MIX_ENV=test mix run --no-start -e 'Portal.Test.EnvelopeVectors.write!()'

  A row names `kind`, one `key` (an entry plus its `keyid`) and the
  `envelope`; optional `extra_keys` (more such keys), `threshold` (default 1)
  and `prefix` (exact bytes used instead of the prefix of `kind`). `valid`
  says whether the envelope verifies with every key resolved under its keyid.
  """
  import Bitwise
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Envelope, PublicKey}

  @path "apps/portal/test/fixtures/precompiled/envelope_vectors.json"
  @payload ~s({"version":1,"sequence":42})
  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @secp256k1_header Base.decode16!("3056301006072A8648CE3D020106052B8104000A034200")
  # The order of the P-256 group, and its field prime.
  @n 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
  @p256_p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @ed_p (1 <<< 255) - 19
  # An Ed25519 point of order 8 (libsodium's small-order blocklist).
  @ed_order8 Base.decode16!("26E8958FC2B227B045C3F489F2EF98F0D5DFAC05D3C63339B13802886D53FC05")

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
      for(len <- [70, 71, 72], do: v("p256-batch-der#{len}", :batch, p, der_of_len(p, len), true)) ++
      non_strict_der(p) ++ bad_keys(e, p) ++ thresholds(e, p) ++ prefixes(e)
  end

  # BER forms of a valid 70-byte signature, each at most 72 bytes.
  defp non_strict_der(p) do
    env = der_of_len(p, 70)
    <<0x30, 68, 0x02, 32, r::binary-size(32), 0x02, 32, s::binary-size(32)>> = sig(env)
    der = sig(env)

    [
      {"p256-der-extra-zero", <<0x30, 69, 0x02, 33, 0, r::binary, 0x02, 32, s::binary>>},
      {"p256-der-long-form", <<0x30, 0x81, 68>> <> binary_part(der, 2, 68)},
      {"p256-der-trailing-byte", der <> <<0>>}
    ]
    |> Enum.map(fn {name, raw} -> v(name, :batch, p, put_sig(env, raw), false) end)
  end

  # A signature that verifies over the bytes, under a key entry no verifier may accept.
  defp bad_keys(e, p) do
    msg = Envelope.prefix(:batch) <> @payload
    <<4, x::256, y::256>> = p.point
    <<h1::binary-size(24), _, h2::binary>> = @spki_header
    {k1_point, k1_private} = :crypto.generate_key(:ecdh, :secp256k1)
    k1_sig = :crypto.sign(:ecdsa, :sha256, msg, [k1_private, :secp256k1])
    identity = <<1, 0::248>>
    forged = identity <> <<0::256>>
    small_env = small_order_forgery()

    [
      bad("key-p256-typed-ed25519", "ed25519", p.public, sig_by(p, msg)),
      bad("key-ed25519-typed-p256", "ecdsa-p256-sha256", e.public, sig_by(e, msg)),
      bad("key-p256-wrong-length", "ecdsa-p256-sha256", p.public <> <<0>>, sig_by(p, msg)),
      bad("key-ed25519-wrong-length", "ed25519", e.public <> <<0>>, sig_by(e, msg)),
      bad(
        "key-p256-wrong-spki-prefix",
        "ecdsa-p256-sha256",
        h1 <> <<8>> <> h2 <> p.point,
        sig_by(p, msg)
      ),
      bad("key-p256-secp256k1", "ecdsa-p256-sha256", @secp256k1_header <> k1_point, k1_sig),
      bad(
        "key-p256-point-prefix-02",
        "ecdsa-p256-sha256",
        @spki_header <> <<2, x::256, y::256>>,
        sig_by(p, msg)
      ),
      bad(
        "key-p256-off-curve",
        "ecdsa-p256-sha256",
        @spki_header <> <<4, x::256, rem(y + 1, @p256_p)::256>>,
        sig_by(p, msg)
      ),
      bad_keyid(e, msg),
      bad("key-ed25519-identity", "ed25519", identity, forged),
      bad("key-ed25519-non-canonical", "ed25519", <<@ed_p + 1::little-256>>, forged),
      # y = 2: (y^2 - 1) / (d y^2 + 1) is not a square mod p, so no x exists.
      bad("key-ed25519-not-a-point", "ed25519", <<2::little-256>>, forged),
      %{bad("key-ed25519-small-order", "ed25519", @ed_order8, forged) | "envelope" => small_env}
    ]
  end

  defp bad(name, type, bytes, raw_sig) do
    keyid = PublicKey.keyid(bytes)

    %{
      "name" => name,
      "kind" => "batch",
      "key" => %{"type" => type, "public" => b64(bytes), "keyid" => keyid},
      "envelope" => Envelope.wrap(@payload, [%{"keyid" => keyid, "sig" => b64(raw_sig)}]),
      "valid" => false
    }
  end

  defp bad_keyid(e, msg) do
    keyid = PublicKey.keyid(e.public <> <<0>>)

    %{
      "name" => "key-keyid-not-hash",
      "kind" => "batch",
      "key" => Map.put(entry(e), "keyid", keyid),
      "envelope" => Envelope.wrap(@payload, [%{"keyid" => keyid, "sig" => b64(sig_by(e, msg))}]),
      "valid" => false
    }
  end

  # A payload whose (identity, 0) signature OpenSSL accepts under the order-8 key.
  defp small_order_forgery do
    forged = <<1, 0::248>> <> <<0::256>>

    payload =
      Enum.find_value(1..1000, fn n ->
        payload = ~s({"version":1,"sequence":#{n}})
        msg = Envelope.prefix(:batch) <> payload
        :crypto.verify(:eddsa, :none, msg, forged, [@ed_order8, :ed25519]) && payload
      end) || raise "no forgery found for the order-8 key"

    keyid = PublicKey.keyid(@ed_order8)
    Envelope.wrap(payload, [%{"keyid" => keyid, "sig" => b64(forged)}])
  end

  defp thresholds(e, p) do
    both = sign_kind(@payload, [e, p], :batch)
    twice = sign_kind(@payload, [p, p], :batch)
    one = sign_kind(@payload, [e], :batch)
    extra = [Map.put(entry(p), "keyid", p.keyid)]

    [
      v("threshold-2-two-keys", :batch, e, both, true)
      |> Map.merge(%{"extra_keys" => extra, "threshold" => 2}),
      v("threshold-2-one-of-two-keys", :batch, e, one, false)
      |> Map.merge(%{"extra_keys" => extra, "threshold" => 2}),
      v("threshold-2-same-keyid-twice", :batch, p, twice, false) |> Map.put("threshold", 2)
    ]
  end

  # A verifier takes the four prefixes only: an unprefixed or truncated one verifies nothing.
  defp prefixes(e) do
    [
      v("empty-prefix", :batch, e, sign_kind(@payload, [e], :none), false)
      |> Map.put("prefix", ""),
      v("prefix-without-newline", :batch, e, sign_over(e, "precompiled-batch"), false)
      |> Map.put("prefix", "precompiled-batch")
    ]
  end

  defp sign_over(k, prefix),
    do:
      Envelope.wrap(@payload, [
        %{"keyid" => k.keyid, "sig" => b64(sig_by(k, prefix <> @payload))}
      ])

  defp sig_by(%{type: "ecdsa-p256-sha256", private: priv}, msg),
    do: :crypto.sign(:ecdsa, :sha256, msg, [priv, :secp256r1])

  defp sig_by(%{private: priv}, msg), do: :crypto.sign(:eddsa, :none, msg, [priv, :ed25519])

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
    |> Enum.find(fn env -> byte_size(sig(env)) == len end)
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
    do: %{env | "signatures" => [%{entry | "sig" => b64(raw)}]}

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

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)
end
