defmodule Portal.Precompiled.RootTest do
  use ExUnit.Case, async: true

  import Portal.PrecompiledTrust,
    only: [
      key: 0,
      p256_key: 0,
      root_envelope: 2,
      root_payload: 1,
      sign_kind: 3,
      tiered_root_payload: 1,
      tiered_root_envelope: 2,
      tiered_root_envelope: 3
    ]

  alias Portal.Precompiled.{Envelope, Keys, Root}

  test "payload names the key in both roles at threshold 1" do
    key = Keys.generate()
    payload = Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2027-10-21 00:00:00Z])
    doc = JSON.decode!(payload)
    assert doc["version"] == 1
    assert doc["expires"] == "2027-10-21T00:00:00Z"

    assert doc["keys"][key.keyid] == %{
             "type" => "ed25519",
             "public" => Base.url_encode64(key.public, padding: false)
           }

    assert doc["roles"]["root"] == %{"keyids" => [key.keyid], "threshold" => 1}
    assert doc["roles"]["batch"] == %{"keyids" => [key.keyid], "threshold" => 1}
    env = Envelope.sign_legacy(payload, [{key.keyid, key.private}])
    assert {:ok, ^payload} = Envelope.verify_legacy(env, %{key.keyid => key.public}, 1)
  end

  test "the test builder's one-key shape is the many-key shape with one key" do
    k = Keys.generate()
    exp = ~U[2027-01-01 00:00:00Z]

    assert Portal.PrecompiledTrust.payload(k.keyid, k.public, exp) ==
             Portal.PrecompiledTrust.payload(%{
               version: 1,
               expires: exp,
               keys: [{k.keyid, k.public}],
               roles: %{"root" => {[k.keyid], 1}, "batch" => {[k.keyid], 1}}
             })
  end

  test "payload/1 writes an offline role with its own key" do
    online = Keys.generate()
    offline = Keys.generate()

    doc =
      Portal.PrecompiledTrust.payload(%{
        version: 2,
        expires: ~U[2027-11-09 00:00:00Z],
        keys: [{online.keyid, online.public}, {offline.keyid, offline.public}],
        roles: %{
          "root" => {[online.keyid], 1},
          "batch" => {[online.keyid], 1},
          "offline" => {[offline.keyid], 1}
        }
      })
      |> JSON.decode!()

    assert doc["version"] == 2
    assert doc["roles"]["offline"] == %{"keyids" => [offline.keyid], "threshold" => 1}
    assert Map.keys(doc["keys"]) |> Enum.sort() == Enum.sort([online.keyid, offline.keyid])
  end

  test "a root with an offline role conforms to RootPayload, and a bad role does not" do
    online = Keys.generate()
    offline = Keys.generate()

    doc =
      Portal.PrecompiledTrust.payload(%{
        version: 2,
        expires: ~U[2027-11-09 00:00:00Z],
        keys: [{online.keyid, online.public}, {offline.keyid, offline.public}],
        roles: %{
          "root" => {[online.keyid], 1},
          "batch" => {[online.keyid], 1},
          "offline" => {[offline.keyid], 1}
        }
      })
      |> JSON.decode!()

    PortalWeb.ApiSpecAssertions.assert_api_schema(doc, "RootPayload")

    assert_raise ExUnit.AssertionError, fn ->
      doc
      |> put_in(["roles", "offline", "threshold"], 0)
      |> PortalWeb.ApiSpecAssertions.assert_api_schema("RootPayload")
    end
  end

  describe "verify_self/1 and follows/2" do
    test "a root that verifies under its own root role, and one that does not" do
      key = Keys.generate()
      other = Keys.generate()
      payload = Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2030-01-01 00:00:00Z])

      assert {:ok, %{"version" => 1}, ^payload} =
               Root.verify_self(
                 JSON.encode!(Envelope.sign_legacy(payload, [{key.keyid, key.private}]))
               )

      assert :error =
               Root.verify_self(Envelope.sign_legacy(payload, [{other.keyid, other.private}]))

      assert :error = Root.verify_self("not json")
    end

    test "a newer root follows only when the current root role signed it too" do
      key = Keys.generate()
      next = Keys.generate()

      current =
        JSON.decode!(
          Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2030-01-01 00:00:00Z])
        )

      v2 =
        Portal.PrecompiledTrust.payload(%{
          version: 2,
          expires: ~U[2020-01-01 00:00:00Z],
          keys: [{next.keyid, next.public}],
          roles: %{"root" => {[next.keyid], 1}, "batch" => {[next.keyid], 1}}
        })

      both = Envelope.sign_legacy(v2, [{key.keyid, key.private}, {next.keyid, next.private}])
      only_new = Envelope.sign_legacy(v2, [{next.keyid, next.private}])

      # Expiry is not part of the chain: v2 expired in 2020 and still follows.
      assert {:ok, %{"version" => 2}, ^v2} = Root.follows(both, current)
      assert :error = Root.follows(only_new, current)
      assert :error = Root.follows(both, %{current | "version" => 2})
    end
  end

  describe "role_keys/2 counts a key only as strictly as the client does" do
    defp root_with_entry(id, entry) do
      %{"keys" => %{id => entry}, "roles" => %{"batch" => %{"keyids" => [id], "threshold" => 1}}}
    end

    test "a role whose keyids are not all strings is no role, as the client has it" do
      k = Keys.generate()
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}

      root = %{
        "keys" => %{k.keyid => entry},
        "roles" => %{"batch" => %{"keyids" => [k.keyid, 7], "threshold" => 1}}
      }

      assert :error = Root.role_keys(root, "batch")
    end

    test "an ed25519 entry under its own keyid counts" do
      k = Keys.generate()
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}
      assert {:ok, {%{} = keys, 1}} = Root.role_keys(root_with_entry(k.keyid, entry), "batch")
      assert keys == %{k.keyid => k.public}
    end

    test "a keyid that is not the sha256 of its public key does not count" do
      [k, other] = [Keys.generate(), Keys.generate()]
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}
      assert {:ok, {keys, 1}} = Root.role_keys(root_with_entry(other.keyid, entry), "batch")
      assert keys == %{}
    end

    test "a type other than ed25519, or none, does not count" do
      k = Keys.generate()
      pub = Base.url_encode64(k.public, padding: false)

      for entry <- [%{"type" => "rsa", "public" => pub}, %{"public" => pub}] do
        assert {:ok, {keys, 1}} = Root.role_keys(root_with_entry(k.keyid, entry), "batch")
        assert keys == %{}, inspect(entry)
      end
    end

    test "a public key that is not 32 bytes does not count, even under its own hash" do
      raw = :crypto.strong_rand_bytes(31)
      id = Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(raw, padding: false)}
      assert {:ok, {keys, 1}} = Root.role_keys(root_with_entry(id, entry), "batch")
      assert keys == %{}
    end
  end

  describe "tiered roots" do
    setup do
      [ra, rb, rc] = for _ <- 1..3, do: key()
      %{ra: ra, rb: rb, rc: rc, i1: p256_key(), b1: key()}
    end

    defp v2(c),
      do:
        root_envelope(
          %{
            version: 2,
            expires: DateTime.add(DateTime.utc_now(), 300, :day),
            root: [c.ra, c.rb],
            batch: [c.b1]
          },
          [c.ra]
        )

    defp v3_spec(c, over \\ %{}),
      do:
        Map.merge(
          %{
            version: 3,
            expires: DateTime.add(DateTime.utc_now(), 365, :day),
            root: [c.ra, c.rb, c.rc],
            root_threshold: 2,
            intermediate: [c.i1],
            min: 1
          },
          over
        )

    test "shape", c do
      assert Root.shape(JSON.decode!(tiered_root_payload(v3_spec(c)))) == :tiered
      {:ok, legacy, _} = Root.verify_self(v2(c))
      assert Root.shape(legacy) == :legacy
      assert Root.shape(%{"roles" => %{}}) == :unknown
    end

    test "a tiered root self-verifies on prefixed entries only, to its threshold", c do
      assert {:ok, %{"version" => 3}, _} =
               Root.verify_self(tiered_root_envelope(v3_spec(c), [c.ra, c.rb]))

      assert Root.verify_self(tiered_root_envelope(v3_spec(c), [c.ra])) == :error
      assert Root.verify_self(tiered_root_envelope(v3_spec(c), [], [c.ra, c.rb])) == :error
    end

    test "the first tiered root after a legacy one follows only with both flavours, each to its threshold",
         c do
      {:ok, legacy, _} = Root.verify_self(v2(c))
      dual = tiered_root_envelope(v3_spec(c), [c.ra, c.rb], [c.ra, c.rb])
      assert {:ok, %{"version" => 3}, _} = Root.follows(dual, legacy)
      assert Root.follows(tiered_root_envelope(v3_spec(c), [c.ra, c.rb]), legacy) == :error

      assert Root.follows(tiered_root_envelope(v3_spec(c), [c.ra, c.rb], [c.ra]), legacy) ==
               :error

      # rb is in the previous root's role at threshold 1, so rc and rb reach both thresholds.
      assert {:ok, _, _} =
               Root.follows(tiered_root_envelope(v3_spec(c), [c.ra, c.rb], [c.rc, c.rb]), legacy)

      # Legacy entries must reach the previous root's threshold too: neither rc nor rb is in
      # a root that names ra alone.
      {:ok, ra_only, _} =
        Root.verify_self(
          root_envelope(
            %{
              version: 2,
              expires: DateTime.add(DateTime.utc_now(), 300, :day),
              root: [c.ra],
              batch: [c.b1]
            },
            [c.ra]
          )
        )

      assert Root.follows(tiered_root_envelope(v3_spec(c), [c.ra, c.rb], [c.rc, c.rb]), ra_only) ==
               :error

      assert {:ok, _, _} =
               Root.follows(tiered_root_envelope(v3_spec(c), [c.ra, c.rb], [c.ra, c.rb]), ra_only)
    end

    test "after a tiered root: prefixed only; legacy entries do not help and a legacy-shaped root is refused",
         c do
      {:ok, v3, _} = Root.verify_self(tiered_root_envelope(v3_spec(c), [c.ra, c.rb]))
      v4 = v3_spec(c, %{version: 4})

      assert {:ok, %{"version" => 4}, _} =
               Root.follows(tiered_root_envelope(v4, [c.rb, c.rc]), v3)

      assert Root.follows(tiered_root_envelope(v4, [], [c.ra, c.rb, c.rc]), v3) == :error

      legacy4 =
        root_envelope(
          %{
            version: 4,
            expires: DateTime.add(DateTime.utc_now(), 30, :day),
            root: [c.ra, c.rb],
            batch: [c.b1]
          },
          [c.ra, c.rb]
        )

      assert Root.follows(legacy4, v3) == :error
    end

    test "intermediate keys drop a key another role names; keyids and min_signing_keys_version",
         c do
      payload = tiered_root_payload(v3_spec(c, %{offline: [c.i1]}))
      root = JSON.decode!(payload)
      assert {:ok, {keys, 1}} = Root.intermediate_keys(root)
      assert keys == %{}

      assert Enum.sort(Root.keyids(root)) ==
               Enum.sort([c.ra.keyid, c.rb.keyid, c.rc.keyid, c.i1.keyid, c.i1.keyid])

      assert Root.min_signing_keys_version(root) == 1
      assert Root.min_signing_keys_version(%{}) == 0
    end

    test "a tiered root whose min_signing_keys_version is not a non-negative integer is refused",
         c do
      {:ok, legacy, _} = Root.verify_self(v2(c))

      for good <- [0, 1, 7] do
        assert {:ok, %{"min_signing_keys_version" => ^good}, _} =
                 Root.verify_self(with_min(c, good, []))

        assert {:ok, _, _} = Root.follows(with_min(c, good, [c.ra, c.rb]), legacy)
      end

      for bad <- [nil, -1, "1", 1.0, [1], %{"n" => 1}] do
        assert Root.verify_self(with_min(c, bad, [])) == :error, "accepted #{inspect(bad)}"
        assert Root.follows(with_min(c, bad, [c.ra, c.rb]), legacy) == :error
      end
    end

    # A v3 root with `min_signing_keys_version` set to `value` (any JSON term),
    # prefixed by ra and rb, unprefixed by `legacy_signers`.
    defp with_min(c, value, legacy_signers) do
      payload =
        v3_spec(c)
        |> tiered_root_payload()
        |> JSON.decode!()
        |> Map.put("min_signing_keys_version", value)
        |> JSON.encode!()

      %{"signatures" => prefixed} = env = sign_kind(payload, [c.ra, c.rb], :root)
      %{"signatures" => legacy} = sign_kind(payload, legacy_signers, :none)
      JSON.encode!(%{env | "signatures" => prefixed ++ legacy})
    end

    test "intermediate keys of a well-formed root, and a key the root role also names dropped",
         c do
      root = JSON.decode!(tiered_root_payload(v3_spec(c)))
      assert {:ok, {keys, 1}} = Root.intermediate_keys(root)
      assert keys == %{c.i1.keyid => {:p256, c.i1.point}}

      shared = JSON.decode!(tiered_root_payload(v3_spec(c, %{intermediate: [c.ra]})))
      assert {:ok, {%{}, 1}} = Root.intermediate_keys(shared)
      assert Root.intermediate_keys(JSON.decode!(root_payload(legacy_spec(c)))) == :error
    end

    test "a root with both a batch and an intermediate role has no shape and verifies nothing",
         c do
      payload =
        v3_spec(c)
        |> tiered_root_payload()
        |> JSON.decode!()
        |> put_in(["roles", "batch"], %{"keyids" => [c.b1.keyid], "threshold" => 1})
        |> put_in(["keys", c.b1.keyid], Portal.PrecompiledTrust.entry(c.b1))
        |> JSON.encode!()

      root = JSON.decode!(payload)
      assert Root.shape(root) == :unknown
      env = both_flavours(payload, [c.ra, c.rb])
      assert Root.verify_self(env) == :error
      {:ok, legacy, _} = Root.verify_self(v2(c))
      assert Root.follows(env, legacy) == :error

      {:ok, v3, _} = Root.verify_self(tiered_root_envelope(v3_spec(c), [c.ra, c.rb]))
      next = put_in(root, ["version"], 4) |> JSON.encode!() |> both_flavours([c.ra, c.rb])
      assert Root.follows(next, v3) == :error

      assert Root.follows(tiered_root_envelope(v3_spec(c, %{version: 4}), [c.ra, c.rb]), root) ==
               :error
    end

    test "a legacy-shaped root counts unprefixed entries only", c do
      payload = root_payload(legacy_spec(c))
      assert Root.verify_self(sign_kind(payload, [c.ra], :root)) == :error
      assert {:ok, _, ^payload} = Root.verify_self(sign_kind(payload, [c.ra], :none))

      {:ok, v1, _} = Root.verify_self(sign_kind(payload, [c.ra], :none))
      v2 = root_payload(%{legacy_spec(c) | version: 2, root: [c.rb]})
      own = sign_kind(v2, [c.rb], :none)
      by_ra = sign_kind(v2, [c.ra], :root)
      prefixed_step = %{own | "signatures" => own["signatures"] ++ by_ra["signatures"]}
      assert Root.follows(prefixed_step, v1) == :error
      assert {:ok, _, _} = Root.follows(both_flavours(v2, [c.ra, c.rb]), v1)
    end

    test "a tiered root role takes keys of both types; the legacy flavour counts Ed25519 only",
         c do
      p = p256_key()
      spec = v3_spec(c, %{root: [c.ra, p]})
      root = JSON.decode!(tiered_root_payload(spec))

      assert {:ok, {keys, 2}} = Root.role_public_keys(root, "root")
      assert keys == %{c.ra.keyid => {:ed25519, c.ra.public}, p.keyid => {:p256, p.point}}
      assert {:ok, {legacy_keys, 2}} = Root.role_keys(root, "root")
      assert legacy_keys == %{c.ra.keyid => c.ra.public}

      assert {:ok, _, _} = Root.verify_self(tiered_root_envelope(spec, [c.ra, p]))

      {:ok, legacy, _} = Root.verify_self(v2(c))

      # The P-256 key's unprefixed entry never counts, so v3's own legacy threshold of 2 fails.
      assert Root.follows(tiered_root_envelope(spec, [c.ra, p], [c.ra, p]), legacy) == :error
    end

    test "every step needs a higher version", c do
      {:ok, legacy, _} = Root.verify_self(v2(c))
      same = tiered_root_envelope(v3_spec(c, %{version: 2}), [c.ra, c.rb], [c.ra, c.rb])
      assert Root.follows(same, legacy) == :error

      {:ok, v3, _} = Root.verify_self(tiered_root_envelope(v3_spec(c), [c.ra, c.rb]))
      assert Root.follows(tiered_root_envelope(v3_spec(c), [c.ra, c.rb]), v3) == :error
    end

    test "a step from a root of no shape is refused", c do
      {:ok, v3, _} = Root.verify_self(tiered_root_envelope(v3_spec(c), [c.ra, c.rb]))
      shapeless = Map.update!(v3, "roles", &Map.delete(&1, "intermediate"))
      next = tiered_root_envelope(v3_spec(c, %{version: 4}), [c.ra, c.rb], [c.ra, c.rb])
      assert Root.follows(next, shapeless) == :error
    end

    defp legacy_spec(c),
      do: %{
        version: 1,
        expires: DateTime.add(DateTime.utc_now(), 300, :day),
        root: [c.ra],
        batch: [c.b1]
      }

    defp both_flavours(payload, signers) do
      %{"signatures" => prefixed} = env = sign_kind(payload, signers, :root)
      %{"signatures" => legacy} = sign_kind(payload, signers, :none)
      JSON.encode!(%{env | "signatures" => prefixed ++ legacy})
    end
  end

  describe "the root functions are total" do
    test "hostile roots give :error, [] or 0, never a raise" do
      improper = ["a" | "b"]

      hostile = [
        nil,
        7,
        %{},
        %{"roles" => []},
        %{"roles" => %{"root" => 1, "intermediate" => "x"}},
        %{"roles" => %{"root" => %{"keyids" => improper, "threshold" => 1}}},
        %{"roles" => %{"intermediate" => %{"keyids" => improper, "threshold" => 1}}},
        %{
          "keys" => [],
          "roles" => %{
            "intermediate" => %{"keyids" => ["a"], "threshold" => 1},
            "offline" => %{"keyids" => improper, "threshold" => 1}
          }
        },
        %{"roles" => %{"root" => %{"keyids" => ["a"], "threshold" => 0}}},
        %{"roles" => %{"root" => %{"keyids" => ["a"], "threshold" => "1"}}},
        %{"min_signing_keys_version" => -1},
        %{"min_signing_keys_version" => "3"},
        %{"min_signing_keys_version" => 1.5}
      ]

      for root <- hostile do
        assert Root.shape(root) in [:legacy, :tiered, :unknown]

        for role <- ["root", "intermediate"] do
          assert Root.role_keys(root, role) in [:error, {:ok, {%{}, 1}}], inspect(root)
          assert Root.role_public_keys(root, role) in [:error, {:ok, {%{}, 1}}], inspect(root)
        end

        assert Root.intermediate_keys(root) in [:error, {:ok, {%{}, 1}}], inspect(root)
        assert is_list(Root.keyids(root))
        assert Root.min_signing_keys_version(root) == 0
        assert Root.follows(~s({"payload":"e30","signatures":[]}), root) == :error
      end
    end
  end

  describe "root limits" do
    setup do
      %{ra: key(), rb: key(), i1: p256_key(), b1: key()}
    end

    defp tiered_spec(c),
      do: %{
        version: 1,
        expires: DateTime.add(DateTime.utc_now(), 365, :day),
        root: [c.ra, c.rb],
        root_threshold: 2,
        intermediate: [c.i1]
      }

    defp legacy_limits_spec(c),
      do: %{
        version: 1,
        expires: DateTime.add(DateTime.utc_now(), 300, :day),
        root: [c.ra, c.rb],
        root_threshold: 2,
        batch: [c.b1]
      }

    # The payload with `extra` more key entries and a `note` of `pad` bytes, signed by the
    # rule of its shape.
    defp padded(c, shape, extra, pad) do
      payload =
        if(shape == :tiered,
          do: tiered_root_payload(tiered_spec(c)),
          else: root_payload(legacy_limits_spec(c))
        )
        |> JSON.decode!()
        |> Map.update!("keys", fn keys ->
          Map.merge(keys, Portal.PrecompiledTrust.entries(for _ <- 1..extra//1, do: key()))
        end)
        |> Map.put("note", String.duplicate("a", pad))
        |> JSON.encode!()

      kind = if shape == :tiered, do: :root, else: :none
      JSON.encode!(sign_kind(payload, [c.ra, c.rb], kind))
    end

    test "a root naming 32 keys verifies and one naming 33 does not, both shapes", c do
      # tiered: ra, rb, i1 listed; legacy: ra, rb, b1 listed.
      for shape <- [:tiered, :legacy] do
        assert {:ok, root, _} = Root.verify_self(padded(c, shape, 29, 0)), inspect(shape)
        assert map_size(root["keys"]) == 32
        assert Root.verify_self(padded(c, shape, 30, 0)) == :error, inspect(shape)
        assert Root.verify_self(JSON.decode!(padded(c, shape, 30, 0))) == :error
      end
    end

    test "a root envelope of 65,536 bytes verifies and a longer one does not, both shapes", c do
      for shape <- [:tiered, :legacy] do
        base = byte_size(padded(c, shape, 0, 0))
        start = div((65_536 - base) * 3, 4) - 8

        {under, over} =
          Enum.reduce_while(start..(start + 64), nil, fn pad, last ->
            env = padded(c, shape, 0, pad)
            if byte_size(env) > 65_536, do: {:halt, {last, env}}, else: {:cont, env}
          end)

        assert byte_size(under) <= 65_536 and byte_size(over) > 65_536
        assert {:ok, _, _} = Root.verify_self(under), inspect(shape)
        assert {:ok, _, _} = Root.verify_self(JSON.decode!(under)), inspect(shape)
        assert Root.verify_self(over) == :error, inspect(shape)
        assert Root.verify_self(JSON.decode!(over)) == :error, inspect(shape)
      end
    end

    test "an over-long next root does not follow", c do
      {:ok, current, _} = Root.verify_self(padded(c, :tiered, 0, 0))

      next =
        tiered_spec(c)
        |> Map.put(:version, 2)
        |> tiered_root_payload()
        |> JSON.decode!()
        |> Map.put("note", String.duplicate("a", 70_000))
        |> JSON.encode!()
        |> sign_kind([c.ra, c.rb], :root)

      assert Root.follows(next, current) == :error
    end
  end
end
