defmodule Portal.Precompiled.OfflineTest do
  use ExUnit.Case, async: true
  alias Portal.Precompiled.{Envelope, Keys, Offline}

  @moduletag :tmp_dir

  @manifest ~s({"format":3,"versions":{}})

  setup %{tmp_dir: dir} do
    key = Keys.generate()
    root = signed_root(1, ~U[2030-01-01 00:00:00Z], [key], [key])
    File.write!(Path.join(dir, "root.json"), root)
    File.mkdir_p!(Path.join(dir, "manifests"))
    File.write!(Path.join(dir, "manifests/recon.json"), @manifest)
    sha = sha256(@manifest)
    write_batch!(dir, key, %{"manifests" => %{"recon" => sha}})
    %{key: key, sha: sha, trusted: root}
  end

  describe "check_bundle/2" do
    test "a verified bundle yields its batch payload", %{tmp_dir: dir, sha: sha, trusted: t} do
      assert {:ok, %{batch: %{"manifests" => %{"recon" => ^sha}}, root: %{"version" => 1}}} =
               Offline.check_bundle(dir, t)
    end

    test "a manifest that does not hash to the batch's sha is refused",
         %{tmp_dir: dir, trusted: t} do
      File.write!(Path.join(dir, "manifests/recon.json"), ~s({"format":3}))
      assert {:error, "manifest recon does not match the batch"} = Offline.check_bundle(dir, t)
    end

    test "a batch signed by another key is refused", %{tmp_dir: dir, trusted: t} do
      other = Keys.generate()
      write_batch!(dir, other, %{"manifests" => %{}})

      assert {:error, "batch.json does not verify under the trusted root"} =
               Offline.check_bundle(dir, t)
    end

    test "a forged self-signed root in the bundle is refused", %{tmp_dir: dir, trusted: t} do
      # The attacker brings a root, batch and manifests that all agree with
      # each other; only the trusted root can tell them apart.
      evil = Keys.generate()

      File.write!(
        Path.join(dir, "root.json"),
        signed_root(2, ~U[2030-01-01 00:00:00Z], [evil], [evil])
      )

      write_batch!(dir, evil, %{"manifests" => %{"recon" => sha256(@manifest)}})

      assert {:error, "bundle root.json does not chain from the trusted root"} =
               Offline.check_bundle(dir, t)
    end

    test "a forged root of the trusted version is refused", %{tmp_dir: dir, trusted: t} do
      evil = Keys.generate()

      File.write!(
        Path.join(dir, "root.json"),
        signed_root(1, ~U[2030-01-01 00:00:00Z], [evil], [evil])
      )

      write_batch!(dir, evil, %{"manifests" => %{"recon" => sha256(@manifest)}})

      assert {:error, "bundle root.json does not match the trusted root"} =
               Offline.check_bundle(dir, t)
    end

    test "a newer root signed by its own keys only does not chain", %{tmp_dir: dir, trusted: t} do
      next = Keys.generate()

      File.write!(
        Path.join(dir, "root.json"),
        signed_root(2, ~U[2030-01-01 00:00:00Z], [next], [next])
      )

      assert {:error, "bundle root.json does not chain from the trusted root"} =
               Offline.check_bundle(dir, t)
    end

    test "a newer bundle root that follows means the trusted root is stale, and is refused",
         %{tmp_dir: dir, key: key, trusted: t} do
      next = Keys.generate()

      File.write!(
        Path.join(dir, "root.json"),
        signed_root(2, ~U[2030-01-01 00:00:00Z], [next], [key, next])
      )

      assert {:error,
              "bundle root.json is version 2, newer than the trusted root (1): " <>
                "pass the current root.json as --root"} = Offline.check_bundle(dir, t)
    end

    test "a stale trusted root: a root forged by a key it still lists signs nothing",
         %{tmp_dir: dir} do
      # v1 trusts k_old; v2 (current) replaced it. Whoever kept k_old forges a
      # v99 that follows v1, delegates the real offline key, and signs a batch.
      k_old = Keys.generate()
      offline = Keys.generate()
      v1 = root_env(1, %{root: [k_old], batch: [k_old]}, [k_old])

      v99 =
        root_env(99, %{root: [k_old], batch: [k_old], offline: [offline]}, [k_old])

      File.write!(Path.join(dir, "root.json"), v99)
      write_batch!(dir, k_old, %{"manifests" => %{"recon" => sha256(@manifest)}})

      # The bundle root follows v1, so v1 is stale: refused outright.
      assert {:error, "bundle root.json is version 99, newer than the trusted root (1): " <> _} =
               Offline.check_bundle(dir, v1)
    end

    test "a forged root that follows a revoked root does not follow the current one",
         %{tmp_dir: dir} do
      k_old = Keys.generate()
      k_new = Keys.generate()
      offline = Keys.generate()
      v2 = root_env(2, %{root: [k_new], batch: [k_new], offline: [offline]}, [k_old, k_new])
      v99 = root_env(99, %{root: [k_old], batch: [k_old], offline: [offline]}, [k_old])
      File.write!(Path.join(dir, "root.json"), v99)
      write_batch!(dir, k_old, %{"manifests" => %{"recon" => sha256(@manifest)}})

      assert {:error, "bundle root.json does not chain from the trusted root"} =
               Offline.check_bundle(dir, v2)
    end

    test "a newer root signed only by the batch-role key does not chain", %{tmp_dir: dir} do
      r = Keys.generate()
      b = Keys.generate()
      trusted = root_env(1, %{root: [r], batch: [b]}, [r])
      next = Keys.generate()

      File.write!(
        Path.join(dir, "root.json"),
        root_env(2, %{root: [next], batch: [b]}, [b, next])
      )

      assert {:error, "bundle root.json does not chain from the trusted root"} =
               Offline.check_bundle(dir, trusted)
    end

    test "a batch signed only by the root-role key is refused", %{tmp_dir: dir} do
      r = Keys.generate()
      b = Keys.generate()
      trusted = root_env(1, %{root: [r], batch: [b]}, [r])
      File.write!(Path.join(dir, "root.json"), trusted)
      write_batch!(dir, r, %{"manifests" => %{"recon" => sha256(@manifest)}})

      assert {:error, "batch.json does not verify under the trusted root"} =
               Offline.check_bundle(dir, trusted)

      write_batch!(dir, b, %{"manifests" => %{"recon" => sha256(@manifest)}})
      assert {:ok, _} = Offline.check_bundle(dir, trusted)
    end

    # A batch an older release signed names documents of a retired shape in
    # `manifests` and carries `manifests_v2`; no client reads an offline
    # document made from it, which can never be withdrawn.
    test "a batch that still carries manifests_v2 is refused",
         %{tmp_dir: dir, key: key, sha: sha, trusted: t} do
      write_batch!(dir, key, %{"manifests" => %{"recon" => sha}, "manifests_v2" => %{}})

      assert {:error, "batch.json is from a portal before the single manifest format"} =
               Offline.check_bundle(dir, t)
    end

    test "a held manifest whose format is not 3 is refused",
         %{tmp_dir: dir, key: key, trusted: t} do
      for bytes <- [
            ~s({"versions":{"1.0.0":{"pure_elixir":{"ebin":[],"priv":[]}}}}),
            ~s({"format":1,"versions":{}}),
            ~s({"format":2,"versions":{}}),
            ~s({"format":4,"versions":{}}),
            ~s({"format":"3","versions":{}}),
            ~s({"format":3.0,"versions":{}}),
            "not json"
          ] do
        File.write!(Path.join(dir, "manifests/recon.json"), bytes)
        write_batch!(dir, key, %{"manifests" => %{"recon" => sha256(bytes)}})

        assert {:error, "manifest recon is not a manifest of format 3"} =
                 Offline.check_bundle(dir, t),
               bytes
      end
    end

    test "a bundle root older than the trusted root is refused", %{tmp_dir: dir, key: key} do
      trusted = signed_root(2, ~U[2030-01-01 00:00:00Z], [key], [key])

      assert {:error, "bundle root.json version 1 is older than the trusted root (2)"} =
               Offline.check_bundle(dir, trusted)
    end

    test "a trusted root that does not verify under itself is refused", %{tmp_dir: dir, key: key} do
      other = Keys.generate()
      payload = Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2030-01-01 00:00:00Z])
      bad = JSON.encode!(Envelope.sign_legacy(payload, [{other.keyid, other.private}]))

      assert {:error, "the trusted root does not verify under itself"} =
               Offline.check_bundle(dir, bad)
    end

    test "only the manifests present in the bundle are kept", %{
      tmp_dir: dir,
      key: key,
      sha: sha,
      trusted: t
    } do
      write_batch!(dir, key, %{
        "manifests" => %{"recon" => sha, "jason" => String.duplicate("a", 64)}
      })

      assert {:ok, %{batch: batch}} = Offline.check_bundle(dir, t)
      assert batch["manifests"] == %{"recon" => sha}
    end

    test "a package name that is not a plain name is never read", %{
      tmp_dir: dir,
      key: key,
      sha: sha,
      trusted: t
    } do
      File.write!(Path.join(dir, "outside.json"), @manifest)

      write_batch!(dir, key, %{
        "manifests" => %{"recon" => sha, "../../outside" => sha256(@manifest)}
      })

      assert {:ok, %{batch: %{"manifests" => kept}}} = Offline.check_bundle(dir, t)
      assert kept == %{"recon" => sha}
    end

    test "a bundle that holds none of the batch's manifests is refused",
         %{tmp_dir: dir, trusted: t} do
      File.rm!(Path.join(dir, "manifests/recon.json"))

      assert {:error, "the bundle holds none of the batch's manifests"} =
               Offline.check_bundle(dir, t)
    end

    test "an expired batch still yields its manifests", %{
      tmp_dir: dir,
      key: key,
      sha: sha,
      trusted: t
    } do
      write_batch!(dir, key, %{"manifests" => %{"recon" => sha}}, "2020-01-08T00:00:00Z")

      assert {:ok, %{batch: %{"manifests" => %{"recon" => ^sha}}}} =
               Offline.check_bundle(dir, t)
    end

    test "a missing root.json is refused", %{tmp_dir: dir, trusted: t} do
      File.rm!(Path.join(dir, "root.json"))

      assert {:error, "bundle root.json is missing or not an envelope"} =
               Offline.check_bundle(dir, t)
    end
  end

  describe "tiered trusted root" do
    import Portal.PrecompiledTrust,
      only: [tiered_bundle!: 1, tiered_bundle!: 2, sign_kind: 3, p256_key: 0, key: 0]

    test "the bundle's batch verifies through keys/signing.json; offline.json is signed with the offline prefix",
         c do
      %{dir: bundle, trusted: trusted, offline_key: o, sha: sha} = tiered_bundle!(c)

      assert {:ok, %{batch: batch, root: root, signing_keys: %{version: 1}}} =
               Offline.check_bundle(bundle, trusted)

      assert batch["manifests"] == %{"recon" => sha}
      body = Offline.payload(batch, 1_800_000_000, DateTime.utc_now())
      env = sign_kind(body, [o], :offline)
      assert {:ok, %{"kind" => "offline"}} = Offline.verify(env, root)
      assert {:error, _} = Offline.verify(sign_kind(body, [o], :none), root)
      assert {:error, _} = Offline.verify(sign_kind(body, [o], :batch), root)
    end

    test "no keys/signing.json in the bundle: refused", c do
      %{dir: bundle, trusted: trusted} = tiered_bundle!(c)
      File.rm!(Path.join(bundle, "keys/signing.json"))

      assert {:error, "bundle keys/signing.json is missing"} =
               Offline.check_bundle(bundle, trusted)
    end

    test "a list the intermediate key does not sign is refused", c do
      for opts <- [[list_signers: [p256_key()]], [list_signers: []]] do
        %{dir: bundle, trusted: trusted} = tiered_bundle!(c, opts)

        assert {:error,
                "bundle keys/signing.json does not verify under the trusted root's intermediate role"} =
                 Offline.check_bundle(bundle, trusted)
      end

      %{dir: bundle, trusted: trusted} = tiered_bundle!(c)
      File.write!(Path.join(bundle, "keys/signing.json"), "not json")

      assert {:error,
              "bundle keys/signing.json does not verify under the trusted root's intermediate role"} =
               Offline.check_bundle(bundle, trusted)
    end

    test "a list signed over another prefix is refused", c do
      %{dir: bundle, trusted: trusted, i1: i1} = tiered_bundle!(c)
      list = bundle |> Path.join("keys/signing.json") |> File.read!() |> JSON.decode!()
      {:ok, payload} = Base.url_decode64(list["payload"], padding: false)

      for kind <- [:none, :root, :batch] do
        File.write!(
          Path.join(bundle, "keys/signing.json"),
          JSON.encode!(sign_kind(payload, [i1], kind))
        )

        assert {:error, "bundle keys/signing.json does not verify" <> _} =
                 Offline.check_bundle(bundle, trusted)
      end
    end

    test "a list below the trusted root's min_signing_keys_version is refused", c do
      %{dir: bundle, trusted: trusted} = tiered_bundle!(c, min: 2, list_version: 1)

      assert {:error,
              "bundle keys/signing.json version 1 is below the trusted root's " <>
                "min_signing_keys_version 2"} = Offline.check_bundle(bundle, trusted)

      %{dir: bundle, trusted: trusted} = tiered_bundle!(c, min: 2, list_version: 2)
      assert {:ok, _} = Offline.check_bundle(bundle, trusted)
    end

    test "a batch not signed over the batch prefix by a usable list key is refused", c do
      other = p256_key()

      cases = [
        # unprefixed, as a legacy batch key signs
        [batch_kind: :none],
        [batch_kind: :signing_keys],
        [batch_kind: :offline],
        # a key the list does not name
        [batch_signers: [other]],
        # revoked, or of no known status
        [list_keys: [{other, "revoked"}], batch_signers: [other]],
        [list_keys: [{other, nil}], batch_signers: [other]],
        [list_keys: [{other, "retiring"}], batch_signers: [other]],
        [batch_signers: []]
      ]

      for opts <- cases do
        %{dir: bundle, trusted: trusted} = tiered_bundle!(c, opts)

        assert {:error, "batch.json does not verify under the trusted root"} =
                 Offline.check_bundle(bundle, trusted),
               inspect(opts)
      end
    end

    test "a key the root names in a role never signs a batch, even listed active", c do
      %{dir: bundle, trusted: trusted, i1: i1, s1: s1} = tiered_bundle!(c)
      # Re-sign the bundle with a list naming the intermediate key active.
      list =
        Portal.PrecompiledTrust.list_envelope(
          %{
            version: 1,
            issued: DateTime.add(DateTime.utc_now(), -60),
            expires: DateTime.add(DateTime.utc_now(), 30, :day),
            keys: [{s1, "active"}, {i1, "active"}]
          },
          [i1]
        )

      File.write!(Path.join(bundle, "keys/signing.json"), list)
      batch = bundle |> Path.join("batch.json") |> File.read!() |> JSON.decode!()
      {:ok, payload} = Base.url_decode64(batch["payload"], padding: false)
      File.write!(Path.join(bundle, "batch.json"), JSON.encode!(sign_kind(payload, [i1], :batch)))

      assert {:error, "batch.json does not verify under the trusted root"} =
               Offline.check_bundle(bundle, trusted)
    end

    test "list and batch expiry play no part in check_bundle", c do
      past = DateTime.add(DateTime.utc_now(), -40, :day)

      %{dir: bundle, trusted: trusted} =
        tiered_bundle!(c,
          list_issued: past,
          list_expires: DateTime.add(past, 30, :day),
          issued: past
        )

      assert {:ok, %{signing_keys: %{version: 1}}} = Offline.check_bundle(bundle, trusted)
    end

    test "an offline key another role names verifies no offline document" do
      [ra, o] = [key(), key()]
      i1 = p256_key()
      now = DateTime.utc_now()

      trusted =
        Portal.PrecompiledTrust.tiered_root_envelope(
          %{
            version: 1,
            expires: DateTime.add(now, 365, :day),
            root: [ra],
            intermediate: [i1],
            offline: [o, ra, i1]
          },
          [ra]
        )

      {:ok, root, _} = Portal.Precompiled.Root.verify_self(trusted)
      body = Offline.payload(%{"manifests" => %{}}, 1, now)
      assert {:ok, _} = Offline.verify(sign_kind(body, [o], :offline), root)

      for k <- [ra, i1] do
        assert {:error, "offline.json does not verify under the root's offline role"} =
                 Offline.verify(sign_kind(body, [k], :offline), root)
      end
    end

    test "a batch with manifests_v2 is refused as under a legacy root", c do
      %{dir: bundle, trusted: trusted, s1: s1, sha: sha} = tiered_bundle!(c)

      payload =
        JSON.encode!(%{
          "version" => 1,
          "sequence" => 1,
          "issued" => DateTime.to_iso8601(DateTime.utc_now()),
          "expires" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 1, :day)),
          "manifests" => %{"recon" => sha},
          "manifests_v2" => %{}
        })

      File.write!(Path.join(bundle, "batch.json"), JSON.encode!(sign_kind(payload, [s1], :batch)))

      assert {:error, "batch.json is from a portal before the single manifest format"} =
               Offline.check_bundle(bundle, trusted)
    end
  end

  test "legacy trusted root: unchanged (unprefixed, batch role)", c do
    %{dir: bundle, trusted: trusted, b1: b1, sha: sha} = Portal.PrecompiledTrust.legacy_bundle!(c)

    assert {:ok, %{batch: %{"manifests" => %{"recon" => ^sha}}} = result} =
             Offline.check_bundle(bundle, trusted)

    refute Map.get(result, :signing_keys)

    # A batch signed over the batch prefix does not count under a legacy root.
    batch = bundle |> Path.join("batch.json") |> File.read!() |> JSON.decode!()
    {:ok, payload} = Base.url_decode64(batch["payload"], padding: false)

    File.write!(
      Path.join(bundle, "batch.json"),
      JSON.encode!(Portal.PrecompiledTrust.sign_kind(payload, [b1], :batch))
    )

    assert {:error, "batch.json does not verify under the trusted root"} =
             Offline.check_bundle(bundle, trusted)
  end

  test "legacy trusted root: a stray keys/signing.json is never read", c do
    %{dir: bundle, trusted: trusted, sha: sha} = Portal.PrecompiledTrust.legacy_bundle!(c)
    %{dir: tiered} = Portal.PrecompiledTrust.tiered_bundle!(c)
    File.mkdir_p!(Path.join(bundle, "keys"))

    for body <- [File.read!(Path.join(tiered, "keys/signing.json")), "not json"] do
      File.write!(Path.join(bundle, "keys/signing.json"), body)

      assert {:ok, %{batch: %{"manifests" => %{"recon" => ^sha}}, signing_keys: nil}} =
               Offline.check_bundle(bundle, trusted)
    end
  end

  test "legacy root: an offline document signed with the offline prefix is refused", c do
    %{trusted: trusted, o: o, sha: sha} = Portal.PrecompiledTrust.legacy_bundle!(c)
    {:ok, root, _} = Portal.Precompiled.Root.verify_self(trusted)
    body = Offline.payload(%{"manifests" => %{"recon" => sha}}, 1, DateTime.utc_now())

    assert {:ok, _} = Offline.verify(Portal.PrecompiledTrust.sign_kind(body, [o], :none), root)

    assert {:error, "offline.json does not verify under the root's offline role"} =
             Offline.verify(Portal.PrecompiledTrust.sign_kind(body, [o], :offline), root)
  end

  describe "payload/3" do
    test "the offline payload has no expiry and names the batch's manifests", %{sha: sha} do
      doc =
        Offline.payload(
          %{"manifests" => %{"recon" => sha}, "content" => ["https://cdn.example"]},
          1_762_646_400,
          ~U[2026-11-09 00:00:00Z]
        )
        |> JSON.decode!()

      assert doc["kind"] == "offline"
      assert doc["version"] == 1
      assert doc["sequence"] == 1_762_646_400
      assert doc["issued"] == "2026-11-09T00:00:00Z"
      refute Map.has_key?(doc, "expires")
      assert doc["manifests"] == %{"recon" => sha}
      assert Map.keys(doc) |> Enum.sort() == ~w(issued kind manifests sequence version)
    end
  end

  describe "verify/2" do
    setup %{key: key} do
      offline = Keys.generate()
      root = root_map(2, "2020-01-01T00:00:00Z", key, offline)
      %{offline: offline, root: root}
    end

    test "an offline document signed by the offline role verifies, even under an expired root",
         %{offline: offline, root: root, sha: sha} do
      env = offline_env(offline, sha)

      assert {:ok, %{"kind" => "offline", "manifests" => %{"recon" => ^sha}}} =
               Offline.verify(env, root)
    end

    test "an offline document signed by the online key is refused",
         %{key: key, root: root, sha: sha} do
      env = offline_env(key, sha)

      assert {:error, "offline.json does not verify under the root's offline role"} =
               Offline.verify(env, root)
    end

    test "a root without an offline role verifies no offline document",
         %{key: key, offline: offline, sha: sha} do
      root =
        JSON.decode!(
          Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2030-01-01 00:00:00Z])
        )

      assert {:error, "the root has no offline role"} =
               Offline.verify(offline_env(offline, sha), root)
    end

    test "a signed document of another kind is refused", %{offline: offline, root: root} do
      env =
        Envelope.sign_legacy(JSON.encode!(%{"kind" => "batch"}), [
          {offline.keyid, offline.private}
        ])

      assert {:error, "offline.json is not an offline document"} = Offline.verify(env, root)
    end
  end

  defp offline_env(key, sha) do
    payload = Offline.payload(%{"manifests" => %{"recon" => sha}}, 1, ~U[2026-11-09 00:00:00Z])
    Envelope.sign_legacy(payload, [{key.keyid, key.private}])
  end

  defp root_map(version, expires, online, offline) do
    {:ok, exp, 0} = DateTime.from_iso8601(expires)

    Portal.PrecompiledTrust.payload(%{
      version: version,
      expires: exp,
      keys: [{online.keyid, online.public}, {offline.keyid, offline.public}],
      roles: %{
        "root" => {[online.keyid], 1},
        "batch" => {[online.keyid], 1},
        "offline" => {[offline.keyid], 1}
      }
    })
    |> JSON.decode!()
  end

  # A root envelope whose root and batch roles name `role_keys`, signed by `signers`.
  defp signed_root(version, expires, role_keys, signers) do
    ids = Enum.map(role_keys, & &1.keyid)

    payload =
      Portal.PrecompiledTrust.payload(%{
        version: version,
        expires: expires,
        keys: Enum.map(role_keys, &{&1.keyid, &1.public}),
        roles: %{"root" => {ids, 1}, "batch" => {ids, 1}}
      })

    JSON.encode!(Envelope.sign_legacy(payload, Enum.map(signers, &{&1.keyid, &1.private})))
  end

  # A root envelope with a key set per role (`root`, `batch`, `offline` when
  # given), signed by `signers`.
  defp root_env(version, roles, signers) do
    keys = roles |> Map.values() |> List.flatten() |> Enum.uniq_by(& &1.keyid)

    payload =
      Portal.PrecompiledTrust.payload(%{
        version: version,
        expires: ~U[2030-01-01 00:00:00Z],
        keys: Enum.map(keys, &{&1.keyid, &1.public}),
        roles:
          Map.new(roles, fn {name, ks} -> {to_string(name), {Enum.map(ks, & &1.keyid), 1}} end)
      })

    JSON.encode!(Envelope.sign_legacy(payload, Enum.map(signers, &{&1.keyid, &1.private})))
  end

  defp write_batch!(dir, key, maps, expires \\ "2026-11-16T00:00:00Z") do
    batch =
      JSON.encode!(
        Map.merge(
          %{
            "version" => 1,
            "sequence" => 7,
            "issued" => "2026-11-09T00:00:00Z",
            "expires" => expires,
            "manifests" => %{}
          },
          maps
        )
      )

    File.write!(
      Path.join(dir, "batch.json"),
      JSON.encode!(Envelope.sign_legacy(batch, [{key.keyid, key.private}]))
    )
  end

  defp sha256(b), do: Base.encode16(:crypto.hash(:sha256, b), case: :lower)
end
