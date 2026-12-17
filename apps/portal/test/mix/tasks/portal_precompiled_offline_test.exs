defmodule Mix.Tasks.Portal.PrecompiledOfflineTest do
  use ExUnit.Case, async: false
  alias Mix.Tasks.Portal.Precompiled.{OfflineKeygen, SignOffline}
  alias Portal.Precompiled.{Envelope, Keys, Offline, Root}

  @moduletag :tmp_dir

  @manifest ~s({"format":3,"versions":{}})

  setup %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    online = Keys.generate()
    Keys.write!(Path.join(dir, "signing.key"), online)
    root1 = Portal.PrecompiledTrust.payload(online.keyid, online.public, ~U[2030-01-01 00:00:00Z])
    write_env!(Path.join(dir, "root.json"), root1, [online])
    %{online: online}
  end

  test "keygen, rotate and sign make an offline.json the rotated root verifies",
       %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    assert File.stat!(Path.join(dir, "off/offline.key")).mode |> Bitwise.band(0o777) == 0o600

    rotate!(dir, public)

    env2 = dir |> Path.join("root2.json") |> File.read!() |> JSON.decode!()
    # Chains from root 1: signed by the key root 1's root role names.
    assert {:ok, payload2} = Envelope.verify_legacy(env2, %{online.keyid => online.public}, 1)
    root2 = JSON.decode!(payload2)
    assert root2["version"] == 2
    assert [offline_id] = root2["roles"]["offline"]["keyids"]
    assert root2["roles"]["batch"] == %{"keyids" => [online.keyid], "threshold" => 1}
    assert root2["roles"]["root"] == %{"keyids" => [online.keyid], "threshold" => 1}

    bundle = make_bundle!(dir, online, "root2.json")

    SignOffline.run([
      "--bundle",
      bundle,
      "--key",
      Path.join(dir, "off/offline.key"),
      "--root",
      Path.join(dir, "root2.json")
    ])

    assert_received {:mix_shell, :info, ["offline.json sequence " <> _]}
    {:ok, off_public} = Base.url_decode64(public, padding: false)
    off_env = bundle |> Path.join("offline.json") |> File.read!() |> JSON.decode!()
    assert {:ok, off_payload} = Envelope.verify_legacy(off_env, %{offline_id => off_public}, 1)
    assert %{"kind" => "offline"} = JSON.decode!(off_payload)
    assert {:ok, _} = Offline.verify(off_env, root2)
    # The online key alone does not make an offline document.
    assert {:error, :below_threshold} =
             Envelope.verify_legacy(off_env, %{online.keyid => online.public}, 1)
  end

  test "--root must be the current root: an older one is refused as stale",
       %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    rotate!(dir, public)
    bundle = make_bundle!(dir, online, "root2.json")

    # The bundle's root 2 follows root 1: --root is stale.
    assert_raise Mix.Error,
                 ~r/newer than the trusted root \(1\): pass the current root.json/,
                 fn ->
                   sign!(dir, bundle, "root.json")
                 end

    refute File.exists?(Path.join(bundle, "offline.json"))
  end

  test "an attacker holding a revoked root key gets nothing signed",
       %{tmp_dir: dir, online: k_old} do
    public = keygen!(dir)
    {:ok, off_public} = Base.url_decode64(public, padding: false)
    off_id = Keys.keyid(off_public)
    k_new = Keys.generate()

    # The current root 2 replaced k_old with k_new and delegates the real offline key.
    v2 =
      Portal.PrecompiledTrust.payload(%{
        version: 2,
        expires: ~U[2030-01-01 00:00:00Z],
        keys: [{k_new.keyid, k_new.public}, {off_id, off_public}],
        roles: %{
          "root" => {[k_new.keyid], 1},
          "batch" => {[k_new.keyid], 1},
          "offline" => {[off_id], 1}
        }
      })

    write_env!(Path.join(dir, "root2.json"), v2, [k_old, k_new])

    # The attacker forges v99 after root 1, naming the real offline key, and a batch.
    v99 =
      Portal.PrecompiledTrust.payload(%{
        version: 99,
        expires: ~U[2030-01-01 00:00:00Z],
        keys: [{k_old.keyid, k_old.public}, {off_id, off_public}],
        roles: %{
          "root" => {[k_old.keyid], 1},
          "batch" => {[k_old.keyid], 1},
          "offline" => {[off_id], 1}
        }
      })

    write_env!(Path.join(dir, "v99.json"), v99, [k_old])
    bundle = make_bundle!(dir, k_old, "v99.json")

    # Under the stale root 1, v99 is refused as newer than --root...
    assert_raise Mix.Error, ~r/newer than the trusted root/, fn ->
      sign!(dir, bundle, "root.json")
    end

    # ...and v99 does not follow the current root.
    assert_raise Mix.Error, ~r/does not chain from the trusted root/, fn ->
      sign!(dir, bundle, "root2.json")
    end

    refute File.exists?(Path.join(bundle, "offline.json"))
  end

  test "an expired --root is refused unless allowed, and its offline.json outlives the batch",
       %{tmp_dir: dir, online: online} do
    public = keygen!(dir)

    rotate!(dir, public, expires: DateTime.add(DateTime.utc_now(), -60, :second))

    bundle = make_bundle!(dir, online, "root2.json")

    assert_raise Mix.Error, ~r/--root \(version 2\) expired at .*--allow-expired-root/, fn ->
      sign!(dir, bundle, "root2.json")
    end

    refute File.exists?(Path.join(bundle, "offline.json"))

    SignOffline.run([
      "--bundle",
      bundle,
      "--key",
      Path.join(dir, "off/offline.key"),
      "--root",
      Path.join(dir, "root2.json"),
      "--allow-expired-root"
    ])

    assert_received {:mix_shell, :error, ["warning: --root (version 2) expired at " <> _]}
    {:ok, root2, _} = dir |> Path.join("root2.json") |> File.read!() |> Root.verify_self()
    off_env = bundle |> Path.join("offline.json") |> File.read!() |> JSON.decode!()
    assert {:ok, %{"manifests" => %{"recon" => _}}} = Offline.verify(off_env, root2)
  end

  test "sign_offline refuses a batch issued more than a day ago", %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    rotate!(dir, public)
    issued = DateTime.add(DateTime.utc_now(), -25, :hour)
    bundle = make_bundle!(dir, online, "root2.json", issued)

    assert_raise Mix.Error, ~r/issued more than a day ago/, fn ->
      sign!(dir, bundle, "root2.json")
    end

    refute File.exists?(Path.join(bundle, "offline.json"))
  end

  test "sign_offline refuses to overwrite offline.json, or write through a link",
       %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    rotate!(dir, public)
    bundle = make_bundle!(dir, online, "root2.json")
    sign!(dir, bundle, "root2.json")
    assert_received {:mix_shell, :info, ["signing offline.json sequence " <> _]}
    before = File.read!(Path.join(bundle, "offline.json"))

    assert_raise Mix.Error, ~r/refusing to overwrite/, fn -> sign!(dir, bundle, "root2.json") end
    assert File.read!(Path.join(bundle, "offline.json")) == before

    File.rm!(Path.join(bundle, "offline.json"))
    File.ln_s!(Path.join(dir, "nowhere.json"), Path.join(bundle, "offline.json"))
    assert_raise Mix.Error, ~r/refusing to overwrite/, fn -> sign!(dir, bundle, "root2.json") end
    refute File.exists?(Path.join(dir, "nowhere.json"))
  end

  test "sign_offline refuses a batch issued more than five minutes ahead", %{
    tmp_dir: dir,
    online: online
  } do
    public = keygen!(dir)
    rotate!(dir, public)

    bundle =
      make_bundle!(dir, online, "root2.json", DateTime.add(DateTime.utc_now(), 10, :minute))

    assert_raise Mix.Error, ~r/issued in the future/, fn -> sign!(dir, bundle, "root2.json") end
    refute File.exists?(Path.join(bundle, "offline.json"))

    bundle2 =
      make_bundle!(dir, online, "root2.json", DateTime.add(DateTime.utc_now(), 2, :minute))

    sign!(dir, bundle2, "root2.json")
    assert File.exists?(Path.join(bundle2, "offline.json"))
  end

  test "sign_offline never prints the --key argument", %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    rotate!(dir, public)
    bundle = make_bundle!(dir, online, "root2.json")
    material = Base.url_encode64(online.private, padding: false)
    arg = JSON.encode!(%{"type" => "ed25519", "public" => "x", "private" => material})

    for key <- [arg, Path.join(dir, "secret-name.key")] do
      error =
        assert_raise Mix.Error, fn ->
          SignOffline.run([
            "--bundle",
            bundle,
            "--key",
            key,
            "--root",
            Path.join(dir, "root2.json")
          ])
        end

      assert error.message =~ "cannot read the key file; give a path, or - for stdin"
      refute error.message =~ material
      refute error.message =~ "secret-name"
    end

    assert_raise Mix.Error, ~r/looks like key material/, fn ->
      SignOffline.run(["--bundle", bundle, "--key", arg, "--root", Path.join(dir, "root2.json")])
    end

    refute File.exists?(Path.join(bundle, "offline.json"))
  end

  test "sign_offline needs --root", %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    rotate!(dir, public)
    bundle = make_bundle!(dir, online, "root2.json")

    assert_raise Mix.Error, ~r/--root FILE is required/, fn ->
      SignOffline.run(["--bundle", bundle, "--key", Path.join(dir, "off/offline.key")])
    end

    refute File.exists?(Path.join(bundle, "offline.json"))
  end

  test "sign_offline refuses a bundle whose root is not the trusted one",
       %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    rotate!(dir, public)
    {:ok, off_public} = Base.url_decode64(public, padding: false)

    # A self-signed root that names the real offline key, so the operator's
    # key would sign it; only the trusted root tells it apart.
    evil = Keys.generate()

    forged =
      Portal.PrecompiledTrust.payload(%{
        version: 3,
        expires: ~U[2030-01-01 00:00:00Z],
        keys: [{evil.keyid, evil.public}, {Keys.keyid(off_public), off_public}],
        roles: %{
          "root" => {[evil.keyid], 1},
          "batch" => {[evil.keyid], 1},
          "offline" => {[Keys.keyid(off_public)], 1}
        }
      })

    write_env!(Path.join(dir, "forged.json"), forged, [evil])
    bundle = make_bundle!(dir, evil, "forged.json")

    assert_raise Mix.Error, ~r/does not chain from the trusted root/, fn ->
      SignOffline.run([
        "--bundle",
        bundle,
        "--key",
        Path.join(dir, "off/offline.key"),
        "--root",
        Path.join(dir, "root2.json")
      ])
    end

    refute File.exists?(Path.join(bundle, "offline.json"))
    _ = online
  end

  test "sign_offline refuses a key outside the offline role", %{tmp_dir: dir, online: online} do
    public = keygen!(dir)
    rotate!(dir, public)
    bundle = make_bundle!(dir, online, "root2.json")

    assert_raise Mix.Error, ~r/is not an offline key of the root in use/, fn ->
      SignOffline.run([
        "--bundle",
        bundle,
        "--key",
        Path.join(dir, "signing.key"),
        "--root",
        Path.join(dir, "root2.json")
      ])
    end

    refute File.exists?(Path.join(bundle, "offline.json"))
  end

  test "sign_offline refuses a root without an offline role", %{tmp_dir: dir, online: online} do
    keygen!(dir)
    bundle = make_bundle!(dir, online, "root.json")

    assert_raise Mix.Error, ~r/has no offline role/, fn ->
      SignOffline.run([
        "--bundle",
        bundle,
        "--key",
        Path.join(dir, "off/offline.key"),
        "--root",
        Path.join(dir, "root.json")
      ])
    end
  end

  test "keygen refuses to overwrite an offline key", %{tmp_dir: dir} do
    keygen!(dir)

    assert_raise Mix.Error, ~r/refusing to overwrite/, fn ->
      OfflineKeygen.run(["--out", Path.join(dir, "off")])
    end
  end

  test "keygen refuses a dangling link where offline.key would go", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "off"))
    File.ln_s!(Path.join(dir, "elsewhere.key"), Path.join(dir, "off/offline.key"))

    assert_raise Mix.Error, ~r/refusing to overwrite/, fn ->
      OfflineKeygen.run(["--out", Path.join(dir, "off")])
    end

    refute File.exists?(Path.join(dir, "elsewhere.key"))
  end

  describe "the split root of the key ceremony: offline root keys, one batch key, one offline key" do
    setup %{tmp_dir: dir} do
      [ra, rb, b1, o] = for _ <- 1..4, do: Keys.generate()
      now = DateTime.utc_now()

      root2 =
        Portal.PrecompiledTrust.root_payload(%{
          version: 2,
          issued: now,
          expires: DateTime.add(now, 365, :day),
          root: [ra, rb],
          batch: [b1],
          offline: [o]
        })

      write_env!(Path.join(dir, "split.json"), root2, [ra])
      Keys.write!(Path.join(dir, "o.key"), o)
      %{ra: ra, b1: b1, o: o}
    end

    test "the offline key, read from stdin, signs an offline.json the split root verifies",
         %{tmp_dir: dir, b1: b1, o: o} do
      bundle = make_bundle!(dir, b1, "split.json")

      ExUnit.CaptureIO.capture_io(File.read!(Path.join(dir, "o.key")), fn ->
        SignOffline.run([
          "--bundle",
          bundle,
          "--key",
          "-",
          "--root",
          Path.join(dir, "split.json")
        ])
      end)

      assert_received {:mix_shell, :info, ["offline.json sequence " <> _]}
      {:ok, root, _} = dir |> Path.join("split.json") |> File.read!() |> Root.verify_self()
      env = bundle |> Path.join("offline.json") |> File.read!() |> JSON.decode!()
      assert {:ok, %{"kind" => "offline"}} = Offline.verify(env, root)
      assert [%{"keyid" => keyid}] = env["signatures"]
      assert keyid == o.keyid
    end

    test "a root key or the batch key is no offline key", %{tmp_dir: dir, ra: ra, b1: b1} do
      for {name, k} <- [ra: ra, b1: b1] do
        Keys.write!(Path.join(dir, "#{name}.key"), k)
        bundle = make_bundle!(dir, b1, "split.json")

        assert_raise Mix.Error, ~r/is not an offline key of the root in use/, fn ->
          SignOffline.run([
            "--bundle",
            bundle,
            "--key",
            Path.join(dir, "#{name}.key"),
            "--root",
            Path.join(dir, "split.json")
          ])
        end

        refute File.exists?(Path.join(bundle, "offline.json"))
      end
    end

    test "stdin that holds no key file is refused before anything is written", %{
      tmp_dir: dir,
      b1: b1
    } do
      bundle = make_bundle!(dir, b1, "split.json")

      assert_raise Mix.Error, ~r/stdin holds no Ed25519 key file/, fn ->
        ExUnit.CaptureIO.capture_io("not a key", fn ->
          SignOffline.run([
            "--bundle",
            bundle,
            "--key",
            "-",
            "--root",
            Path.join(dir, "split.json")
          ])
        end)
      end

      refute File.exists?(Path.join(bundle, "offline.json"))
    end
  end

  describe "a tiered --root" do
    import Portal.PrecompiledTrust, only: [tiered_bundle!: 1, tiered_bundle!: 2]

    test "offline.json is signed over the offline prefix, never unprefixed", c do
      b = tiered_bundle!(c)
      sign_tiered!(c, b)

      assert_received {:mix_shell, :info, ["offline.json sequence " <> _]}
      env = b.dir |> Path.join("offline.json") |> File.read!() |> JSON.decode!()
      keys = %{b.o.keyid => {:ed25519, b.o.public}}

      assert {:ok, payload, [_]} = Envelope.verify(env, Envelope.prefix(:offline), keys, 1)
      assert %{"kind" => "offline", "manifests" => %{"recon" => _}} = JSON.decode!(payload)

      assert {:error, :below_threshold} =
               Envelope.verify_legacy(env, %{b.o.keyid => b.o.public}, 1)

      {:ok, root, _} = Root.verify_self(b.trusted)
      assert {:ok, %{"kind" => "offline"}} = Offline.verify(env, root)
    end

    test "the offline key from stdin signs under a tiered root", c do
      b = tiered_bundle!(c)
      root = Path.join(c.tmp_dir, "trusted.json")
      File.write!(root, b.trusted)
      key = Path.join(c.tmp_dir, "stdin.key")
      Keys.write!(key, b.o)

      ExUnit.CaptureIO.capture_io(File.read!(key), fn ->
        SignOffline.run(["--bundle", b.dir, "--key", "-", "--root", root])
      end)

      env = b.dir |> Path.join("offline.json") |> File.read!() |> JSON.decode!()
      keys = %{b.o.keyid => {:ed25519, b.o.public}}
      assert {:ok, _, _} = Envelope.verify(env, Envelope.prefix(:offline), keys, 1)
    end

    test "a bundle without keys/signing.json is refused, nothing written", c do
      b = tiered_bundle!(c)
      File.rm!(Path.join(b.dir, "keys/signing.json"))

      assert_raise Mix.Error, "bundle keys/signing.json is missing", fn -> sign_tiered!(c, b) end
      refute File.exists?(Path.join(b.dir, "offline.json"))
    end

    test "a signing key list expired by the signer's clock is refused, nothing written", c do
      past = DateTime.add(DateTime.utc_now(), -31, :day)
      b = tiered_bundle!(c, list_issued: past, list_expires: DateTime.add(past, 30, :day))

      assert_raise Mix.Error, ~r/^bundle keys\/signing.json \(version 1\) expired at /, fn ->
        sign_tiered!(c, b)
      end

      refute File.exists?(Path.join(b.dir, "offline.json"))
    end

    test "a signing key list issued more than five minutes ahead is refused", c do
      ahead = DateTime.add(DateTime.utc_now(), 10, :minute)
      b = tiered_bundle!(c, list_issued: ahead)

      assert_raise Mix.Error, ~r/keys\/signing.json \(version 1\) was issued in the future/, fn ->
        sign_tiered!(c, b)
      end

      refute File.exists?(Path.join(b.dir, "offline.json"))

      b2 = tiered_bundle!(c, list_issued: DateTime.add(DateTime.utc_now(), 2, :minute))
      sign_tiered!(c, b2)
      assert File.exists?(Path.join(b2.dir, "offline.json"))
    end

    test "a signing key list that expires more than 35 days ahead is refused", c do
      now = DateTime.utc_now()

      for {issued, expires} <- [
            {DateTime.add(now, -60), DateTime.add(now, 40, :day)},
            {DateTime.add(now, -10, :day), DateTime.add(now, 26, :day)},
            # issued a little ahead: within 35 days of issued, beyond 35 days of now
            {DateTime.add(now, 120), DateTime.add(now, 35 * 86_400 + 120)}
          ] do
        b = tiered_bundle!(c, list_issued: issued, list_expires: expires)

        assert_raise Mix.Error, ~r/keys\/signing.json \(version 1\) expires too far ahead/, fn ->
          sign_tiered!(c, b)
        end

        refute File.exists?(Path.join(b.dir, "offline.json"))
      end

      b =
        tiered_bundle!(c,
          list_issued: DateTime.add(now, -5, :day),
          list_expires: DateTime.add(now, 29, :day)
        )

      sign_tiered!(c, b)
      assert File.exists?(Path.join(b.dir, "offline.json"))
    end

    test "the batch's own checks still apply: a day-old batch is refused", c do
      b = tiered_bundle!(c, issued: DateTime.add(DateTime.utc_now(), -25, :hour))

      assert_raise Mix.Error, ~r/issued more than a day ago/, fn -> sign_tiered!(c, b) end
      refute File.exists?(Path.join(b.dir, "offline.json"))
    end
  end

  defp sign_tiered!(c, b, args \\ []) do
    key = Path.join(c.tmp_dir, "o-#{System.unique_integer([:positive])}.key")
    Keys.write!(key, b.o)
    root = Path.join(c.tmp_dir, "trusted-#{System.unique_integer([:positive])}.json")
    File.write!(root, b.trusted)
    SignOffline.run(["--bundle", b.dir, "--key", key, "--root", root | args])
  end

  defp keygen!(dir) do
    OfflineKeygen.run(["--out", Path.join(dir, "off")])
    assert_received {:mix_shell, :info, ["public: " <> public]}
    public
  end

  # Root version 2 of the test chain: root 1's keys and roles plus an
  # offline role naming `public`, signed by the online key, as the ceremony
  # would sign it (ops/precompiled-root.exs draft --offline-key).
  defp rotate!(dir, public, opts \\ []) do
    {:ok, root1, _} = dir |> Path.join("root.json") |> File.read!() |> Root.verify_self()
    online = Keys.read(Path.join(dir, "signing.key")) |> elem(1)
    {:ok, off} = Base.url_decode64(public, padding: false)
    off_id = Keys.keyid(off)
    expires = Keyword.get(opts, :expires, DateTime.add(DateTime.utc_now(), 365, :day))

    payload =
      Portal.PrecompiledTrust.payload(%{
        version: root1["version"] + 1,
        expires: expires,
        keys: [{online.keyid, online.public}, {off_id, off}],
        roles: %{
          "root" => {[online.keyid], 1},
          "batch" => {[online.keyid], 1},
          "offline" => {[off_id], 1}
        }
      })

    write_env!(Path.join(dir, "root2.json"), payload, [online])
  end

  defp sign!(dir, bundle, root_file) do
    SignOffline.run([
      "--bundle",
      bundle,
      "--key",
      Path.join(dir, "off/offline.key"),
      "--root",
      Path.join(dir, root_file)
    ])
  end

  defp write_env!(path, payload, signers) do
    File.write!(
      path,
      JSON.encode!(Envelope.sign_legacy(payload, Enum.map(signers, &{&1.keyid, &1.private})))
    )
  end

  # A bundle: the named root as root.json, a batch signed by `key`, one manifest.
  defp make_bundle!(dir, key, root_file, issued \\ DateTime.utc_now()) do
    b = Path.join(dir, "bundle")
    File.mkdir_p!(Path.join(b, "manifests"))
    File.cp!(Path.join(dir, root_file), Path.join(b, "root.json"))
    File.write!(Path.join(b, "manifests/recon.json"), @manifest)
    sha = Base.encode16(:crypto.hash(:sha256, @manifest), case: :lower)

    batch =
      JSON.encode!(%{
        "version" => 1,
        "sequence" => 1,
        "issued" => DateTime.to_iso8601(issued),
        "expires" => DateTime.to_iso8601(DateTime.add(issued, 24, :hour)),
        "manifests" => %{"recon" => sha}
      })

    write_env!(Path.join(b, "batch.json"), batch, [key])
    b
  end
end
