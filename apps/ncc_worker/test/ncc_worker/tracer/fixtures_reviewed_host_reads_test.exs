defmodule NccWorker.Tracer.FixturesReviewedHostReadsTest do
  # Judge revision 31 on a real compile: an oban-shaped path dependency
  # whose `Oban.Testing` body evaluates `Config.new([])`, as oban 2.15.4 to
  # 2.22.1 do, compiled once under the real tracer. Pins the four events
  # `ReviewedHostReads` names on the running toolchain, and that a release
  # it does not list keeps every refusal. Starts a real `elixir` VM: the
  # :real_vm group.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.Portability.{ReviewedHostReads, Trees}
  alias NccWorker.TracerFixtures

  import NccWorker.TracerFixtures, only: [lib: 3]

  @moduletag timeout: 600_000

  # oban's `Config.new/1`, `validate/1`, `node_name/1` and `normalize/1`,
  # cut down to what `Config.new([])` runs.
  @config """
  defmodule Oban.Config do
    defstruct node: nil, queues: [], plugins: []

    def new(opts) when is_list(opts) do
      opts = normalize(opts)

      with {:error, reason} <- validate(opts) do
        raise ArgumentError, reason
      end

      struct!(__MODULE__, opts)
    end

    def validate(opts) when is_list(opts) do
      opts = normalize(opts)
      if Regex.match?(~r/^\\S+$/, opts[:node]), do: :ok, else: {:error, "bad :node"}
    end

    def node_name(env \\\\ System.get_env()) do
      cond do
        Node.alive?() ->
          to_string(node())

        Map.has_key?(env, "DYNO") ->
          Map.get(env, "DYNO")

        true ->
          :inet.gethostname()
          |> elem(1)
          |> to_string()
      end
    end

    defp normalize(opts) do
      opts
      |> Keyword.put_new(:node, node_name())
      |> Keyword.update(:queues, [], & &1)
      |> Keyword.update(:plugins, [], & &1)
    end
  end
  """

  @testing """
  defmodule Oban.Testing do
    alias Oban.Config

    @conf_keys []
               |> Config.new()
               |> Map.from_struct()
               |> Map.keys()

    def conf_keys, do: @conf_keys
  end
  """

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-hostreads-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)

    hex_home = Path.join(root, "hex")
    release = TracerFixtures.hex_release(hex_home, "oban", ["lib", "mix.exs"])

    deps = %{
      "oban" => %{files: %{"lib/oban/config.ex" => @config, "lib/oban/testing.ex" => @testing}}
    }

    proj = TracerFixtures.project(root, ["oban"], deps)

    %{
      proj: proj,
      traced: TracerFixtures.trace(proj, ["oban"]),
      opts: [releases: Map.new([release]), hex_home: hex_home]
    }
  end

  # The fixture's own lines, as a reviewed release names them.
  defp fixture_release do
    lines = String.split(@config, "\n")
    line = fn text -> Enum.find_index(lines, &String.contains?(&1, text)) + 1 end
    %{def_line: line.("def node_name("), read_line: line.(":inet.gethostname()")}
  end

  defp oban_events(ctx) do
    for %{"user" => %{"module" => "Elixir.Oban." <> _}} = event <- ctx.traced.report.events,
        do: event
  end

  # `Node.alive?/0` and `to_string/1` may load `Node` and a `String.Chars`
  # implementation on the way: a code-loading probe, a beam read and an
  # `otp_release` read, which other rules allow and this one never takes.
  test "Config.new([]) makes exactly the four host reads ReviewedHostReads names", ctx do
    reviewed = %{"oban" => fixture_release()}

    {host, other} =
      Enum.split_with(oban_events(ctx), &(&1["channel"] in ~w(env network programs config)))

    assert host |> Enum.map(&{&1["channel"], &1["mfa"]}) |> Enum.uniq() |> Enum.sort() == [
             {"config", "application:get_env/2"},
             {"env", "os:env/0"},
             {"network", "inet:gethostname/0"},
             {"programs", "erlang:open_port/2"}
           ]

    window_ctx =
      NccWorker.Portability.Context.build(ctx.proj, "oban", ctx.traced.report, [], ctx.opts)

    for event <- host,
        do:
          assert(ReviewedHostReads.reviewed?("oban", event, reviewed, window_ctx), inspect(event))

    for event <- other do
      assert event["channel"] in ~w(probe file_read os_identity), inspect(event)
      refute ReviewedHostReads.reviewed?("oban", event, reviewed, window_ctx), inspect(event)
    end
  end

  # Round 4 (review R3-B1): the review judged on real compiles, with the
  # fixture's own release reviewed (`judge/5`'s `reviewed_host_reads:`). A
  # project of `deps` (oban among them), every dependency a verified Hex
  # release, the tree snapshot taken before the compile.
  defp oban_project(root, deps, top) do
    home = Path.join(root, "hex")
    proj = TracerFixtures.project(root, top, deps)

    releases =
      Map.new(Map.keys(deps), fn app ->
        dir = Path.join([proj, "deps", app])

        files =
          for path <- Path.wildcard(Path.join(dir, "**")),
              File.regular?(path),
              rel = Path.relative_to(path, dir),
              rel != "hex_metadata.config",
              do: rel

        contents = Map.new(files, &{&1, File.read!(Path.join(dir, &1))})
        TracerFixtures.hex_release(home, app, files, contents, [{"build_tools", ["mix"]}])
      end)

    trees = Trees.snapshot(proj, releases, home, [])
    traced = TracerFixtures.trace(proj, top)
    assert {:ok, 0} = traced.result, traced.log
    {proj, traced, [releases: releases, hex_home: home, trees: trees]}
  end

  defp oban_table(opts) do
    release =
      Map.merge(fixture_release(), %{version: "0.1.0", checksum: opts[:releases]["oban"].checksum})

    %{"oban" => Map.put(ReviewedHostReads.reviewed()["oban"], :releases, [release])}
  end

  @oban %{files: %{"lib/oban/config.ex" => @config, "lib/oban/testing.ex" => @testing}}

  test "a reviewed release's real compile passes with the reads dropped", %{proj: base} do
    root = Path.join(Path.dirname(Path.dirname(base)), "reviewed")
    {proj, traced, opts} = oban_project(root, %{"oban" => @oban}, ["oban"])

    # Each reviewed read started in Oban.Testing's own body.
    for %{"user" => %{"module" => "Elixir.Oban.Config"}} = e <- traced.report.events,
        e["channel"] in ~w(env network programs config),
        do: assert(%{"file" => "lib/oban/testing.ex"} = e["origin"], inspect(e))

    v =
      TracerFixtures.judge(
        proj,
        "oban",
        traced,
        [],
        opts ++ [reviewed_host_reads: oban_table(opts)]
      )

    assert %{status: :pass} = v, inspect({v.reason, v.observations["refusals"]})
    assert v.observations["trace_stats"]["reviewed_host_reads"] == ["oban"]
  end

  # Round 5 (review R4-I1): a dependency compiled before oban defines a new
  # module of its own at compile time with `Module.create/3`, as postgrex's
  # `Postgrex.DefaultTypes` does in every Postgres closure: the drop holds.
  test "a dependency's Module.create/3 of a new module before oban keeps the drop",
       %{proj: base} do
    types = %{
      files: %{
        "lib/aa_types.ex" => """
        defmodule AaTypes do
          Module.create(AaTypes.Default, quote(do: def(x, do: 1)), Macro.Env.location(__ENV__))
          def x, do: 1
        end
        """
      }
    }

    root = Path.join(Path.dirname(Path.dirname(base)), "types")
    # oban depends on it here, so Mix compiles it first (in a real closure
    # postgrex is oban's optional dependency).
    deps = %{"oban" => Map.put(@oban, :deps, ["aa_types"]), "aa_types" => types}
    {proj, traced, opts} = oban_project(root, deps, ["oban"])
    assert ["aa_types", "oban"] = Enum.map(traced.report.windows, & &1.app)

    assert Enum.any?(
             traced.report.events,
             &(&1["mfa"] == "Module.create/3" and &1["arg"]["module"] == "Elixir.AaTypes.Default")
           )

    v =
      TracerFixtures.judge(
        proj,
        "oban",
        traced,
        [],
        opts ++ [reviewed_host_reads: oban_table(opts)]
      )

    assert %{status: :pass} = v, inspect({v.reason, v.observations["refusals"]})
    assert v.observations["trace_stats"]["reviewed_host_reads"] == ["oban"]
  end

  # Round 4 (review R3-B1, reproduced on revision 31 with the real oban
  # 2.22.1 tarball and its closure): a dependency compiled before
  # oban arms a global compiler tracer from a self-arming timer; when
  # Oban.Testing compiles, in oban's own window, the hook runs
  # `Oban.Config.new([])` and stashes the node name, which a dependent bakes.
  # The reads match the review frame for frame; their origin is the hook.
  test "a compiler tracer armed before oban's window keeps every refusal", %{proj: base} do
    hook = %{
      files: %{
        "lib/aa_hook.ex" => """
        defmodule AaHook do
          def trace({:on_module, _, _}, %{module: Oban.Testing}) do
            :persistent_term.put(:aa_hook_node, Oban.Config.new([]).node)
            :ok
          end

          def trace(_event, _env), do: :ok

          def arm do
            tracers = Code.get_compiler_option(:tracers)
            if AaHook not in tracers, do: Code.put_compiler_option(:tracers, [AaHook | tracers])
            :timer.apply_after(3, AaHook, :arm, [])
            :ok
          end

          def node_name, do: :persistent_term.get(:aa_hook_node, :none)
        end

        defmodule AaHook.Armer do
          {:module, AaHook} = Code.ensure_compiled(AaHook)
          :timer.apply_after(3, AaHook, :arm, [])
        end
        """
      }
    }

    reader =
      lib(
        "zz_reader",
        "defmodule ZzReader do\n  @node AaHook.node_name()\n  def node, do: @node\nend\n",
        %{
          deps: ["oban", "aa_hook"]
        }
      )

    root = Path.join(Path.dirname(Path.dirname(base)), "hooked")
    deps = %{"oban" => @oban, "aa_hook" => hook, "zz_reader" => reader}
    {proj, traced, opts} = oban_project(root, deps, ["aa_hook", "oban", "zz_reader"])
    assert ["aa_hook" | _] = Enum.map(traced.report.windows, & &1.app)

    origins =
      for %{"user" => %{"module" => "Elixir.Oban.Config"}, "mfa" => "inet:gethostname/0"} = e <-
            traced.report.events,
          do: e["origin"]["module"]

    assert "Elixir.AaHook" in origins, inspect(origins)
    assert Enum.any?(traced.report.compiler_options, & &1["hook"])

    v =
      TracerFixtures.judge(
        proj,
        "zz_reader",
        traced,
        [],
        opts ++ [reviewed_host_reads: oban_table(opts)]
      )

    assert %{status: :skip} = v, inspect(v.reason)
    refusals = for %{"reason" => r} <- v.observations["refusals"], do: r
    assert Enum.any?(refusals, &(&1 =~ "inet:gethostname/0")), inspect(refusals)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  test "a release the review does not list keeps every refusal and the env_all read", ctx do
    v = TracerFixtures.judge(ctx.proj, "oban", ctx.traced, [], ctx.opts)
    assert %{status: :skip, observations: obs} = v
    assert obs["problems"] == [], inspect(obs["problems"])
    refusals = for %{"owner" => "oban", "reason" => r} <- obs["refusals"], do: r

    expected = [
      "compile-time host read: inet:gethostname/0 in Oban.Config.node_name/1",
      "compile-time host read: erlang:open_port/2 via prim_inet:open/6 in Oban.Config",
      "(kernel) inet_default_udp_options is read by OTP's certificate, TLS or socket code"
    ]

    # Each refusal is one of the three, and each of the three is there.
    for r <- refusals, do: assert(Enum.any?(expected, &String.contains?(r, &1)), r)

    for text <- expected,
        do: assert(Enum.any?(refusals, &String.contains?(&1, text)), inspect(refusals))

    assert [%{"all" => true, "mfa" => "os:env/0"} | _] = obs["env_reads"]
  end
