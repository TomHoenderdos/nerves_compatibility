defmodule Portal.Ops.PrecompiledRootScriptTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  import ExUnit.CaptureIO
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Envelope, Keys, PublicKey, Root}

  @script Path.expand("../../../../ops/precompiled-root.exs", __DIR__)
  @prod_roots Path.expand("../../priv/precompiled/roots", __DIR__)

  # Loaded while this file compiles, so the calls below name a defined module.
  System.put_env("PRECOMPILED_ROOT_LIB", "1")
  Code.require_file(@script)
  System.delete_env("PRECOMPILED_ROOT_LIB")

  # Runs a command as `elixir ops/precompiled-root.exs` would, minus the
  # network guard: %{code, out, err}.
  def run(args, input \\ "") do
    parent = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(input, fn -> send(parent, {:code, PrecompiledRoot.run(args)}) end)
        send(parent, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    %{code: code, out: out, err: err}
  end

  def year_from(now), do: DateTime.add(now, 365, :day)
  def now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  # v1 like production's (no issued), signed by k1.
  def v1(k1, expires \\ nil),
    do:
      root_envelope(
        %{
          version: 1,
          expires: expires || year_from(now()),
          root: [k1],
          batch: [k1],
          issued: false
        },
        [k1]
      )

  def v2(ra, b1, signers, extra \\ %{}) do
    n = now()

    root_envelope(
      Map.merge(%{version: 2, issued: n, expires: year_from(n), root: [ra], batch: [b1]}, extra),
      signers
    )
  end

  # ExUnit's tmp_dir lies inside this repository's work tree, where keygen
  # refuses to write: a key file goes outside every repository.
  def outside_git_dir! do
    dir = Path.join(System.tmp_dir!(), "precompiled-root-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  def chain_dir!(dir, envelopes) do
    roots = Path.join(dir, "roots-#{System.unique_integer([:positive])}")
    File.mkdir_p!(roots)

    envelopes
    |> Enum.with_index(1)
    |> Enum.each(fn {b, n} -> File.write!(Path.join(roots, "#{n}.json"), b) end)

    roots
  end

  def private_b64(k), do: Base.url_encode64(k.private, padding: false)

  def b64(b), do: Base.url_encode64(b, padding: false)

  # A key file as the script reads it on stdin, for either key type.
  def private_json(%{type: "ecdsa-p256-sha256"} = k),
    do: JSON.encode!(%{"type" => k.type, "public" => b64(k.public), "private" => b64(k.private)})

  def private_json(k),
    do:
      JSON.encode!(%{"type" => "ed25519", "public" => b64(k.public), "private" => b64(k.private)})

  describe "conventions shared with the portal" do
    test "keyid, envelope and verification are the portal's" do
      k = Keys.generate()
      payload = ~s({"version":7})
      assert PrecompiledRoot.keyid(k.public) == Keys.keyid(k.public)

      assert PrecompiledRoot.envelope(payload, [k]) ==
               Envelope.sign_legacy(payload, [{k.keyid, k.private}])

      env = Envelope.sign_legacy(payload, [{k.keyid, k.private}])

      assert PrecompiledRoot.verify(env, %{k.keyid => k.public}, 1) ==
               Envelope.verify_legacy(env, %{k.keyid => k.public}, 1)

      root = v1(k)
      {:ok, portal_root, bytes} = Root.verify_self(root)
      assert {:ok, ^portal_root, ^bytes} = PrecompiledRoot.self_verify(JSON.decode!(root))
    end
  end

  describe "keygen" do
    test "writes a 0600 key file and prints only its public half" do
      path = Path.join(outside_git_dir!(), "ra.key")
      %{code: 0, out: out} = run(["keygen", "--out", path])
      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
      assert {:ok, key} = Keys.read(path)
      assert out =~ "keyid:  #{key.keyid}"
      assert out =~ "public: #{Base.url_encode64(key.public, padding: false)}"
      refute out =~ private_b64(key)
    end

    test "refuses to overwrite, and refuses a path inside a git work tree", %{tmp_dir: dir} do
      path = Path.join(dir, "ra.key")
      File.write!(path, "x")
      assert %{code: 1, err: err} = run(["keygen", "--out", path])
      assert err =~ "exists"

      repo = Path.join(dir, "repo")
      File.mkdir_p!(repo)
      {_, 0} = System.cmd("git", ["init", "-q", repo])
      assert %{code: 1, err: err} = run(["keygen", "--out", Path.join(repo, "ra.key")])
      assert err =~ "git work tree"
      refute File.exists?(Path.join(repo, "ra.key"))
    end

    test "refuses a path inside a .git dir", %{tmp_dir: dir} do
      repo = Path.join(dir, "repo3")
      File.mkdir_p!(repo)
      {_, 0} = System.cmd("git", ["init", "-q", repo])
      path = Path.join([repo, ".git", "k.key"])
      assert %{code: 1, err: err} = run(["keygen", "--out", path])
      assert err =~ "git"
      refute File.exists?(path)
    end

    test "fails closed when git is missing or broken" do
      stub = outside_git_dir!()
      File.write!(Path.join(stub, "git"), "#!/bin/sh\nexit 127\n")
      File.chmod!(Path.join(stub, "git"), 0o755)
      path = Path.join(outside_git_dir!(), "k.key")

      for dirs <- [stub, Path.join(stub, "empty")] do
        old = System.get_env("PATH")
        System.put_env("PATH", dirs)

        try do
          assert %{code: 1, err: err} = run(["keygen", "--out", path])
          assert err =~ "cannot tell whether"
        after
          System.put_env("PATH", old)
        end

        refute File.exists?(path)
      end
    end

    test "refuses a path inside a git work tree whose parent dirs do not exist yet",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo2")
      File.mkdir_p!(repo)
      {_, 0} = System.cmd("git", ["init", "-q", repo])
      path = Path.join([repo, "new", "deeper", "ra.key"])
      assert %{code: 1, err: err} = run(["keygen", "--out", path])
      assert err =~ "git work tree"
      refute File.exists?(Path.join(repo, "new"))
    end
  end

  describe "selftest" do
    setup %{tmp_dir: dir} do
      k = Keys.generate()
      path = Path.join(dir, "k.key")
      Keys.write!(path, k)
      %{k: k, path: path}
    end

    test "a key from a file or from stdin signs and verifies", %{k: k, path: path} do
      assert %{code: 0, out: out} = run(["selftest", "--key", path, "--expect-keyid", k.keyid])
      assert out =~ "ok keyid #{k.keyid}"
      assert %{code: 0, out: out} = run(["selftest", "--key", "-"], File.read!(path))
      refute out =~ private_b64(k)
    end

    test "another keyid than expected, or no key at all, fails", %{path: path} do
      assert %{code: 1} =
               run(["selftest", "--key", path, "--expect-keyid", String.duplicate("0", 64)])

      assert %{code: 1, err: err} = run(["selftest", "--key", "-"], "not a key")
      assert err =~ "not an Ed25519 key file"
    end

    test "a key file whose private half does not match its public half fails", %{
      tmp_dir: dir,
      k: k
    } do
      other = Keys.generate()
      path = Path.join(dir, "mixed.key")

      File.write!(
        path,
        JSON.encode!(%{
          "type" => "ed25519",
          "public" => Base.url_encode64(k.public, padding: false),
          "private" => private_b64(other)
        })
      )

      assert %{code: 1} = run(["selftest", "--key", path])
    end
  end

  describe "verify" do
    setup do
      %{k1: Keys.generate(), ra: Keys.generate(), b1: Keys.generate()}
    end

    test "the committed production chain verifies" do
      assert %{code: 0, out: out} = run(["verify", "--dir", @prod_roots])
      assert out =~ "v1 ok (legacy)"
      assert out =~ "v2 ok (legacy)"
    end

    test "v1 -> v2 signed by v1's root key and its own verifies", %{
      tmp_dir: dir,
      k1: k1,
      ra: ra,
      b1: b1
    } do
      roots = chain_dir!(dir, [v1(k1), v2(ra, b1, [k1, ra])])
      assert %{code: 0, out: out} = run(["verify", "--dir", roots])
      assert out =~ "v2 ok"
    end

    test "each broken chain is refused, naming the step", %{tmp_dir: dir, k1: k1, ra: ra, b1: b1} do
      n = now()

      for {envs, why} <- [
            {[v1(k1), v2(ra, b1, [ra])], "v2 FAIL: is not signed to v1's root role threshold"},
            {[v1(k1), v2(ra, b1, [k1])], "v2 FAIL: does not verify under its own root role"},
            {[v1(k1), v2(ra, b1, [k1, ra], %{issued: false})], "v2 FAIL: issued missing"},
            {[v1(k1), v2(ra, b1, [k1, ra], %{expires: DateTime.add(n, 401, :day)})],
             "v2 FAIL: issued missing, in the future, or a lifetime over 400 days"},
            {[v1(k1, DateTime.add(n, -1, :day))], "expired"}
          ] do
        roots = chain_dir!(dir, envs)
        %{code: code, out: out, err: err} = run(["verify", "--dir", roots])
        assert code == 1, why
        assert out <> err =~ why
      end
    end

    test "a gap, or a changed payload byte, is refused", %{tmp_dir: dir, k1: k1, ra: ra, b1: b1} do
      roots = chain_dir!(dir, [v1(k1), v2(ra, b1, [k1, ra])])
      File.rename!(Path.join(roots, "2.json"), Path.join(roots, "3.json"))
      assert %{code: 1, err: err} = run(["verify", "--dir", roots])
      assert err =~ "without a gap"

      roots = chain_dir!(dir, [v1(k1)])
      env = JSON.decode!(File.read!(Path.join(roots, "1.json")))
      {:ok, p} = Base.url_decode64(env["payload"], padding: false)
      tampered = String.replace(p, ~s("version":1), ~s("version":1 ))

      File.write!(
        Path.join(roots, "1.json"),
        JSON.encode!(%{env | "payload" => Base.url_encode64(tampered, padding: false)})
      )

      assert %{code: 1} = run(["verify", "--dir", roots])
    end

    test "--allow-expired makes an expired newest root a warning; a broken chain still fails",
         %{tmp_dir: dir, k1: k1, ra: ra, b1: b1} do
      roots = chain_dir!(dir, [v1(k1, DateTime.add(now(), -1, :day))])
      assert %{code: 0, out: out} = run(["verify", "--dir", roots, "--allow-expired"])
      assert out =~ "::warning::root v1 expired at"
      broken = chain_dir!(dir, [v1(k1), v2(ra, b1, [ra])])
      assert %{code: 1} = run(["verify", "--dir", broken, "--allow-expired"])
    end

    test "--candidate is folded as the next version", %{tmp_dir: dir, k1: k1, ra: ra, b1: b1} do
      roots = chain_dir!(dir, [v1(k1)])
      cand = Path.join(dir, "v2.json")
      File.write!(cand, v2(ra, b1, [k1, ra]))
      assert %{code: 0, out: out} = run(["verify", "--dir", roots, "--candidate", cand])
      assert out =~ "v2 ok"
    end

    test "expiry: a warning below --warn-days, a failure below --fail-days", %{
      tmp_dir: dir,
      k1: k1
    } do
      roots = chain_dir!(dir, [v1(k1, DateTime.add(now(), 20, :day))])
      assert %{code: 0, out: out} = run(["verify", "--dir", roots, "--warn-days", "90"])
      assert out =~ "::warning::root v1 expires in"

      assert %{code: 1, err: err} =
               run(["verify", "--dir", roots, "--warn-days", "90", "--fail-days", "30"])

      assert err =~ "::error::root v1 expires in"
    end
  end

  describe "draft, sign, add-signature end to end" do
    setup %{tmp_dir: dir} do
      k1 = Keys.generate()
      ra = Keys.generate()
      rb = Keys.generate()
      b1 = Keys.generate()
      roots = chain_dir!(dir, [v1(k1)])

      for {name, k} <- [k1: k1, ra: ra, rb: rb, b1: b1],
          do: Keys.write!(Path.join(dir, "#{name}.key"), k)

      pub = &("=" <> Base.url_encode64(&1.public, padding: false))

      draft_args =
        [
          "draft",
          "--dir",
          roots,
          "--version",
          "2",
          "--root-key" <> pub.(ra),
          "--root-key" <> pub.(rb),
          "--root-threshold",
          "1",
          "--batch-key" <> pub.(b1),
          "--batch-threshold",
          "1",
          "--out",
          Path.join(dir, "v2.payload")
        ]

      %{dir: dir, roots: roots, k1: k1, ra: ra, rb: rb, b1: b1, pub: pub, draft_args: draft_args}
    end

    test "draft writes the next root, a year from now, and prints what changes", ctx do
      assert %{code: 0, out: out} = run(ctx.draft_args)
      payload = File.read!(Path.join(ctx.dir, "v2.payload"))
      next = JSON.decode!(payload)
      assert next["version"] == 2
      {:ok, issued, _} = DateTime.from_iso8601(next["issued"])
      {:ok, expires, _} = DateTime.from_iso8601(next["expires"])
      assert DateTime.diff(expires, issued, :day) == 365
      assert abs(DateTime.diff(issued, DateTime.utc_now())) < 60

      assert next["roles"]["root"] == %{
               "keyids" => [ctx.ra.keyid, ctx.rb.keyid],
               "threshold" => 1
             }

      assert next["roles"]["batch"] == %{"keyids" => [ctx.b1.keyid], "threshold" => 1}
      refute Map.has_key?(next["roles"], "offline")

      assert Map.keys(next["keys"]) |> Enum.sort() ==
               Enum.sort([ctx.ra.keyid, ctx.rb.keyid, ctx.b1.keyid])

      assert out =~ "    - #{ctx.k1.keyid} (removed)"
      assert out =~ "    + #{ctx.ra.keyid} (added)"

      assert out =~
               "payload sha256: #{Base.encode16(:crypto.hash(:sha256, payload), case: :lower)}"
    end

    test "draft refuses what the policy forbids", ctx do
      out_at = fn args ->
        i = Enum.find_index(args, &(&1 == "--out"))

        List.replace_at(
          args,
          i + 1,
          Path.join(ctx.dir, "x-#{System.unique_integer([:positive])}")
        )
      end

      for {args, why} <- [
            {List.replace_at(ctx.draft_args, 4, "3"), "--version must be 2"},
            {ctx.draft_args ++ ["--days", "366"], "--days must be 1..365"},
            {List.replace_at(ctx.draft_args, 8, "3"), "the root threshold 3 is not 1..2"},
            {ctx.draft_args ++ ["--root-threshold", "0"], "the root threshold 0"},
            {List.replace_at(ctx.draft_args, 9, "--batch-key" <> ctx.pub.(ctx.ra)),
             "named by more than one role"},
            {ctx.draft_args ++ ["--offline-key" <> ctx.pub.(ctx.b1), "--offline-threshold", "1"],
             "named by more than one role"},
            {List.replace_at(ctx.draft_args, 9, "--batch-key=AAAA"), "not a 32-byte base64url"},
            {ctx.draft_args ++ ["--root-key" <> ctx.pub.(ctx.ra)], "names #{ctx.ra.keyid} twice"}
          ] do
        %{code: code, err: err} = run(out_at.(args))
        assert code in [1, 64], why
        assert err =~ why
      end
    end

    test "draft takes a key whose base64url starts with a dash, in the = form", ctx do
      dashed =
        Stream.repeatedly(&Keys.generate/0)
        |> Enum.find(&String.starts_with?(Base.url_encode64(&1.public, padding: false), "-"))

      args = List.replace_at(ctx.draft_args, 9, "--batch-key" <> ctx.pub.(dashed))
      assert %{code: 0} = run(args)
    end

    test "draft can add an offline role with a key of its own", ctx do
      off = Keys.generate()

      assert %{code: 0} =
               run(
                 ctx.draft_args ++ ["--offline-key" <> ctx.pub.(off), "--offline-threshold", "1"]
               )

      next = JSON.decode!(File.read!(Path.join(ctx.dir, "v2.payload")))
      assert next["roles"]["offline"] == %{"keyids" => [off.keyid], "threshold" => 1}
    end

    test "sign shows the diff and stops before it opens any key without --confirm", ctx do
      %{code: 0} = run(ctx.draft_args)

      sign = [
        "sign",
        "--dir",
        ctx.roots,
        "--payload",
        Path.join(ctx.dir, "v2.payload"),
        "--key",
        "/nonexistent/ra.key",
        "--out",
        Path.join(ctx.dir, "v2.partial.json")
      ]

      assert %{code: 2, out: out, err: err} = run(sign)
      assert out =~ "root v1 -> v2"
      assert err =~ "--confirm "
      refute err =~ "nonexistent"
      assert %{code: 2, err: err} = run(sign ++ ["--confirm", "0000000000000000"])
      assert err =~ "does not match"
      refute File.exists?(Path.join(ctx.dir, "v2.partial.json"))
    end

    test "a new root key signs, the current root key's signature is added, the chain verifies",
         ctx do
      %{code: 0} = run(ctx.draft_args)
      payload_path = Path.join(ctx.dir, "v2.payload")
      payload = File.read!(payload_path)

      confirm =
        payload
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)
        |> String.slice(0, 16)

      partial = Path.join(ctx.dir, "v2.partial.json")
      final = Path.join(ctx.dir, "v2.json")

      # The new root key from stdin, as a password manager's command line pipes it.
      %{code: 0, out: out} =
        run(
          [
            "sign",
            "--dir",
            ctx.roots,
            "--payload",
            payload_path,
            "--key",
            "-",
            "--out",
            partial,
            "--confirm",
            confirm
          ],
          File.read!(Path.join(ctx.dir, "ra.key"))
        )

      assert out =~ "signed by #{ctx.ra.keyid}"
      assert out =~ "v1's root role (the chain): 0 of 1 MISSING"
      assert out =~ "v2's root role (its own): 1 of 1 ok"
      refute out =~ private_b64(ctx.ra)

      # The current root key's signature, as `RootCosign.sign_file/3` returns it.
      k1_sig = JSON.encode!(PrecompiledRoot.signature(payload, ctx.k1))

      %{code: 0, out: out} =
        run([
          "add-signature",
          "--dir",
          ctx.roots,
          "--payload",
          payload_path,
          "--envelope",
          partial,
          "--signature",
          k1_sig,
          "--out",
          final
        ])

      assert out =~ "v1's root role (the chain): 1 of 1 ok"
      assert %{code: 0, out: out} = run(["verify", "--dir", ctx.roots, "--candidate", final])
      assert out =~ "v2 ok"

      # And the portal's own chain rule agrees.
      {:ok, v1_root, _} = Root.verify_self(File.read!(Path.join(ctx.roots, "1.json")))
      assert {:ok, %{"version" => 2}, ^payload} = Root.follows(File.read!(final), v1_root)
    end

    test "a draft with an offline role: the chain verifies, and only the offline key signs offline documents",
         ctx do
      o = Keys.generate()

      %{code: 0, out: out} =
        run(ctx.draft_args ++ ["--offline-key" <> ctx.pub.(o), "--offline-threshold", "1"])

      assert out =~ "  offline role: threshold - -> 1"
      assert out =~ "    + #{o.keyid} (added)"
      payload_path = Path.join(ctx.dir, "v2.payload")
      payload = File.read!(payload_path)

      confirm =
        payload
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)
        |> String.slice(0, 16)

      partial = Path.join(ctx.dir, "v2.partial.json")
      final = Path.join(ctx.dir, "v2.json")

      %{code: 0} =
        run([
          "sign",
          "--dir",
          ctx.roots,
          "--payload",
          payload_path,
          "--key",
          Path.join(ctx.dir, "ra.key"),
          "--out",
          partial,
          "--confirm",
          confirm
        ])

      %{code: 0} =
        run([
          "add-signature",
          "--dir",
          ctx.roots,
          "--payload",
          payload_path,
          "--envelope",
          partial,
          "--signature",
          JSON.encode!(PrecompiledRoot.signature(payload, ctx.k1)),
          "--out",
          final
        ])

      assert %{code: 0} = run(["verify", "--dir", ctx.roots, "--candidate", final])

      {:ok, v2, _} = Root.verify_self(File.read!(final))

      doc =
        Portal.Precompiled.Offline.payload(
          %{"manifests" => %{"recon" => String.duplicate("a", 64)}},
          1,
          DateTime.utc_now()
        )

      assert {:ok, _} =
               Portal.Precompiled.Offline.verify(
                 Envelope.sign_legacy(doc, [{o.keyid, o.private}]),
                 v2
               )

      for k <- [ctx.ra, ctx.rb, ctx.b1, ctx.k1] do
        assert {:error, _} =
                 Portal.Precompiled.Offline.verify(
                   Envelope.sign_legacy(doc, [{k.keyid, k.private}]),
                   v2
                 )
      end
    end

    test "sign refuses a key in neither root role, and a second signature by one key", ctx do
      %{code: 0} = run(ctx.draft_args)
      payload_path = Path.join(ctx.dir, "v2.payload")

      confirm =
        payload_path
        |> File.read!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)
        |> String.slice(0, 16)

      base = ["sign", "--dir", ctx.roots, "--payload", payload_path, "--confirm", confirm]

      assert %{code: 1, err: err} =
               run(
                 base ++
                   ["--key", Path.join(ctx.dir, "b1.key"), "--out", Path.join(ctx.dir, "a.json")]
               )

      assert err =~ "in neither"

      %{code: 0} =
        run(
          base ++ ["--key", Path.join(ctx.dir, "ra.key"), "--out", Path.join(ctx.dir, "p.json")]
        )

      assert %{code: 1, err: err} =
               run(
                 base ++
                   [
                     "--key",
                     Path.join(ctx.dir, "ra.key"),
                     "--envelope",
                     Path.join(ctx.dir, "p.json"),
                     "--out",
                     Path.join(ctx.dir, "q.json")
                   ]
               )

      assert err =~ "already signed"
    end

    test "add-signature refuses a signature no root key made, or over other bytes", ctx do
      %{code: 0} = run(ctx.draft_args)
      payload_path = Path.join(ctx.dir, "v2.payload")
      payload = File.read!(payload_path)

      confirm =
        payload
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)
        |> String.slice(0, 16)

      partial = Path.join(ctx.dir, "p.json")

      %{code: 0} =
        run([
          "sign",
          "--dir",
          ctx.roots,
          "--payload",
          payload_path,
          "--key",
          Path.join(ctx.dir, "ra.key"),
          "--out",
          partial,
          "--confirm",
          confirm
        ])

      for sig <- [
            PrecompiledRoot.signature(payload, ctx.b1),
            PrecompiledRoot.signature(payload <> " ", ctx.k1)
          ] do
        assert %{code: 1, err: err} =
                 run([
                   "add-signature",
                   "--dir",
                   ctx.roots,
                   "--payload",
                   payload_path,
                   "--envelope",
                   partial,
                   "--signature",
                   JSON.encode!(sig),
                   "--out",
                   Path.join(ctx.dir, "f-#{System.unique_integer([:positive])}.json")
                 ])

        assert err =~ "does not verify"
      end
    end
  end

  describe "genesis: a first root for local development or another deployment" do
    setup %{tmp_dir: dir} do
      root_key = Keys.generate()
      batch_key = Keys.generate()
      Keys.write!(Path.join(dir, "root.key"), root_key)
      Keys.write!(Path.join(dir, "batch.key"), batch_key)
      roots = Path.join(dir, "roots")
      File.mkdir_p!(roots)
      pub = &("=" <> Base.url_encode64(&1.public, padding: false))

      draft =
        [
          "draft",
          "--genesis",
          "--dir",
          roots,
          "--version",
          "1",
          "--root-key" <> pub.(root_key),
          "--root-threshold",
          "1",
          "--batch-key" <> pub.(batch_key),
          "--batch-threshold",
          "1",
          "--out",
          Path.join(dir, "genesis.payload")
        ]

      %{dir: dir, roots: roots, draft: draft}
    end

    defp confirm(path),
      do:
        path
        |> File.read!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)
        |> String.slice(0, 16)

    test "draft and sign make roots/1.json; verify folds it; the portal serves it and accepts the batch key",
         ctx do
      assert %{code: 0, out: out} = run(ctx.draft)
      assert out =~ "root v0 -> v1"
      payload = Path.join(ctx.dir, "genesis.payload")
      assert JSON.decode!(File.read!(payload))["version"] == 1

      sign = [
        "sign",
        "--genesis",
        "--dir",
        ctx.roots,
        "--payload",
        payload,
        "--key",
        Path.join(ctx.dir, "root.key"),
        "--out",
        Path.join(ctx.roots, "1.json")
      ]

      assert %{code: 2} = run(sign)
      assert %{code: 0, out: out} = run(sign ++ ["--confirm", confirm(payload)])
      assert out =~ "v1's root role (its own): 1 of 1 ok"
      refute out =~ "the chain"

      assert %{code: 0, out: out} = run(["verify", "--dir", ctx.roots])
      assert out =~ "v1 ok"

      Portal.PrecompiledTrust.roots_dir!(ctx.roots)
      Portal.PrecompiledTrust.key_paths!([Path.join(ctx.dir, "batch.key")])
      assert {:ok, 1, _bytes, _root} = Portal.Precompiled.Roots.latest()
      # Health reads the stored batches and signing key lists.
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Portal.Repo)
      on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
      Portal.Precompiled.Signer.reset_node_state()
      Portal.Precompiled.Signer.Kms.reset()
      assert %{level: :ok, root_version: 1} = Portal.Precompiled.Health.status()
    end

    test "genesis refuses a dir that holds a root, and a version other than 1", ctx do
      %{code: 0} = run(ctx.draft)
      File.write!(Path.join(ctx.roots, "1.json"), "{}")

      out_at = fn args ->
        List.replace_at(args, -1, Path.join(ctx.dir, "g-#{System.unique_integer([:positive])}"))
      end

      assert %{code: 1, err: err} = run(out_at.(ctx.draft))
      assert err =~ "already holds a root"
      File.rm!(Path.join(ctx.roots, "1.json"))
      assert %{code: 1, err: err} = run(out_at.(List.replace_at(ctx.draft, 5, "2")))
      assert err =~ "--version must be 1"
    end

    test "without --genesis, an empty dir is no chain to draft or sign from", ctx do
      assert %{code: 1, err: err} = run(List.delete(ctx.draft, "--genesis"))
      assert err =~ "no root in"
    end

    test "the genesis signer must be in the payload's own root role", ctx do
      %{code: 0} = run(ctx.draft)
      payload = Path.join(ctx.dir, "genesis.payload")

      assert %{code: 1, err: err} =
               run([
                 "sign",
                 "--genesis",
                 "--dir",
                 ctx.roots,
                 "--payload",
                 payload,
                 "--key",
                 Path.join(ctx.dir, "batch.key"),
                 "--out",
                 Path.join(ctx.roots, "1.json"),
                 "--confirm",
                 confirm(payload)
               ])

      assert err =~ "in neither"
    end

    test "a tiered genesis root is prefixed only, and --legacy is refused", ctx do
      rk = Keys.generate()
      i = p256_key()
      payload = Path.join(ctx.dir, "tiered-genesis.payload")

      assert %{code: 0, out: out} =
               run([
                 "draft",
                 "--genesis",
                 "--dir",
                 ctx.roots,
                 "--version",
                 "1",
                 "--root-key=#{b64(rk.public)}",
                 "--root-threshold",
                 "1",
                 "--intermediate-key=#{b64(i.public)}",
                 "--intermediate-threshold",
                 "1",
                 "--min-signing-keys-version",
                 "0",
                 "--out",
                 payload
               ])

      assert out =~ i.keyid

      sign = [
        "sign",
        "--genesis",
        "--dir",
        ctx.roots,
        "--payload",
        payload,
        "--key",
        "-",
        "--out",
        Path.join(ctx.roots, "1.json"),
        "--confirm",
        confirm(payload)
      ]

      assert %{code: 1, err: err} = run(sign ++ ["--legacy"], private_json(rk))
      assert err =~ "--legacy"
      assert %{code: 0} = run(sign, private_json(rk))
      assert %{code: 0, out: out} = run(["verify", "--dir", ctx.roots])
      assert out =~ "v1 ok (prefixed)"
      bytes = File.read!(Path.join(ctx.roots, "1.json"))
      assert {:ok, %{"version" => 1} = root, _} = Root.verify_self(bytes)
      assert Root.shape(root) == :tiered
      assert length(JSON.decode!(bytes)["signatures"]) == 1
    end
  end

  describe "tiered roots" do
    setup %{tmp_dir: dir} do
      [ra, rb, rc] = for _ <- 1..3, do: Keys.generate()
      b1 = Keys.generate()
      i1 = p256_key()
      v1 = v1(ra)
      v2 = v2(ra, b1, [ra], %{root: [ra, rb]})
      roots = chain_dir!(dir, [v1, v2])
      %{ra: ra, rb: rb, rc: rc, b1: b1, i1: i1, roots: roots, dir: dir}
    end

    defp draft3!(c, extra \\ []) do
      out = Path.join(c.dir, "v3.payload")

      args =
        [
          "draft",
          "--dir",
          c.roots,
          "--version",
          "3",
          "--root-key=#{b64(c.ra.public)}",
          "--root-key=#{b64(c.rb.public)}",
          "--root-key=#{b64(c.rc.public)}",
          "--root-threshold",
          "2",
          "--intermediate-key=#{b64(c.i1.public)}",
          "--intermediate-threshold",
          "1",
          "--min-signing-keys-version",
          "1",
          "--out",
          out
        ] ++ extra

      assert %{code: 0} = run(args)
      out
    end

    defp draft4_args(c, out),
      do: [
        "draft",
        "--dir",
        c.roots,
        "--version",
        "4",
        "--root-key=#{b64(c.ra.public)}",
        "--root-key=#{b64(c.rb.public)}",
        "--root-key=#{b64(c.rc.public)}",
        "--root-threshold",
        "2",
        "--intermediate-key=#{b64(c.i1.public)}",
        "--intermediate-threshold",
        "1",
        "--min-signing-keys-version",
        "1",
        "--out",
        out
      ]

    defp sign!(c, payload, k, partial, legacy?) do
      out = Path.join(c.dir, "env-#{System.unique_integer([:positive])}.json")

      args =
        [
          "sign",
          "--dir",
          c.roots,
          "--payload",
          payload,
          "--key",
          "-",
          "--out",
          out,
          "--confirm",
          confirm(payload)
        ] ++
          if(partial, do: ["--envelope", partial], else: []) ++
          if(legacy?, do: ["--legacy"], else: [])

      assert %{code: 0} = run(args, private_json(k))
      out
    end

    # v3 dual-flavour, signed by ra and rb, committed.
    defp commit_v3!(c) do
      p = draft3!(c)
      e = sign!(c, p, c.ra, nil, true) |> then(&sign!(c, p, c.rb, &1, true))
      File.cp!(e, Path.join(c.roots, "3.json"))
    end

    test "pem-keyid prints the DER keyid of a P-256 PEM", c do
      pem = Path.join(c.dir, "i1.pem")

      File.write!(
        pem,
        :public_key.pem_encode([{:SubjectPublicKeyInfo, c.i1.public, :not_encrypted}])
      )

      assert %{code: 0, out: out} = run(["pem-keyid", "--pem", pem])
      assert out =~ "keyid: #{c.i1.keyid}"
      assert out =~ "public: #{b64(c.i1.public)}"

      File.write!(pem, "not a pem")
      assert %{code: 1} = run(["pem-keyid", "--pem", pem])
    end

    test "the dual-flavour v3: two prefixed and two legacy entries; verify checks each flavour to its threshold",
         c do
      p = draft3!(c)
      e1 = sign!(c, p, c.ra, nil, true)
      e2 = sign!(c, p, c.rb, e1, true)
      env = JSON.decode!(File.read!(e2))
      assert length(env["signatures"]) == 4
      File.cp!(e2, Path.join(c.roots, "3.json"))
      assert %{code: 0, out: out} = run(["verify", "--dir", c.roots])
      assert out =~ "v1 ok (legacy)"
      assert out =~ "v2 ok (legacy)"
      assert out =~ "v3 ok (prefixed) + (legacy) for pre-1.0 clients"
      assert {:ok, %{"version" => 3}, _} = Root.verify_self(File.read!(e2))
      {:ok, v2root, _} = Root.verify_self(File.read!(Path.join(c.roots, "2.json")))
      assert {:ok, _, _} = Root.follows(File.read!(e2), v2root)
    end

    test "v3 with only one legacy entry fails verify (pre-1.0 clients need two)", c do
      p = draft3!(c)
      e1 = sign!(c, p, c.ra, nil, true)
      e2 = sign!(c, p, c.rb, e1, false)
      File.cp!(e2, Path.join(c.roots, "3.json"))
      assert %{code: 1, err: err} = run(["verify", "--dir", c.roots])
      assert err =~ "legacy"
      {:ok, v2root, _} = Root.verify_self(File.read!(Path.join(c.roots, "2.json")))
      assert :error = Root.follows(File.read!(e2), v2root)
    end

    test "after v3: --legacy is refused, and an unprefixed v4 fails verify", c do
      commit_v3!(c)
      p4 = Path.join(c.dir, "v4.payload")
      assert %{code: 0} = run(draft4_args(c, p4))

      assert %{code: 1, err: err} =
               run(
                 [
                   "sign",
                   "--dir",
                   c.roots,
                   "--payload",
                   p4,
                   "--key",
                   "-",
                   "--out",
                   Path.join(c.dir, "x.json"),
                   "--confirm",
                   confirm(p4),
                   "--legacy"
                 ],
                 private_json(c.ra)
               )

      assert err =~ "--legacy"
      legacy4 = PrecompiledRoot.legacy_envelope(File.read!(p4), [c.ra, c.rb])
      File.write!(Path.join(c.roots, "4.json"), JSON.encode!(legacy4))
      assert %{code: 1, out: out} = run(["verify", "--dir", c.roots])
      assert out =~ "v4 FAIL"
    end

    test "a v4 signed by v3's root keys verifies prefixed only", c do
      commit_v3!(c)
      p4 = Path.join(c.dir, "v4.payload")
      assert %{code: 0} = run(draft4_args(c, p4))
      e = sign!(c, p4, c.rb, nil, false) |> then(&sign!(c, p4, c.rc, &1, false))
      assert length(JSON.decode!(File.read!(e))["signatures"]) == 2
      File.cp!(e, Path.join(c.roots, "4.json"))
      assert %{code: 0, out: out} = run(["verify", "--dir", c.roots])
      assert out =~ "v4 ok (prefixed): "
      {:ok, v3root, _} = Root.verify_self(File.read!(Path.join(c.roots, "3.json")))
      assert {:ok, %{"version" => 4}, _} = Root.follows(File.read!(e), v3root)
    end

    test "draft refuses lowering min_signing_keys_version, a key in two roles, and mixing batch with intermediate",
         c do
      commit_v3!(c)

      base = [
        "draft",
        "--dir",
        c.roots,
        "--version",
        "4",
        "--root-key=#{b64(c.ra.public)}",
        "--root-key=#{b64(c.rb.public)}",
        "--root-threshold",
        "2",
        "--intermediate-threshold",
        "1",
        "--out",
        Path.join(c.dir, "bad.payload")
      ]

      assert %{code: 1, err: e1} =
               run(
                 base ++
                   ["--intermediate-key=#{b64(c.i1.public)}", "--min-signing-keys-version", "0"]
               )

      assert e1 =~ "min_signing_keys_version"

      # One key named by two roles, well-formed for both switches.
      assert %{code: 1, err: e2} =
               run(
                 base ++
                   [
                     "--intermediate-key=#{b64(c.i1.public)}",
                     "--offline-key=#{b64(c.ra.public)}",
                     "--offline-threshold",
                     "1",
                     "--min-signing-keys-version",
                     "1"
                   ]
               )

      assert e2 =~ "named by more than one role"

      assert %{code: 1, err: e3} =
               run(
                 base ++
                   ["--intermediate-key=#{b64(c.ra.public)}", "--min-signing-keys-version", "1"]
               )

      assert e3 =~ "named by more than one role"

      assert %{code: 64} =
               run(
                 base ++
                   [
                     "--intermediate-key=#{b64(c.i1.public)}",
                     "--batch-key=#{b64(c.rc.public)}",
                     "--batch-threshold",
                     "1",
                     "--min-signing-keys-version",
                     "1"
                   ]
               )

      refute File.exists?(Path.join(c.dir, "bad.payload"))
    end

    test "draft refuses a legacy root after a tiered one, weak intermediate keys, and more than 32 keys",
         c do
      commit_v3!(c)
      out = Path.join(c.dir, "bad.payload")
      base = draft4_args(c, out)

      legacy =
        Enum.reject(base, &String.starts_with?(&1, "--intermediate-key=")) --
          ["--intermediate-threshold", "1", "--min-signing-keys-version", "1"]

      assert %{code: 1, err: err} =
               run(
                 legacy ++
                   ["--batch-key=#{b64(Keys.generate().public)}", "--batch-threshold", "1"]
               )

      assert err =~ "cannot follow"

      identity = <<1, 0::248>>
      off_curve = binary_part(c.i1.public, 0, 26) <> <<4, 1::256, 1::256>>

      for weak <- [identity, off_curve] do
        args =
          Enum.map(base, fn
            "--intermediate-key=" <> _ -> "--intermediate-key=#{b64(weak)}"
            a -> a
          end)

        assert %{code: 1, err: err} = run(args)
        assert err =~ "intermediate key"
      end

      many = for _ <- 1..30, do: "--root-key=#{b64(Keys.generate().public)}"
      assert %{code: 1, err: err} = run(base ++ many)
      assert err =~ "at most 32 keys"
      refute File.exists?(out)
    end

    test "draft takes --intermediate-pem and names the intermediate keyid", c do
      pem = Path.join(c.dir, "i1.pem")

      File.write!(
        pem,
        :public_key.pem_encode([{:SubjectPublicKeyInfo, c.i1.public, :not_encrypted}])
      )

      out = Path.join(c.dir, "v3.payload")

      args =
        Enum.map(draft4_args(c, out), fn
          "4" -> "3"
          "--intermediate-key=" <> _ -> "--intermediate-pem=#{pem}"
          a -> a
        end)

      assert %{code: 0, out: o} = run(args)
      assert o =~ "intermediate key #{c.i1.keyid} (ecdsa-p256-sha256)"
      doc = JSON.decode!(File.read!(out))
      assert doc["keys"][c.i1.keyid] == entry(c.i1)
      assert doc["roles"]["intermediate"] == %{"keyids" => [c.i1.keyid], "threshold" => 1}
      assert doc["min_signing_keys_version"] == 1
      refute Map.has_key?(doc["roles"], "batch")
    end

    test "a root with both a batch and an intermediate role: sign and verify refuse it", c do
      p = draft3!(c)
      doc = JSON.decode!(File.read!(p))
      b = Keys.generate()

      both =
        doc
        |> put_in(["keys", b.keyid], entry(b))
        |> put_in(["roles", "batch"], %{"keyids" => [b.keyid], "threshold" => 1})
        |> JSON.encode!()

      bad = Path.join(c.dir, "both.payload")
      File.write!(bad, both)

      assert %{code: 1, err: err} =
               run(
                 [
                   "sign",
                   "--dir",
                   c.roots,
                   "--payload",
                   bad,
                   "--key",
                   "-",
                   "--out",
                   Path.join(c.dir, "both.json"),
                   "--confirm",
                   confirm(bad),
                   "--legacy"
                 ],
                 private_json(c.ra)
               )

      assert err =~ "either shape"

      %{"signatures" => pre} = env = sign_kind(both, [c.ra, c.rb], :root)
      %{"signatures" => leg} = sign_kind(both, [c.ra, c.rb], :none)
      File.write!(Path.join(c.roots, "3.json"), JSON.encode!(%{env | "signatures" => pre ++ leg}))
      assert %{code: 1, out: out} = run(["verify", "--dir", c.roots])
      assert out =~ "both a batch and an intermediate role"
    end

    test "sign refuses an envelope of more than 16 entries; draft refuses a floor from 2^53",
         c do
      p = draft3!(c)
      junk = for _ <- 1..15, do: %{"keyid" => String.duplicate("0", 64), "sig" => "AAAA"}
      partial = Path.join(c.dir, "junk.json")
      File.write!(partial, JSON.encode!(%{"payload" => b64(File.read!(p)), "signatures" => junk}))

      assert %{code: 1, err: err} =
               run(
                 [
                   "sign",
                   "--dir",
                   c.roots,
                   "--payload",
                   p,
                   "--key",
                   "-",
                   "--out",
                   Path.join(c.dir, "j.json"),
                   "--confirm",
                   confirm(p),
                   "--envelope",
                   partial,
                   "--legacy"
                 ],
                 private_json(c.ra)
               )

      assert err =~ "more than 16"

      out = Path.join(c.dir, "big.payload")

      args = draft4_args(c, out) |> List.replace_at(4, "3") |> List.replace_at(14, "#{2 ** 53}")
      assert Enum.at(args, 13) == "--min-signing-keys-version"
      assert %{code: 1, err: err} = run(args)
      assert err =~ "--min-signing-keys-version must be 0.."
      assert %{code: 0} = run(List.replace_at(args, 14, "#{2 ** 53 - 1}"))
    end

    test "sign refuses a payload that lowers min_signing_keys_version", c do
      commit_v3!(c)
      p4 = Path.join(c.dir, "v4.payload")
      assert %{code: 0} = run(draft4_args(c, p4))
      low = Path.join(c.dir, "low.payload")

      File.write!(
        low,
        p4
        |> File.read!()
        |> JSON.decode!()
        |> Map.delete("min_signing_keys_version")
        |> JSON.encode!()
      )

      assert %{code: 1, err: err} =
               run(
                 [
                   "sign",
                   "--dir",
                   c.roots,
                   "--payload",
                   low,
                   "--key",
                   "-",
                   "--out",
                   Path.join(c.dir, "low.json"),
                   "--confirm",
                   confirm(low)
                 ],
                 private_json(c.ra)
               )

      assert err =~ "min_signing_keys_version"
    end

    test "sign-list: a break-glass list the client rules accept, signed with a local intermediate key",
         c do
      i_off = Keys.generate()
      s = p256_key()
      keys = Path.join(c.dir, "keys.json")

      File.write!(
        keys,
        JSON.encode!([
          %{"type" => "ecdsa-p256-sha256", "public" => b64(s.public), "status" => "active"}
        ])
      )

      out = Path.join(c.dir, "list.json")

      assert %{code: 0, out: o, err: e} =
               run(
                 [
                   "sign-list",
                   "--dir",
                   c.roots,
                   "--keys",
                   keys,
                   "--version",
                   "5000",
                   "--days",
                   "30",
                   "--first",
                   "--key",
                   "-",
                   "--out",
                   out
                 ],
                 private_json(i_off)
               )

      assert o =~ s.keyid
      assert e =~ "warning"
      assert e =~ "--first: no previous list"
      refute o <> e =~ b64(i_off.private)

      {:ok, pk} =
        Portal.Precompiled.PublicKey.from_entry(
          %{"type" => "ed25519", "public" => b64(i_off.public)},
          i_off.keyid
        )

      assert {:ok, _, _} =
               Envelope.verify(
                 File.read!(out),
                 Envelope.prefix(:signing_keys),
                 %{i_off.keyid => pk},
                 1
               )

      assert {:ok, %{version: 5000}} = Portal.Precompiled.SigningKeys.parse(File.read!(out))

      File.write!(
        keys,
        JSON.encode!([%{"type" => "ed25519", "public" => b64(c.ra.public), "status" => "active"}])
      )

      assert %{code: 1} =
               run(
                 [
                   "sign-list",
                   "--dir",
                   c.roots,
                   "--keys",
                   keys,
                   "--version",
                   "5001",
                   "--first",
                   "--key",
                   "-",
                   "--out",
                   out <> "2"
                 ],
                 private_json(i_off)
               )
    end

    test "the script's prefixes and P-256 keyid agree with the portal's", c do
      for kind <- [:root, :signing_keys, :batch, :offline],
          do: assert(PrecompiledRoot.prefix(kind) == Envelope.prefix(kind))

      assert PrecompiledRoot.p256_keyid(c.i1.public) == c.i1.keyid
    end
  end

  describe "sign-list under a tiered root" do
    setup %{tmp_dir: dir} do
      ra = Keys.generate()
      i1 = p256_key()

      v1 =
        tiered_root_envelope(
          %{version: 1, expires: year_from(now()), root: [ra], intermediate: [i1], min: 7},
          [ra]
        )

      s1 = p256_key()
      prev = Path.join(dir, "prev6.json")
      File.write!(prev, list!(6, [{s1, "active"}], [i1]))

      %{
        dir: dir,
        roots: chain_dir!(dir, [v1]),
        ra: ra,
        i1: i1,
        s1: s1,
        s2: p256_key(),
        prev: prev
      }
    end

    defp list!(version, keys, signers) do
      n = DateTime.utc_now()

      list_envelope(
        %{version: version, issued: n, expires: DateTime.add(n, 30, :day), keys: keys},
        signers
      )
    end

    # The newest published list is c.prev unless `previous:` says otherwise (nil: none).
    defp sign_list(c, entries, version, key, opts \\ []) do
      keys = Path.join(c.dir, "keys-#{System.unique_integer([:positive])}.json")
      File.write!(keys, JSON.encode!(for {k, s} <- entries, do: Map.put(entry(k), "status", s)))
      out = opts[:out] || Path.join(c.dir, "list-#{System.unique_integer([:positive])}.json")
      roots = opts[:roots] || c.roots

      args =
        ["sign-list", "--dir", roots, "--keys", keys, "--version", "#{version}"] ++
          ["--key", opts[:key] || "-", "--out", out] ++
          if(p = Keyword.get(opts, :previous, c.prev), do: ["--previous", p], else: []) ++
          (opts[:args] || [])

      run(args, private_json(key)) |> Map.put(:path, out)
    end

    test "a P-256 intermediate key from stdin signs a list the portal verifies under the root",
         c do
      assert %{code: 0, out: out, err: err, path: path} =
               sign_list(c, [{c.s1, "active"}, {c.s2, "revoked"}], 7, c.i1)

      assert out =~ "listed #{c.s1.keyid} active"
      assert out =~ "listed #{c.s2.keyid} revoked"
      refute err =~ "warning"
      refute out <> err =~ b64(c.i1.private)
      body = File.read!(path)
      {:ok, root, _} = Root.verify_self(File.read!(Path.join(c.roots, "1.json")))
      {:ok, {keys, 1}} = Root.intermediate_keys(root)
      assert {:ok, _, [id]} = Envelope.verify(body, Envelope.prefix(:signing_keys), keys, 1)
      assert id == c.i1.keyid
      assert {:ok, %{version: 7}} = Portal.Precompiled.SigningKeys.parse(body)
    end

    test "--key takes stdin only", c do
      assert %{code: 64} = sign_list(c, [{c.s1, "active"}], 7, c.i1, key: "/some/path.key")
    end

    test "refuses what the scheduled job refuses", c do
      for {entries, version, args, why} <- [
            {[{c.s1, "active"}], 6, [], "below the chain's min_signing_keys_version 7"},
            {[{c.s1, "active"}], 0, [], "--version must be 1.."},
            {[{c.s1, "active"}], 2 ** 53, [], "--version must be 1.."},
            {[{c.s1, "retiring"}], 7, [], "status must be active or revoked"},
            {[{c.s1, "revoked"}], 7, [], "no active key"},
            {[{c.s1, "active"}, {c.s1, "revoked"}], 7, [], "listed twice"},
            {[{c.s1, "active"}, {c.i1, "active"}], 7, [], "intermediate key"},
            {[{c.s1, "active"}, {c.ra, "revoked"}], 7, [], "the root names"},
            {[{c.s1, "active"}], 7, ["--days", "31"], "--days must be 1..30"},
            {for(_ <- 1..33, do: {p256_key(), "active"}), 7, [], "more than 32 keys"}
          ] do
        %{code: code, err: err, path: path} = sign_list(c, entries, version, c.i1, args: args)
        assert code == 1, why
        assert err =~ why
        refute File.exists?(path)
      end
    end

    test "a key the root names in another role never signs a list; an unlisted key warns", c do
      assert %{code: 1, err: err} = sign_list(c, [{c.s1, "active"}], 7, c.ra)
      assert err =~ "root role"
      assert %{code: 0, err: err} = sign_list(c, [{c.s1, "active"}], 7, Keys.generate())
      assert err =~ "warning"
    end

    test "--previous: the version rises, no key is dropped, no revoked key is active again", c do
      prev = Path.join(c.dir, "prev.json")
      assert %{code: 0} = sign_list(c, [{c.s1, "revoked"}, {c.s2, "active"}], 10, c.i1, out: prev)

      for {entries, version, why} <- [
            {[{c.s1, "revoked"}, {c.s2, "active"}], 10, "above the previous list's 10"},
            {[{c.s2, "active"}], 11, "missing from --keys"},
            {[{c.s1, "active"}, {c.s2, "active"}], 11, "active again"}
          ] do
        %{code: code, err: err} = sign_list(c, entries, version, c.i1, previous: prev)
        assert code == 1, why
        assert err =~ why
      end

      assert %{code: 0} =
               sign_list(c, [{c.s1, "revoked"}, {c.s2, "active"}], 11, c.i1, previous: prev)

      forged = Path.join(c.dir, "forged.json")
      n = DateTime.utc_now()

      File.write!(
        forged,
        list_envelope(
          %{
            version: 3,
            issued: n,
            expires: DateTime.add(n, 30, :day),
            keys: [{c.s1, "active"}]
          },
          [p256_key()]
        )
      )

      assert %{code: 1, err: err} = sign_list(c, [{c.s1, "active"}], 11, c.i1, previous: forged)
      assert err =~ "--previous does not verify"
    end

    test "--previous is required; --first only before any list, and never with --previous", c do
      assert %{code: 64, err: err, path: path} =
               sign_list(c, [{c.s1, "active"}], 7, c.i1, previous: nil)

      assert err =~ "--previous LIST"
      refute File.exists?(path)

      assert %{code: 1, err: err, path: path} =
               sign_list(c, [{c.s1, "active"}], 7, c.i1, previous: nil, args: ["--first"])

      assert err =~ "min_signing_keys_version 7"
      refute File.exists?(path)

      assert %{code: 64} = sign_list(c, [{c.s1, "active"}], 7, c.i1, args: ["--first"])
    end

    test "without --previous a list that re-activates a revoked key is never written", c do
      prev = Path.join(c.dir, "prev10.json")
      assert %{code: 0} = sign_list(c, [{c.s1, "revoked"}, {c.s2, "active"}], 10, c.i1, out: prev)

      for opts <- [[previous: nil], [previous: nil, args: ["--first"]]] do
        %{code: code, path: path} = sign_list(c, [{c.s1, "active"}], 8, c.i1, opts)
        assert code != 0
        refute File.exists?(path)
      end
    end

    test "a version jump is capped at 10,000,000 above the previous list, as the job does", c do
      prev = Path.join(c.dir, "prev10.json")
      assert %{code: 0} = sign_list(c, [{c.s1, "active"}], 10, c.i1, out: prev)

      for version <- [10 + 10_000_001, 2 ** 53 - 1] do
        assert %{code: 1, err: err, path: path} =
                 sign_list(c, [{c.s1, "active"}], version, c.i1, previous: prev)

        assert err =~ "more than 10,000,000 above 10"
        refute File.exists?(path)
      end

      assert %{code: 0} =
               sign_list(c, [{c.s1, "active"}], 10 + 10_000_000, c.i1, previous: prev)
    end

    test "prints the keyid that verified --previous, and says when the newest root no longer names it",
         c do
      assert %{code: 0, out: out} = sign_list(c, [{c.s1, "active"}], 7, c.i1)

      assert out =~
               "previous list version 6 verified by #{c.i1.keyid} (an intermediate key of the newest root)"

      i2 = p256_key()

      v2 =
        tiered_root_envelope(
          %{version: 2, expires: year_from(now()), root: [c.ra], intermediate: [i2], min: 7},
          [c.ra]
        )

      roots =
        chain_dir!(Path.join(c.dir, "rotated"), [File.read!(Path.join(c.roots, "1.json")), v2])

      assert %{code: 0, out: out} = sign_list(c, [{c.s1, "active"}], 7, i2, roots: roots)
      assert out =~ "verified by #{c.i1.keyid} (NOT named by the newest root"
    end

    test "a list below the newest root's intermediate threshold is refused, with what is missing",
         c do
      i2 = p256_key()

      v1 =
        tiered_root_envelope(
          %{
            version: 1,
            expires: year_from(now()),
            root: [c.ra],
            intermediate: [c.i1, i2],
            intermediate_threshold: 2,
            min: 7
          },
          [c.ra]
        )

      roots = chain_dir!(Path.join(c.dir, "two"), [v1])
      prev = Path.join(c.dir, "prev-two.json")
      File.write!(prev, list!(6, [{c.s1, "active"}], [c.i1, i2]))

      assert %{code: 1, err: err, path: path} =
               sign_list(c, [{c.s1, "active"}], 7, c.i1, roots: roots, previous: prev)

      assert err =~ "needs 2 signatures"
      assert err =~ "1 more needed"
      refute File.exists?(path)
    end

    test "verify --candidate refuses a root that lowers min_signing_keys_version", c do
      cand = Path.join(c.dir, "v2.json")

      File.write!(
        cand,
        tiered_root_envelope(
          %{version: 2, expires: year_from(now()), root: [c.ra], intermediate: [c.i1], min: 0},
          [c.ra]
        )
      )

      assert %{code: 1, out: out, err: err} =
               run(["verify", "--dir", c.roots, "--candidate", cand])

      assert out <> err =~ "lowers"
    end

    test "verify refuses a root whose offline role has no key of its own", c do
      cand = Path.join(c.dir, "v2.json")

      File.write!(
        cand,
        tiered_root_envelope(
          %{
            version: 2,
            expires: year_from(now()),
            root: [c.ra],
            intermediate: [c.i1],
            offline: [c.ra],
            min: 7
          },
          [c.ra]
        )
      )

      assert %{code: 1, out: out, err: err} =
               run(["verify", "--dir", c.roots, "--candidate", cand])

      assert out <> err =~ "offline role names 0 usable keys"
    end

    test "sign and add-signature refuse a hand-written payload that draft would refuse", c do
      p = fn name, spec ->
        path = Path.join(c.dir, name)

        File.write!(
          path,
          tiered_root_payload(
            Map.merge(
              %{
                version: 2,
                expires: year_from(now()),
                root: [c.ra],
                intermediate: [c.i1],
                min: 7
              },
              spec
            )
          )
        )

        path
      end

      weak = %{public: <<1::256-little>>, keyid: PrecompiledRoot.keyid(<<1::256-little>>)}

      for {path, why} <- [
            {p.("offline-root.payload", %{offline: [c.ra]}), "more than one role"},
            {p.("weak-offline.payload", %{offline: [weak]}), "weak or malformed"},
            {p.("offline-t2.payload", %{offline: [Keys.generate()], offline_threshold: 2}),
             "offline role names 1 usable keys for threshold 2"},
            {p.("p256-root.payload", %{root: [c.ra, p256_key()], root_threshold: 1}),
             "not an Ed25519 key"}
          ] do
        out = Path.join(c.dir, "out-#{System.unique_integer([:positive])}.json")

        assert %{code: 1, err: err} =
                 run(
                   ["sign", "--dir", c.roots, "--payload", path, "--key", "-", "--out", out] ++
                     ["--confirm", confirm(path)],
                   private_json(c.ra)
                 )

        assert err =~ why
        refute File.exists?(out)

        assert %{code: 1, err: err} =
                 run([
                   "add-signature",
                   "--dir",
                   c.roots,
                   "--payload",
                   path,
                   "--envelope",
                   path,
                   "--signature",
                   path,
                   "--out",
                   out
                 ])

        assert err =~ why
        refute File.exists?(out)
      end
    end
  end

  describe "signing errors" do
    test "a key :crypto.sign cannot use gives a fixed error, never the key" do
      for key <- [
            %{keyid: "k", alg: :p256, private: nil},
            %{keyid: "k", private: <<1, 2, 3>>}
          ] do
        assert {:error, why} = PrecompiledRoot.sign_entry(:root, "payload", key)
        assert why == "signing failed; nothing written"

        assert_raise RuntimeError, "signing failed; nothing written", fn ->
          PrecompiledRoot.prefixed_signature(:root, "payload", key)
        end
      end
    end
  end

  describe "the script's root rules are the portal's" do
    setup do
      %{ra: Keys.generate(), rb: Keys.generate(), i1: p256_key(), exp: year_from(now())}
    end

    defp signed(doc, prefixed, legacy) do
      payload = JSON.encode!(doc)
      %{"signatures" => p} = env = sign_kind(payload, prefixed, :root)
      %{"signatures" => l} = sign_kind(payload, legacy, :none)
      JSON.encode!(%{env | "signatures" => p ++ l})
    end

    defp tiered_doc(c, spec \\ %{}),
      do:
        %{version: 1, expires: c.exp, root: [c.ra], intermediate: [c.i1], min: 1}
        |> Map.merge(spec)
        |> tiered_root_payload()
        |> JSON.decode!()

    defp self_both(bytes),
      do:
        {match?({:ok, _, _}, PrecompiledRoot.self_verify(JSON.decode!(bytes))),
         match?({:ok, _, _}, Root.verify_self(bytes))}

    defp follows_both(bytes, current),
      do:
        {match?({:ok, _, _}, PrecompiledRoot.follows(JSON.decode!(bytes), current)),
         match?({:ok, _, _}, Root.follows(bytes, current))}

    defp payload_map(bytes),
      do:
        bytes
        |> JSON.decode!()
        |> Map.fetch!("payload")
        |> Base.url_decode64!(padding: false)
        |> JSON.decode!()

    test "a root verifies under its own root role in the script exactly when it does in the portal",
         c do
      doc = tiered_doc(c)
      p = p256_key()
      extra = for _ <- 1..32, k = Keys.generate(), into: %{}, do: {k.keyid, entry(k)}

      junk = fn n ->
        for _ <- 1..n, do: %{"keyid" => String.duplicate("0", 64), "sig" => "AAAA"}
      end

      with_junk = fn n ->
        env = JSON.decode!(signed(doc, [c.ra], []))
        JSON.encode!(%{env | "signatures" => env["signatures"] ++ junk.(n)})
      end

      # The identity point: raw OpenSSL accepts R = identity, S = 0 under it.
      identity = %{public: <<1, 0::248>>, keyid: Keys.keyid(<<1, 0::248>>)}

      forged_doc =
        doc
        |> put_in(["keys", identity.keyid], entry(identity))
        |> put_in(["roles", "root"], %{"keyids" => [identity.keyid], "threshold" => 1})

      forged =
        JSON.encode!(%{
          "payload" => b64(JSON.encode!(forged_doc)),
          "signatures" => [%{"keyid" => identity.keyid, "sig" => b64(<<1, 0::248, 0::256>>)}]
        })

      cases = [
        {"tiered, prefixed", signed(doc, [c.ra], []), true},
        {"tiered, no min", signed(Map.delete(doc, "min_signing_keys_version"), [c.ra], []), true},
        {"tiered, legacy entries only", signed(doc, [], [c.ra]), false},
        {"tiered, 16 entries", with_junk.(15), true},
        {"tiered, 17 entries", with_junk.(16), false},
        {"tiered, a P-256 root key",
         signed(
           doc
           |> put_in(["keys", p.keyid], entry(p))
           |> put_in(["roles", "root", "keyids"], [p.keyid]),
           [p],
           []
         ), true},
        {"both batch and intermediate",
         signed(put_in(doc, ["roles", "batch"], doc["roles"]["intermediate"]), [c.ra], [c.ra]),
         false},
        {"min -1", signed(Map.put(doc, "min_signing_keys_version", -1), [c.ra], []), false},
        {"min \"1\"", signed(Map.put(doc, "min_signing_keys_version", "1"), [c.ra], []), false},
        {"min 1.5", signed(Map.put(doc, "min_signing_keys_version", 1.5), [c.ra], []), false},
        {"over 32 keys", signed(Map.update!(doc, "keys", &Map.merge(&1, extra)), [c.ra], []),
         false},
        {"identity-point forgery", forged, false},
        {"legacy v1", v1(c.ra), true},
        {"legacy, prefixed entries only",
         signed(
           JSON.decode!(root_payload(%{version: 1, expires: c.exp, root: [c.ra], batch: [c.rb]})),
           [c.ra],
           []
         ), false}
      ]

      for {name, bytes, ok?} <- cases do
        assert self_both(bytes) == {ok?, ok?}, name
        doc = payload_map(bytes)
        assert PrecompiledRoot.shape(doc) == Root.shape(doc), name
      end
    end

    test "verify refuses a tiered root whose intermediate role has no usable key (stricter than the portal)",
         c do
      doc = put_in(tiered_doc(c), ["roles", "intermediate", "keyids"], [c.ra.keyid])
      bytes = signed(doc, [c.ra], [])
      assert {:ok, root, _} = Root.verify_self(bytes)
      assert {:ok, {keys, 1}} = Root.intermediate_keys(root)
      assert keys == %{}
      assert %{code: 1, out: out} = run(["verify", "--dir", chain_dir!(c.tmp_dir, [bytes])])
      assert out =~ "usable keys"
    end

    test "min_signing_keys_version at 2^53: the script is stricter than the portal", c do
      bytes = signed(Map.put(tiered_doc(c), "min_signing_keys_version", 2 ** 53), [c.ra], [])
      assert self_both(bytes) == {false, true}
    end

    test "a root follows another in the script exactly when it does in the portal", c do
      legacy =
        root_payload(%{version: 1, expires: c.exp, root: [c.ra], batch: [c.rb]}) |> JSON.decode!()

      tiered1 = tiered_doc(c)
      v2 = tiered_doc(c, %{version: 2, root: [c.ra, c.rb], root_threshold: 2})

      v2_legacy =
        JSON.decode!(root_payload(%{version: 2, expires: c.exp, root: [c.ra], batch: [c.rb]}))

      cases = [
        {"legacy -> tiered, both flavours", legacy, signed(v2, [c.ra, c.rb], [c.ra, c.rb]), true},
        {"legacy -> tiered, one legacy entry", legacy, signed(v2, [c.ra, c.rb], [c.ra]), false},
        {"legacy -> tiered, prefixed only", legacy, signed(v2, [c.ra, c.rb], []), false},
        {"legacy -> legacy", legacy, signed(v2_legacy, [], [c.ra]), true},
        {"tiered -> tiered, prefixed", tiered1, signed(v2, [c.ra, c.rb], []), true},
        {"tiered -> tiered, legacy only", tiered1, signed(v2, [], [c.ra, c.rb]), false},
        {"tiered -> tiered, not the chain's key", tiered1,
         signed(tiered_doc(c, %{version: 2, root: [c.rb]}), [c.rb], []), false},
        {"tiered -> legacy", tiered1, signed(v2_legacy, [c.ra], [c.ra]), false}
      ]

      for {name, current, bytes, ok?} <- cases do
        assert follows_both(bytes, current) == {ok?, ok?}, name
      end
    end

    test "key validity: the script's rule is the portal's" do
      p = 2 ** 255 - 19
      y8 = 0x05FC536D880238B13933C6D305ACDFD5F098EFF289F4C345B027B2C28F95E826
      sign = 2 ** 255

      eds =
        for(y <- [0, 1, p - 1, y8, p - y8, p, p + 1], s <- [0, sign], do: <<y + s::little-256>>) ++
          for(_ <- 1..300, do: :crypto.strong_rand_bytes(32)) ++
          [Keys.generate().public, <<1, 2>>]

      p256 = p256_key()

      keys =
        Enum.map(eds, &{:ed25519, &1}) ++
          [
            {:p256, p256.point},
            {:p256, <<4, 1::256, 1::256>>},
            {:p256, <<2>> <> binary_part(p256.point, 1, 64)},
            {:p256, <<4, 2 ** 256 - 1::256, 1::256>>},
            {:rsa, "x"}
          ]

      for k <- keys, do: assert(PrecompiledRoot.key_id(k) == PublicKey.id(k), inspect(k))
    end
  end

  describe "a key passed where a path belongs" do
    test "selftest, and every --key reader, never print the argument" do
      k = Keys.generate()
      material = Base.url_encode64(k.private, padding: false)
      arg = JSON.encode!(%{"type" => "ed25519", "public" => "x", "private" => material})

      %{code: 1, out: out, err: err} = run(["selftest", "--key", arg])
      refute out <> err =~ material
      assert err =~ "cannot read the key file; give a path, or - for stdin"
      assert err =~ "looks like key material"

      assert {:error, why} = PrecompiledRoot.read_key(arg)
      refute why =~ material
      assert {:error, why} = PrecompiledRoot.read_key("/nonexistent/secret-name.key")
      refute why =~ "secret-name"
    end

    test "an unknown argument or a bad public key is named by switch only", %{tmp_dir: dir} do
      k = Keys.generate()
      material = Base.url_encode64(k.private, padding: false)
      arg = JSON.encode!(%{"type" => "ed25519", "private" => material})

      for args <- [
            ["selftest", "--key", "-", arg],
            ["selftest", "--key", "-", "--" <> material],
            ["selftest", "--key", "-", "--frob=" <> material]
          ] do
        %{code: 64, out: out, err: err} = run(args)
        refute out <> err =~ material, inspect(args)
      end

      k1 = Keys.generate()
      roots = chain_dir!(dir, [v1(k1)])

      %{code: 1, err: err} =
        run([
          "draft",
          "--dir",
          roots,
          "--version",
          "2",
          "--root-key=" <> Base.url_encode64(k1.public, padding: false),
          "--root-threshold",
          "1",
          "--batch-key=" <> material <> "xx",
          "--batch-threshold",
          "1",
          "--out",
          Path.join(dir, "x.payload")
        ])

      assert err =~ "a batch key is not a 32-byte base64url Ed25519 public key"
      refute err =~ material
    end
  end

  describe "the script's resolver is the client's" do
    defp script_role_keys(id, entry) do
      root = %{
        "keys" => %{id => entry},
        "roles" => %{"batch" => %{"keyids" => [id], "threshold" => 1}}
      }

      {:ok, {keys, 1}} = PrecompiledRoot.role_keys(root, "batch")
      keys
    end

    test "only an ed25519 entry under its own keyid counts" do
      [k, other] = [Keys.generate(), Keys.generate()]
      pub = Base.url_encode64(k.public, padding: false)

      assert script_role_keys(k.keyid, %{"type" => "ed25519", "public" => pub}) == %{
               k.keyid => k.public
             }

      assert script_role_keys(other.keyid, %{"type" => "ed25519", "public" => pub}) == %{}
      assert script_role_keys(k.keyid, %{"type" => "rsa", "public" => pub}) == %{}
      assert script_role_keys(k.keyid, %{"public" => pub}) == %{}
    end
  end

  describe "a role whose keyids are not all strings" do
    test "is no role: role_keys refuses it, and verify fails the root", %{tmp_dir: dir} do
      k = Keys.generate()

      payload =
        root_payload(%{
          version: 1,
          expires: year_from(now()),
          root: [k],
          batch: [k],
          issued: false
        })

      doc = JSON.decode!(payload)
      bad = put_in(doc, ["roles", "batch", "keyids"], [k.keyid, 7])
      assert :error = PrecompiledRoot.role_keys(bad, "batch")

      roots = chain_dir!(dir, [envelope(JSON.encode!(bad), [k])])
      assert %{code: 1, out: out} = run(["verify", "--dir", roots])
      assert out =~ "v1 FAIL: its batch role is malformed"
    end
  end

  describe "a version-1 root's dates" do
    test "a v1 with issued gets the 400-day cap; a v1 without issued is exempt", %{tmp_dir: dir} do
      k = Keys.generate()
      n = now()

      long =
        root_envelope(
          %{version: 1, issued: n, expires: DateTime.add(n, 500, :day), root: [k], batch: [k]},
          [k]
        )

      roots = chain_dir!(dir, [long])
      assert %{code: 1, out: out} = run(["verify", "--dir", roots])
      assert out =~ "v1 FAIL: issued missing, in the future, or a lifetime over 400 days"

      exempt =
        root_envelope(
          %{
            version: 1,
            issued: false,
            expires: DateTime.add(n, 500, :day),
            root: [k],
            batch: [k]
          },
          [k]
        )

      assert %{code: 0} = run(["verify", "--dir", chain_dir!(dir, [exempt])])
    end
  end

  test "the script refuses to run with :ssl loaded" do
    # With -e, elixir runs no script file of its own: -r loads it after
    # -e has started ssl, and the rest is the script's argv.
    {out, code} =
      System.cmd("elixir", ["-e", ":ssl.start()", "-r", @script, "verify", "--dir", @prod_roots],
        env: [{"PRECOMPILED_ROOT_LIB", nil}],
        stderr_to_stdout: true
      )

    assert code == 3
    assert out =~ "refusing to run with ssl"
  end

  test "main turns off crash dumps before it reads anything" do
    old = {System.get_env("ERL_CRASH_DUMP_SECONDS"), System.get_env("ERL_CRASH_DUMP")}

    try do
      System.delete_env("ERL_CRASH_DUMP_SECONDS")
      capture_io(:stderr, fn -> PrecompiledRoot.main(["frobnicate"]) end)
      assert System.get_env("ERL_CRASH_DUMP_SECONDS") == "0"
      assert System.get_env("ERL_CRASH_DUMP") == "/dev/null"
    after
      for {k, v} <- Enum.zip(["ERL_CRASH_DUMP_SECONDS", "ERL_CRASH_DUMP"], Tuple.to_list(old)),
          do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end
  end

  test "an unknown command or switch is a usage error" do
    assert %{code: 64} = run(["frobnicate"])
    assert %{code: 64} = run(["verify", "--dri", "x"])
  end
end
