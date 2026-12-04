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
               Envelope.sign(payload, [{k.keyid, k.private}])

      env = Envelope.sign(payload, [{k.keyid, k.private}])

      assert PrecompiledRoot.verify(env, %{k.keyid => k.public}, 1) ==
               Envelope.verify(env, %{k.keyid => k.public}, 1)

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

  test "an unknown command or switch is a usage error" do
    assert %{code: 64} = run(["frobnicate"])
    assert %{code: 64} = run(["verify", "--dri", "x"])
  end
end
