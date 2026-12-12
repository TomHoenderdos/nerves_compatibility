defmodule Portal.Precompiled.HealthTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Health, Keys}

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
    assert {:error, :batch_keys_below_threshold} = Portal.Precompiled.Batches.build_and_sign()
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
end
