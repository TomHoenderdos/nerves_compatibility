defmodule Portal.Ops.PrecompiledKeylistTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Crc32c, Envelope, PublicKey, SigningKeys}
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

  setup do
    fake = FakeGcp.start()
    inter = FakeGcp.add_kms_key(fake, @inter, :p256)
    sign = FakeGcp.add_kms_key(fake, @sign, :p256)

    env = %{
      "KEYLIST_POLICY_BUCKET" => "pol",
      "KEYLIST_LISTS_BUCKET" => "lists",
      "KEYLIST_METADATA_URL" => fake.base_url,
      "KEYLIST_STORAGE_URL" => fake.base_url,
      "KEYLIST_KMS_URL" => fake.base_url
    }

    %{fake: fake, inter: inter, sign: sign, env: env}
  end

  defp policy(c, over \\ %{}) do
    %{
      "intermediate" => [@inter],
      "previous_intermediate" => [],
      "keys" => [%{"kms" => @sign, "status" => "active"}],
      "root_keyids" => ["aa", "bb"],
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
    assert :ok = Keylist.write(ep, token, "lists", "signing/9.json", "same", :create_only)
    assert :ok = Keylist.write(ep, token, "lists", "signing/9.json", "same", :create_only)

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
          {%{"keys" => [%{"kms" => @sign, "status" => "revoked"}]}, "no active"},
          {%{"keys" => [%{"kms" => @sign_next, "status" => "active"}]}, "missing"},
          {%{
             "keys" => [%{"kms" => @sign, "status" => "active"}],
             "root_keyids" => [c.sign.keyid]
           }, "root names"},
          {%{
             "keys" => [
               %{"kms" => @sign, "status" => "active"},
               %{"kms" => @inter, "status" => "active"}
             ]
           }, "intermediate"},
          {%{"validity_days" => 31}, "validity"},
          {%{"validity_days" => 0}, "validity"},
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
          {%{"allow_first_lists" => true}, "unknown field"}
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
    FakeGcp.add_kms_key(c.fake, @inter_next, :p256)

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
    policy(c, %{
      "keys" => [
        %{"kms" => @sign, "status" => "revoked"},
        %{"kms" => @sign_next, "status" => "active"}
      ]
    })

    FakeGcp.add_kms_key(c.fake, @sign_next, :p256)
    {:ok, 1} = run(c.env, @now)

    policy(c, %{
      "keys" => [
        %{"kms" => @sign, "status" => "active"},
        %{"kms" => @sign_next, "status" => "active"}
      ]
    })

    assert {:error, msg} = run(c.env, DateTime.add(@now, 1, :day))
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
        env:
          Map.merge(
            c.env,
            Map.new(
              ~w(KEYLIST_METADATA_URL KEYLIST_STORAGE_URL KEYLIST_KMS_URL),
              &{&1, fake.base_url}
            )
          )
    }

    policy(c, %{"protection_level" => "SOFTWARE"})
    assert {:ok, 1} = run(c.env, @now)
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
    next = FakeGcp.add_kms_key(c.fake, @inter_next, :p256)
    policy(c, %{"intermediate" => [@inter_next], "previous_intermediate" => [@inter]})
    assert {:ok, 2} = run(c.env, DateTime.add(@now, 1, :day))
    assert {:ok, _, [_]} = verify(latest(c), next)
    assert {:error, _} = verify(latest(c), c.inter)
  end

  test "rotation: both intermediate keys sign a dual-signed list", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    next = FakeGcp.add_kms_key(c.fake, @inter_next, :p256)
    policy(c, %{"intermediate" => [@inter, @inter_next]})
    assert {:ok, 2} = run(c.env, DateTime.add(@now, 1, :day))
    assert {:ok, _, [_]} = verify(latest(c), next)
    assert {:ok, _, [_]} = verify(latest(c), c.inter)
  end

  test "without previous_intermediate the old key's list does not verify", c do
    policy(c)
    {:ok, 1} = run(c.env, @now)
    FakeGcp.add_kms_key(c.fake, @inter_next, :p256)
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
    base = %{"root_keyids" => ["aa"], "validity_days" => 30, "allow_first_list" => true}
    assert {:ok, payload, 1} = Keylist.build(base, nil, keys, @now)
    assert {:ok, ^payload, 1} = Keylist.build(base, nil, keys, @now)
    latest = %{"version" => 41, "keys" => %{key.keyid => %{"status" => "active"}}}
    assert {:ok, _, 42} = Keylist.build(base, latest, keys, @now)

    assert {:error, "validity_days must be 1..30"} =
             Keylist.build(%{base | "validity_days" => 45}, nil, keys, @now)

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
      assert out =~ "refused: validity_days must be 1..30\n"

      policy(c)
      FakeGcp.put_object(c.fake, "lists", "signing/latest.json", "{")
      assert %{code: 2, out: out} = script(c.env)
      assert out =~ "\nthe newest published list does not verify: malformed envelope\n"
    end
  end
end
