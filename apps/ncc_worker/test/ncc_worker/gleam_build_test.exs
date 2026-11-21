defmodule NccWorker.GleamBuildTest do
  use ExUnit.Case, async: true

  alias NccWorker.GleamBuild

  @moduletag :tmp_dir

  # lustre's shape, cut down: the package `app` on `json` on `stdlib`, every
  # one a Gleam release (gleam.toml, no Mix build file, `[:gleam]` or `[]`).
  @lock """
  %{
    "app": {:hex, :app, "1.0.0", "i-app", [:gleam], [{:json, ">= 1.0.0", [hex: :json, repo: "hexpm", optional: false]}], "hexpm", "o-app"},
    "json": {:hex, :json, "3.1.0", "i-json", [:gleam], [{:stdlib, ">= 0.51.0", [hex: :stdlib, repo: "hexpm", optional: false]}], "hexpm", "o-json"},
    "stdlib": {:hex, :stdlib, "1.1.0", "i-stdlib", [], [], "hexpm", "o-stdlib"},
  }
  """

  @closure ["app", "json", "stdlib"]

  defp project(dir, opts \\ []) do
    proj = Path.join(dir, "proj")
    File.mkdir_p!(proj)
    File.write!(Path.join(proj, "mix.lock"), Keyword.get(opts, :lock, @lock))

    File.write!(
      Path.join(proj, "mix.exs"),
      "defp deps do\n  [\n    {:app, \"== 1.0.0\"}\n  ]\nend\n"
    )

    for app <- Keyword.get(opts, :fetched, @closure), do: gleam_dep(proj, app)
    proj
  end

  defp gleam_dep(proj, app) do
    dir = Path.join([proj, "deps", app])
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "gleam.toml"), ~s(name = "#{app}"\n))
    File.write!(Path.join(dir, "src/#{app}.gleam"), "pub fn f() { 1 }\n")
    dir
  end

  defp paths(dir) do
    out = Path.join(dir, "out")
    File.mkdir_p!(Path.join(out, "logs"))
    %{work_dir: dir, output_dir: out, logs_dir: Path.join(out, "logs")}
  end

  # A stand-in for `gleam`: `--version` prints `version`, and
  # `compile-package` writes what the real one does, a beam and a `.app` in
  # `<out>/ebin`. `bake:` names apps whose beam holds its `--out` dir in a
  # literal, as a build that reads its build root would.
  defp fake_gleam(parent, opts \\ []) do
    version = Keyword.get(opts, :version, "1.19.2")
    bake = Keyword.get(opts, :bake, [])
    fail = Keyword.get(opts, :fail, [])

    fn
      ["--version"], _cmd_opts ->
        {"gleam #{version}\n", 0}

      ["compile-package" | _] = args, cmd_opts ->
        send(parent, {:gleam, args, cmd_opts})
        out = value(args, "--out")
        app = Path.basename(out)

        if app in fail,
          do: {"error: Unknown module\n  ┌─ src/#{app}.gleam:1:1\n", 1},
          else: fake_build(out, app, literal(app, bake, out))
    end
  end

  defp literal(app, bake, out), do: if(app in bake, do: out, else: "same")

  # What the fake writes for `app` into `out`: a beam whose one function
  # returns `literal`, its `.app`, and a `.cache` naming the out dir.
  defp fake_build(out, app, literal) do
    # The source file names the root, as an FFI file's does: it reaches
    # `Dbgi` and `Line` only.
    forms = [
      {:attribute, 1, :file, {String.to_charlist(Path.join(out, "x.erl")), 1}},
      {:attribute, 1, :module, String.to_atom(app)},
      {:attribute, 1, :export, [f: 0]},
      {:function, 1, :f, 0, [{:clause, 1, [], [], [string_form(literal)]}]}
    ]

    {:ok, _, beam} = :compile.forms(forms, [:debug_info])
    File.mkdir_p!(Path.join(out, "ebin"))
    File.write!(Path.join([out, "ebin", app <> ".beam"]), beam)

    File.write!(
      Path.join([out, "ebin", app <> ".app"]),
      ~s({application, #{app}, [{vsn, "1.0.0"}, {modules, [#{app}]}]}.\n)
    )

    File.mkdir_p!(Path.join(out, "_gleam_artefacts"))
    File.write!(Path.join([out, "_gleam_artefacts", app <> ".cache"]), out)
    {"Compiled in 0.01s\n", 0}
  end

  defp string_form(literal),
    do:
      {:bin, 1,
       [{:bin_element, 1, {:string, 1, String.to_charlist(literal)}, :default, :default}]}

  defp gleam_call do
    receive do
      {:gleam, args, cmd_opts} -> {args, cmd_opts}
    after
      0 -> flunk("gleam ran fewer times than expected")
    end
  end

  defp value(args, flag) do
    i = Enum.find_index(args, &(&1 == flag))
    Enum.at(args, i + 1)
  end

  defp ok_trees, do: fn _project_dir -> Map.new(@closure, &{&1, {:ok, []}}) end

  defp compile(proj, dir, opts) do
    GleamBuild.compile(
      proj,
      "app",
      paths(dir),
      Keyword.merge(
        [gleam: fake_gleam(self()), trees: ok_trees(), deps_get: fn _, _ -> :ok end, env: []],
        opts
      )
    )
  end

  test "compiles the closure dependencies first, the way Mix's gleam manager does",
       %{tmp_dir: dir} do
    proj = project(dir)

    assert {:ok, %{host: %{status: :pass}, verdict: verdict}} = compile(proj, dir, [])

    lib = Path.join([proj, "_build", "host", "lib"])

    for app <- ["stdlib", "json", "app"] do
      assert_received {:gleam, args, cmd_opts}
      dest = Path.join([proj, "deps", app])

      assert args == [
               "compile-package",
               "--no-dev",
               "--target",
               "erlang",
               "--package",
               dest,
               "--out",
               Path.join(lib, app),
               "--lib",
               lib
             ]

      assert cmd_opts[:cd] == dest
      assert {"ERL_LIBS", lib} in cmd_opts[:env]
      assert {"ERL_COMPILER_OPTIONS", nil} in cmd_opts[:env]
    end

    assert %{
             status: :pass,
             manager: "gleam",
             compile_env: [],
             compile_inputs: [%{"kind" => "gleam", "version" => "1.19.2"}]
           } = verdict

    assert verdict.observations["trace_stats"]["judge_compile"] == "finished"
    assert verdict.observations["gleam"]["closure"] == ["stdlib", "json", "app"]
    assert File.regular?(Path.join([lib, "app", "ebin", "app.beam"]))
  end

  test "the second build in another root runs with another home and one scheduler",
       %{tmp_dir: dir} do
    proj = project(dir)
    assert {:ok, %{verdict: %{status: :pass}}} = compile(proj, dir, [])

    calls = for _ <- 1..6, do: gleam_call()
    {first, second} = Enum.split(calls, 3)

    for {{_, a}, {b_args, b}} <- Enum.zip(first, second) do
      refute String.starts_with?(value(b_args, "--out"), proj)
      assert {"ERL_AFLAGS", "+S 1"} in b[:env]
      refute List.keyfind(a[:env], "HOME", 0) == List.keyfind(b[:env], "HOME", 0)
    end

    refute File.exists?(GleamBuild.second_root(proj))
  end

  test "a closure dependency's missing tree is fetched at its locked version", %{tmp_dir: dir} do
    proj = project(dir, fetched: ["app"])
    parent = self()

    deps_get = fn project_dir, _env ->
      send(parent, {:deps_get, File.read!(Path.join(project_dir, "mix.exs"))})
      for app <- ["json", "stdlib"], do: gleam_dep(project_dir, app)
      :ok
    end

    assert {:ok, %{verdict: %{status: :pass}}} = compile(proj, dir, deps_get: deps_get)
    assert_received {:deps_get, mix_exs}
    assert mix_exs =~ ~s({:json, "== 3.1.0"})
    assert mix_exs =~ ~s({:stdlib, "== 1.1.0"})
  end

  test "a closure dependency gleam does not build refuses, compiling nothing", %{tmp_dir: dir} do
    proj = project(dir)
    File.write!(Path.join([proj, "deps", "stdlib", "rebar.config"]), "{erl_opts, []}.\n")

    assert {:ok, %{gleam_skip: "gleam closure has a non-Gleam dependency: stdlib"}} =
             compile(proj, dir, [])

    refute_received {:gleam, _, _}
  end

  test "Elixir FFI anywhere in the closure refuses", %{tmp_dir: dir} do
    proj = project(dir)
    File.write!(Path.join([proj, "deps", "json", "src", "json_ffi.ex"]), "defmodule J do end\n")

    assert {:ok, %{gleam_skip: "gleam package compiles Elixir: json"}} = compile(proj, dir, [])
  end

  test "an Erlang FFI file naming a parse or core transform refuses", %{tmp_dir: dir} do
    for {name, text} <- [
          {"src/x_ffi.erl", "-compile({parse_transform, x}).\n"},
          {"include/x.hrl", "-compile([{core_transform, x}]).\n"}
        ] do
      sub = Path.join(dir, "c#{System.unique_integer([:positive])}")
      proj = project(sub)
      path = Path.join([proj, "deps", "stdlib", name])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)

      assert {:ok, %{gleam_skip: "gleam FFI uses a parse transform: stdlib (" <> rest}} =
               compile(proj, sub, [])

      assert rest == name <> ")"
    end
  end

  test "a tree that is not its verified tarball refuses", %{tmp_dir: dir} do
    proj = project(dir)

    differs = fn _ ->
      Map.new(@closure, &{&1, {:ok, []}}) |> Map.put("json", {:differs, "extra file x"})
    end

    assert {:ok, %{gleam_skip: "dependency tree differs from its tarball: json (extra file x)"}} =
             compile(proj, dir, trees: differs)

    unverified = fn _ -> Map.new(@closure, &{&1, {:ok, []}}) |> Map.delete("stdlib") end

    assert {:ok, %{gleam_skip: "gleam dependency tree not verified: stdlib (not checked)"}} =
             compile(proj, dir, trees: unverified)
  end

  test "code that differs between the two roots refuses", %{tmp_dir: dir} do
    proj = project(dir)

    assert {:ok, %{gleam_skip: "gleam build differs between build roots: json/ebin/json.beam"}} =
             compile(proj, dir, gleam: fake_gleam(self(), bake: ["json"]))
  end

  test "metadata chunks and gleam's own caches may differ between the roots", %{tmp_dir: dir} do
    # The fake's beams name their root in `Dbgi` and `Line`, and its `.cache`
    # is the out dir itself, as gleam's holds the source path.
    proj = project(dir)
    assert {:ok, %{verdict: %{status: :pass}}} = compile(proj, dir, [])

    beam = File.read!(Path.join([proj, "_build", "host", "lib", "json", "ebin", "json.beam"]))
    assert beam =~ proj
  end

  test "a failed gleam compile is the package's compile failure, named", %{tmp_dir: dir} do
    proj = project(dir)

    assert {:ok, %{host: %{status: :fail, error: error, log_tail: tail}}} =
             compile(proj, dir, gleam: fake_gleam(self(), fail: ["json"]))

    assert error == "gleam compile-package of json exited with code 1"
    assert tail =~ "Unknown module"
  end

  test "an image without a usable gleam is a worker failure", %{tmp_dir: dir} do
    proj = project(dir)
    none = fn ["--version"], _ -> {"", 127} end
    assert {:error, {:gleam_unavailable, _}} = compile(proj, dir, gleam: none)
  end

  test "the argv is the one elixir-lang/elixir#14262 runs" do
    assert GleamBuild.argv("/p/deps/x", "/p/_build/host/lib") == [
             "compile-package",
             "--no-dev",
             "--target",
             "erlang",
             "--package",
             "/p/deps/x",
             "--out",
             "/p/_build/host/lib/x",
             "--lib",
             "/p/_build/host/lib"
           ]
  end

  # The real binary, where one is on PATH (the toolchain image has it; CI and
  # most laptops do not): a Gleam module and an Erlang FFI file build, and
  # build the same in the second root.
  @tag :gleam
  test "the image's gleam builds a package and passes its second build", %{tmp_dir: dir} do
    lock = """
    %{
      "app": {:hex, :app, "1.0.0", "i-app", [:gleam], [], "hexpm", "o-app"},
    }
    """

    proj = project(dir, lock: lock, fetched: ["app"])
    src = Path.join([proj, "deps", "app", "src"])

    File.write!(
      Path.join([proj, "deps", "app", "gleam.toml"]),
      ~s(name = "app"\nversion = "1.0.0"\n)
    )

    File.write!(Path.join(src, "app.gleam"), """
    @external(erlang, "app_ffi", "id")
    pub fn id(x: Int) -> Int

    pub fn twice(x: Int) -> Int {
      let assert True = x >= 0
      id(x) * 2
    }
    """)

    File.write!(
      Path.join(src, "app_ffi.erl"),
      "-module(app_ffi).\n-export([id/1]).\nid(X) -> X.\n"
    )

    trees = fn _ -> %{"app" => {:ok, []}} end

    assert {:ok, %{host: %{status: :pass}, verdict: verdict}} =
             GleamBuild.compile(proj, "app", paths(dir), trees: trees, env: [])

    assert [%{"kind" => "gleam", "version" => version}] = verdict.compile_inputs
    assert {:ok, ^version} = Compatibility.Gleam.parse_version("gleam " <> version)

    ebin = Path.join([proj, "_build", "host", "lib", "app", "ebin"])
    assert File.regular?(Path.join(ebin, "app.beam"))
    assert File.regular?(Path.join(ebin, "app_ffi.beam"))
    assert File.read!(Path.join(ebin, "app.app")) =~ ~s({vsn, "1.0.0"})
  end
end
