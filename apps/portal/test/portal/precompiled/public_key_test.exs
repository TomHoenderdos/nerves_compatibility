defmodule Portal.Precompiled.PublicKeyTest do
  use ExUnit.Case, async: true
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Envelope, PublicKey}

  test "a P-256 PEM from KMS gives the 91-byte DER, its keyid and an entry" do
    k = p256_key()
    pem = :public_key.pem_encode([{:SubjectPublicKeyInfo, k.public, :not_encrypted}])
    assert {:ok, %{der: der, keyid: id, entry: entry}} = PublicKey.from_pem(pem)
    assert der == k.public and byte_size(der) == 91
    assert id == k.keyid

    assert entry == %{
             "type" => "ecdsa-p256-sha256",
             "public" => Base.url_encode64(k.public, padding: false)
           }

    assert {:ok, {:p256, point}} = PublicKey.from_entry(entry, id)
    assert point == k.point
  end

  test "an RSA or P-384 PEM is refused" do
    rsa = :public_key.generate_key({:rsa, 2048, 65_537})
    pub = {:RSAPublicKey, elem(rsa, 2), elem(rsa, 3)}
    rsa_pem = :public_key.pem_encode([:public_key.pem_entry_encode(:SubjectPublicKeyInfo, pub)])
    assert PublicKey.from_pem(rsa_pem) == :error

    {point, _} = :crypto.generate_key(:ecdh, :secp384r1)
    p384 = {{:ECPoint, point}, {:namedCurve, {1, 3, 132, 0, 34}}}
    p384_pem = :public_key.pem_encode([:public_key.pem_entry_encode(:SubjectPublicKeyInfo, p384)])
    assert PublicKey.from_pem(p384_pem) == :error

    assert PublicKey.from_pem("not a pem") == :error
    assert PublicKey.from_pem(nil) == :error
  end

  test "an entry of another type, length, prefix or keyid is refused" do
    e = key()
    p = p256_key()
    assert {:ok, {:ed25519, pub}} = PublicKey.from_entry(entry(e), e.keyid)
    assert pub == e.public

    assert PublicKey.from_entry(entry(e), p.keyid) == :error
    assert PublicKey.from_entry(entry(p), e.keyid) == :error
    assert PublicKey.from_entry(entry(p), String.upcase(p.keyid)) == :error
    assert PublicKey.from_entry(%{entry(e) | "type" => "ecdsa-p256-sha256"}, e.keyid) == :error
    assert PublicKey.from_entry(%{entry(p) | "type" => "ed25519"}, p.keyid) == :error
    assert PublicKey.from_entry(%{entry(p) | "type" => "rsa"}, p.keyid) == :error

    long = p.public <> <<0>>
    long_entry = %{"type" => "ecdsa-p256-sha256", "public" => b64(long)}
    assert PublicKey.from_entry(long_entry, PublicKey.keyid(long)) == :error

    <<head::binary-size(26), 4, point::binary>> = p.public
    <<h1::binary-size(24), _curve_byte, h2::binary>> = head

    for der <- [head <> <<2>> <> point, h1 <> <<8>> <> h2 <> <<4>> <> point] do
      entry = %{"type" => "ecdsa-p256-sha256", "public" => b64(der)}
      assert PublicKey.from_entry(entry, PublicKey.keyid(der)) == :error
    end

    assert PublicKey.from_entry(%{"type" => "ed25519", "public" => "%%%"}, e.keyid) == :error
    assert PublicKey.from_entry(%{"type" => "ed25519", "public" => 1}, e.keyid) == :error
    assert PublicKey.from_entry(nil, e.keyid) == :error
    assert PublicKey.from_entry(entry(e), nil) == :error
  end

  test "resolve keeps only the named ids whose entries are valid" do
    e = key()
    p = p256_key()
    bad = %{"type" => "ed25519", "public" => b64(<<1, 2, 3>>)}
    keys = entries([e, p]) |> Map.put("bad", bad)

    assert PublicKey.resolve(keys, [e.keyid, p.keyid, "bad", "missing", 7]) == %{
             e.keyid => {:ed25519, e.public},
             p.keyid => {:p256, p.point}
           }

    assert PublicKey.resolve(keys, [p.keyid]) == %{p.keyid => {:p256, p.point}}
    assert PublicKey.resolve(nil, [e.keyid]) == %{}
    assert PublicKey.resolve(keys, nil) == %{}
    assert PublicKey.resolve(keys, [e.keyid | :improper]) == %{}
  end

  test "DER signatures of 70, 71 and 72 bytes all verify" do
    k = p256_key()

    {:ok, pk} =
      PublicKey.from_entry(
        %{"type" => "ecdsa-p256-sha256", "public" => Base.url_encode64(k.public, padding: false)},
        k.keyid
      )

    msg = Envelope.prefix(:batch) <> "payload"
    sigs = for _ <- 1..400, do: :crypto.sign(:ecdsa, :sha256, msg, [k.private, :secp256r1])
    lens = sigs |> Enum.map(&byte_size/1) |> Enum.uniq() |> Enum.sort()
    assert Enum.all?([70, 71, 72], &(&1 in lens))
    assert Enum.all?(sigs, &PublicKey.verify(pk, msg, &1))
    refute Enum.any?(sigs, &PublicKey.verify(pk, "payload", &1))
  end

  test "random keys and signatures never raise" do
    for _ <- 1..300 do
      der = <<0x30, 0x59>> <> :crypto.strong_rand_bytes(89)

      assert PublicKey.from_entry(
               %{
                 "type" => "ecdsa-p256-sha256",
                 "public" => Base.url_encode64(der, padding: false)
               },
               PublicKey.keyid(der)
             ) == :error

      point = <<4>> <> :crypto.strong_rand_bytes(64)

      refute PublicKey.verify(
               {:p256, point},
               "m",
               :crypto.strong_rand_bytes(Enum.random([0, 8, 70, 72, 100]))
             )

      refute PublicKey.verify(
               {:ed25519, :crypto.strong_rand_bytes(32)},
               "m",
               :crypto.strong_rand_bytes(64)
             )
    end
  end

  test "malformed keys, messages and signatures are false, never a raise" do
    k = p256_key()
    sig = :crypto.sign(:ecdsa, :sha256, "m", [k.private, :secp256r1])
    refute PublicKey.verify({:p256, <<4, 1, 2>>}, "m", sig)
    refute PublicKey.verify({:p256, :not_binary}, "m", sig)
    refute PublicKey.verify({:p256, k.point}, :not_binary, sig)
    refute PublicKey.verify({:p256, k.point}, "m", :not_binary)
    refute PublicKey.verify({:ed25519, <<1>>}, "m", :binary.copy(<<0>>, 64))
    refute PublicKey.verify({:rsa, k.point}, "m", sig)
    refute PublicKey.verify(nil, "m", sig)
  end

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)
end
