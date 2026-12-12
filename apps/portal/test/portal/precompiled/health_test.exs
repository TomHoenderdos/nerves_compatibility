defmodule Portal.Precompiled.HealthTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Health, Keys, Signer}
  alias Portal.Test.FakeGcp

  @now ~U[2027-01-01 00:00:00Z]

  defp days(n), do: DateTime.add(@now, n, :day)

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

    test "a KMS error of the past hour warns; an older one does not", c do
      tiered!(c, [{c.s1, "active"}])
      FakeGcp.fail(c.fake, ":asymmetricSign", [{:status, 400}])
      assert {:error, _} = Signer.Kms.sign(@s1, "message")

      assert {:warning, "last KMS error at " <> _} =
               kms = Enum.find(Health.status().problems, &match?({:warning, "last KMS" <> _}, &1))

      refute elem(kms, 1) =~ "Bearer"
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
  end
end
