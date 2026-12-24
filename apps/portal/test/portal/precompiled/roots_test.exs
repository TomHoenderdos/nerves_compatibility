defmodule Portal.Precompiled.RootsTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Root, Roots}

  # The root every released client ships (elixir_precompiled
  # priv/precompiled/root.json): served as roots/1.json, byte for byte.
  @v1_sha256 "ecfedba487b2337f1b794815cd58d745aa703daeec1bb22d2e803d385c0fe810"
  @v1_keyid "bd256b605ae49b8d916c3f90b17c102b0374d3fc1b0161e1ac50a815269e59bb"
  @cap_seconds 400 * 86_400

  defp year_from_now, do: DateTime.add(DateTime.utc_now(), 365, :day)

  describe "the committed chain in priv" do
    setup do
      old = Application.fetch_env(:portal, Roots)
      Application.delete_env(:portal, Roots)

      on_exit(fn ->
        with {:ok, v} <- old, do: Application.put_env(:portal, Roots, v)
      end)
    end

    test "roots/1.json is the root the client ships, byte for byte" do
      bytes = File.read!(Path.join(Roots.dir(), "1.json"))
      assert Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == @v1_sha256
      assert {:ok, root, _payload} = Root.verify_self(bytes)
      assert root["version"] == 1
      assert root["roles"]["root"] == %{"keyids" => [@v1_keyid], "threshold" => 1}
      assert root["roles"]["batch"] == %{"keyids" => [@v1_keyid], "threshold" => 1}
      refute Map.has_key?(root["roles"], "offline")
    end

    test "every committed root verifies under itself and follows the one before it" do
      assert {:ok, [{1, first, _} | rest]} = Roots.all()
      assert {:ok, _, _} = Root.verify_self(first)

      Enum.reduce(rest, Root.verify_self(first) |> elem(1), fn {v, bytes, _}, previous ->
        assert {:ok, root, _} = Root.follows(bytes, previous), "roots/#{v}.json does not follow"
        assert root["version"] == v
        {:ok, issued, _} = DateTime.from_iso8601(root["issued"])
        {:ok, expires, _} = DateTime.from_iso8601(root["expires"])
        assert DateTime.diff(expires, issued) in 1..@cap_seconds
        root
      end)
    end
  end

  describe "a roots dir of the test's own" do
    setup %{tmp_dir: dir} do
      k = key()

      v1 =
        root_envelope(
          %{version: 1, expires: year_from_now(), root: [k], batch: [k], issued: false},
          [k]
        )

      v2 = root_envelope(%{version: 2, expires: year_from_now(), root: [k], batch: [k]}, [k])
      %{dir: Path.join(dir, "roots"), k: k, v1: v1, v2: v2}
    end

    test "latest is the highest version; get serves each", %{dir: dir, v1: v1, v2: v2} do
      write_roots!(dir, [v1, v2])
      assert {:ok, 2, ^v2, %{"version" => 2}} = Roots.latest()
      assert {:ok, ^v1} = Roots.get(1)
      assert {:ok, ^v2} = Roots.get(2)
      assert :error = Roots.get(3)
      assert :error = Roots.get(0)
      assert :error = Roots.get("1")
    end

    test "a gap is an error, not a shorter chain", %{dir: dir, v1: v1, v2: v2} do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "1.json"), v1)
      File.write!(Path.join(dir, "3.json"), v2)
      roots_dir!(dir)
      assert {:error, why} = Roots.latest()
      assert why =~ "gap"
      assert :error = Roots.get(1)
    end

    test "a file whose payload names another version is an error", %{dir: dir, v1: v1} do
      write_roots!(dir, [v1, v1])
      assert {:error, "2.json is not a root envelope of version 2"} = Roots.all()
    end

    test "names other than N.json are ignored", %{dir: dir, v1: v1} do
      write_roots!(dir, [v1])

      for name <- ["01.json", "2.json.tmp", "README.md", "root.json"],
          do: File.write!(Path.join(dir, name), "x")

      assert {:ok, 1, ^v1, _} = Roots.latest()
    end

    test "an empty or missing dir is an error", %{dir: dir} do
      roots_dir!(Path.join(dir, "missing"))
      assert {:error, "cannot list " <> _} = Roots.latest()
      File.mkdir_p!(dir)
      roots_dir!(dir)
      assert {:error, "no root in " <> _} = Roots.latest()
    end
  end

  describe "the beta chain" do
    setup %{tmp_dir: dir} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      %{c: %{now: now, dir: dir, s1: p256_key()}}
    end

    test "official latest ignores roots_next", %{c: c} do
      %{next: v2} = beta_chain!(c)
      assert {:ok, 1, _, _} = Roots.latest()
      assert :error = Roots.get(2)
      assert {:ok, 2, ^v2, _} = Roots.latest(:beta)
      assert {:ok, ^v2} = Roots.get(2, :beta)
      assert {:ok, _} = Roots.get(1, :beta)
    end

    test "beta chain must continue the official one", %{c: c} do
      beta_chain!(c)
      File.rename!(Path.join(Roots.next_dir(), "2.json"), Path.join(Roots.next_dir(), "3.json"))
      assert {:error, msg} = Roots.all(:beta)
      assert msg =~ "without a gap"
    end

    test "a version in both dirs is an error", %{c: c} do
      %{next: v2} = beta_chain!(c)
      File.write!(Path.join(Roots.dir(), "2.json"), v2)
      assert {:error, msg} = Roots.all(:beta)
      assert msg =~ "both"
    end

    test "an empty or missing roots_next makes the beta latest the official latest", %{c: c} do
      beta_chain!(c)
      File.rm!(Path.join(Roots.next_dir(), "2.json"))
      assert Roots.latest(:beta) == Roots.latest()
      merge_env!(Roots, next_dir: Path.join(c.dir, "missing"))
      assert Roots.latest(:beta) == Roots.latest()
    end
  end
end
