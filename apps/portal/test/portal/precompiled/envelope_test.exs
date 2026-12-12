defmodule Portal.Precompiled.EnvelopeTest do
  use ExUnit.Case, async: true
  import Portal.PrecompiledTrust, only: [key: 0, p256_key: 0, sign_kind: 3, entries: 1]
  alias Portal.Precompiled.{Envelope, Keys, PublicKey}

  setup do
    key = Keys.generate()
    %{key: key, keys: %{key.keyid => key.public}}
  end

  test "signs and verifies raw payload bytes", %{key: key, keys: keys} do
    env = Envelope.sign_legacy(~s({"a":1}), [{key.keyid, key.private}])
    assert %{"payload" => _, "signatures" => [%{"keyid" => kid, "sig" => _}]} = env
    assert kid == key.keyid
    assert {:ok, ~s({"a":1})} = Envelope.verify_legacy(env, keys, 1)
    assert {:ok, ~s({"a":1})} = Envelope.verify_legacy(JSON.encode!(env), keys, 1)
  end

  test "a tampered payload fails", %{key: key, keys: keys} do
    env = Envelope.sign_legacy("hello", [{key.keyid, key.private}])
    tampered = Map.put(env, "payload", Base.url_encode64("hellp", padding: false))
    assert {:error, :below_threshold} = Envelope.verify_legacy(tampered, keys, 1)
  end

  test "an unknown keyid does not count toward the threshold", %{key: key} do
    env = Envelope.sign_legacy("hello", [{key.keyid, key.private}])
    assert {:error, :below_threshold} = Envelope.verify_legacy(env, %{"other" => key.public}, 1)
  end

  test "threshold two needs two distinct valid keys", %{key: key} do
    other = Keys.generate()
    env = Envelope.sign_legacy("hello", [{key.keyid, key.private}, {other.keyid, other.private}])
    keys = %{key.keyid => key.public, other.keyid => other.public}
    assert {:ok, "hello"} = Envelope.verify_legacy(env, keys, 2)
    dup = Map.update!(env, "signatures", fn [s, _] -> [s, s] end)
    assert {:error, :below_threshold} = Envelope.verify_legacy(dup, keys, 2)
  end

  test "garbage is a bad envelope" do
    assert {:error, :bad_envelope} = Envelope.verify_legacy("not json", %{}, 1)
    assert {:error, :bad_envelope} = Envelope.verify_legacy(%{"payload" => 1}, %{}, 1)
  end

  test "malformed public key does not crash, returns below_threshold" do
    key = Keys.generate()
    env = Envelope.sign_legacy("hello", [{key.keyid, key.private}])
    # Replace the valid key with a 5-byte key
    malformed_keys = %{key.keyid => <<1, 2, 3, 4, 5>>}
    assert {:error, :below_threshold} = Envelope.verify_legacy(env, malformed_keys, 1)
  end

  test "a key that is not a binary never counts and never raises", %{key: key} do
    env = Envelope.sign_legacy("hello", [{key.keyid, key.private}])

    for bad <- [{:ed25519, key.public}, 7, nil, %{}, [key.public]] do
      assert {:error, :below_threshold} = Envelope.verify_legacy(env, %{key.keyid => bad}, 1)
    end

    other = Keys.generate()
    both = Envelope.sign_legacy("hello", [{key.keyid, key.private}, {other.keyid, other.private}])
    mixed = %{key.keyid => {:ed25519, key.public}, other.keyid => other.public}
    assert {:ok, "hello"} = Envelope.verify_legacy(both, mixed, 1)
    assert {:error, :below_threshold} = Envelope.verify_legacy(both, mixed, 2)
  end

  test "keys that are not a map, or an improper signature list, are a bad envelope", %{
    key: key,
    keys: keys
  } do
    env = Envelope.sign_legacy("hello", [{key.keyid, key.private}])

    for bad <- [nil, [{key.keyid, key.public}], "keys"] do
      assert {:error, :bad_envelope} = Envelope.verify_legacy(env, bad, 1)
    end

    improper = %{env | "signatures" => [hd(env["signatures"]) | :tail]}
    assert {:error, :bad_envelope} = Envelope.verify_legacy(improper, keys, 1)
  end

  test "malformed signature does not crash, returns below_threshold" do
    key = Keys.generate()
    env = Envelope.sign_legacy("hello", [{key.keyid, key.private}])
    # Replace the signature with a short base64url-encoded value
    tampered =
      Map.update!(env, "signatures", fn [sig] ->
        [Map.put(sig, "sig", Base.url_encode64(<<1, 2, 3>>, padding: false))]
      end)

    assert {:error, :below_threshold} =
             Envelope.verify_legacy(tampered, %{key.keyid => key.public}, 1)
  end

  describe "prefixed envelopes" do
    @kinds [:root, :signing_keys, :batch, :offline]

    test "the prefixes are the exact bytes" do
      assert Envelope.prefix(:root) == "precompiled-root\n"
      assert Envelope.prefix(:signing_keys) == "precompiled-signing-keys\n"
      assert Envelope.prefix(:batch) == "precompiled-batch\n"
      assert Envelope.prefix(:offline) == "precompiled-offline\n"
      assert Envelope.max_signatures() == 16
    end

    test "only the kind signed verifies, for both key types; unprefixed never does" do
      for k <- [key(), p256_key()], signed <- @kinds ++ [:none], checked <- @kinds do
        payload = ~s({"n":1})
        env = sign_kind(payload, [k], signed)
        keys = PublicKey.resolve(entries([k]), [k.keyid])
        result = Envelope.verify(env, Envelope.prefix(checked), keys, 1)

        if signed == checked,
          do: assert({:ok, ^payload, [_]} = result),
          else: assert({:error, :below_threshold} = result)
      end
    end

    test "the JSON bytes verify like the map, and the signers come back sorted" do
      ks = [key(), p256_key(), key()]
      env = sign_kind("{}", ks, :root)
      keys = PublicKey.resolve(entries(ks), Enum.map(ks, & &1.keyid))
      ids = ks |> Enum.map(& &1.keyid) |> Enum.sort()

      assert {:ok, "{}", ^ids} =
               Envelope.verify(JSON.encode!(env), Envelope.prefix(:root), keys, 3)

      assert {:error, :below_threshold} = Envelope.verify(env, Envelope.prefix(:root), keys, 4)
    end

    test "the threshold counts distinct keyids, not entries" do
      [a, b] = [key(), p256_key()]
      env = sign_kind("{}", [a, b], :batch)
      keys = PublicKey.resolve(entries([a, b]), [a.keyid, b.keyid])
      [sa, _] = env["signatures"]
      dup = %{env | "signatures" => [sa, sa, sa]}
      assert {:ok, "{}", [_]} = Envelope.verify(dup, Envelope.prefix(:batch), keys, 1)
      assert {:error, :below_threshold} = Envelope.verify(dup, Envelope.prefix(:batch), keys, 2)
    end

    test "a key the caller did not resolve does not count" do
      [a, b] = [key(), p256_key()]
      env = sign_kind("{}", [a, b], :batch)
      keys = PublicKey.resolve(entries([a, b]), [a.keyid])
      assert {:ok, "{}", [id]} = Envelope.verify(env, Envelope.prefix(:batch), keys, 1)
      assert id == a.keyid
      assert {:error, :below_threshold} = Envelope.verify(env, Envelope.prefix(:batch), keys, 2)
    end

    test "17 entries sign nothing" do
      k = key()
      env = sign_kind("{}", [k], :batch)

      env = %{
        env
        | "signatures" =>
            env["signatures"] ++ for(n <- 1..16, do: %{"keyid" => "j#{n}", "sig" => "AA"})
      }

      assert Envelope.verify(
               env,
               Envelope.prefix(:batch),
               PublicKey.resolve(entries([k]), [k.keyid]),
               1
             ) == {:error, :too_many_signatures}

      sixteen = %{env | "signatures" => Enum.take(env["signatures"], 16)}
      keys = PublicKey.resolve(entries([k]), [k.keyid])
      assert {:ok, "{}", [_]} = Envelope.verify(sixteen, Envelope.prefix(:batch), keys, 1)
    end

    test "hostile envelopes are refused, never a raise" do
      k = p256_key()
      env = sign_kind("{}", [k], :batch)
      keys = PublicKey.resolve(entries([k]), [k.keyid])
      prefix = Envelope.prefix(:batch)
      [entry] = env["signatures"]

      for bad <- [
            "not json",
            "[]",
            "null",
            ~s({"payload":"e30","signatures":{}}),
            nil,
            %{"payload" => 1, "signatures" => []},
            %{"payload" => "!!", "signatures" => [entry]},
            %{env | "signatures" => [entry | :improper]},
            %{env | "signatures" => [entry, entry | entry]}
          ] do
        assert {:error, :bad_envelope} = Envelope.verify(bad, prefix, keys, 1), inspect(bad)
      end

      for sigs <- [
            [],
            [nil, 1, "x", %{}],
            [%{"keyid" => k.keyid}],
            [%{"keyid" => k.keyid, "sig" => 5}],
            [%{"keyid" => k.keyid, "sig" => "!!"}],
            [%{"keyid" => 5, "sig" => entry["sig"]}],
            [%{entry | "sig" => Base.url_encode64(:binary.copy(<<0>>, 200), padding: false)}]
          ] do
        assert {:error, :below_threshold} =
                 Envelope.verify(%{env | "signatures" => sigs}, prefix, keys, 1)
      end

      assert {:error, :bad_envelope} = Envelope.verify(env, prefix, keys, 0)
      assert {:error, :bad_envelope} = Envelope.verify(env, prefix, keys, "1")
      assert {:error, :bad_envelope} = Envelope.verify(env, nil, keys, 1)
      assert {:error, :bad_envelope} = Envelope.verify(env, prefix, nil, 1)

      junk = %{k.keyid => {:p256, <<1, 2>>}, "x" => :nope}
      assert {:error, :below_threshold} = Envelope.verify(env, prefix, junk, 1)
    end

    test "only the four prefixes are accepted; anything else is a bad envelope" do
      k = key()
      keys = PublicKey.resolve(entries([k]), [k.keyid])

      for prefix <- ["", "precompiled-batch", "precompiled-batch\n\n", "x", "precompiled-root"] do
        env = %{
          "payload" => Base.url_encode64("{}", padding: false),
          "signatures" => [
            %{
              "keyid" => k.keyid,
              "sig" =>
                Base.url_encode64(
                  :crypto.sign(:eddsa, :none, prefix <> "{}", [k.private, :ed25519]),
                  padding: false
                )
            }
          ]
        }

        assert {:error, :bad_envelope} = Envelope.verify(env, prefix, keys, 1), inspect(prefix)
        assert {:error, :bad_envelope} = Envelope.verify(JSON.encode!(env), prefix, keys, 1)
      end
    end

    test "a key counts only under its own keyid" do
      k = p256_key()
      env = sign_kind("{}", [k, k], :batch)
      [s1, s2] = env["signatures"]
      {:ok, pk} = PublicKey.from_entry(entries([k])[k.keyid], k.keyid)
      env = %{env | "signatures" => [%{s1 | "keyid" => "a"}, %{s2 | "keyid" => "b"}]}
      prefix = Envelope.prefix(:batch)

      assert {:error, :below_threshold} = Envelope.verify(env, prefix, %{"a" => pk, "b" => pk}, 1)

      e = key()
      {:ok, ek} = PublicKey.from_entry(entries([e])[e.keyid], e.keyid)
      env = sign_kind("{}", [k], :batch)
      assert {:error, :below_threshold} = Envelope.verify(env, prefix, %{k.keyid => ek}, 1)
      assert {:ok, "{}", [_]} = Envelope.verify(env, prefix, %{k.keyid => pk}, 1)
    end

    test "two different signatures by one key count once" do
      k = p256_key()
      env = sign_kind("{}", [k, k], :batch)
      [%{"sig" => a}, %{"sig" => b}] = env["signatures"]
      assert a != b
      keys = PublicKey.resolve(entries([k]), [k.keyid])
      assert {:ok, "{}", [_]} = Envelope.verify(env, Envelope.prefix(:batch), keys, 1)
      assert {:error, :below_threshold} = Envelope.verify(env, Envelope.prefix(:batch), keys, 2)
    end

    test "a small-order key put in the map by hand never counts" do
      identity = <<1, 0::248>>
      id = PublicKey.keyid(identity)
      forged = Base.url_encode64(identity <> <<0::256>>, padding: false)
      env = Envelope.wrap("{}", [%{"keyid" => id, "sig" => forged}])

      assert {:error, :below_threshold} =
               Envelope.verify(env, Envelope.prefix(:batch), %{id => {:ed25519, identity}}, 1)
    end

    test "wrap gives the envelope shape" do
      assert Envelope.wrap("{}", []) == %{"payload" => "e30", "signatures" => []}
    end

    test "verify_legacy and sign_legacy are the old functions, byte for byte" do
      k = key()
      env = Envelope.sign_legacy("{}", [{k.keyid, k.private}])
      assert [%{"sig" => sig}] = env["signatures"]

      assert Base.url_decode64!(sig, padding: false) ==
               :crypto.sign(:eddsa, :none, "{}", [k.private, :ed25519])

      assert Envelope.verify_legacy(env, %{k.keyid => k.public}, 1) == {:ok, "{}"}
    end

    test "a legacy signature never verifies prefixed, and a prefixed one never legacy" do
      k = key()
      keys = PublicKey.resolve(entries([k]), [k.keyid])
      legacy = Envelope.sign_legacy("{}", [{k.keyid, k.private}])

      for kind <- @kinds do
        assert {:error, :below_threshold} =
                 Envelope.verify(legacy, Envelope.prefix(kind), keys, 1)

        prefixed = sign_kind("{}", [k], kind)

        assert {:error, :below_threshold} =
                 Envelope.verify_legacy(prefixed, %{k.keyid => k.public}, 1)
      end
    end
  end
end
