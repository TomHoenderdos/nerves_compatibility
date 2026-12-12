defmodule Portal.Precompiled.SignerTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  @moduletag :capture_log
  import Portal.PrecompiledTrust, except: [payload: 1, payload: 3]
  alias Portal.Precompiled.{Envelope, PublicKey, Signer}
  alias Portal.Test.FakeGcp

  @s1 "projects/p/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/1"
  @s2 "projects/p/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/2"

  setup %{tmp_dir: dir} do
    Signer.reset_node_state()
    Signer.Kms.reset()
    on_exit(&Signer.Kms.reset/0)
    fake = FakeGcp.start()
    s1 = FakeGcp.add_kms_key(fake, @s1, :p256)

    put_env!(Signer,
      kms_url: fake.base_url,
      credential_path: FakeGcp.credential!(dir, fake),
      backoff_ms: [0, 0, 0],
      kms_keys: "#{@s1}=#{s1.keyid}",
      local_key_path: nil,
      env: :test
    )

    key_paths!([])
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    %{fake: fake, s1: s1, now: now, dir: dir}
  end

  defp tiered!(c, list_keys, opts \\ []) do
    [ra, rb] = [key(), key()]
    i1 = p256_key()

    v =
      tiered_root_envelope(
        %{
          version: 1,
          expires: DateTime.add(c.now, 300, :day),
          root: [ra, rb],
          root_threshold: 2,
          intermediate: [i1]
        },
        [ra, rb]
      )

    write_roots!(Path.join(c.dir, "roots-#{System.unique_integer([:positive])}"), [v])
    list_exp = Keyword.get(opts, :list_expires, DateTime.add(c.now, 30, :day))
    # A rising version per call: a test that builds two chains stores two lists.
    version = Keyword.get(opts, :list_version, System.unique_integer([:positive, :monotonic]))

    store_list!(
      list_envelope(
        %{version: version, issued: DateTime.add(c.now, -60), expires: list_exp, keys: list_keys},
        [i1]
      )
    )

    %{ra: ra, i1: i1}
  end

  defp payload(c, seq, over \\ %{}) do
    %{
      "version" => 1,
      "sequence" => seq,
      "issued" => DateTime.to_iso8601(c.now),
      "expires" => DateTime.to_iso8601(DateTime.add(c.now, 24, :hour)),
      "manifests" => %{}
    }
    |> Map.merge(over)
    |> JSON.encode!()
  end

  # `prev` (a sequence or nil) becomes the only stored batch: the signer reads the newest itself.
  defp sign(c, p, prev \\ nil) do
    Portal.Repo.query!("DELETE FROM precompiled_batches")
    Signer.sign_batch(p, prev && stored!(c, prev), now: c.now)
  end

  defp stored!(c, seq) do
    Portal.Precompiled.Batch
    |> Ash.Changeset.for_create(:create, %{
      sequence: seq,
      issued_at: c.now,
      expires_at: DateTime.add(c.now, 24, :hour),
      payload: "{}",
      signatures: [],
      manifest_count: 0
    })
    |> Ash.create!(domain: Portal.Precompiled)
  end

  defp wait_sign_call(fake, n \\ 300) do
    cond do
      FakeGcp.sign_calls(fake) != [] ->
        :ok

      n == 0 ->
        flunk("no sign call")

      true ->
        Process.sleep(10)
        wait_sign_call(fake, n - 1)
    end
  end

  test "sequence: the previous batch given must be the newest stored", c do
    tiered!(c, [{c.s1, "active"}])
    fake_previous = %Portal.Precompiled.Batch{sequence: 999_999_999}

    assert {:error, {:refused, msg}} =
             Signer.sign_batch(payload(c, 1_000_000_000), fake_previous, now: c.now)

    assert msg =~ "newest stored"
    stored!(c, 4)

    assert {:error, {:refused, _}} =
             Signer.sign_batch(payload(c, 1), nil, now: c.now)

    assert FakeGcp.sign_calls(c.fake) == []
  end

  test "one sign_batch at a time per node: a second call while one signs is refused", c do
    tiered!(c, [{c.s1, "active"}])
    FakeGcp.fail(c.fake, ":asymmetricSign", [{:status, 503}])
    merge_env!(Signer, backoff_ms: [500, 0, 0])
    a = Task.async(fn -> Signer.sign_batch(payload(c, 1), nil, now: c.now) end)
    wait_sign_call(c.fake)
    b = Task.async(fn -> Signer.sign_batch(payload(c, 1), nil, now: c.now) end)
    assert {:error, {:refused, "another batch is being signed on this node"}} = Task.await(b)
    assert {:ok, _} = Task.await(a)
    assert {:ok, _} = Signer.sign_batch(payload(c, 1), nil, now: c.now)
  end

  test "a signing process killed mid-call (a job timeout) does not hold the node", c do
    tiered!(c, [{c.s1, "active"}])
    FakeGcp.fail(c.fake, ":asymmetricSign", [{:status, 503}])
    merge_env!(Signer, backoff_ms: [5_000, 0, 0])
    pid = spawn(fn -> Signer.sign_batch(payload(c, 1), nil, now: c.now) end)
    wait_sign_call(c.fake)
    Process.exit(pid, :kill)
    merge_env!(Signer, backoff_ms: [0, 0, 0])
    assert {:ok, _} = eventually(fn -> Signer.sign_batch(payload(c, 1), nil, now: c.now) end)
  end

  defp eventually(fun, n \\ 50) do
    case fun.() do
      {:error, {:refused, "another batch" <> _}} when n > 0 ->
        Process.sleep(20)
        eventually(fun, n - 1)

      other ->
        other
    end
  end

  test "tiered: a KMS signature over the batch prefix, verified as a client would", c do
    tiered!(c, [{c.s1, "active"}])
    assert {:ok, %{envelope: env, digest: digest, signer_refs: [@s1]}} = sign(c, payload(c, 1))
    {:ok, pk} = PublicKey.from_entry(entry(c.s1), c.s1.keyid)
    assert {:ok, _, [_]} = Envelope.verify(env, Envelope.prefix(:batch), %{c.s1.keyid => pk}, 1)

    assert digest ==
             Base.encode16(:crypto.hash(:sha256, Envelope.prefix(:batch) <> payload(c, 1)),
               case: :lower
             )
  end

  test "size and shape: oversize and malformed payloads are refused before KMS", c do
    tiered!(c, [{c.s1, "active"}])
    assert {:error, {:refused, _}} = sign(c, payload(c, 1, %{"manifests_v2" => %{}}))

    assert {:error, {:refused, "batch payload over 8 MiB"}} =
             sign(c, :binary.copy("a", 8_388_609))

    assert FakeGcp.sign_calls(c.fake) == []
  end

  test "sequence: the sequence must be the newest stored + 1 and above what this node signed",
       c do
    tiered!(c, [{c.s1, "active"}])
    assert {:error, {:refused, msg}} = sign(c, payload(c, 7))
    assert msg =~ "sequence"
    prev = 6
    assert {:ok, _} = sign(c, payload(c, 7), prev)
  end

  test "sequence: never at or below a sequence this node signed, the same one excepted", c do
    tiered!(c, [{c.s1, "active"}])
    assert {:ok, _} = sign(c, payload(c, 7), 6)
    later = %{c | now: DateTime.add(c.now, 600)}

    assert {:error, {:refused, msg}} =
             sign(later, payload(later, 3), 2)

    assert msg =~ "sequence 3"
  end

  test "time: issued more than 120 s from the node clock, or an expiry other than issued + 24 h",
       c do
    tiered!(c, [{c.s1, "active"}])
    late = DateTime.to_iso8601(DateTime.add(c.now, -121))
    assert {:error, {:refused, _}} = sign(c, payload(c, 1, %{"issued" => late}))

    assert {:error, {:refused, _}} =
             sign(
               c,
               payload(c, 1, %{"expires" => DateTime.to_iso8601(DateTime.add(c.now, 25, :hour))})
             )

    assert FakeGcp.sign_calls(c.fake) == []
  end

  test "rate: one signature per 5 minutes per node, except a retry of the same sequence", c do
    tiered!(c, [{c.s1, "active"}])
    assert {:ok, _} = sign(c, payload(c, 1))
    assert {:ok, _} = sign(c, payload(c, 1))

    assert {:error, {:refused, msg}} =
             sign(c, payload(c, 2), 1)

    assert msg =~ "rate"
    later = %{c | now: DateTime.add(c.now, 300)}
    assert {:ok, _} = sign(later, payload(later, 2), 1)
  end

  test "keys: a configured key missing, revoked, or a list that expires before the batch", c do
    other = p256_key()
    tiered!(c, [{other, "active"}])
    assert {:error, {:refused, _}} = sign(c, payload(c, 1))
    Signer.reset_node_state()
    tiered!(c, [{c.s1, "revoked"}])
    assert {:error, {:refused, _}} = sign(c, payload(c, 1))
    Signer.reset_node_state()
    tiered!(c, [{c.s1, "active"}], list_expires: DateTime.add(c.now, 23, :hour))

    assert {:error, {:refused, "signing key list expires before this batch"}} =
             sign(c, payload(c, 1))

    assert FakeGcp.sign_calls(c.fake) == []
  end

  test "keys, in the health row's words: the list's version is named", c do
    tiered!(c, [{c.s1, "revoked"}], list_version: 41)
    assert {:error, {:refused, msg}} = sign(c, payload(c, 1))
    assert msg == "signing key #{c.s1.keyid} is not active in signing key list version 41"
  end

  test "keys: no list the served root's intermediate keys sign", c do
    tiered!(c, [{c.s1, "active"}])
    # A second chain: the stored list is signed by the first chain's intermediate key.
    [ra, rb] = [key(), key()]

    v =
      tiered_root_envelope(
        %{
          version: 1,
          expires: DateTime.add(c.now, 300, :day),
          root: [ra, rb],
          intermediate: [p256_key()]
        },
        [ra, rb]
      )

    write_roots!(Path.join(c.dir, "roots-other"), [v])
    assert {:error, {:refused, msg}} = sign(c, payload(c, 1))
    assert msg =~ "signing key list verifies under the served root"
  end

  test "keys: nothing configured is no signer", c do
    tiered!(c, [{c.s1, "active"}])
    merge_env!(Signer, kms_keys: nil)
    assert {:error, :no_signer} = sign(c, payload(c, 1))
  end

  test "after signing: a signature by the wrong key for its keyid stores nothing", c do
    s2 = FakeGcp.add_kms_key(c.fake, @s2, :p256)
    tiered!(c, [{c.s1, "active"}, {s2, "active"}])
    merge_env!(Signer, kms_keys: "#{@s2}=#{c.s1.keyid}")
    assert {:error, {:refused, msg}} = sign(c, payload(c, 1))
    assert msg =~ "does not verify"
    # KMS was asked, and signed with the other key.
    assert [_] = FakeGcp.sign_calls(c.fake)
    # A refused signature still spends the rate; a retry of its sequence is allowed.
    assert {:error, {:refused, "batch signing rate" <> _}} =
             sign(c, payload(c, 2), 1)

    merge_env!(Signer, kms_keys: "#{@s1}=#{c.s1.keyid}")
    assert {:ok, _} = sign(c, payload(c, 1))
  end

  test "confirm: the list the batch was checked against must still count", c do
    %{i1: i1} = tiered!(c, [{c.s1, "active"}], list_version: 1)
    assert {:ok, signed} = sign(c, payload(c, 1))
    assert :ok = Signer.confirm(signed)

    store_list!(
      list_envelope(
        %{
          version: 2,
          issued: DateTime.add(c.now, -30),
          expires: DateTime.add(c.now, 30, :day),
          keys: [{c.s1, "revoked"}]
        },
        [i1]
      )
    )

    assert {:error, {:refused, msg}} = Signer.confirm(signed)
    assert msg =~ "version 2 replaced version 1"
  end

  test "KMS down: unavailable, nothing signed", c do
    tiered!(c, [{c.s1, "active"}])
    FakeGcp.fail(c.fake, ":asymmetricSign", List.duplicate({:status, 503}, 4))
    assert {:error, :kms_unavailable} = sign(c, payload(c, 1))
  end

  test "a KMS refusal is a refusal naming KMS", c do
    tiered!(c, [{c.s1, "active"}])
    FakeGcp.fail(c.fake, ":asymmetricSign", [:wrong_name])
    assert {:error, {:refused, "KMS: " <> _}} = sign(c, payload(c, 1))
  end

  test "a local key active in the list signs in the tiered mode", c do
    path = Path.join(c.dir, "local.key")
    local = Signer.Local.generate_file!(path, :p256)
    pub = Base.url_decode64!(local.public, padding: false)
    lk = %{type: "ecdsa-p256-sha256", keyid: local.keyid, public: pub}
    tiered!(c, [{lk, "active"}])
    merge_env!(Signer, kms_keys: nil, local_key_path: path)
    assert {:ok, %{envelope: env, signer_refs: [ref]}} = sign(c, payload(c, 1))
    assert ref == "local:" <> local.keyid
    {:ok, pk} = PublicKey.from_entry(entry(lk), lk.keyid)
    assert {:ok, _, [_]} = Envelope.verify(env, Envelope.prefix(:batch), %{lk.keyid => pk}, 1)
  end

  test "ready?: a node that would refuse says so before any render", c do
    assert {:error, _} = Signer.ready?()
    tiered!(c, [{c.s1, "active"}])
    assert :ok = Signer.ready?()
    merge_env!(Signer, kms_keys: nil)
    assert {:error, :no_signer} = Signer.ready?()
    assert FakeGcp.sign_calls(c.fake) == []
  end

  describe "migration mode" do
    setup c do
      ra = key()
      b1 = key()

      v2 =
        root_envelope(
          %{version: 1, expires: DateTime.add(c.now, 300, :day), root: [ra], batch: [b1]},
          [ra]
        )

      write_roots!(Path.join(c.dir, "roots-legacy"), [v2])
      b1_path = Path.join(c.dir, "b1.key")
      Portal.Precompiled.Keys.write!(b1_path, b1)
      key_paths!([b1_path])
      %{b1: b1}
    end

    test "mode/1 is :migration for a legacy root", _c do
      {:ok, _v, _b, root} = Portal.Precompiled.Roots.latest()
      assert Signer.mode(root) == :migration
      assert Signer.mode(%{"roles" => %{}}) == :none
    end

    test "dark: a legacy root and file keys only sign exactly as before", c do
      merge_env!(Signer, kms_keys: nil)
      p = payload(c, 1)
      assert {:ok, %{envelope: env, signer_refs: []}} = sign(c, p)
      assert env == Envelope.sign_legacy(p, [{c.b1.keyid, c.b1.private}])
    end

    test "confirm in migration mode: a newer stored list refuses; dark mode needs no list", c do
      i1 = p256_key()

      store_list!(
        list_envelope(
          %{
            version: 1,
            issued: c.now,
            expires: DateTime.add(c.now, 30, :day),
            keys: [{c.s1, "active"}]
          },
          [i1]
        )
      )

      assert {:ok, signed} = sign(c, payload(c, 1))
      assert :ok = Signer.confirm(signed)

      store_list!(
        list_envelope(
          %{
            version: 2,
            issued: c.now,
            expires: DateTime.add(c.now, 30, :day),
            keys: [{c.s1, "active"}]
          },
          [i1]
        )
      )

      assert {:error, {:refused, _}} = Signer.confirm(signed)
      merge_env!(Signer, kms_keys: nil)
      Signer.reset_node_state()
      assert {:ok, dark} = sign(c, payload(c, 1))
      assert :ok = Signer.confirm(dark)
    end

    test "file key unprefixed plus KMS prefixed, KMS checked against the stored list", c do
      i1 = p256_key()

      store_list!(
        list_envelope(
          %{
            version: 1,
            issued: c.now,
            expires: DateTime.add(c.now, 30, :day),
            keys: [{c.s1, "active"}]
          },
          [i1]
        )
      )

      p = payload(c, 1)
      assert {:ok, %{envelope: env, signer_refs: [@s1]}} = sign(c, p)
      assert {:ok, ^p} = Envelope.verify_legacy(env, %{c.b1.keyid => c.b1.public}, 1)
      {:ok, pk} = PublicKey.from_entry(entry(c.s1), c.s1.keyid)
      assert {:ok, ^p, _} = Envelope.verify(env, Envelope.prefix(:batch), %{c.s1.keyid => pk}, 1)
    end

    test "a KMS key the stored list does not name refuses the batch", c do
      assert {:error, {:refused, _}} = sign(c, payload(c, 1))
      i1 = p256_key()

      store_list!(
        list_envelope(
          %{
            version: 1,
            issued: c.now,
            expires: DateTime.add(c.now, 30, :day),
            keys: [{p256_key(), "active"}]
          },
          [i1]
        )
      )

      assert {:error, {:refused, msg}} = sign(c, payload(c, 1))
      assert msg =~ c.s1.keyid
      assert FakeGcp.sign_calls(c.fake) == []
    end

    test "after signing, in migration mode: a KMS signature by the wrong key refuses", c do
      s2 = FakeGcp.add_kms_key(c.fake, @s2, :p256)

      store_list!(
        list_envelope(
          %{
            version: 1,
            issued: c.now,
            expires: DateTime.add(c.now, 30, :day),
            keys: [{c.s1, "active"}, {s2, "active"}]
          },
          [p256_key()]
        )
      )

      merge_env!(Signer, kms_keys: "#{@s2}=#{c.s1.keyid}")
      assert {:error, {:refused, msg}} = sign(c, payload(c, 1))
      assert msg =~ "does not verify"
    end

    test "a file key that cannot meet the legacy batch role: no batch", c do
      key_paths!([])
      merge_env!(Signer, kms_keys: nil)
      assert {:error, :no_signer} = sign(c, payload(c, 1))
      other = key()
      path = Path.join(c.dir, "other.key")
      Portal.Precompiled.Keys.write!(path, other)
      key_paths!([path])
      assert {:error, {:refused, _}} = sign(c, payload(c, 1))
    end

    test "a configured file key that cannot be read refuses, naming its path", c do
      missing = Path.join(c.dir, "missing.key")
      key_paths!([missing])
      assert {:error, {:refused, msg}} = sign(c, payload(c, 1))
      assert msg =~ missing
    end

    test "a legacy served root with only KMS keys configured refuses", c do
      key_paths!([])
      i1 = p256_key()

      store_list!(
        list_envelope(
          %{
            version: 1,
            issued: c.now,
            expires: DateTime.add(c.now, 30, :day),
            keys: [{c.s1, "active"}]
          },
          [i1]
        )
      )

      assert {:error, {:refused, msg}} = sign(c, payload(c, 1))
      assert msg =~ "batch role"
      assert FakeGcp.sign_calls(c.fake) == []
    end
  end

  test "a root with an intermediate role never enters migration mode, whatever the env", c do
    tiered!(c, [{c.s1, "active"}])
    b1 = key()
    path = Path.join(c.dir, "b1.key")
    Portal.Precompiled.Keys.write!(path, b1)
    key_paths!([path])
    {:ok, _v, _b, root} = Portal.Precompiled.Roots.latest()
    assert Signer.mode(root) == :tiered
    assert {:ok, %{envelope: env}} = sign(c, payload(c, 1))
    refute Enum.any?(env["signatures"], &(&1["keyid"] == b1.keyid))
  end
end