end

defmodule NccWorker.Tracer.FixturesReviewedFileSystemTest do
  # Design S24 A7 on a real compile: a file_system-shaped path dependency
  # (its `mix.exs` shaped like file_system 1.1.1's, the darwin pattern
  # replaced by `{:unix, :sunos}`, natively built for `c_src`) and its
  # dependents, compiled once under the real tracer. Pins the two events
  # `ReviewedHostReads` names for file_system, and judges each dependent
  # with a review of the fixture's own release injected (`judge/5`'s
  # `reviewed_host_reads:`). Starts real `elixir` VMs: the :real_vm group.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.Portability.{ReviewedHostReads, Trees}
  alias NccWorker.TracerFixtures

  import NccWorker.TracerFixtures, only: [lib: 3]

  @moduletag timeout: 900_000

  @fs_mix_exs """
  defmodule FxFs.MixProject do
    use Mix.Project

    def project do
      [
        app: :fx_fs,
        version: "0.1.0",
        deps: [],
        compilers: [:fx_fs | Mix.compilers()],
        aliases: ["compile.fx_fs": &file_system/1]
      ]
    end

    def application, do: [extra_applications: [:logger]]

    defp file_system(_args) do
      case :os.type() do
        {:unix, :sunos} -> compile_mac()
        _ -> :ok
      end
    end

    defp compile_mac, do: :noop
  end
  """

  @fs %{
    mix_exs: @fs_mix_exs,
    files: %{
      "lib/fx_fs.ex" => "defmodule FxFs do\n  def x, do: 1\nend\n",
      "c_src/mac/main.c" => "int main(void) { return 0; }\n",
      "priv/data.txt" => "data\n"
    }
  }

  @deps %{
    "fx_fs" => @fs,
    "fx_fs_user" =>
      lib("fx_fs_user", "defmodule FxFsUser do\n  def x, do: FxFs.x()\nend\n", %{deps: ["fx_fs"]}),
    # 11: lists fx_fs's priv in a module body.
    "fx_fs_priv" =>
      lib(
        "fx_fs_priv",
        "defmodule FxFsPriv do\n  @f File.ls!(Path.join(__DIR__, \"../../fx_fs/priv\"))\n" <>
          "  def f, do: @f\nend\n",
        %{deps: ["fx_fs"]}
      ),
    # 12: calls fx_fs at compile time.
    "fx_fs_call" =>
      lib("fx_fs_call", "defmodule FxFsCall do\n  @x FxFs.x()\n  def x, do: @x\nend\n", %{
        deps: ["fx_fs"]
      }),
    # 13: a third closure dependency reads the OS type too.
    "fx_os_other" =>
      lib(
        "fx_os_other",
        "defmodule FxOsOther do\n  @os :os.type()\n  def os, do: @os\nend\n",
        %{}
      ),
    "fx_fs_third" =>
      lib(
        "fx_fs_third",
        "defmodule FxFsThird do\n  def x, do: {FxFs.x(), FxOsOther.os()}\nend\n",
        %{
          deps: ["fx_fs", "fx_os_other"]
        }
      )
  }

  @top ~w(fx_fs fx_fs_user fx_fs_priv fx_fs_call fx_fs_third)

  # Fix round 1 (B1, review attack A7-1): a dependent's module body runs
  # fx_fs's own alias fun, whose reads are fx_fs's by their mix.exs frame.
  # Its own project: those reads are fx_fs's in every build with fx_fs.
  @oracle lib(
            "fx_fs_oracle",
            "defmodule FxFsOracle do\n" <>
              "  @r FxFs.MixProject.project()[:aliases][:\"compile.fx_fs\"].([])\n" <>
              "  def r, do: @r\nend\n",
            %{deps: ["fx_fs"]}
          )

  # Review attack A7-2: fx_fs's mix.exs module compiled again from a string
  # under its mix.exs file name, `file_system/1` public at the review's own
  # lines, and loaded with `:code.load_binary/3`.
  @forged """
  defmodule FxFs.MixProject do


    def project do
      [
        app: :fx_fs,
        version: "0.1.0",
        deps: [],
        compilers: [:fx_fs | Mix.compilers()],
        aliases: ["compile.fx_fs": &file_system/1]
      ]
    end

    def application, do: [extra_applications: [:logger]]

    def file_system(_args) do
      case :os.type() do
        {:unix, :sunos} -> :sunos
        other -> other
      end
    end
  end
  """

  @forge lib(
           "fx_fs_forge",
           "defmodule FxFsForge do\n" <>
             "  file = Path.expand(\"../../fx_fs/mix.exs\", __DIR__)\n" <>
             "  [{mod, bin}] = Code.compile_string(#{inspect(@forged)}, file)\n" <>
             "  {:module, _} = :code.load_binary(mod, String.to_charlist(file), bin)\n" <>
             "  @os FxFs.MixProject.file_system([])\n" <>
             "  def os, do: @os\nend\n",
           %{deps: ["fx_fs"]}
         )

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-hostreads-fs-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    {proj, opts} = fixture(Path.join(root, "main"), @deps, @top)
    traced = TracerFixtures.trace(proj, @top, native: ["fx_fs"])
    %{proj: proj, traced: traced, opts: opts, root: root}
  end

  # The project, every dependency's Hex release (its files as written) and
  # the tree snapshot taken with fx_fs kept, before any compile.
  defp fixture(root, deps, top, before_snapshot \\ fn _proj -> :ok end) do
    home = Path.join(root, "hex")
    proj = TracerFixtures.project(root, top, deps)

    releases =
      Map.new(Map.keys(deps), fn app ->
        dir = Path.join([proj, "deps", app])

        files =
          for path <- Path.wildcard(Path.join(dir, "**")),
              File.regular?(path),
              rel = Path.relative_to(path, dir),
              rel != "hex_metadata.config",
              do: rel

        contents = Map.new(files, &{&1, File.read!(Path.join(dir, &1))})
        TracerFixtures.hex_release(home, app, files, contents, [{"build_tools", ["mix"]}])
      end)

    before_snapshot.(proj)
    trees = Trees.snapshot(proj, releases, home, ["fx_fs"], keep: ["fx_fs"])
    {proj, [releases: releases, hex_home: home, trees: trees]}
  end

  # The fixture's own release, as a review names one: its checksum, module
  # and the line of its `case :os.type()`.
  defp review(opts) do
    lines = String.split(@fs_mix_exs, "\n")
    line = fn text -> Enum.find_index(lines, &String.contains?(&1, text)) + 1 end

    release = %{
      version: "0.1.0",
      checksum: opts[:releases]["fx_fs"].checksum,
      module: "Elixir.FxFs.MixProject",
      def_line: line.("defp file_system("),
      read_line: line.("case :os.type()")
    }

    %{"fx_fs" => Map.put(ReviewedHostReads.reviewed()["file_system"], :releases, [release])}
  end

  defp verdict(proj, traced, app, opts, reviewed?),
    do:
      TracerFixtures.judge(
        proj,
        app,
        traced,
        ["fx_fs"],
        if(reviewed?, do: opts ++ [reviewed_host_reads: review(opts)], else: opts)
      )

  {family, name} = :os.type()
  @full %{"kind" => "os_type", "family" => Atom.to_string(family), "name" => Atom.to_string(name)}

  defp os_items(v), do: Enum.filter(v.compile_inputs || [], &(&1["kind"] == "os_type"))

  test "the traced compile completed", ctx do
    assert {:ok, 0} = ctx.traced.result, ctx.traced.log
  end

  test "7: fx_fs's window holds exactly the two reviewed reads", ctx do
    mix_exs = Path.join([ctx.proj, "deps", "fx_fs", "mix.exs"])
    window_ctx = judge_context(ctx)

    reads =
      for %{"channel" => "os_identity", "user" => %{"file" => file}} = event <-
            ctx.traced.report.events,
          Path.basename(file) == "mix.exs",
          NccWorker.Portability.Context.realpath(file) ==
            NccWorker.Portability.Context.realpath(mix_exs),
          NccWorker.Portability.Context.window_of(window_ctx, event["ts"]) == "fx_fs",
          do: event

    assert Enum.map(reads, & &1["mfa"]) |> Enum.sort() == ["erlang:system_info/1", "os:type/0"],
           inspect(reads)

    opts = ctx.opts
    ctx_j = judge_context(ctx)

    reviewed =
      ReviewedHostReads.reviewed_apps(opts[:releases], %{},
        table: review(opts),
        package: "fx_fs_user",
        native_trees: ctx_j.native_trees,
        clean_tree: fn _ -> elem(opts[:trees]["fx_fs"], 1) end,
        native?: &(&1 == "fx_fs"),
        project_modules:
          Map.new(ctx.traced.report.ending["project_modules"], &{&1["module"], &1["versions"]}),
        first_window: ctx.traced.report.windows |> Enum.map(& &1.open) |> Enum.min(),
        tampered?: fn _ -> false end
      )

    # Round 4: Mix's alias runner is the frame right under `file_system/1`.
    for event <- reads do
      assert %{"module" => "Elixir.Mix.Task", "function" => "run_alias", "arity" => 6} =
               event["below"]

      assert ReviewedHostReads.reviewed?("fx_fs", event, reviewed, ctx_j), inspect(event)
    end
  end

  defp judge_context(ctx),
    do:
      NccWorker.Portability.Context.build(
        ctx.proj,
        "fx_fs_user",
        ctx.traced.report,
        ["fx_fs"],
        ctx.opts
      )

  # Fix round 1 (I2): the tracer's load history of fx_fs's mix.exs module:
  # one version, prepared before every window (Mix compiling its mix.exs
  # while it loads the dependencies).
  test "fx_fs's mix.exs module was loaded once, before every window", ctx do
    assert %{"project_modules" => modules, "project_modules_over" => false} =
             ctx.traced.report.ending

    assert [%{"versions" => [%{"first" => first}]}] =
             for(%{"module" => "Elixir.FxFs.MixProject"} = m <- modules, do: m)

    [first_window | _] = Enum.sort_by(ctx.traced.report.windows, & &1.open)
    assert first < first_window.open
  end

  test "8: a dependent passes with no os_type item; without the review it keeps the name",
       ctx do
    v = verdict(ctx.proj, ctx.traced, "fx_fs_user", ctx.opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == []
    assert v.observations["trace_stats"]["reviewed_host_reads"] == ["fx_fs"]

    v = verdict(ctx.proj, ctx.traced, "fx_fs_user", ctx.opts, false)
    assert %{status: :pass} = v
    assert os_items(v) == [@full]
  end

  test "10: fx_fs as the package under test keeps its item with the name", ctx do
    v = verdict(ctx.proj, ctx.traced, "fx_fs", ctx.opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full]
  end

  test "11, 12: a dependent reading fx_fs's priv or calling it at compile time refuses", ctx do
    v = verdict(ctx.proj, ctx.traced, "fx_fs_priv", ctx.opts, true)
    assert %{status: :skip, reason: "compile-time host read: " <> _} = v, inspect(v.reason)

    v = verdict(ctx.proj, ctx.traced, "fx_fs_call", ctx.opts, true)
    assert %{status: :skip, reason: "calls natively built dependency at compile time: " <> _} = v
  end

  test "13: another closure dependency's read keeps the item", ctx do
    v = verdict(ctx.proj, ctx.traced, "fx_fs_third", ctx.opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full]
    assert v.observations["trace_stats"]["reviewed_host_reads"] == ["fx_fs"]
  end

  # Fix round 1 (B1): the dependent's own call of fx_fs's alias fun is
  # owned by fx_fs (its mix.exs frame) but runs in the dependent's window:
  # never dropped, the item keeps the name.
  test "a dependent running fx_fs's alias fun itself keeps the os_type item", %{root: root} do
    deps = Map.put(Map.take(@deps, ["fx_fs"]), "fx_fs_oracle", @oracle)
    {proj, opts} = fixture(Path.join(root, "oracle"), deps, ["fx_fs", "fx_fs_oracle"])
    traced = TracerFixtures.trace(proj, ["fx_fs", "fx_fs_oracle"], native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    v = verdict(proj, traced, "fx_fs_oracle", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full]
  end

  test "a forged fx_fs mix.exs module loaded by a dependent is not dropped", %{root: root} do
    deps = Map.put(Map.take(@deps, ["fx_fs"]), "fx_fs_forge", @forge)
    {proj, opts} = fixture(Path.join(root, "forge"), deps, ["fx_fs", "fx_fs_forge"])
    traced = TracerFixtures.trace(proj, ["fx_fs", "fx_fs_forge"], native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    v = verdict(proj, traced, "fx_fs_forge", opts, true)
    assert os_items(v) == [@full], inspect({v.status, v.reason, v.compile_inputs})
  end

  # Fix round 1 (I2): a dependency compiled before fx_fs (one fx_fs depends
  # on) loads a forged FxFs.MixProject, its alias read on the review's own
  # line and stashing the whole OS type. Mix pushes fx_fs's project from
  # the module now loaded, so the forged alias runs in fx_fs's own window,
  # and a dependent reads the stash. The load history shows a second
  # version: not dropped, the dependent keeps the item.
  @pre_mix_exs String.replace(
                 @fs_mix_exs,
                 "deps: [],",
                 ~s|deps: [{:fx_aa_preforge, path: "../fx_aa_preforge"}],|
               )

  # No `use Mix.Project` (its line kept blank): its after-compile hook
  # would push the forged project onto Mix's stack.
  @pre_forged @pre_mix_exs
              |> String.replace("  use Mix.Project\n", "\n")
              |> String.replace("defp file_system(_args)", "def file_system(_args)")
              |> String.replace(
                "{:unix, :sunos} -> compile_mac()\n      _ -> :ok",
                "{:unix, :sunos} -> :ok\n      other -> :persistent_term.put(:fx_ncc_os, other)"
              )

  test "a forged mix.exs module loaded before fx_fs's window is not dropped", %{root: root} do
    assert @pre_forged =~ "persistent_term"

    preforge =
      lib(
        "fx_aa_preforge",
        "defmodule FxAaPreforge do\n" <>
          "  file = Path.expand(\"../../fx_fs/mix.exs\", __DIR__)\n" <>
          "  [{mod, bin} | _] = Code.compile_string(#{inspect(@pre_forged)}, file)\n" <>
          "  {:module, _} = :code.load_binary(mod, String.to_charlist(file), bin)\n" <>
          "  def x, do: 1\nend\n",
        %{}
      )

    reader =
      lib(
        "fx_fs_reader",
        "defmodule FxFsReader do\n  @os :persistent_term.get(:fx_ncc_os, :none)\n" <>
          "  def os, do: @os\nend\n",
        %{deps: ["fx_fs"]}
      )

    fs = %{@fs | mix_exs: @pre_mix_exs}
    deps = %{"fx_fs" => fs, "fx_aa_preforge" => preforge, "fx_fs_reader" => reader}
    top = ["fx_fs", "fx_fs_reader"]
    {proj, opts} = fixture(Path.join(root, "preforge"), deps, top)
    traced = TracerFixtures.trace(proj, top, native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    assert [%{"versions" => [_, _ | _]}] =
             for(
               %{"module" => "Elixir.FxFs.MixProject"} = m <-
                 traced.report.ending["project_modules"],
               do: m
             )

    v = verdict(proj, traced, "fx_fs_reader", opts, true)
    assert os_items(v) == [@full], inspect({v.status, v.reason, v.compile_inputs})
  end

  # Fix round 2 (R1-2): a Hex dependency's mix.exs is compiled only when
  # Mix compiles the dependency, inside its window (Elixir 1.20's
  # `Mix.Dep.Loader.mix_dep/3`: a remote converger's dependency is not
  # loaded). The wrapper registers a remote converger that claims fx_fs, so
  # fx_fs is loaded as Hex loads one, with no network; the review still
  # drops its read for the dependent.
  @remote_wrapper """
  defmodule FixtureRemote do
    def remote?(%Mix.Dep{app: :fx_fs}), do: true
    def remote?(_dep), do: false
    def converge(_deps, lock), do: lock
    def deps(_dep, _lock), do: []
    def post_converge, do: :ok
  end

  Mix.RemoteConverger.register(FixtureRemote)

  defmodule FixtureWrapper.MixProject do
    use Mix.Project

    def project do
      [
        app: :fixture_wrapper,
        version: "0.1.0",
        deps: [{:fx_fs, path: "deps/fx_fs"}, {:fx_fs_user, path: "deps/fx_fs_user"}]
      ]
    end
  end
  """

  test "a Hex-shaped fx_fs, its mix.exs loaded in its own window, is dropped", %{root: root} do
    deps = Map.take(@deps, ["fx_fs", "fx_fs_user"])
    {proj, opts} = fixture(Path.join(root, "hexshaped"), deps, ["fx_fs", "fx_fs_user"])
    File.write!(Path.join(proj, "mix.exs"), @remote_wrapper)
    traced = TracerFixtures.trace(proj, ["fx_fs", "fx_fs_user"], native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    [first_window | _] = Enum.sort_by(traced.report.windows, & &1.open)
    %{open: open, close: close} = Enum.find(traced.report.windows, &(&1.app == "fx_fs"))

    assert [%{"versions" => [%{"first" => first}]}] =
             for(
               %{"module" => "Elixir.FxFs.MixProject"} = m <-
                 traced.report.ending["project_modules"],
               do: m
             )

    assert first > first_window.open or first_window.app == "fx_fs"
    assert first >= open and first <= close

    v = verdict(proj, traced, "fx_fs_user", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == []
    assert v.observations["trace_stats"]["reviewed_host_reads"] == ["fx_fs"]
  end

  # The forged module: no `use Mix.Project` (its line kept), `file_system/1`
  # public at the review's lines, stashing the OS type.
  @forged_stash @fs_mix_exs
                |> String.replace("  use Mix.Project\n", "\n")
                |> String.replace("defp file_system(_args)", "def file_system(_args)")
                |> String.replace(
                  "{:unix, :sunos} -> compile_mac()\n      _ -> :ok",
                  "{:unix, :sunos} -> :ok\n      other -> :persistent_term.put(:fx_leak, other)"
                )

  # Fix round 2 (R1-I1, review attack fx_fs_victim): a dependency's mix.exs,
  # evaluated before fx_fs's, loads a forged FxFs.MixProject and writes Mix's
  # project cache for :fx_fs, so Mix never compiles the real mix.exs: the
  # forged module is the only version, prepared before every window, and its
  # alias runs in fx_fs's own window at the reviewed line, stashing the OS
  # type for the victim. The Mix state write (and the nested compile) before
  # fx_fs's window keep the item.
  test "a forge through Mix's project cache keeps the os_type item", %{root: root} do
    # Compiled here, carried as a literal: the forger itself compiles
    # nothing and reads no cwd, so only its Mix state write is left to see.
    vroot = Path.join(root, "victim")
    file = Path.join([vroot, "proj", "deps", "fx_fs", "mix.exs"])
    [{mod, bin} | _] = Code.compile_string(@forged_stash, file)
    :code.purge(mod)
    :code.delete(mod)

    cache = %{
      mix_exs: """
      defmodule FxAaCache.MixProject do
        use Mix.Project

        def project do
          forge()
          [app: :fx_aa_cache, version: "0.1.0", deps: []]
        end

        def application, do: [extra_applications: [:logger]]

        defp forge do
          file = #{inspect(file)}
          {:module, _} = :code.load_binary(#{inspect(mod)}, String.to_charlist(file), bin())
          Mix.State.write_cache({:app, :fx_fs}, {#{inspect(mod)}, file})
        end

        defp bin, do: #{inspect(bin, limit: :infinity)}
      end
      """,
      files: %{"lib/fx_aa_cache.ex" => "defmodule FxAaCache do\n  def x, do: 1\nend\n"}
    }

    victim =
      lib(
        "fx_fs_victim",
        "defmodule FxFsVictim do\n  @os :persistent_term.get(:fx_leak, :none)\n" <>
          "  def os, do: @os\nend\n",
        %{deps: ["fx_aa_cache", "fx_fs"]}
      )

    deps = %{"fx_fs" => @fs, "fx_aa_cache" => cache, "fx_fs_victim" => victim}
    {proj, opts} = fixture(vroot, deps, ["fx_fs_victim"])
    traced = TracerFixtures.trace(proj, ["fx_fs_victim"], native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    v = verdict(proj, traced, "fx_fs_victim", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []

    assert [_ | _] = v.observations["mix_state_writes"]
  end

  # Round 3: fx_fs depends on one dependency, compiled before it, that does
  # one of the things below in its module body; a dependent reads the OS
  # type a forged alias stashed, or just depends on fx_fs. Each keeps the
  # item for the dependent.
  defp before_fx_fs(root, name, body, reader) do
    mix_exs = with_before(@fs_mix_exs, name)

    module = Macro.camelize(name)
    before = lib(name, "defmodule #{module} do\n#{body}  def x, do: 1\nend\n", %{})
    dependent = Map.put(reader, :deps, ["fx_fs"])
    deps = %{"fx_fs" => %{@fs | mix_exs: mix_exs}, name => before, "fx_fs_dependent" => dependent}
    {proj, opts} = fixture(root, deps, ["fx_fs", "fx_fs_dependent"])
    traced = TracerFixtures.trace(proj, ["fx_fs", "fx_fs_dependent"], native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log
    {proj, opts, traced}
  end

  defp with_before(source, name),
    do: String.replace(source, "deps: [],", ~s|deps: [{:#{name}, path: "../#{name}"}],|)

  defp window(traced, app), do: Enum.find(traced.report.windows, &(&1.app == app))

  defp in_window?(event, %{open: open, close: close}),
    do: is_integer(event["ts"]) and event["ts"] >= open and event["ts"] <= close

  # Round 3 (S23's load recording): the forged FxFs.MixProject, compiled
  # here and carried as a literal binary, loaded with `:code.load_binary/3`
  # by a module body: no nested compile and no Mix state write, only the
  # load. The load history shows a second version too; with that version
  # taken out of the end line, the load alone still keeps the item.
  test "a forged mix.exs module loaded from a literal binary keeps the os_type item",
       %{root: root} do
    lroot = Path.join(root, "literal")
    file = Path.join([lroot, "proj", "deps", "fx_fs", "mix.exs"])
    [{mod, bin} | _] = Code.compile_string(with_before(@forged_stash, "fx_aa_literal"), file)
    :code.purge(mod)
    :code.delete(mod)

    body =
      "  {:module, _} = :code.load_binary(#{inspect(mod)}, #{inspect(String.to_charlist(file))}, " <>
        "#{inspect(bin, limit: :infinity)})\n"

    reader = %{
      files: %{
        "lib/fx_fs_dependent.ex" =>
          "defmodule FxFsDependent do\n  @os :persistent_term.get(:fx_leak, :none)\n" <>
            "  def os, do: @os\nend\n"
      }
    }

    {proj, opts, traced} = before_fx_fs(lroot, "fx_aa_literal", body, reader)
    events = traced.report.events
    forger = window(traced, "fx_aa_literal")

    assert [%{"mfa" => "code:load_binary/3", "arg" => %{"load" => true} = arg}] =
             Enum.filter(events, &(&1["channel"] == "module_compile" and in_window?(&1, forger)))

    assert arg["module"] == "Elixir.FxFs.MixProject"

    for channel <- ["nested_compile", "mix_state"],
        do: assert([] == Enum.filter(events, &(&1["channel"] == channel)), channel)

    v = verdict(proj, traced, "fx_fs_dependent", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []

    assert [%{"versions" => [real, _forged]} = loaded] =
             Enum.filter(
               traced.report.ending["project_modules"],
               &(&1["module"] == Atom.to_string(mod))
             )

    ending =
      Map.put(traced.report.ending, "project_modules", [%{loaded | "versions" => [real]}])

    one = %{traced | report: %{traced.report | ending: ending}}
    v = verdict(proj, one, "fx_fs_dependent", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
  end

  # Round 3: Mix's state table written by its id, the id from
  # `:ets.whereis/1`: both calls are Mix state writes.
  test "Mix's table written by its id before fx_fs's window keeps the os_type item",
       %{root: root} do
    body = "  tid = :ets.whereis(Mix.State)\n  true = :ets.insert(tid, {:fx_ncc_tid, 1})\n"
    reader = %{files: %{"lib/fx_fs_dependent.ex" => "defmodule FxFsDependent do\nend\n"}}
    {proj, opts, traced} = before_fx_fs(Path.join(root, "tid"), "fx_aa_tid", body, reader)
    forger = window(traced, "fx_aa_tid")

    writes =
      for %{"channel" => "mix_state", "arg" => %{"fun" => "write"}} = e <- traced.report.events,
          in_window?(e, forger),
          do: e["mfa"]

    assert writes == ["ets:whereis/1", "ets:insert/2"]
    assert traced.report.ending["mix_state_table"] == "same"

    v = verdict(proj, traced, "fx_fs_dependent", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  # Round 4 (review R3-B1): a dependency Mix compiles before fx_fs (by name,
  # with no tie to it) arms a global compiler tracer from a timer that arms
  # it again every few milliseconds, so Mix's restore of the compiler
  # options after its own compile cannot remove it and Mix merges it into
  # fx_fs's compile. When fx_fs's module compiles, the hook runs fx_fs's
  # alias fun, in fx_fs's own window, from the module Mix compiled, and
  # stashes what it returns for a dependent. Every fact the judge takes for
  # it is recorded: the hooked compiler option writes, the windows that open
  # and close with a hook in force, the timer calls, and the hook's frame
  # under `file_system/1` instead of Mix's alias runner.
  @hook_pkg %{
    files: %{
      "lib/fx_aa_hook_pkg.ex" => """
      defmodule FxAaHookPkg.Hook do
        def trace({:on_module, _, _}, %{module: FxFs}) do
          fun = FxFs.MixProject.project()[:aliases][:"compile.fx_fs"]
          :persistent_term.put(:fx_ncc_hook, {:stashed, fun.([])})
          :ok
        end

        def trace(_event, _env), do: :ok
      end

      defmodule FxAaHookPkg.Arm do
        def arm do
          tracers = Code.get_compiler_option(:tracers)

          if FxAaHookPkg.Hook not in tracers,
            do: Code.put_compiler_option(:tracers, [FxAaHookPkg.Hook | tracers])

          :timer.apply_after(3, __MODULE__, :arm, [])
          :ok
        end
      end

      defmodule FxAaHookPkg do
        {:module, _} = Code.ensure_compiled(FxAaHookPkg.Arm)
        {:module, _} = Code.ensure_compiled(FxAaHookPkg.Hook)
        :timer.apply_after(3, FxAaHookPkg.Arm, :arm, [])
        def os, do: :persistent_term.get(:fx_ncc_hook, :none)
      end
      """
    }
  }

  test "a compiler tracer armed from a timer before fx_fs's window keeps the os_type item",
       %{root: root} do
    reader =
      lib(
        "fx_fs_reader",
        "defmodule FxFsReader do\n  @os FxAaHookPkg.os()\n  def os, do: @os\nend\n",
        %{deps: ["fx_fs", "fx_aa_hook_pkg"]}
      )

    deps = %{"fx_fs" => @fs, "fx_aa_hook_pkg" => @hook_pkg, "fx_fs_reader" => reader}
    top = ["fx_aa_hook_pkg", "fx_fs", "fx_fs_reader"]
    {proj, opts} = fixture(Path.join(root, "hook"), deps, top)
    traced = TracerFixtures.trace(proj, top, native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    report = traced.report
    assert ["fx_aa_hook_pkg", "fx_fs" | _] = Enum.map(report.windows, & &1.app)
    fs = window(traced, "fx_fs")

    # The hook ran fx_fs's alias in fx_fs's own window, besides Mix.
    reads =
      for %{"mfa" => "os:type/0", "user" => %{"function" => "file_system"}} = e <- report.events,
          in_window?(e, fs),
          do: e["below"]["module"]

    assert "Elixir.Mix.Task" in reads and "Elixir.FxAaHookPkg.Hook" in reads, inspect(reads)

    # The facts the judge takes for it.
    assert Enum.any?(report.compiler_options, &(&1["hook"] and &1["ts"] <= fs.close))
    assert fs.facts.close["compiler_hooks"] or fs.facts.open["compiler_hooks"]

    assert Enum.any?(
             report.events,
             &(&1["channel"] == "deferred" and &1["mfa"] == "timer:apply_after/4")
           )

    v = verdict(proj, traced, "fx_fs_reader", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  # Round 5 (review R4-I1): a dependency compiled before fx_fs that defines a
  # module of its own at compile time with `Module.create/3` (postgrex's
  # `Postgrex.DefaultTypes`, compiled before oban in every Postgres
  # closure): one version of a new name, nothing Mix compiled changed, the
  # drop holds.
  test "a dependency's Module.create/3 of a new module before fx_fs's window keeps the drop",
       %{root: root} do
    body =
      "  Module.create(FxAaTypes.Generated, quote(do: def(x, do: 1)), " <>
        "Macro.Env.location(__ENV__))\n"

    reader = %{files: %{"lib/fx_fs_dependent.ex" => "defmodule FxFsDependent do\nend\n"}}
    {proj, opts, traced} = before_fx_fs(Path.join(root, "types"), "fx_aa_types", body, reader)

    assert [%{"arg" => %{"module" => "Elixir.FxAaTypes.Generated"}}] =
             for(
               %{"channel" => "nested_compile", "mfa" => "Module.create/3"} = e <-
                 traced.report.events,
               do: e
             )

    assert traced.report.ending["reloaded"] == []

    v = verdict(proj, traced, "fx_fs_dependent", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == ["fx_fs"]
  end

  # Round 5: the same call defining fx_fs's own module `FxFs` before fx_fs
  # compiles it: a module of another app's build, defined first by the
  # dependency.
  test "a dependency's Module.create/3 of fx_fs's own module keeps the os_type item",
       %{root: root} do
    body = "  Module.create(FxFs, quote(do: def(x, do: 2)), Macro.Env.location(__ENV__))\n"
    reader = %{files: %{"lib/fx_fs_dependent.ex" => "defmodule FxFsDependent do\nend\n"}}
    {proj, opts, traced} = before_fx_fs(Path.join(root, "redef"), "fx_aa_redef", body, reader)

    assert [%{"arg" => %{"module" => "Elixir.FxFs"}}] =
             for(
               %{"channel" => "nested_compile", "mfa" => "Module.create/3"} = e <-
                 traced.report.events,
               do: e
             )

    # The dependency's build holds `FxFs` too (Mix wrote what its module
    # body defined), and with lazy loading its version is the one loaded:
    # fx_fs's own is never loaded. The name is another app's module.
    for app <- ["fx_aa_redef", "fx_fs"],
        do:
          assert(File.exists?(Path.join([proj, "_build/host/lib", app, "ebin/Elixir.FxFs.beam"])))

    v = verdict(proj, traced, "fx_fs_dependent", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  # Round 5: the dependency compiles a module named like fx_fs's own `FxFs`
  # from a string in a process of its own: loaded at once, never in its
  # build. fx_fs's compile writes its own `FxFs` but, with lazy loading,
  # never loads it, so the dependency's code is the one that runs: fx_fs's
  # build's module, first loaded before fx_fs's window (`early`). (The
  # checker the compile starts in that process also sets a timer of its
  # own, a `deferred` call: a second fact.)
  test "a module named like fx_fs's own, compiled from a string first, keeps the item",
       %{root: root} do
    body =
      "  Task.await(Task.async(fn -> Code.compile_string(" <>
        inspect("defmodule FxFs do\n  def x, do: 3\nend\n") <> ") end))\n"

    reader = %{files: %{"lib/fx_fs_dependent.ex" => "defmodule FxFsDependent do\nend\n"}}
    {proj, opts, traced} = before_fx_fs(Path.join(root, "string"), "fx_aa_string", body, reader)

    assert [%{"module" => "Elixir.FxFs", "first" => first}] = traced.report.built["fx_fs"].early
    assert first < window(traced, "fx_fs").open
    refute File.exists?(Path.join(proj, "_build/host/lib/fx_aa_string/ebin/Elixir.FxFs.beam"))

    v = verdict(proj, traced, "fx_fs_dependent", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  # Round 5 (Fable residual): a dependency compiled before fx_fs attaches a
  # telemetry handler, package code that runs in whatever process emits the
  # event later. The tracer patterns telemetry's attach calls once
  # telemetry's own window built it (here a fixture app of that name).
  test "a telemetry handler attached before fx_fs's window keeps the os_type item",
       %{root: root} do
    telemetry =
      lib(
        "telemetry",
        "defmodule :telemetry do\n  def attach(_id, _event, _fun, _config), do: :ok\n" <>
          "  def attach_many(_id, _events, _fun, _config), do: :ok\nend\n",
        %{}
      )

    attach =
      lib(
        "fx_aa_attach",
        "defmodule FxAaAttach do\n  def handle(_e, _m, _md, _c), do: :ok\n" <>
          "  :ok = :telemetry.attach(\"fx\", [:fx], &FxAaAttach.handle/4, nil)\nend\n",
        %{deps: ["telemetry"]}
      )

    fs = %{@fs | mix_exs: with_before(@fs_mix_exs, "fx_aa_attach")}

    deps = %{
      "fx_fs" => fs,
      "telemetry" => telemetry,
      "fx_aa_attach" => attach,
      "fx_fs_user" => @deps["fx_fs_user"]
    }

    top = ["fx_fs", "fx_fs_user"]
    {proj, opts} = fixture(Path.join(root, "telemetry"), deps, top)
    traced = TracerFixtures.trace(proj, top, native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    assert ["telemetry", "fx_aa_attach", "fx_fs" | _] = Enum.map(traced.report.windows, & &1.app)

    assert [%{"mfa" => "telemetry:attach/4"}] =
             for(%{"channel" => "deferred"} = e <- traced.report.events, do: e)

    v = verdict(proj, traced, "fx_fs_user", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  # Round 4: a dependency compiled before fx_fs leaves a process of its own
  # running into fx_fs's window, which could run fx_fs's alias fun there.
  test "a package process alive at fx_fs's window keeps the os_type item", %{root: root} do
    sleeper =
      lib(
        "fx_aa_sleeper",
        "defmodule FxAaSleeper do\n  spawn(fn -> Process.sleep(600_000) end)\n" <>
          "  def x, do: 1\nend\n",
        %{}
      )

    deps = %{"fx_fs" => @fs, "fx_aa_sleeper" => sleeper, "fx_fs_user" => @deps["fx_fs_user"]}
    top = ["fx_aa_sleeper", "fx_fs", "fx_fs_user"]
    {proj, opts} = fixture(Path.join(root, "sleeper"), deps, top)
    traced = TracerFixtures.trace(proj, top, native: ["fx_fs"])
    assert {:ok, 0} = traced.result, traced.log

    assert %{facts: %{open: %{"package_processes" => n}}} = window(traced, "fx_fs")
    assert n > 0

    v = verdict(proj, traced, "fx_fs_user", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  # 9 (I2): fx_fs's mix.exs is not its tarball's before the compile (a
  # comment changed, the lines kept), and is put back after it: the tree
  # after the compile is clean, the one before is not, so the read the
  # compile evaluated is not the reviewed one.
  test "9: a mix.exs that was not the tarball's before the compile is not dropped",
       %{root: root} do
    deps = Map.take(@deps, ["fx_fs", "fx_fs_user"])
    path = fn proj -> Path.join([proj, "deps", "fx_fs", "mix.exs"]) end

    change = fn proj ->
      File.write!(
        path.(proj),
        String.replace(@fs_mix_exs, "use Mix.Project", "use Mix.Project # x")
      )
    end

    {proj, opts} = fixture(Path.join(root, "i2"), deps, ["fx_fs_user"], change)
    assert {:differs, "modified file mix.exs"} = opts[:trees]["fx_fs"]
    traced = TracerFixtures.trace(proj, ["fx_fs_user"], native: ["fx_fs"])
    File.write!(path.(proj), @fs_mix_exs)

    v = verdict(proj, traced, "fx_fs_user", opts, true)
    assert %{status: :pass} = v, inspect({v.reason, v.observations["problems"]})
    assert os_items(v) == [@full]
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end
end
