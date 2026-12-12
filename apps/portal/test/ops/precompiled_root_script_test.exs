defmodule Portal.Ops.PrecompiledRootScriptTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  import ExUnit.CaptureIO
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Envelope, Keys, Root}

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
      assert out =~ "v1 ok"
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
