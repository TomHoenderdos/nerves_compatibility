defmodule Portal.Precompiled.HealthTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Health, Keys, Signer, SigningKeys}
  alias Portal.Test.FakeGcp

  @now ~U[2027-01-01 00:00:00Z]

  defp days(n), do: DateTime.add(@now, n, :day)

  # Refusals and KMS errors are node-wide; another module's must not show here.
  setup do
    Signer.reset_node_state()
    SigningKeys.reset_node_state()
    Signer.Kms.reset()

    on_exit(fn ->
      Signer.reset_node_state()
      SigningKeys.reset_node_state()
    end)

    :ok
  end

  defp setup_root(dir, expires_in_days) do
    %{key: key} = signing_key!(dir, expires: days(expires_in_days))
    key
  end

  test "a root with more than 90 days left and its batch key loaded is ok", %{tmp_dir: dir} do
    setup_root(dir, 200)
    assert %{level: :ok, root_version: 1, problems: []} = Health.status(@now)
  end

  test "expiry: a warning below 90 days, an error below 30 and when expired", %{tmp_dir: dir} do
    setup_root(dir, 60)
    assert %{level: :warning, problems: [{:warning, text}]} = Health.status(@now)
    assert text =~ "expires in 60 days"
    assert %{level: :error, problems: [{:error, _}]} = Health.status(days(35))
    assert %{level: :error, problems: [{:error, expired}]} = Health.status(days(61))
    assert expired =~ "expired"
  end

  test "no key loaded is an error", %{tmp_dir: dir} do
    setup_root(dir, 200)
    key_paths!([])

    assert %{level: :error, problems: [{:error, "no batch signing key" <> _}]} =
             Health.status(@now)
  end

  test "loaded keys below the batch threshold are an error naming the keyids", %{tmp_dir: dir} do
    setup_root(dir, 200)
    stranger = Keys.generate()
    Keys.write!(Path.join(dir, "stranger.key"), stranger)
    key_paths!([Path.join(dir, "stranger.key")])
    assert %{level: :error, problems: problems} = Health.status(@now)
    assert Enum.any?(problems, fn {_, t} -> t =~ "meet 0 of 1" end)
    assert Enum.any?(problems, fn {_, t} -> t =~ stranger.keyid end)
  end

  test "a loaded key the served root does not name, beside one it does, is a warning", %{
    tmp_dir: dir
  } do
    setup_root(dir, 200)
    extra = Keys.generate()
    Keys.write!(Path.join(dir, "batch.key"), extra)
    key_paths!([Path.join(dir, "signing.key"), Path.join(dir, "batch.key")])
    assert %{level: :warning, problems: [{:warning, text}]} = Health.status(@now)
    assert text =~ extra.keyid
    assert text =~ "not in root version 1's batch role"
  end

  test "key material configured as a path is not shown", %{tmp_dir: dir} do
    setup_root(dir, 200)
    material = Base.url_encode64(Keys.generate().private, padding: false)
    key_paths!([~s({"private":"#{material}"})])
    assert %{level: :error, problems: [{:error, text}]} = Health.status(@now)
    refute text =~ material
  end

  test "a served batch role with a keyid that is not a string is an error, and nothing signs",
       %{tmp_dir: dir} do
    %{key: k} = signing_key!(dir, expires: days(200))
    doc = JSON.decode!(root_payload(%{version: 1, expires: days(200), root: [k], batch: [k]}))
    bad = put_in(doc, ["roles", "batch", "keyids"], [k.keyid, 7])
    write_roots!(Path.join(dir, "bad"), [envelope(JSON.encode!(bad), [k])])
    assert %{level: :error, problems: problems} = Health.status(@now)
    assert Enum.any?(problems, fn {_, t} -> t =~ "has no batch role" end)
    assert {:error, {:refused, _}} = Portal.BatchHooks.build_and_sign()
  end

  test "no served root is an error", %{tmp_dir: dir} do
    roots_dir!(Path.join(dir, "none"))

    assert %{level: :error, root_version: nil, problems: [{:error, "no served root: " <> _}]} =
             Health.status(@now)
  end

  describe "candidate/2" do
    setup %{tmp_dir: dir} do
      %{key: k1} = signing_key!(dir, expires: days(200))
      b1 = Keys.generate()
      Keys.write!(Path.join(dir, "batch.key"), b1)
      key_paths!([Path.join(dir, "signing.key"), Path.join(dir, "batch.key")])
      ra = key()
      %{k1: k1, b1: b1, ra: ra}
    end

    defp v2(spec, signers),
      do: root_envelope(Map.merge(%{version: 2, expires: days(365), issued: @now}, spec), signers)

    # Two batch keys loaded while a new one is introduced, and a next root
    # that names only the new one: the one warning is the old key.
    test "v2 signed by the served root's key and its own, naming a loaded batch key, passes",
         %{k1: k1, b1: b1, ra: ra} do
      assert %{level: :warning, root_version: 2, problems: [{:warning, text}]} =
               Health.candidate(v2(%{root: [ra], batch: [b1]}, [k1, ra]), @now)

      assert text =~ k1.keyid
    end

    test "a batch role no loaded key meets is an error", %{k1: k1, ra: ra} do
      other = key()

      assert %{level: :error, problems: problems} =
               Health.candidate(v2(%{root: [ra], batch: [other]}, [k1, ra]), @now)

      assert Enum.any?(problems, fn {_, t} -> t =~ "meet 0 of 1" end)
    end

    test "not signed by the served root's root role is an error", %{b1: b1, ra: ra} do
      assert %{level: :error, problems: problems} =
               Health.candidate(v2(%{root: [ra], batch: [b1]}, [ra]), @now)

      assert Enum.any?(problems, fn {_, t} -> t =~ "does not follow root version 1" end)
    end

    test "a skipped version, no issued, or a lifetime over 400 days is an error",
         %{k1: k1, b1: b1, ra: ra} do
      for spec <- [
            %{version: 3, root: [ra], batch: [b1]},
            %{issued: false, root: [ra], batch: [b1]},
            %{expires: days(401), root: [ra], batch: [b1]}
          ] do
        assert %{level: :error} = Health.candidate(v2(spec, [k1, ra]), @now), inspect(spec)
      end
    end

    test "a candidate that lowers min_signing_keys_version is an error; absent counts as 0",
         %{tmp_dir: dir, ra: ra} do
      i1 = p256_key()
      tiered = %{expires: days(365), issued: @now, root: [ra], intermediate: [i1]}
      served = tiered_root_envelope(Map.merge(tiered, %{version: 1, min: 3}), [ra])
      write_roots!(Path.join(dir, "tiered"), [served])

      problem = fn over ->
        spec = Map.merge(Map.put(tiered, :version, 2), over)
        %{problems: ps} = Health.candidate(tiered_root_envelope(spec, [ra]), @now)
        Enum.filter(ps, fn {_, t} -> t =~ "min_signing_keys_version" end)
      end

      assert problem.(%{min: 2}) == [
               {:error, "candidate lowers min_signing_keys_version from 3 to 2"}
             ]

      assert problem.(%{}) == [{:error, "candidate lowers min_signing_keys_version from 3 to 0"}]
      assert problem.(%{min: 3}) == []
      assert problem.(%{min: 4}) == []
    end

    test "a legacy served root has min_signing_keys_version 0: a candidate cannot lower it",
         %{k1: k1, b1: b1, ra: ra} do
      %{problems: ps} = Health.candidate(v2(%{root: [ra], batch: [b1]}, [k1, ra]), @now)
      refute Enum.any?(ps, fn {_, t} -> t =~ "min_signing_keys_version" end)
    end
  end

  describe "tiered rows" do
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
      merge_env!(SigningKeys, url: "https://lists.example/signing/latest.json")
      SigningKeys.record_fetch_ok(now)
      %{fake: fake, s1: s1, now: now, dir: dir}
    end

    test "a list expiring in 10 days warns; in 5 days errors", c do
      tiered!(c, [{c.s1, "active"}],
        list_version: 1,
        list_expires: DateTime.add(DateTime.utc_now(), 10, :day)
      )

      assert %{level: :warning, problems: ps} = Health.status()
      assert Enum.any?(ps, &match?({:warning, "signing key list version 1 expires in " <> _}, &1))

      tiered!(c, [{c.s1, "active"}],
        list_version: 2,
        list_expires: DateTime.add(DateTime.utc_now(), 5, :day)
      )

      assert %{level: :error, problems: ps} = Health.status()
      assert Enum.any?(ps, &match?({:error, "signing key list version 2 expires in " <> _}, &1))
    end

    test "a list with more than 14 days left, an active key and no batch yet is ok", c do
      tiered!(c, [{c.s1, "active"}])
      assert %{level: :ok, problems: []} = Health.status()
    end

    test "the list fetch: a warning when the URL is unset or none succeeded in the past hour",
         c do
      tiered!(c, [{c.s1, "active"}])
      assert %{level: :ok} = Health.status(c.now)

      later = DateTime.add(c.now, 61, :minute)
      assert %{level: :warning, problems: [{:warning, text}]} = Health.status(later)

      assert text ==
               "no signing key list fetch succeeded in the past hour " <>
                 "(last at #{DateTime.to_iso8601(c.now)})"

      SigningKeys.record_fetch_ok(later)
      assert %{level: :ok} = Health.status(later)

      SigningKeys.reset_node_state()
      far = DateTime.add(DateTime.utc_now(), 2, :hour)

      assert {:warning,
              "no signing key list fetch succeeded in the past hour (none since this node started)"} in Health.status(
               far
             ).problems

      merge_env!(SigningKeys, url: nil)

      assert {:warning,
              "PRECOMPILED_SIGNING_KEYS_URL is unset: no new signing key list is fetched"} in Health.status().problems
    end

    test "no list under a tiered root is an error", c do
      tiered_root_only!(c)
      assert %{level: :error, problems: ps} = Health.status()
      assert {:error, "no signing key list stored"} in ps
    end

    test "a stored list the served root's intermediate key does not sign is an error", c do
      tiered_root_only!(c)

      store_list!(
        list_envelope(
          %{
            version: 3,
            issued: c.now,
            expires: DateTime.add(c.now, 30, :day),
            keys: [{c.s1, "active"}]
          },
          [p256_key()]
        )
      )

      assert %{level: :error, problems: ps} = Health.status()

      assert {:error,
              "signing key list version 3 does not verify under the served root: " <>
                "signing key list signature invalid"} in ps
    end

    test "a configured key the list does not make active is an error", c do
      tiered!(c, [{c.s1, "revoked"}], list_version: 1)
      assert %{level: :error, problems: ps} = Health.status()

      assert {:error, "signing key #{c.s1.keyid} is not active in signing key list version 1"} in ps
    end

    test "no batch signer configured under a tiered root is an error", c do
      tiered!(c, [{c.s1, "active"}])
      merge_env!(Signer, kms_keys: nil)
      assert %{level: :error, problems: ps} = Health.status()
      assert {:error, "no batch signer configured (PRECOMPILED_KMS_KEYS)"} in ps
    end

    test "batch age", c do
      tiered!(c, [{c.s1, "active"}])
      insert_batch!(sequence: 1, issued_at: DateTime.add(DateTime.utc_now(), -7, :hour))

      assert Enum.any?(
               Health.status().problems,
               &match?({:error, "newest batch is 7 hours old"}, &1)
             )

      insert_batch!(sequence: 2, issued_at: DateTime.add(DateTime.utc_now(), -61, :minute))
      assert {:warning, "newest batch is 61 minutes old"} in Health.status().problems
      insert_batch!(sequence: 3, issued_at: DateTime.add(DateTime.utc_now(), -30, :minute))
      assert %{level: :ok, problems: []} = Health.status()
    end

    test "a KMS error older than an hour raises no row", c do
      tiered!(c, [{c.s1, "active"}])
      FakeGcp.fail(c.fake, ":asymmetricSign", [{:status, 400}])
      assert {:error, _} = Signer.Kms.sign(@s1, "message")

      {:error, "last KMS error at " <> text} =
        Enum.find(Health.status().problems, &match?({_, "last KMS" <> _}, &1))

      refute text =~ "Bearer"
      later = Health.status(DateTime.add(DateTime.utc_now(), 2, :hour)).problems
      refute Enum.any?(later, &match?({_, "last KMS error" <> _}, &1))
    end

    test "break-glass is red for as long as it is set", c do
      tiered!(c, [{c.s1, "active"}])

      merge_env!(Portal.Precompiled.Signer,
        env: :prod,
        break_glass: Date.to_iso8601(Date.utc_today())
      )

      assert {:error, "break-glass signer in use (PRECOMPILED_BREAK_GLASS)"} in Health.status().problems

      merge_env!(Portal.Precompiled.Signer, break_glass: "2020-01-01")

      assert {:error, "break-glass signer in use (PRECOMPILED_BREAK_GLASS)"} in Health.status().problems
    end

    test "migration mode warns", c do
      legacy_with_kms!(c)
      assert %{level: :warning, problems: ps} = Health.status()
      assert Enum.any?(ps, &match?({:warning, "migration mode: " <> _}, &1))
    end

    test "migration mode: a configured key the stored list does not make active is an error", c do
      legacy_with_kms!(c)
      s2 = FakeGcp.add_kms_key(c.fake, @s2, :p256)
      merge_env!(Signer, kms_keys: "#{@s1}=#{c.s1.keyid},#{@s2}=#{s2.keyid}")
      assert %{level: :error, problems: ps} = Health.status()
      assert {:error, "signing key #{s2.keyid} is not active in signing key list version 1"} in ps
    end

    test "a legacy root with file keys only and no list: no migration row (today's batches)", c do
      legacy_with_kms!(c)
      Portal.Repo.query!("DELETE FROM precompiled_signing_key_lists")
      merge_env!(Signer, kms_keys: nil)
      assert %{level: :ok, problems: []} = Health.status()
    end

    test "candidate: a tiered v2 whose intermediate role does not verify the stored list", c do
      c = Map.merge(c, legacy_with_kms!(c))
      other_i = p256_key()
      cand = dual_candidate!(c, intermediate: [other_i])
      assert %{level: :error, problems: ps} = Health.candidate(cand)

      assert {:error,
              "the stored signing key list does not verify under the candidate's intermediate role"} in ps
    end

    test "candidate: a tiered v2 whose intermediate key signs the stored list passes", c do
      c = Map.merge(c, legacy_with_kms!(c))
      assert %{level: :ok, root_version: 2, problems: []} = Health.candidate(dual_candidate!(c))
    end

    test "candidate: a configured key the candidate cannot use is an error", c do
      c = Map.merge(c, legacy_with_kms!(c))
      s2 = FakeGcp.add_kms_key(c.fake, @s2, :p256)
      merge_env!(Signer, kms_keys: "#{@s1}=#{c.s1.keyid},#{@s2}=#{s2.keyid}")
      assert %{level: :error, problems: ps} = Health.candidate(dual_candidate!(c))
      assert {:error, "signing key #{s2.keyid} is not active under the candidate"} in ps
    end

    test "candidate: a min_signing_keys_version above the stored list is an error", c do
      c = Map.merge(c, legacy_with_kms!(c))
      assert %{level: :error, problems: ps} = Health.candidate(dual_candidate!(c, min: 2))

      assert {:error,
              "signing key list version 1 is below the candidate's min_signing_keys_version 2"} in ps
    end

    # Review fix round: each row below fails its test when removed.

    test "migration mode: a stored list expiring within 7 days or expired is an error", c do
      legacy_with_kms!(c)
      ps = Health.status(DateTime.add(c.now, 26, :day)).problems
      assert {:error, "signing key list version 1 expires in 4 days"} in ps
      ps = Health.status(DateTime.add(c.now, 31, :day)).problems
      assert Enum.any?(ps, &match?({:error, "signing key list version 1 expired at " <> _}, &1))
    end

    test "migration mode with a stored list and no KMS key still checks the list's dates", c do
      legacy_with_kms!(c)
      merge_env!(Signer, kms_keys: nil)
      assert [{:warning, "migration mode: " <> _}] = Health.status().problems
      ps = Health.status(DateTime.add(c.now, 31, :day)).problems
      assert Enum.any?(ps, &match?({:error, "signing key list version 1 expired at " <> _}, &1))
    end

    test "candidate: the list that counts now expired is an error", c do
      c = Map.merge(c, legacy_with_kms!(c))
      ps = Health.candidate(dual_candidate!(c), DateTime.add(c.now, 31, :day)).problems
      assert Enum.any?(ps, &match?({:error, "signing key list version 1 expired at " <> _}, &1))
    end

    test "a list below the served root's min_signing_keys_version is an error", c do
      tiered!(c, [{c.s1, "active"}], list_version: 1, min: 5)

      assert {:error,
              "signing key list version 1 is below the served root's min_signing_keys_version 5"} in Health.status().problems
    end

    test "an expired list under a tiered root is an error", c do
      tiered!(c, [{c.s1, "active"}], list_version: 1)
      ps = Health.status(DateTime.add(c.now, 31, :day)).problems
      assert Enum.any?(ps, &match?({:error, "signing key list version 1 expired at " <> _}, &1))
    end

    test "migration mode: a KMS key configured and no list stored is an error", c do
      legacy_with_kms!(c)
      Portal.Repo.query!("DELETE FROM precompiled_signing_key_lists")
      assert %{level: :error, problems: ps} = Health.status()
      assert {:error, "no signing key list stored"} in ps
      assert Enum.any?(ps, &match?({:warning, "migration mode: " <> _}, &1))
    end

    test "migration mode: a stored list that does not parse is an error", c do
      legacy_with_kms!(c)
      Portal.Repo.query!("UPDATE precompiled_signing_key_lists SET body = 'not json'")
      assert %{level: :error, problems: ps} = Health.status()

      assert {:error, "the stored signing key list is unusable: signing key list malformed"} in ps
    end

    test "a malformed PRECOMPILED_KMS_KEYS is an error, in either mode", c do
      bad = "PRECOMPILED_KMS_KEYS: each entry is <key version name>=<keyid>"
      # Above the legacy fixture's list version 1, stored below.
      tiered!(c, [{c.s1, "active"}], list_version: 10)
      merge_env!(Signer, kms_keys: "nonsense")
      assert {:error, bad} in Health.status().problems
      legacy_with_kms!(c)
      assert {:error, bad} in Health.status().problems
    end

    test "a served root with both a batch and an intermediate role is an error", c do
      k = key()

      doc =
        JSON.decode!(
          root_payload(%{
            version: 1,
            expires: DateTime.add(c.now, 300, :day),
            root: [k],
            batch: [k]
          })
        )

      doc = put_in(doc, ["roles", "intermediate"], %{"keyids" => [k.keyid], "threshold" => 1})
      write_roots!(Path.join(c.dir, "both"), [envelope(JSON.encode!(doc), [k])])

      assert {:error,
              "root version 1 has neither a batch nor an intermediate role: no batch is signed"} in Health.status().problems
    end

    test "candidate: no batch signer configured is an error", c do
      c = Map.merge(c, legacy_with_kms!(c))
      merge_env!(Signer, kms_keys: nil)
      ps = Health.candidate(dual_candidate!(c)).problems
      assert {:error, "no batch signer configured (PRECOMPILED_KMS_KEYS)"} in ps
    end

    test "a signer refusal of the past hour is an error until a batch is stored", c do
      tiered!(c, [{c.s1, "revoked"}], list_version: 1)
      assert {:error, {:refused, _}} = Signer.ready?()
      assert {at, _why, :error} = Signer.last_refusal()
      ps = Health.status().problems

      assert Enum.any?(
               ps,
               &match?({:error, "last batch refusal at " <> _}, &1)
             )

      assert Enum.any?(ps, fn {_, t} -> t =~ "is not active in signing key list version 1" end)
      later = Health.status(DateTime.add(at, 2, :hour)).problems
      refute Enum.any?(later, &match?({_, "last batch refusal" <> _}, &1))
      insert_batch!(sequence: 1, issued_at: DateTime.add(at, 1, :second))

      assert Enum.any?(
               Health.status().problems,
               &match?({:warning, "last batch refusal at " <> _}, &1)
             )
    end

    test "a KMS error of the past hour is an error until a batch is stored", c do
      tiered!(c, [{c.s1, "active"}])
      FakeGcp.fail(c.fake, ":asymmetricSign", [{:status, 400}])
      assert {:error, _} = Signer.Kms.sign(@s1, "message")
      assert Enum.any?(Health.status().problems, &match?({:error, "last KMS error at " <> _}, &1))
      {at, _} = Signer.Kms.last_error()
      insert_batch!(sequence: 1, issued_at: DateTime.add(at, 1, :second))

      assert Enum.any?(
               Health.status().problems,
               &match?({:warning, "last KMS error at " <> _}, &1)
             )
    end

    test "after an intermediate key rotation the superseded list raises no row", c do
      [ra, rb] = [key(), key()]
      [i1, i2] = [p256_key(), p256_key()]
      spec = %{expires: DateTime.add(c.now, 300, :day), root: [ra, rb], root_threshold: 2}
      v1 = tiered_root_envelope(Map.merge(spec, %{version: 1, intermediate: [i1]}), [ra, rb])
      v2 = tiered_root_envelope(Map.merge(spec, %{version: 2, intermediate: [i2]}), [ra, rb])
      write_roots!(Path.join(c.dir, "rotated"), [v1, v2])

      for {v, i} <- [{1, i1}, {2, i2}] do
        store_list!(
          list_envelope(
            %{
              version: v,
              issued: DateTime.add(c.now, -60),
              expires: DateTime.add(c.now, 30, :day),
              keys: [{c.s1, "active"}]
            },
            [i]
          )
        )
      end

      assert %{level: :ok, root_version: 2, problems: []} = Health.status()
    end

    defp batch_payload(c, seq, over \\ %{}) do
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

    defp refusal_rows(ps), do: Enum.filter(ps, &match?({_, "last batch refusal at " <> _}, &1))

    test "a refusal while another batch is being signed on this node is a warning", c do
      tiered!(c, [{c.s1, "active"}])
      me = self()

      holder =
        spawn(fn ->
          :global.trans(
            {{Signer, :sign_batch}, self()},
            fn ->
              send(me, :held)
              receive do: (:release -> :ok)
            end,
            [node()],
            0
          )
        end)

      assert_receive :held

      assert {:error, {:refused, "another batch is being signed" <> _}} =
               Signer.sign_batch(batch_payload(c, 1), nil, now: c.now)

      send(holder, :release)
      assert %{level: :warning, problems: ps} = Health.status()
      assert [{:warning, _}] = refusal_rows(ps)
      assert [{:warning, _}] = ps
    end

    test "the 5-minute rate refusal is a warning", c do
      tiered!(c, [{c.s1, "active"}])
      assert {:ok, _} = Signer.sign_batch(batch_payload(c, 1), nil, now: c.now)
      first = insert_batch!(sequence: 1, issued_at: c.now)

      assert {:error, {:refused, "batch signing rate" <> _}} =
               Signer.sign_batch(batch_payload(c, 2), first, now: c.now)

      assert [{:warning, _}] = refusal_rows(Health.status().problems)
    end

    test "a previous batch that is not the newest stored is a warning", c do
      tiered!(c, [{c.s1, "active"}])
      insert_batch!(sequence: 4, issued_at: c.now)

      assert {:error, {:refused, "the previous batch given" <> _}} =
               Signer.sign_batch(batch_payload(c, 5), nil, now: c.now)

      assert [{:warning, _}] = refusal_rows(Health.status().problems)
    end

    test "a trust or shape refusal stays an error", c do
      tiered!(c, [{c.s1, "active"}])

      bad =
        batch_payload(c, 1, %{"expires" => DateTime.to_iso8601(DateTime.add(c.now, 25, :hour))})

      assert {:error, {:refused, "batch expiry is not issued + 24 h"}} =
               Signer.sign_batch(bad, nil, now: c.now)

      assert %{level: :error, problems: ps} = Health.status()
      assert [{:error, "last batch refusal at " <> _}] = refusal_rows(ps)
    end
  end

  describe "beta rows" do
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

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      c = %{now: now, dir: dir, s1: s1}
      beta_chain!(c)
      old = Application.get_env(:portal, Portal.Precompiled.Beta)
      on_exit(fn -> Application.put_env(:portal, Portal.Precompiled.Beta, old || []) end)
      %{c: c}
    end

    defp insert_beta_batch!(sequence, issued) do
      Portal.Precompiled.BetaBatch
      |> Ash.Changeset.for_create(:create, %{
        sequence: sequence,
        issued_at: issued,
        expires_at: DateTime.add(issued, 24, :hour),
        payload: "{}",
        signatures: [],
        manifest_count: 0
      })
      |> Ash.create!(domain: Portal.Precompiled)
    end

    defp beta_problems(problems), do: Enum.filter(problems, fn {_, t} -> t =~ "beta" end)

    test "beta off: no beta rows" do
      Application.put_env(:portal, Portal.Precompiled.Beta, enabled: false)
      assert beta_problems(Health.status().problems) == []
    end

    test "beta on, no beta batch yet" do
      assert {:warning, "beta: no batch yet"} in Health.status().problems
    end

    test "beta batch age: warning over 2 hours, error over 6" do
      insert_beta_batch!(1, DateTime.add(DateTime.utc_now(), -180, :minute))
      assert {:warning, "beta: newest batch is 180 minutes old"} in Health.status().problems
      insert_beta_batch!(2, DateTime.add(DateTime.utc_now(), -90, :minute))
      assert beta_problems(Health.status().problems) == []
      insert_beta_batch!(3, DateTime.add(DateTime.utc_now(), -7, :hour))
      insert_beta_batch!(4, DateTime.add(DateTime.utc_now(), -7, :hour))
      assert {:error, "beta: newest batch is 7 hours old"} in Health.status().problems
    end

    test "beta root near expiry", %{c: c} do
      insert_beta_batch!(1, DateTime.utc_now())
      later = DateTime.add(c.now, 345, :day)
      assert Enum.any?(Health.status(later).problems, &match?({:error, "beta: " <> _}, &1))
    end

    test "official rows are unchanged by a healthy beta" do
      insert_beta_batch!(1, DateTime.utc_now())
      on = Health.status()
      assert beta_problems(on.problems) == []
      Application.put_env(:portal, Portal.Precompiled.Beta, enabled: false)
      assert Health.status() == on
    end
  end
end
