defmodule NccWorker.NativeBuildTest do
  use ExUnit.Case, async: true

  alias NccWorker.{BuildCache, BuildSelection, NativeBuild}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf(dir) end)
  end

  # A Hex tarball whose `metadata.config` lists `build_tools` (`nil`: no key).
  defp tools_tarball(build_tools) do
    meta =
      [{"name", "x"}, {"version", "1.0.0"}] ++
        if(build_tools, do: [{"build_tools", build_tools}], else: [])

    meta = Enum.map_join(meta, "", &IO.chardata_to_string(:io_lib.format(~c"~p.~n", [&1])))
    path = Path.join(System.tmp_dir!(), "ncc-tools-#{System.unique_integer([:positive])}.tar")
    :ok = :erl_tar.create(String.to_charlist(path), [{~c"metadata.config", meta}])
    bytes = File.read!(path)
    File.rm!(path)
    bytes
  end

  # A Hex tarball with no `build_tools` whose `contents.tar.gz` holds
  # `members` (path => body), as erlang.mk publishes (dbus, eministat).
  defp contents_tarball(members) do
    n = System.unique_integer([:positive])
    gz = Path.join(System.tmp_dir!(), "ncc-members-#{n}.tar.gz")
    entries = for {p, b} <- members, do: {String.to_charlist(p), b}
    :ok = :erl_tar.create(String.to_charlist(gz), entries, [:compressed])
    meta = ~s({<<"name">>,<<"x">>}.\n{<<"version">>,<<"1.0.0">>}.\n)
    path = Path.join(System.tmp_dir!(), "ncc-members-#{n}.tar")

    outer = [
      {~c"VERSION", "3"},
      {~c"metadata.config", meta},
      {~c"contents.tar.gz", File.read!(gz)}
    ]

    :ok = :erl_tar.create(String.to_charlist(path), outer)
    bytes = File.read!(path)
    File.rm!(path)
    File.rm!(gz)
    bytes
  end

  # The verified tarball of each dependency `dep/4` made, by name.
  defp tarball_of(root), do: &read_tarball(root, &1)

  defp read_tarball(root, name) do
    case File.read(Path.join([root, "tarballs", name <> ".tar"])) do
      {:ok, bytes} -> bytes
      _ -> nil
    end
  end

  # deps/<name> with `files` (path => body), its lock entry's managers and
  # a verified tarball whose `build_tools` are the same; `nil` managers
  # leave the dependency out of the lock and give it no tarball.
  defp dep(root, name, files, managers) do
    dir = Path.join([root, "deps", name])
    File.mkdir_p!(dir)

    Enum.each(files, fn {path, body} ->
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), body)
    end)

    lock = Path.join(root, "mix.lock")
    {entries, _} = if File.exists?(lock), do: Code.eval_file(lock), else: {%{}, []}

    entries =
      if managers,
        do:
          Map.put(
            entries,
            name,
            {:hex, String.to_atom(name), "1.0.0", "i", managers, [], "hexpm", "o"}
          ),
        else: entries

    File.write!(lock, inspect(entries, limit: :infinity))

    if managers do
      File.mkdir_p!(Path.join(root, "tarballs"))
      tools = Enum.map(managers, &Atom.to_string/1)
      File.write!(Path.join([root, "tarballs", name <> ".tar"]), tools_tarball(tools))
    end

    dir
  end

  describe "computed/2 (Mix.Dep.Loader: lock managers, then files)" do
    test "mix wins over rebar3, which wins over the files", %{tmp_dir: root} do
      dir = dep(root, "x", %{"Makefile" => "all:\n", "rebar.config" => "{erl_opts, []}.\n"}, [])
      assert NativeBuild.computed(["make", "rebar3"], dir) == "rebar3"
      assert NativeBuild.computed(["rebar3", "mix"], dir) == "mix"
      assert NativeBuild.computed(["make"], dir) == "rebar3"
      assert NativeBuild.computed(nil, dir) == nil
    end

    test "an empty managers list falls to the files: mix.exs, rebar files, then Makefile",
         %{tmp_dir: root} do
      assert NativeBuild.computed([], dep(root, "m", %{"mix.exs" => ""}, [])) == "mix"
      assert NativeBuild.computed([], dep(root, "r", %{"rebar.lock" => ""}, [])) == "rebar3"
      assert NativeBuild.computed([], dep(root, "k", %{"Makefile" => ""}, [])) == "make"
      assert NativeBuild.computed([], dep(root, "e", %{}, [])) == nil
    end
  end

  test "split/1 declassifies only a native build file Mix never runs", %{tmp_dir: root} do
    dep(root, "ranch", %{"Makefile" => "all:\n", "src/ranch.erl" => "-module(ranch).\n"}, [
      :make,
      :rebar3
    ])

    dep(root, "makeonly", %{"Makefile" => "all:\n"}, [:make])
    dep(root, "csrc", %{"c_src/x.c" => "", "rebar.config" => "{erl_opts, []}.\n"}, [:rebar3])
    dep(root, "emake", %{"Makefile" => "", "mix.exs" => "compilers: [:elixir_make]"}, [:mix])
    dep(root, "unlocked", %{"Makefile" => "all:\n"}, nil)
    dep(root, "plain", %{"mix.exs" => "defmodule P.MixProject do end"}, [:mix])
    # A Makefile Mix never runs beside another rule-2 refusal stays native.
    dep(root, "portenv", %{"Makefile" => "", "rebar.config" => "{port_env, []}.\n"}, [
      :make,
      :rebar3
    ])

    dep(root, "target", %{"Makefile" => "", "lib/t.ex" => "Mix.target()"}, [:make, :rebar3])
    dep(root, "nerves_foo", %{"Makefile" => "", "src/f.erl" => "-module(f).\n"}, [:make, :rebar3])
    dep(root, "csrcmix", %{"Makefile" => "", "c_src/x.c" => "", "mix.exs" => ""}, [:mix])

    assert NativeBuild.split(root, tarball_of(root)) ==
             {[
                "csrc",
                "csrcmix",
                "emake",
                "makeonly",
                "nerves_foo",
                "portenv",
                "target",
                "unlocked"
              ], %{"ranch" => "rebar3"}}
  end

  test "split/4 skips the package's own doc files only, and nothing else (revision 21)",
       %{tmp_dir: root} do
    readme = "Build with `MIX_TARGET=rpi4 mix firmware`, or `Mix.target()`.\n"
    mix_exs = "defmodule P.MixProject do end\n"
    docs = %{"README.md" => readme, "CHANGELOG.markdown" => readme, "LICENSE" => readme}
    plain = Map.put(docs, "mix.exs", mix_exs)

    dep(root, "fledex", plain, [:mix])
    dep(root, "docdep", plain, [:mix])
    # Really native, or a target read in code, with the same README.
    dep(root, "emake", Map.put(docs, "mix.exs", "compilers: [:elixir_make]"), [:mix])
    dep(root, "csrc", Map.merge(plain, %{"c_src/x.c" => ""}), [:mix])
    dep(root, "zigler", Map.put(docs, "mix.exs", "[app: :zigler]"), [:mix])
    dep(root, "code", Map.put(plain, "lib/t.ex", "def t, do: Mix.target()"), [:mix])
    dep(root, "notes", Map.put(plain, "notes.rst", readme), [:mix])
    dep(root, "nerves_x", plain, [:mix])
    # Mix runs make for it, or nothing says which manager: native.
    dep(root, "mk", Map.merge(docs, %{"Makefile" => "all:\n"}), [:make])
    dep(root, "unlocked", plain, nil)

    all = ~w(code csrc docdep emake fledex mk nerves_x notes unlocked zigler)

    for package <- ~w(code csrc emake mk nerves_x notes unlocked zigler) do
      assert NativeBuild.split(root, tarball_of(root), nil, package: package) == {all, %{}},
             package
    end

    assert NativeBuild.split(root, tarball_of(root), nil, package: "fledex") ==
             {all -- ["fledex"], %{"fledex" => "mix"}}

    # As a dependency, the same package keeps its doc files: split/2.
    assert NativeBuild.split(root, tarball_of(root)) == {all, %{}}

    assert NativeBuild.split(root, tarball_of(root), nil, package: "docdep") ==
             {all -- ["docdep"], %{"docdep" => "mix"}}

    # Rule 1, the build cache keys and the static rules' `own: true` do not move.
    deps = Path.join(root, "deps")
    refute BuildCache.dep_target_agnostic?(deps, "fledex")
    refute BuildCache.dep_target_agnostic_rule2?(deps, "fledex", "mix")
    assert BuildCache.dep_target_agnostic_rule2?(deps, "fledex", "mix", own: true)
    assert BuildCache.dep_target_agnostic_rule2?(deps, "zigler", "mix", own: true)
    refute BuildCache.dep_target_agnostic_rule2?(deps, "zigler", "mix", docs: false)
  end

  # S3: with `native_side: true` a dependency whose only target mention is a
  # bare `alias Mix` (pfx) or a `function_exported('Elixir.Mix', ...)`
  # check (tls_certificate_check) leaves the native list.
  test "split/4 with native_side reads those mentions finer", %{tmp_dir: root} do
    alias_mix = "defmodule Mix.Tasks.X do\n  use Mix.Task\n  alias Mix\nend\n"

    exported =
      "case erlang:function_exported('Elixir.Mix', module_info, 1) of _ -> CONFIG end.\n"

    dep(root, "pfx", %{"mix.exs" => "defmodule P do end", "lib/x.ex" => alias_mix}, [:mix])

    dep(root, "tcc", %{"rebar.config" => "{deps, []}.", "rebar.config.script" => exported}, [
      :rebar3
    ])

    dep(root, "reads", %{"mix.exs" => "defmodule R do end", "lib/t.ex" => "@t Mix.target()"}, [
      :mix
    ])

    assert NativeBuild.split(root, tarball_of(root)) == {~w(pfx reads tcc), %{}}

    assert NativeBuild.split(root, tarball_of(root), nil, native_side: true) ==
             {["reads"], %{"pfx" => "mix", "tcc" => "rebar3"}}
  end

  test "under make or no manager, the rule-2 predicate is dep_target_agnostic?/2",
       %{tmp_dir: root} do
    fixtures = %{
      "plain" => %{"mix.exs" => "defmodule P.MixProject do end"},
      "makefile" => %{"Makefile" => "all:\n", "src/a.erl" => "-module(a).\n"},
      "cmake" => %{"CMakeLists.txt" => "", "mix.exs" => ""},
      "gnumake" => %{"GNUmakefile" => ""},
      "csrc" => %{"c_src/x.c" => ""},
      "zig" => %{"zig_src/x.zig" => ""},
      "emake" => %{"mix.exs" => "compilers: [:elixir_make]"},
      "rustler" => %{"mix.exs" => "{:rustler, \"~> 0.30\"}"},
      "portspecs" => %{"rebar.config" => "{port_specs, []}.\n"},
      "portenv" => %{"rebar.config" => "{port_env, []}.\n"},
      "target" => %{"lib/t.ex" => "Mix.target()"},
      "nerves_foo" => %{"mix.exs" => ""}
    }

    Enum.each(fixtures, fn {name, files} -> dep(root, name, files, [:rebar3]) end)
    deps = Path.join(root, "deps")

    for name <- ["missing" | Map.keys(fixtures)], manager <- ["make", nil] do
      assert BuildCache.dep_target_agnostic_rule2?(deps, name, manager) ==
               BuildCache.dep_target_agnostic?(deps, name),
             "#{name} under #{inspect(manager)}"
    end

    # Only the plain one is agnostic, so the comparison above is not vacuous.
    assert Enum.filter(Map.keys(fixtures), &BuildCache.dep_target_agnostic?(deps, &1)) ==
             ["plain"]
  end

  test "rule 1, the build cache and the Nerves classification do not move", %{tmp_dir: root} do
    dep(root, "ranch", %{"Makefile" => "all:\n", "src/ranch.erl" => "-module(ranch).\n"}, [
      :make,
      :rebar3
    ])

    deps = Path.join(root, "deps")

    # `BuildCache.agnostic_deps/4`, and so the `plan/6` keys, and
    # `classify/4` read only this predicate.
    refute BuildCache.dep_target_agnostic?(deps, "ranch")
    assert BuildCache.dep_target_agnostic_rule2?(deps, "ranch", "rebar3")
    refute BuildCache.dep_target_agnostic_rule2?(deps, "ranch", "make")
    refute BuildCache.dep_target_agnostic_rule2?(deps, "ranch", nil)
    assert BuildSelection.classify(root, "ranch", "", %{"root" => ["ranch"]}) == :firmware
  end

  # Design S24 A3 (I10): with no `build_tools`, the manager Mix infers
  # (`Mix.Dep.Loader.infer_manager/1`'s order), read from the verified
  # tarball's exact root member names, never from the disk.
  describe "no build_tools: the manager from the tarball's root members" do
    test "mix.exs, then a rebar file, then a Makefile, at the root only", %{tmp_dir: root} do
      dest = Path.join(root, "deps/x")
      File.mkdir_p!(dest)
      manager = &NativeBuild.manager({:binary, contents_tarball(&1)}, dest)

      assert manager.(%{"rebar.lock" => "", "src/x.erl" => ""}) == "rebar3"
      assert manager.(%{"rebar" => ""}) == "rebar3"
      assert manager.(%{"rebar.config.script" => ""}) == "rebar3"
      assert manager.(%{"mix.exs" => "", "rebar.config" => "", "Makefile" => ""}) == "mix"
      assert manager.(%{"Makefile" => "all:\n", "src/x.erl" => ""}) == "make"
      assert manager.(%{"Makefile.win" => ""}) == "make"
      assert manager.(%{"src/x.erl" => "", "README.md" => ""}) == nil

      # An exact root name: a nested mix.exs or Makefile does not count.
      assert manager.(%{"test/fixtures/mix.exs" => "", "rebar.config" => ""}) == "rebar3"
      assert manager.(%{"test/fixtures/mix.exs" => "", "c_src/Makefile" => ""}) == nil
      assert manager.(%{"lib/mix.exs.txt" => "", "xmix.exs" => ""}) == nil

      # The disk is never read: a mix.exs the tarball lacks changes nothing.
      File.write!(Path.join(dest, "mix.exs"), "")
      assert manager.(%{"rebar.config" => ""}) == "rebar3"

      # A tarball whose contents cannot be read says nothing.
      assert NativeBuild.manager({:binary, tools_tarball(nil)}, dest) == nil
      # With `build_tools`, they decide as before.
      assert NativeBuild.manager({:binary, tools_tarball(["rebar3"])}, dest) == "rebar3"
    end

    test "split/4 declassifies an erlang.mk dependency by its rebar.config", %{tmp_dir: root} do
      files = %{"Makefile" => "all:\n", "erlang.mk" => "", "rebar.config" => "{deps, []}.\n"}
      files = Map.put(files, "src/dbus.erl", "-module(dbus).\n")
      dep(root, "dbus", files, nil)
      File.mkdir_p!(Path.join(root, "tarballs"))
      File.write!(Path.join(root, "tarballs/dbus.tar"), contents_tarball(files))

      assert NativeBuild.split(root, tarball_of(root)) == {[], %{"dbus" => "rebar3"}}

      # Without a rebar file it is make's, and stays native.
      dep(root, "mkonly", %{"Makefile" => "all:\n", "src/m.erl" => "-module(m).\n"}, nil)
      mk = %{"Makefile" => "all:\n", "src/m.erl" => "-module(m).\n"}
      File.write!(Path.join(root, "tarballs/mkonly.tar"), contents_tarball(mk))
      assert NativeBuild.split(root, tarball_of(root)) == {["mkonly"], %{"dbus" => "rebar3"}}
    end
  end

  describe "the build tools come from the verified tarball, never mix.lock" do
    test "build_tools/1 reads metadata.config and fails closed" do
      assert NativeBuild.build_tools(tools_tarball(["make", "rebar3"])) == ["make", "rebar3"]
      assert NativeBuild.build_tools(tools_tarball(nil)) == nil
      assert NativeBuild.build_tools(tools_tarball([])) == nil
      assert NativeBuild.build_tools("not a tar") == nil
      assert NativeBuild.build_tools(nil) == nil
    end

    test "a lock saying rebar3 over a tarball saying make stays native", %{tmp_dir: root} do
      dep(root, "ranch", %{"Makefile" => "all:\n", "src/ranch.erl" => "-module(ranch).\n"}, [
        :rebar3
      ])

      File.write!(Path.join([root, "tarballs", "ranch.tar"]), tools_tarball(["make"]))
      assert NativeBuild.split(root, tarball_of(root)) == {["ranch"], %{}}

      # No verified tarball: native, whatever the lock says.
      assert NativeBuild.split(root, fn _ -> nil end) == {["ranch"], %{}}

      # The tarball agreeing declassifies it.
      File.write!(Path.join([root, "tarballs", "ranch.tar"]), tools_tarball(["rebar3"]))
      assert NativeBuild.split(root, tarball_of(root)) == {[], %{"ranch" => "rebar3"}}

      dest = Path.join([root, "deps", "ranch"])
      assert NativeBuild.manager({:binary, tools_tarball(["make"])}, dest) == "make"
      assert NativeBuild.manager({:binary, tools_tarball(["make", "rebar3"])}, dest) == "rebar3"
      assert NativeBuild.manager(nil, dest) == nil
    end
  end
end
