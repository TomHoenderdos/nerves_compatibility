defmodule Portal.Ops.PrecompiledKeylistTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Crc32c, Envelope, PublicKey, Root, SigningKeys}
  alias Portal.Test.FakeGcp

  @script Path.expand("../../../../ops/precompiled-keylist/keylist.exs", __DIR__)

  # Loaded while this file compiles, so the calls below name a defined module.
  System.put_env("KEYLIST_LIB", "1")
  Code.require_file(@script)
  System.delete_env("KEYLIST_LIB")

  @inter "projects/b/locations/l/keyRings/r/cryptoKeys/intermediate/cryptoKeyVersions/1"
  @inter_next "projects/b/locations/l/keyRings/r/cryptoKeys/intermediate/cryptoKeyVersions/2"
  @sign "projects/a/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/1"
  @sign_next "projects/a/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/2"
  @now ~U[2027-01-04 03:00:00Z]
  @root_hex String.duplicate("ab", 32)

  setup do
    fake = FakeGcp.start()
    inter = FakeGcp.add_kms_key(fake, @inter, :p256)
    sign = FakeGcp.add_kms_key(fake, @sign, :p256)
    next = FakeGcp.add_kms_key(fake, @inter_next, :p256)

    env = %{
      "KEYLIST_POLICY_BUCKET" => "pol",
      "KEYLIST_LISTS_BUCKET" => "lists",
      "KEYLIST_METADATA_URL" => fake.base_url,
      "KEYLIST_STORAGE_URL" => fake.base_url,
      "KEYLIST_KMS_URL" => fake.base_url
    }

    %{fake: fake, inter: inter, next: next, sign: sign, env: env}
  end

  defp policy(c, over \\ %{}) do
    %{
      "intermediate" => [@inter],
      "previous_intermediate" => [],
      "keys" => [%{"kms" => @sign, "status" => "active"}],
      "root_keyids" => [@root_hex, c.inter.keyid, c.next.keyid],
      "validity_days" => 30,
      "allow_first_list" => true
    }
    |> Map.merge(over)
    |> then(&FakeGcp.put_object(c.fake, "pol", "signing-keys.json", JSON.encode!(&1)))
  end

  defp latest(c) do
    {:ok, bytes} = FakeGcp.get_object(c.fake, "lists", "signing/latest.json")
    bytes
  end

  # Keylist.run/2 prints one line per listed key; keep it out of the test log.
  defp run(env, now) do
    parent = self()

    _ =
      capture_io(:stderr, fn ->
        capture_io(fn -> send(parent, {:result, Keylist.run(env, now)}) end)
      end)

    assert_received {:result, result}
    result
  end

  defp run_io(env, now) do
    parent = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(fn -> send(parent, {:result, Keylist.run(env, now)}) end)
        send(parent, {:out, out})
      end)

    assert_received {:result, result}
    assert_received {:out, out}
    {result, out, err}
  end

  defp active(name), do: %{"kms" => name, "status" => "active"}
  defp revoked(key), do: %{"keyid" => key.keyid, "status" => "revoked"}

  # A tiered root naming `inter` as its intermediate key, as the client and
  # the portal read it.
  defp recovery_root(inter, min) do
    %{
      version: 4,
      expires: DateTime.add(@now, 300, :day),
      root: [key(), key()],
      root_threshold: 2,
      intermediate: [inter],
      min: min
    }
    |> tiered_root_payload()
    |> JSON.decode!()
  end

  defp verify(body, key) do
    {:ok, pk} = PublicKey.from_entry(entry(key), key.keyid)
    Envelope.verify(body, Envelope.prefix(:signing_keys), %{key.keyid => pk}, 1)
  end

  # Runs the script as the job's image does: %{code, out}.
  defp script(env) do
    env = [{"KEYLIST_LIB", nil} | Enum.to_list(env)]
    {out, code} = System.cmd("elixir", [@script], env: env, stderr_to_stdout: true)
    %{code: code, out: out}
  end

  test "a first list: version 1, 30 days, the signing key active, signed by the intermediate key over the list prefix, written twice",
       c do
    policy(c)
    assert {:ok, 1} = run(c.env, @now)
    body = latest(c)
    assert {:ok, ^body} = FakeGcp.get_object(c.fake, "lists", "signing/1.json")
    assert {:ok, payload, [_]} = verify(body, c.inter)
    doc = JSON.decode!(payload)
    assert doc["version"] == 1
    assert doc["issued"] == "2027-01-04T03:00:00Z"
    assert doc["keys"][c.sign.keyid] == Map.put(entry(c.sign), "status", "active")
    assert DateTime.diff(elem(DateTime.from_iso8601(doc["expires"]), 1), @now, :day) == 30
    refute payload =~ "projects/"
    assert {:ok, %{version: 1}} = SigningKeys.parse(body)
  end

  test "keys are sorted by keyid in the payload", c do
    extra = for n <- 2..6, do: "#{@sign}#{n}"
    keys = Enum.map(extra, &FakeGcp.add_kms_key(c.fake, &1, :p256))

    policy(c, %{
      "keys" => [
        %{"kms" => @sign, "status" => "active"}
        | Enum.map(extra, &%{"kms" => &1, "status" => "active"})
      ]
    })

    assert {:ok, 1} = run(c.env, @now)
    {:ok, payload, _} = verify(latest(c), c.inter)
    ids = Regex.scan(~r/"([0-9a-f]{64})":/, payload, capture: :all_but_first) |> List.flatten()
    assert ids == Enum.sort([c.sign.keyid | Enum.map(keys, & &1.keyid)])
  end

  test "the weekly re-sign raises the version and never overwrites", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    assert {:ok, 2} = run(c.env, DateTime.add(@now, 7, :day))
    assert {:ok, two} = FakeGcp.get_object(c.fake, "lists", "signing/2.json")
    assert latest(c) == two
    FakeGcp.put_object(c.fake, "lists", "signing/3.json", "taken")
    assert {:error, msg} = run(c.env, DateTime.add(@now, 14, :day))
    assert msg =~ "exists"
    assert latest(c) == two
  end

  test "a create-only write of the bytes already there counts as written", c do
    {:ok, ep} = Keylist.endpoints(c.env)
    {:ok, token} = Keylist.token(ep)
    assert {:ok, _} = Keylist.write(ep, token, "lists", "signing/9.json", "same", :create_only)
    assert {:ok, _} = Keylist.write(ep, token, "lists", "signing/9.json", "same", :create_only)

    assert {:error, "signing/9.json exists"} =
             Keylist.write(ep, token, "lists", "signing/9.json", "other", :create_only)

    assert {:ok, "same"} = FakeGcp.get_object(c.fake, "lists", "signing/9.json")
  end

  test "no latest.json without allow_first_list: refused", c do
    policy(c, %{"allow_first_list" => false})
    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "no published list"
    assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/1.json")
  end

  test "the newest published list must verify under intermediate or previous_intermediate", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)

    FakeGcp.put_object(
      c.fake,
      "lists",
      "signing/latest.json",
      list_envelope(
        %{version: 1, issued: @now, expires: DateTime.add(@now, 30, :day), keys: []},
        [p256_key()]
      )
    )

    assert {:error, "the newest published list does not verify" <> _} = run(c.env, @now)
    assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/2.json")
  end

  test "a newest list signed without the list prefix does not verify", c do
    policy(c)

    payload =
      list_payload(%{version: 1, issued: @now, expires: DateTime.add(@now, 30, :day), keys: []})

    body = payload |> sign_kind([c.inter], :batch) |> JSON.encode!()
    FakeGcp.put_object(c.fake, "lists", "signing/latest.json", body)
    assert {:error, "the newest published list does not verify" <> _} = run(c.env, @now)
  end

  test "a malformed newest list is an alert", c do
    policy(c)

    for body <- ["{", ~s({"payload":"x","signatures":[]}), String.duplicate(" ", 65_537)] do
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", body)
      assert {:error, "the newest published list does not verify" <> _} = run(c.env, @now)
    end
  end

  test "policy refusals", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    _next = FakeGcp.add_kms_key(c.fake, @sign_next, :p256)

    for {over, why} <- [
          {%{"keys" => [revoked(c.sign)]}, "no active"},
          {%{"keys" => [%{"kms" => @sign_next, "status" => "active"}]}, "missing"},
          {%{
             "keys" => [%{"kms" => @sign, "status" => "active"}],
             "root_keyids" => [c.inter.keyid, c.sign.keyid]
           }, "root names"},
          {%{
             "keys" => [
               %{"kms" => @sign, "status" => "active"},
               %{"kms" => @inter, "status" => "active"}
             ]
           }, "intermediate"},
          {%{"validity_days" => 31}, "validity"},
          {%{"validity_days" => 0}, "validity"},
          {%{"validity_days" => 6}, "at least 7"},
          {%{
             "keys" => [
               %{"kms" => @sign, "status" => "active"},
               %{"kms" => @sign, "status" => "active"}
             ]
           }, "twice"},
          {%{"keys" => [%{"kms" => @sign, "status" => "retired"}]}, "status"},
          {%{"keys" => [%{"kms" => "projects/a/../x", "status" => "active"}]}, "key version"},
          {%{"intermediate" => []}, "intermediate"},
          {%{"root_keyids" => []}, "root_keyids"},
          {%{"allow_first_lists" => true}, "unknown field"},
          {%{"min_version" => -1}, "min_version"},
          {%{"min_version" => "5000"}, "min_version"},
          {%{"previous_intermediate_public" => ["not a pem"]}, "previous_intermediate_public"},
          {%{"previous_intermediate_public" => [%{"type" => "rsa", "public" => "AA"}]},
           "previous_intermediate_public"}
        ] do
      policy(c, over)
      assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
      assert msg =~ why, "#{why}: #{msg}"
    end

    assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/2.json")
  end

  test "a policy that is not a JSON object is refused", c do
    FakeGcp.put_object(c.fake, "pol", "signing-keys.json", "[1]")
    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "policy"
  end

  test "a previous intermediate key cannot be a signing key", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)

    policy(c, %{
      "intermediate" => [@inter_next],
      "previous_intermediate" => [@inter],
      "keys" => [
        %{"kms" => @sign, "status" => "active"},
        %{"kms" => @inter, "status" => "active"}
      ]
    })

    assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
    assert msg =~ "intermediate key"
  end

  test "a revoked key is never active again", c do
    FakeGcp.add_kms_key(c.fake, @sign_next, :p256)
    policy(c, %{"keys" => [active(@sign), active(@sign_next)]})
    {:ok, 1} = run(c.env, @now)
    policy(c, %{"keys" => [revoked(c.sign), active(@sign_next)]})
    {:ok, 2} = run(c.env, DateTime.add(@now, 1, :day))

    policy(c, %{
      "keys" => [
        %{"kms" => @sign, "status" => "active"},
        %{"kms" => @sign_next, "status" => "active"}
      ]
    })

    assert {:error, msg} = run(c.env, DateTime.add(@now, 2, :day))
    assert msg =~ "revoked"
    assert msg =~ c.sign.keyid
  end

  test "a key that is not EC_SIGN_P256_SHA256 at HSM is refused", c do
    FakeGcp.add_kms_key(c.fake, @sign_next, :p256, "SOFTWARE")

    policy(c, %{
      "keys" => [
        %{"kms" => @sign, "status" => "active"},
        %{"kms" => @sign_next, "status" => "active"}
      ]
    })

    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "HSM"
  end

  test "protection_level SOFTWARE (a staging chain) takes SOFTWARE keys and refuses HSM ones",
       c do
    fake = FakeGcp.start()
    inter = FakeGcp.add_kms_key(fake, @inter, :p256, "SOFTWARE")
    FakeGcp.add_kms_key(fake, @sign, :p256, "SOFTWARE")

    c = %{
      c
      | fake: fake,
        inter: inter,
        env:
          c.env
          |> Map.merge(
            Map.new(
              ~w(KEYLIST_METADATA_URL KEYLIST_STORAGE_URL KEYLIST_KMS_URL),
              &{&1, fake.base_url}
            )
          )
          |> Map.put("KEYLIST_ALLOW_SOFTWARE", "1")
    }

    policy(c, %{"protection_level" => "SOFTWARE"})
    assert {{:ok, 1}, _out, err} = run_io(c.env, @now)
    assert err =~ "warning: protection_level SOFTWARE"
    assert {:ok, _, [_]} = verify(latest(c), inter)

    FakeGcp.add_kms_key(fake, @sign_next, :p256)

    policy(c, %{
      "protection_level" => "SOFTWARE",
      "keys" => [
        %{"kms" => @sign, "status" => "active"},
        %{"kms" => @sign_next, "status" => "active"}
      ]
    })

    assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
    assert msg =~ "is not EC_SIGN_P256_SHA256 at SOFTWARE"

    policy(c, %{"protection_level" => "EXTERNAL"})
    assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
    assert msg =~ "protection_level"
  end

  test "the default HSM level refuses a SOFTWARE intermediate key", c do
    FakeGcp.add_kms_key(c.fake, @inter_next, :p256, "SOFTWARE")
    policy(c, %{"intermediate" => [@inter_next]})
    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "at HSM"
  end

  test "rotation: the new intermediate key signs, the previous one is accepted for the newest list",
       c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    next = c.next
    policy(c, %{"intermediate" => [@inter_next], "previous_intermediate" => [@inter]})
    assert {:ok, 2} = run(c.env, DateTime.add(@now, 1, :day))
    assert {:ok, _, [_]} = verify(latest(c), next)
    assert {:error, _} = verify(latest(c), c.inter)
  end

  test "rotation: both intermediate keys sign a dual-signed list", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    next = c.next
    policy(c, %{"intermediate" => [@inter, @inter_next]})
    assert {:ok, 2} = run(c.env, DateTime.add(@now, 1, :day))
    assert {:ok, _, [_]} = verify(latest(c), next)
    assert {:ok, _, [_]} = verify(latest(c), c.inter)
  end

  test "without previous_intermediate the old key's list does not verify", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    policy(c, %{"intermediate" => [@inter_next]})

    assert {:error, "the newest published list does not verify" <> _} =
             run(c.env, DateTime.add(@now, 1, :day))
  end

  test "KMS reply checks: a wrong CRC stops the job, nothing written", c do
    policy(c)
    FakeGcp.fail(c.fake, ":asymmetricSign", [:wrong_crc])
    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "CRC32C"
    assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/latest.json")
    assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/1.json")
  end

  test "KMS reply checks: another key version's name, an unverified digest", c do
    policy(c)

    for fault <- [:wrong_name, :unverified_digest] do
      FakeGcp.fail(c.fake, ":asymmetricSign", [fault])
      assert {:error, _} = run(c.env, @now)
      assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/1.json")
    end

    FakeGcp.fail(c.fake, "/publicKey", [:wrong_name])
    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "another key version"
  end

  test "KMS reply checks: a signature by another key, CRCs right, stops the job", c do
    policy(c)
    FakeGcp.fail(c.fake, ":asymmetricSign", [:other_key])
    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "does not verify under its public key"
    assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/1.json")
  end

  test "a 503 is retried", c do
    policy(c)
    FakeGcp.fail(c.fake, "signing-keys.json", [{:status, 503}])
    assert {:ok, 1} = run(c.env, @now)
  end

  test "the digest sent is SHA-256 of the list prefix and the payload, with its CRC32C", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    [%{"digest" => %{"sha256" => d64}, "digestCrc32c" => crc}] = FakeGcp.sign_calls(c.fake)
    {:ok, payload, _} = verify(latest(c), c.inter)
    digest = :crypto.hash(:sha256, Envelope.prefix(:signing_keys) <> payload)
    assert Base.decode64!(d64) == digest
    assert crc == Integer.to_string(Crc32c.checksum(digest))
  end

  test "errors never carry the access token", c do
    policy(c)
    FakeGcp.fail(c.fake, "signing-keys.json", [{:status, 403}])
    assert {:error, msg} = run(c.env, @now)
    refute msg =~ "meta-"
    assert msg =~ "403"
    assert Enum.all?(FakeGcp.issued_tokens(c.fake), &(not String.contains?(msg, &1)))
  end

  test "a storage error reading latest.json is not a first list", c do
    policy(c)
    FakeGcp.fail(c.fake, "latest.json", [{:status, 403}])
    assert {:error, msg} = run(c.env, @now)
    refute msg =~ "no published list"
    assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/1.json")
  end

  test "the payload stays under 65,536 bytes; 33 keys are refused", c do
    keys = for n <- 1..33, do: %{"kms" => "#{@sign}#{n}", "status" => "active"}
    for %{"kms" => n} <- keys, do: FakeGcp.add_kms_key(c.fake, n, :p256)
    policy(c, %{"keys" => keys})
    assert {:error, msg} = run(c.env, @now)
    assert msg =~ "32"
  end

  test "build/4 is pure and refuses an empty or a too-long validity" do
    key = p256_key()
    keys = [%{name: @sign, keyid: key.keyid, entry: entry(key), status: "active"}]
    base = %{"root_keyids" => [@root_hex], "validity_days" => 30, "allow_first_list" => true}
    assert {:ok, payload, 1} = Keylist.build(base, nil, keys, @now)
    assert {:ok, ^payload, 1} = Keylist.build(base, nil, keys, @now)
    latest = %{"version" => 41, "keys" => %{key.keyid => %{"status" => "active"}}}
    assert {:ok, _, 42} = Keylist.build(base, latest, keys, @now)

    assert {:error, "validity_days must be 7..30"} =
             Keylist.build(%{base | "validity_days" => 45}, nil, keys, @now)

    # The portal signs no batch in a list's last 24 h.
    assert {:error, "usage: validity_days must be at least 7" <> _} =
             short = Keylist.build(%{base | "validity_days" => 6}, nil, keys, @now)

    assert Keylist.exit_code(short) == 64
    assert {:ok, _, 1} = Keylist.build(%{base | "validity_days" => 7}, nil, keys, @now)

    assert {:error, "no published list" <> _} =
             Keylist.build(%{base | "allow_first_list" => false}, nil, keys, @now)
  end

  test "its CRC32C agrees with the portal's" do
    for _ <- 1..100 do
      bytes = :crypto.strong_rand_bytes(:rand.uniform(300) - 1)
      assert Keylist.crc32c(bytes) == Crc32c.checksum(bytes)
    end
  end

  test "test URL overrides are refused unless they are loopback http" do
    buckets = %{"KEYLIST_POLICY_BUCKET" => "pol", "KEYLIST_LISTS_BUCKET" => "lists"}

    for url <- [
          "http://evil.example",
          "https://127.0.0.1:443",
          "http://127.0.0.1.evil.example:80",
          "http://127.0.0.1:80@evil.example",
          "http://127.0.0.1:80/x"
        ] do
      assert {:error, msg} = Keylist.endpoints(Map.put(buckets, "KEYLIST_KMS_URL", url))
      assert msg =~ url
    end

    assert {:ok, ep} =
             Keylist.endpoints(Map.put(buckets, "KEYLIST_KMS_URL", "http://127.0.0.1:8080"))

    assert ep.kms == "http://127.0.0.1:8080"
    assert {:ok, ep} = Keylist.endpoints(buckets)
    assert ep.kms == "https://cloudkms.googleapis.com"
    assert ep.storage == "https://storage.googleapis.com"
    assert ep.metadata == "http://metadata.google.internal"
    assert ep.policy_object == "signing-keys.json"
  end

  test "the buckets are required and must be bucket names" do
    assert {:error, msg} = Keylist.endpoints(%{"KEYLIST_LISTS_BUCKET" => "lists"})
    assert msg =~ "KEYLIST_POLICY_BUCKET"
    assert {:error, msg} = Keylist.endpoints(%{"KEYLIST_POLICY_BUCKET" => "pol"})
    assert msg =~ "KEYLIST_LISTS_BUCKET"

    assert {:error, msg} =
             Keylist.endpoints(%{
               "KEYLIST_POLICY_BUCKET" => "pol/../x",
               "KEYLIST_LISTS_BUCKET" => "lists"
             })

    assert msg =~ "KEYLIST_POLICY_BUCKET"
  end

  describe "revoked keys are named by keyid and never read from KMS" do
    test "a revoked key whose KMS version no longer answers still re-signs", c do
      s2 = FakeGcp.add_kms_key(c.fake, @sign_next, :p256)
      policy(c, %{"keys" => [active(@sign), active(@sign_next)]})
      {:ok, 1} = run(c.env, @now)
      # Disabled, then destroyed: KMS refuses its public key from now on.
      FakeGcp.fail(c.fake, @sign <> "/publicKey", List.duplicate({:status, 400}, 5))
      policy(c, %{"keys" => [revoked(c.sign), active(@sign_next)]})
      assert {:ok, 2} = run(c.env, DateTime.add(@now, 7, :day))
      assert {:ok, 3} = run(c.env, DateTime.add(@now, 14, :day))
      {:ok, payload, _} = verify(latest(c), c.inter)
      doc = JSON.decode!(payload)
      assert doc["keys"][c.sign.keyid] == Map.put(entry(c.sign), "status", "revoked")
      assert doc["keys"][s2.keyid]["status"] == "active"
    end

    test "a revoked entry needs the keyid of a key the newest list has", c do
      policy(c, %{"keys" => [active(@sign), revoked(p256_key())]})
      assert {:error, msg} = run(c.env, @now)
      assert msg =~ "not in the newest list"

      policy(c)
      {:ok, 1} = run(c.env, @now)
      FakeGcp.add_kms_key(c.fake, @sign_next, :p256)

      for {keys, why} <- [
            {[active(@sign_next), revoked(p256_key())], "not in the newest list"},
            {[active(@sign_next), %{"kms" => @sign, "status" => "revoked"}], "by keyid"},
            {[active(@sign_next), %{"keyid" => c.sign.keyid, "status" => "active"}], "by kms"},
            {[active(@sign_next), %{"keyid" => "AB", "status" => "revoked"}], "keyid"}
          ] do
        policy(c, %{"keys" => keys})
        assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
        assert msg =~ why, "#{why}: #{msg}"
      end
    end
  end

  describe "recovery" do
    test "a recovery run never promotes: a numbered list ahead of latest.json is an alert until moved aside",
         c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      one = latest(c)
      {:ok, 2} = run(c.env, DateTime.add(@now, 7, :day))
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", one)
      policy(c, %{"min_version" => 5000})
      assert {:error, msg} = run(c.env, DateTime.add(@now, 8, :day))
      assert msg =~ "signing/2.json exists and cannot be promoted"
      assert msg =~ "recovery"
      assert Keylist.exit_code({:error, msg}) == 2
      assert latest(c) == one
      FakeGcp.delete_object(c.fake, "lists", "signing/2.json")
      assert {:ok, 5000} = run(c.env, DateTime.add(@now, 8, :day))
    end

    test "after an attacker's newest list: restore the honest list, then the job writes the floor from the honest keys",
         c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      honest = latest(c)
      junk = for _ <- 1..31, do: {p256_key(), "active"}

      evil =
        list_envelope(
          %{
            version: 999_000,
            issued: DateTime.add(@now, 1, :day),
            expires: DateTime.add(@now, 31, :day),
            keys: [{c.sign, "active"} | junk]
          },
          [c.inter]
        )

      FakeGcp.put_object(c.fake, "lists", "signing/999000.json", evil)
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", evil)
      FakeGcp.fail(c.fake, @inter <> "/publicKey", List.duplicate({:status, 400}, 5))
      floor = 999_000 + 1_000
      pem = :public_key.pem_encode([{:SubjectPublicKeyInfo, c.inter.public, :not_encrypted}])

      policy(c, %{
        "intermediate" => [@inter_next],
        "previous_intermediate_public" => [pem],
        "min_version" => floor,
        "root_keyids" => [@root_hex, c.next.keyid]
      })

      # The attacker's list cannot be carried forward: its keys are not the policy's.
      assert {:error, msg} = run(c.env, DateTime.add(@now, 2, :day))
      assert msg =~ "missing"

      # The owner restores latest.json from object versioning to the last honest list.
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", honest)
      assert {:ok, ^floor} = run(c.env, DateTime.add(@now, 2, :day))

      root = recovery_root(c.next, floor)
      assert {:ok, list} = SigningKeys.verify(latest(c), root)
      assert list.version >= Root.min_signing_keys_version(root)
      assert Map.keys(list.keys) == [c.sign.keyid]
      assert Map.keys(SigningKeys.usable_keys(list, root)) == [c.sign.keyid]
    end

    test "min_version is at most 2^53 - 1 and at most 10^7 above the newest list (usage)", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)

      for {min, why} <- [
            {9_007_199_254_740_992, "9007199254740991"},
            {9_223_372_036_854_775_807, "9007199254740991"},
            {10_000_002, "10000002"}
          ] do
        policy(c, %{"min_version" => min})
        assert {:error, "usage: " <> msg} = error = run(c.env, DateTime.add(@now, 1, :day))
        assert msg =~ why, "#{why}: #{msg}"
        assert Keylist.exit_code(error) == 64
      end

      assert {:error, "usage: " <> msg} = run(c.env, DateTime.add(@now, 1, :day))
      assert msg =~ "the newest list's version 1"
      policy(c, %{"min_version" => 10_000_001})
      assert {:ok, 10_000_001} = run(c.env, DateTime.add(@now, 1, :day))
    end

    test "min_version raises the next version; a lower one changes nothing", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      policy(c, %{"min_version" => 5000})
      assert {:ok, 5000} = run(c.env, DateTime.add(@now, 1, :day))
      assert {:ok, 5001} = run(c.env, DateTime.add(@now, 2, :day))
      policy(c, %{"min_version" => 3})
      assert {:ok, 5002} = run(c.env, DateTime.add(@now, 3, :day))
    end

    test "after a compromised intermediate key: its pinned public key checks the newest list, and clients accept the next",
         c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      # Disabled at once: KMS no longer gives the compromised key's public key.
      FakeGcp.fail(c.fake, @inter <> "/publicKey", List.duplicate({:status, 400}, 5))
      floor = 1_000_000 + 1_000
      pem = :public_key.pem_encode([{:SubjectPublicKeyInfo, c.inter.public, :not_encrypted}])
      recovery = %{"intermediate" => [@inter_next], "root_keyids" => [@root_hex, c.next.keyid]}

      policy(c, Map.put(recovery, "min_version", floor))

      assert {:error, "the newest published list does not verify" <> _} =
               run(c.env, DateTime.add(@now, 1, :day))

      policy(
        c,
        Map.merge(recovery, %{"min_version" => floor, "previous_intermediate_public" => [pem]})
      )

      assert {{:ok, ^floor}, _out, err} = run_io(c.env, DateTime.add(@now, 1, :day))
      assert err =~ "previous_intermediate_public #{c.inter.keyid}"
      assert {:error, _} = verify(latest(c), c.inter)

      root = recovery_root(c.next, floor)
      assert {:ok, list} = SigningKeys.verify(latest(c), root)
      assert list.version >= Root.min_signing_keys_version(root)
      assert Map.keys(SigningKeys.usable_keys(list, root)) == [c.sign.keyid]
    end

    test "after a break-glass list signed by the offline intermediate key: the job takes over",
         c do
      off = key()
      local = p256_key()

      bg =
        list_envelope(
          %{
            version: 5000,
            issued: @now,
            expires: DateTime.add(@now, 30, :day),
            keys: [{local, "active"}, {c.sign, "revoked"}]
          },
          [off]
        )

      FakeGcp.put_object(c.fake, "lists", "signing/5000.json", bg)
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", bg)
      s_new = FakeGcp.add_kms_key(c.fake, @sign_next, :p256)

      policy(c, %{
        "intermediate" => [@inter_next],
        "previous_intermediate_public" => [entry(off)],
        "keys" => [active(@sign_next), revoked(local), revoked(c.sign)],
        "root_keyids" => [@root_hex, c.next.keyid, off.keyid],
        "allow_first_list" => false
      })

      assert {{:ok, 5001}, _out, err} = run_io(c.env, DateTime.add(@now, 2, :day))
      assert err =~ "previous_intermediate_public #{off.keyid}"
      assert length(FakeGcp.sign_calls(c.fake)) == 1

      root = recovery_root(c.next, 0)
      assert {:ok, list} = SigningKeys.verify(latest(c), root)
      assert Map.keys(SigningKeys.usable_keys(list, root)) == [s_new.keyid]
      assert list.keys[local.keyid].status == "revoked"
      assert list.keys[c.sign.keyid].status == "revoked"
    end

    test "a pinned public key never signs and never becomes a signing key", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      pinned = p256_key()

      policy(c, %{
        "previous_intermediate_public" => [
          :public_key.pem_encode([{:SubjectPublicKeyInfo, pinned.public, :not_encrypted}])
        ]
      })

      assert {:ok, 2} = run(c.env, DateTime.add(@now, 1, :day))
      assert {:error, _} = verify(latest(c), pinned)
      assert length(FakeGcp.sign_calls(c.fake)) == 2
    end
  end

  describe "writes" do
    test "latest.json is uploaded with Cache-Control no-store; numbered lists keep the default",
         c do
      policy(c)
      {:ok, 1} = run(c.env, @now)

      assert %{"cacheControl" => "no-store", "name" => "signing/latest.json"} =
               FakeGcp.object_metadata(c.fake, "lists", "signing/latest.json")

      meta = FakeGcp.object_metadata(c.fake, "lists", "signing/1.json")
      assert meta["name"] == "signing/1.json"
      refute Map.has_key?(meta, "cacheControl")
    end

    test "latest.json changed while the job ran: refused, the other writer's bytes stay", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      FakeGcp.fail(c.fake, ":asymmetricSign", [:drip])
      task = Task.async(fn -> run(c.env, DateTime.add(@now, 7, :day)) end)
      Process.sleep(500)
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", "another writer")
      assert {:error, msg} = Task.await(task, 15_000)
      assert msg =~ "changed"
      assert latest(c) == "another writer"
    end

    test "a write against a stale generation is refused", c do
      {:ok, ep} = Keylist.endpoints(c.env)
      {:ok, token} = Keylist.token(ep)
      FakeGcp.put_object(c.fake, "lists", "x.json", "old")

      assert {:error, msg} =
               Keylist.write(ep, token, "lists", "x.json", "new", {:generation, "999999"})

      assert msg =~ "changed"
      assert {:ok, "old"} = FakeGcp.get_object(c.fake, "lists", "x.json")
    end

    test "a numbered list one ahead of latest.json is checked, promoted, then the next is built",
         c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      one = latest(c)
      {:ok, 2} = run(c.env, DateTime.add(@now, 7, :day))
      two = latest(c)
      # The run that wrote signing/2.json stopped before latest.json.
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", one)

      assert {{:ok, 3}, out, _err} = run_io(c.env, DateTime.add(@now, 14, :day))
      assert out =~ "promoted signing/2.json"
      assert {:ok, ^two} = FakeGcp.get_object(c.fake, "lists", "signing/2.json")
      {:ok, payload, _} = verify(latest(c), c.inter)
      assert JSON.decode!(payload)["version"] == 3
    end

    test "a numbered list ahead of latest.json that fails a check is not promoted", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      one = latest(c)

      at = fn v, keys ->
        %{version: v, issued: @now, expires: DateTime.add(@now, 30, :day), keys: keys}
      end

      # A key the policy pins: it may verify latest.json, never a promoted list.
      pinned = p256_key()
      pem = :public_key.pem_encode([{:SubjectPublicKeyInfo, pinned.public, :not_encrypted}])
      policy(c, %{"previous_intermediate_public" => [pem]})
      honest = [{c.sign, "active"}]
      attacker = [{c.sign, "active"}, {p256_key(), "active"}]

      # Every case here is not a list this job's stopped run could have left.

      for {body, why} <- [
            {"taken", "signing/2.json exists and cannot be promoted: it does not verify"},
            {list_envelope(at.(7, honest), [c.inter]), "version"},
            {list_envelope(at.(2, honest), [p256_key()]), "does not verify"},
            {list_envelope(%{at.(2, honest) | expires: DateTime.add(@now, 40, :day)}, [c.inter]),
             "35 days"},
            # Signed by the pinned key, with an attacker's key active.
            {list_envelope(at.(2, attacker), [pinned]), "exactly the intermediate keys"},
            {list_envelope(at.(2, honest), [pinned]), "exactly the intermediate keys"},
            {list_envelope(at.(2, honest), [c.inter, p256_key()]),
             "exactly the intermediate keys"},
            {list_envelope(
               %{
                 at.(2, honest)
                 | issued: DateTime.add(@now, -400, :day),
                   expires: DateTime.add(@now, -370, :day)
               },
               [c.inter]
             ), "issued"},
            {list_envelope(
               %{at.(2, honest) | issued: DateTime.add(@now, -1, :day)},
               [c.inter]
             ), "issued"}
          ] do
        FakeGcp.put_object(c.fake, "lists", "signing/2.json", body)
        FakeGcp.put_object(c.fake, "lists", "signing/latest.json", one)
        assert {:error, msg} = run(c.env, DateTime.add(@now, 7, :day))
        assert msg =~ why, "#{why}: #{msg}"
        assert msg =~ "signing/2.json"
        assert Keylist.exit_code({:error, msg}) == 2, msg
        assert latest(c) == one
        assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/3.json")
      end
    end

    test "the policy's own checks run before anything is promoted", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      one = latest(c)
      # A bad policy (a key the root names) and a planted list that matches it.
      bad = FakeGcp.add_kms_key(c.fake, @sign_next, :p256)

      planted =
        list_envelope(
          %{
            version: 2,
            issued: @now,
            expires: DateTime.add(@now, 30, :day),
            keys: [{c.sign, "active"}, {bad, "active"}]
          },
          [c.inter]
        )

      FakeGcp.put_object(c.fake, "lists", "signing/2.json", planted)

      policy(c, %{
        "keys" => [active(@sign), active(@sign_next)],
        "root_keyids" => [@root_hex, c.inter.keyid, bad.keyid]
      })

      assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
      assert msg =~ "the root names #{bad.keyid}"
      assert latest(c) == one
    end

    test "two numbered lists ahead of latest.json: one promotion at most, then refused", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      one = latest(c)
      {:ok, 2} = run(c.env, DateTime.add(@now, 7, :day))
      two = latest(c)
      {:ok, 3} = run(c.env, DateTime.add(@now, 14, :day))
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", one)
      assert {:error, msg} = run(c.env, DateTime.add(@now, 21, :day))
      assert msg =~ "signing/3.json exists"
      assert latest(c) == two
    end
  end

  describe "a stopped run's list" do
    # A run that wrote signing/<v>.json and stopped before latest.json.
    defp stop_after_numbered(c) do
      FakeGcp.fail(c.fake, "/upload/storage/v1/b/lists/o", [nil, {:status, 403}])
    end

    test "an interrupted recovery run: the next run promotes signing/<min_version>.json", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      policy(c, %{"min_version" => 5000})
      stop_after_numbered(c)

      assert {:error, "writing signing/latest.json: HTTP 403"} =
               run(c.env, DateTime.add(@now, 1, :day))

      {:ok, stopped} = FakeGcp.get_object(c.fake, "lists", "signing/5000.json")

      assert {{:ok, 5001}, out, _} = run_io(c.env, DateTime.add(@now, 2, :day))
      assert out =~ "promoted signing/5000.json"
      assert {:ok, ^stopped} = FakeGcp.get_object(c.fake, "lists", "signing/5000.json")
      {:ok, payload, _} = verify(latest(c), c.inter)
      assert JSON.decode!(payload)["version"] == 5001
    end

    test "a recovery run's target signed by a pinned key is an alert", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      pinned = p256_key()
      pem = :public_key.pem_encode([{:SubjectPublicKeyInfo, pinned.public, :not_encrypted}])

      planted =
        list_envelope(
          %{
            version: 5000,
            issued: @now,
            expires: DateTime.add(@now, 30, :day),
            keys: [{c.sign, "active"}]
          },
          [pinned]
        )

      FakeGcp.put_object(c.fake, "lists", "signing/5000.json", planted)
      policy(c, %{"min_version" => 5000, "previous_intermediate_public" => [pem]})
      assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
      assert msg =~ "signing/5000.json exists and cannot be promoted: it is not signed by exactly"
      assert Keylist.exit_code({:error, msg}) == 2
    end

    test "after an emergency revocation the stopped list is skipped, not promoted", c do
      s2 = FakeGcp.add_kms_key(c.fake, @sign_next, :p256)
      policy(c)
      {:ok, 1} = run(c.env, @now)
      one = latest(c)
      policy(c, %{"keys" => [active(@sign), active(@sign_next)]})
      stop_after_numbered(c)
      {:error, _} = run(c.env, DateTime.add(@now, 7, :day))
      {:ok, two} = FakeGcp.get_object(c.fake, "lists", "signing/2.json")
      assert latest(c) == one

      # The new key is revoked before the stopped list ever reached a client;
      # its entry comes from the skipped list, the only one that has it.
      policy(c, %{"keys" => [active(@sign), revoked(s2)]})
      assert {{:ok, 3}, _out, err} = run_io(c.env, DateTime.add(@now, 8, :day))

      assert err =~
               "warning: skipped signing/2.json (stale: its keys are not the ones this policy lists)"

      assert {:ok, ^two} = FakeGcp.get_object(c.fake, "lists", "signing/2.json")
      {:ok, payload, _} = verify(latest(c), c.inter)
      doc = JSON.decode!(payload)
      assert doc["version"] == 3
      assert doc["keys"][s2.keyid]["status"] == "revoked"
      assert doc["keys"][c.sign.keyid]["status"] == "active"
    end

    test "an expired stopped list is skipped", c do
      policy(c)
      {:ok, 1} = run(c.env, @now)
      stop_after_numbered(c)
      {:error, _} = run(c.env, DateTime.add(@now, 7, :day))
      assert {{:ok, 3}, _out, err} = run_io(c.env, DateTime.add(@now, 40, :day))
      assert err =~ "warning: skipped signing/2.json (stale: it has expired)"
    end

    test "a recovery run skips its stale target and writes the version above it", c do
      s2 = FakeGcp.add_kms_key(c.fake, @sign_next, :p256)
      policy(c)
      {:ok, 1} = run(c.env, @now)
      policy(c, %{"min_version" => 5000, "keys" => [active(@sign), active(@sign_next)]})
      stop_after_numbered(c)
      {:error, _} = run(c.env, DateTime.add(@now, 1, :day))
      policy(c, %{"min_version" => 5000, "keys" => [active(@sign), revoked(s2)]})
      assert {{:ok, 5001}, _out, err} = run_io(c.env, DateTime.add(@now, 2, :day))
      assert err =~ "skipped signing/5000.json"
    end

    test "the skipped list binds the next one: no key it revoked comes back, none it has is dropped",
         c do
      s2 = FakeGcp.add_kms_key(c.fake, @sign_next, :p256)
      policy(c, %{"keys" => [active(@sign), active(@sign_next)]})
      {:ok, 1} = run(c.env, @now)
      one = latest(c)

      # The stopped run revoked s2.
      policy(c, %{"keys" => [active(@sign), revoked(s2)]})
      stop_after_numbered(c)
      {:error, _} = run(c.env, DateTime.add(@now, 7, :day))

      policy(c, %{"keys" => [active(@sign), active(@sign_next)]})
      assert {:error, msg} = run(c.env, DateTime.add(@now, 8, :day))
      assert msg =~ "signing/2.json marks revoked is active again: #{s2.keyid}"
      assert Keylist.exit_code({:error, msg}) == 1
      assert latest(c) == one

      # A stopped list naming a key the policy no longer lists.
      third = FakeGcp.add_kms_key(c.fake, "#{@sign}3", :p256)
      FakeGcp.delete_object(c.fake, "lists", "signing/2.json")
      policy(c, %{"keys" => [active(@sign), active(@sign_next), active("#{@sign}3")]})
      stop_after_numbered(c)
      {:error, _} = run(c.env, DateTime.add(@now, 9, :day))
      policy(c, %{"keys" => [active(@sign), active(@sign_next)]})
      assert {:error, msg} = run(c.env, DateTime.add(@now, 10, :day))
      assert msg =~ "a key signing/2.json has is missing from the policy: #{third.keyid}"
      assert latest(c) == one
    end

    test "a stale-looking list not signed by exactly the intermediate keys is still an alert",
         c do
      policy(c)
      {:ok, 1} = run(c.env, @now)

      planted =
        list_envelope(
          %{version: 2, issued: @now, expires: DateTime.add(@now, 30, :day), keys: []},
          [c.inter, p256_key()]
        )

      FakeGcp.put_object(c.fake, "lists", "signing/2.json", planted)
      assert {:error, msg} = run(c.env, DateTime.add(@now, 40, :day))
      assert Keylist.exit_code({:error, msg}) == 2
    end
  end

  describe "policy guards" do
    test "each intermediate key must be in root_keyids; root_keyids are 64 lowercase hex", c do
      for {roots, why} <- [
            {[@root_hex], "#{c.inter.keyid} is not in root_keyids"},
            {[String.upcase(c.inter.keyid)], "64 lowercase hex"},
            {["aa", c.inter.keyid], "64 lowercase hex"}
          ] do
        policy(c, %{"root_keyids" => roots})
        assert {:error, msg} = run(c.env, @now)
        assert msg =~ why, "#{why}: #{msg}"
      end

      assert {:error, :not_found} = FakeGcp.get_object(c.fake, "lists", "signing/1.json")
    end

    test "protection_level SOFTWARE needs KEYLIST_ALLOW_SOFTWARE=1 in the job's env", c do
      policy(c, %{"protection_level" => "SOFTWARE"})
      assert {:error, "usage: " <> msg} = run(c.env, @now)
      assert msg =~ "KEYLIST_ALLOW_SOFTWARE=1"

      assert {:error, msg} = Keylist.endpoints(Map.put(c.env, "KEYLIST_ALLOW_SOFTWARE", "yes"))
      assert msg =~ "KEYLIST_ALLOW_SOFTWARE"
      # The env alone changes nothing for an HSM policy.
      policy(c)
      assert {{:ok, 1}, _, err} = run_io(Map.put(c.env, "KEYLIST_ALLOW_SOFTWARE", "1"), @now)
      refute err =~ "SOFTWARE"
    end
  end

  describe "the script's exit codes" do
    @describetag timeout: 120_000

    test "64 without its env", c do
      env = Map.new(c.env, fn {k, _} -> {k, nil} end)
      assert %{code: 64, out: out} = script(env)
      assert out =~ "KEYLIST_POLICY_BUCKET"
    end

    test "0 with a list written, 1 refused, 2 when the newest list does not verify", c do
      policy(c)
      assert %{code: 0, out: out} = script(c.env)
      assert out =~ "signing key list version 1 written"
      assert out =~ "listed #{c.sign.keyid} active"
      refute out =~ "meta-"

      policy(c, %{"validity_days" => 31})
      assert %{code: 1, out: out} = script(c.env)
      assert out =~ "refused: validity_days must be 7..30\n"

      policy(c, %{"validity_days" => 1})
      assert %{code: 64, out: out} = script(c.env)
      assert out =~ "usage: validity_days must be at least 7"

      policy(c, %{"protection_level" => "SOFTWARE"})
      assert %{code: 64, out: out} = script(c.env)
      assert out =~ "usage: protection_level SOFTWARE needs KEYLIST_ALLOW_SOFTWARE=1"

      policy(c)
      FakeGcp.put_object(c.fake, "lists", "signing/2.json", "planted")
      assert %{code: 2, out: out} = script(c.env)
      assert out =~ "signing/2.json exists and cannot be promoted: it does not verify"
      FakeGcp.delete_object(c.fake, "lists", "signing/2.json")

      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", "{")
      assert %{code: 2, out: out} = script(c.env)
      assert out =~ "\nthe newest published list does not verify: malformed envelope\n"
    end
  end
end
