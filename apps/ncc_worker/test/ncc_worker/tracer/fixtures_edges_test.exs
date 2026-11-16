defmodule NccWorker.Tracer.FixturesEdgesTest do
  # Spec #108 (compile-time call edges), section 8.1: one fixture per path
  # by which a package's beams can depend on a closure member, each with a
  # taint the edges may scope (a baked build path, `Path.expand("lib")`) in the member, judged with
  # `call_edges: true`. Every path must keep the refusal; only a package
  # whose compile provably never reached the tainted member, through any
  # channel, passes with it scoped (`call_edges.scoped`). Negative twins (an
  # alias, a doc, a typespec, a clean intermediary) pass.
  #
  # Dependencies are fetchable (`TracerFixtures.project/4`'s `fetchable:`),
  # as Hex dependencies are: Mix checks path dependencies for staleness in
  # every later compile, which would reach every one of them.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.{Portability, TracerFixtures}
  alias NccWorker.Tracer.Report

  import NccWorker.TracerFixtures, only: [lib: 2, lib: 3, erl_module: 1]

  @moduletag timeout: 900_000

  @taint "closure dependency observed the host: "

  @d_source """
  defmodule FxD do
    @os Path.expand("lib")
    @type t :: atom()
    def os, do: @os
    defmacro os_m, do: Macro.escape(@os)
  end

  defmodule FxD.S do
    defstruct [:a]
  end

  defprotocol FxD.Proto do
    def f(x)
  end
  """

  @d %{
    files: %{
      "lib/fx_d.ex" => @d_source,
      "src/fx_d_pt.erl" =>
        "-module(fx_d_pt).\n-export([parse_transform/2]).\nparse_transform(F, _) -> F.\n",
      "include/fx_d.hrl" => "-define(FX_D, 1).\n",
      "priv/x.txt" => "x"
    }
  }

  # Each package depends on fx_d (some through fx_a), so fx_d is in every
  # closure; what differs is whether its compile reaches fx_d.
  defp p(name, body, extra \\ %{}),
    do: lib(name, body, Map.merge(%{deps: ["fx_d"]}, extra))

  defp mod(name), do: Macro.camelize(name)

  # A dependency mix.exs that runs `expr` when Mix loads it.
  defp pre_mix_exs(expr) do
    """
    defmodule FxD.MixProject do
      use Mix.Project
      _ = #{expr}
      def project, do: [app: :fx_d, version: "0.1.0", deps: []]
    end
    """
  end

  @shared_packages %{
    # Reached: refuse.
    "fx_p_macro" => "require FxD\n  def x, do: FxD.os_m()",
    "fx_p_struct" => "def x, do: %FxD.S{a: 1}",
    "fx_p_info" => "@f FxD.__info__(:functions)\n  def f, do: @f",
    "fx_p_exported" => "@e function_exported?(FxD, :os, 0)\n  def e, do: @e",
    "fx_p_spec" => "@v Application.spec(:fx_d, :vsn)\n  def v, do: @v",
    "fx_p_priv" => "@x File.read!(Application.app_dir(:fx_d, \"priv/x.txt\"))\n  def x, do: @x",
    "fx_p_path" =>
      "@x File.read!(Path.expand(\"../../fx_d/priv/x.txt\", __DIR__))\n  def x, do: @x",
    "fx_p_impl" => "defimpl FxD.Proto, for: Integer do\n    def f(x), do: x\n  end",
    "fx_p_runtime" => "def x, do: FxD.os()",
    "fx_p_docs" => "@d Code.fetch_docs(FxD)\n  def d, do: @d",
    "fx_p_absent" => "@n Code.ensure_loaded?(FxD.NotThere)\n  def n, do: @n",
    "fx_p_apps" => "@a length(Application.loaded_applications())\n  def a, do: @a",
    "fx_p_lock" =>
      "@l byte_size(File.read!(Path.expand(\"../../../mix.lock\", __DIR__)))\n  def l, do: @l",
    # Not reached: pass, fx_d scoped.
    "fx_p_none" => "def x, do: 1",
    "fx_p_alias" => "alias FxD, as: D\n  def x, do: 1\n  _ = D",
    "fx_p_doc" => "@moduledoc \"Uses FxD.os/0 one day.\"\n  def x, do: 1",
    "fx_p_typespec" => "@spec x() :: FxD.t()\n  def x, do: :a"
  }

  defp shared do
    Map.merge(
      %{
        "fx_d" => @d,
        # Tom's ruling on D2: a host read is never scoped on the reach
        # argument alone, not even beside a baked path.
        "fx_d_host" =>
          lib(
            "fx_d_host",
            "defmodule FxDHost do\n  @a :erlang.system_info(:system_architecture)\n  def a, do: @a\nend\n"
          ),
        "fx_d_mixed" =>
          lib(
            "fx_d_mixed",
            "defmodule FxDMixed do\n  @p Path.expand(\"lib\")\n  @a :erlang.system_info(:system_architecture)\n" <>
              "  def a, do: {@p, @a}\nend\n"
          ),
        "fx_p_host_none" =>
          lib("fx_p_host_none", "defmodule FxPHostNone do\n  def x, do: 1\nend\n", %{
            deps: ["fx_d_host"]
          }),
        "fx_p_mixed_none" =>
          lib("fx_p_mixed_none", "defmodule FxPMixedNone do\n  def x, do: 1\nend\n", %{
            deps: ["fx_d_mixed"]
          }),
        "fx_a_clean" =>
          lib("fx_a_clean", "defmodule FxAClean do\n  def a, do: :a\nend\n", %{
            deps: ["fx_d"]
          }),
        "fx_a_uses" =>
          lib("fx_a_uses", "defmodule FxAUses do\n  @os FxD.os()\n  def os, do: @os\nend\n", %{
            deps: ["fx_d"]
          }),
        "fx_p_via_clean" =>
          lib(
            "fx_p_via_clean",
            "defmodule FxPViaClean do\n  @a FxAClean.a()\n  def a, do: @a\nend\n",
            %{
              deps: ["fx_a_clean"]
            }
          ),
        "fx_p_via_uses" =>
          lib(
            "fx_p_via_uses",
            "defmodule FxPViaUses do\n  @a FxAUses.os()\n  def a, do: @a\nend\n",
            %{
              deps: ["fx_a_uses"]
            }
          ),
        "fx_p_include" =>
          p("fx_p_include", "defmodule FxPInclude do\nend\n", %{
            files: %{
              "lib/fx_p_include.ex" => "defmodule FxPInclude do\nend\n",
              "src/fx_p_inc.erl" =>
                "-module(fx_p_inc).\n-include_lib(\"fx_d/include/fx_d.hrl\").\n" <>
                  "-export([f/0]).\nf() -> ?FX_D.\n"
            }
          }),
        "fx_p_transform" =>
          p("fx_p_transform", "defmodule FxPTransform do\nend\n", %{
            files: %{
              "lib/fx_p_transform.ex" => "defmodule FxPTransform do\nend\n",
              "src/fx_p_tr.erl" =>
                "-module(fx_p_tr).\n-compile({parse_transform, fx_d_pt}).\n" <>
                  "-export([f/0]).\nf() -> ok.\n"
            }
          })
      },
      Map.new(@shared_packages, fn {name, body} ->
        {name, p(name, "defmodule #{mod(name)} do\n  #{body}\nend\n")}
      end)
    )
  end

  # A member that leaves state behind is in reach of every later compile.
  defp isolated do
    %{
      "agent" =>
        {%{
           "fx_d" =>
             lib("fx_d", """
             defmodule FxD do
               @os Path.expand("lib")
               {:ok, _} = Agent.start(fn -> @os end, name: :fx_agent)
               def os, do: @os
             end
             """),
           "fx_p" => p("fx_p", "defmodule FxP do\n  def x, do: 1\nend\n")
         }, "fx_p"},
      "persistent_term" =>
        {%{
           "fx_d" =>
             lib(
               "fx_d",
               "defmodule FxD do\n  @os Path.expand(\"lib\")\n  :persistent_term.put(:fx_os, @os)\n  def os, do: @os\nend\n"
             ),
           "fx_p" => p("fx_p", "defmodule FxP do\n  def x, do: 1\nend\n")
         }, "fx_p"},
      "env_write" =>
        {%{
           "fx_d" =>
             lib(
               "fx_d",
               "defmodule FxD do\n  @os Path.expand(\"lib\")\n  def os, do: @os\nend\n",
               %{
                 mix_exs: """
                 defmodule FxD.MixProject do
                   use Mix.Project
                   System.put_env("FX_D_SET", "1")
                   def project, do: [app: :fx_d, version: "0.1.0", deps: []]
                 end
                 """
               }
             ),
           "fx_p" => p("fx_p", "defmodule FxP do\n  def x, do: 1\nend\n")
         }, "fx_p"},
      # Mix evaluates every dependency's mix.exs before the first window:
      # what it leaves there (a persistent term, a named ETS table, a
      # process) no window owns.
      "pre_pt" =>
        {%{
           "fx_d" =>
             lib(
               "fx_d",
               "defmodule FxD do\n  @os Path.expand(\"lib\")\n  def os, do: @os\nend\n",
               %{
                 mix_exs: pre_mix_exs(":persistent_term.put(:fx_pre, :os.type())")
               }
             ),
           "fx_p" => p("fx_p", "defmodule FxP do\n  def x, do: 1\nend\n")
         }, "fx_p"},
      "pre_ets" =>
        {%{
           "fx_d" =>
             lib(
               "fx_d",
               "defmodule FxD do\n  @os Path.expand(\"lib\")\n  def os, do: @os\nend\n",
               %{
                 mix_exs:
                   pre_mix_exs(
                     ":ets.new(:fx_pre, [:named_table, :public]) |> :ets.insert({:os, :os.type()})"
                   )
               }
             ),
           "fx_p" => p("fx_p", "defmodule FxP do\n  def x, do: 1\nend\n")
         }, "fx_p"},
      "pre_proc" =>
        {%{
           "fx_d" =>
             lib(
               "fx_d",
               "defmodule FxD do\n  @os Path.expand(\"lib\")\n  def os, do: @os\nend\n",
               %{
                 mix_exs: pre_mix_exs("Agent.start(fn -> :os.type() end, name: :fx_pre)")
               }
             ),
           "fx_p" => p("fx_p", "defmodule FxP do\n  def x, do: 1\nend\n")
         }, "fx_p"},
      # A write is not confined: it refuses whatever the package reached.
      "write" =>
        {%{
           "fx_d" =>
             lib("fx_d", """
             defmodule FxD do
               File.write!(Path.join(System.tmp_dir!(), "fx_edges_d_\#{System.pid()}"), "x")
             end
             """),
           "fx_p" => p("fx_p", "defmodule FxP do\n  def x, do: 1\nend\n")
         }, "fx_p"},
      # A rebar3 member whose parse transform bakes its own src dir into
      # fx_r3 (a taint the edges may scope), one module per source file: the
      # package's absent names cannot be its.
      "rebar3" =>
        {%{
           "fx_r3" => %{
             manager: :rebar3,
             files: %{
               "src/fx_r3_pt.erl" =>
                 "-module(fx_r3_pt).\n-export([parse_transform/2]).\n" <>
                   "parse_transform(F, _) ->\n" <>
                   "  {eof, L} = lists:last(F), D = filename:absname(\"src\"),\n" <>
                   "  Fun = {function, L, dir, 0, [{clause, L, [], [], [erl_parse:abstract(D)]}]},\n" <>
                   "  lists:droplast(F) ++ [Fun, {eof, L}].\n",
               "src/fx_r3.erl" =>
                 "-module(fx_r3).\n-compile({parse_transform, fx_r3_pt}).\n" <>
                   "-export([f/0, dir/0]).\nf() -> ok.\n"
             }
           },
           "fx_p" =>
             lib(
               "fx_p",
               "defmodule FxP do\n  @n Code.ensure_loaded?(FxNotThere)\n  def n, do: @n\nend\n",
               %{deps: ["fx_r3"]}
             ),
           "fx_p_calls" =>
             lib(
               "fx_p_calls",
               "defmodule FxPCalls do\n  @f :fx_r3.f()\n  def f, do: @f\nend\n",
               %{deps: ["fx_r3"]}
             )
         }, ["fx_p", "fx_p_calls"]}
    }
  end

  setup_all do
    tmp = Portability.Context.realpath(System.tmp_dir!())

    root =
      Path.join(tmp, "ncc-fixtures-edges-#{System.pid()}-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(root) end)
    hex_home = Path.join(root, "hex")

    groups =
      [{"shared", shared(), Map.keys(shared())}] ++
        for {name, {deps, packages}} <- isolated(), do: {name, deps, List.wrap(packages)}

    runs =
      groups
      |> Task.async_stream(
        fn {name, deps, packages} -> {name, compile(Path.join(root, name), deps, packages)} end,
        timeout: :infinity,
        ordered: false,
        max_concurrency: 4
      )
      |> Map.new(fn {:ok, {name, run}} -> {name, run} end)

    %{runs: runs, judge_opts: [releases: rebar3_releases(hex_home), hex_home: hex_home]}
  end

  defp rebar3_releases(home) do
    for {_name, {deps, _}} <- isolated(),
        {app, %{manager: :rebar3} = spec} <- deps,
        into: %{} do
      config = Map.get(spec, :rebar_config, "{erl_opts, []}.\n")
      TracerFixtures.hex_release(home, app, ["src", "rebar.config"], %{"rebar.config" => config})
    end
  end

  defp compile(root, deps, packages) do
    proj = TracerFixtures.project(root, Map.keys(deps), deps, fetchable: true)
    File.write!(Path.join(proj, "mix.lock"), "%{}\n")
    %{proj: proj, traced: TracerFixtures.trace(proj, packages)}
  end

  defp verdict(ctx, app, run \\ "shared", opts \\ []) do
    run = ctx.runs[run]
    opts = Keyword.merge(ctx.judge_opts ++ [call_edges: true], opts)
    TracerFixtures.judge(run.proj, app, run.traced, [], opts)
  end

  # The package refuses: for the member's taint, or for its own read (a
  # path the judge refuses in the package's window anyway). Nothing scoped.
  defp refused(ctx, app, run \\ "shared", member \\ "fx_d") do
    v = verdict(ctx, app, run)
    assert %{status: :skip, reason: reason} = v, "#{app}: #{inspect(v, pretty: true)}"
    assert reason != "portability could not be judged", "#{app}: #{inspect(v.observations)}"
    assert v.call_edges["scoped"] == [], app
    _ = member
    v
  end

  defp tainted?(v, member), do: String.starts_with?(v.reason, @taint <> member <> " (")

  defp scoped(ctx, app, run \\ "shared", member \\ "fx_d") do
    v = verdict(ctx, app, run)
    assert %{status: :pass} = v, "#{app}: #{inspect(v, pretty: true)}"
    assert %{"complete" => true, "scoped" => [^member]} = v.call_edges, app
    refute member in v.call_edges["reached"], app
    v
  end

  test "the traced compiles completed with whole edge files", ctx do
    for {name, run} <- ctx.runs do
      assert {:ok, 0} = run.traced.result, "#{name}: #{run.traced.log}"
      assert run.traced.report.problems == [], name
      assert %{main: %{ending: %{}, problems: []}, problems: []} = run.traced.report.edges, name
    end
  end

  test "the tainted member refuses on its own", ctx do
    assert %{status: :skip, reason: "bakes the build path: " <> _} = verdict(ctx, "fx_d")
  end

  test "every path by which the package's compile reaches the member keeps the refusal", ctx do
    for app <- [
          "fx_p_macro",
          "fx_p_struct",
          "fx_p_info",
          "fx_p_exported",
          "fx_p_spec",
          "fx_p_priv",
          "fx_p_path",
          "fx_p_impl",
          "fx_p_runtime",
          "fx_p_docs",
          "fx_p_include",
          "fx_p_transform"
        ] do
      v = refused(ctx, app)
      assert %{"complete" => true, "reached" => reached} = v.call_edges, app
      assert reached == "all" or "fx_d" in reached, "#{app}: #{inspect(v.call_edges)}"
    end
  end

  test "a member reached through another member keeps the refusal", ctx do
    v = refused(ctx, "fx_p_via_uses")
    assert "fx_a_uses" in v.call_edges["reached"]
    assert "fx_d" in v.call_edges["reached"]
  end

  test "a name the compile looked up and did not find could be the member's", ctx do
    v = refused(ctx, "fx_p_absent")
    assert "Elixir.FxD.NotThere" in v.call_edges["names"]
  end

  test "a listing of every application or the lock reaches every member", ctx do
    for app <- ["fx_p_apps", "fx_p_lock"] do
      v = refused(ctx, app)
      assert v.call_edges["reached"] == "all", "#{app}: #{inspect(v.call_edges)}"
    end
  end

  test "a package whose compile never reached the member passes with it scoped", ctx do
    for app <- ["fx_p_none", "fx_p_alias", "fx_p_doc", "fx_p_typespec", "fx_p_via_clean"] do
      v = scoped(ctx, app)
      assert v.call_edges["apps"] == %{"fx_d" => "fx_d"} or app == "fx_p_via_clean", app
      # Its own modules and the toolchain's are never names; nothing of fx_d's.
      names = v.call_edges["names"]
      refute Enum.any?(names, &String.starts_with?(&1, "Elixir.FxD")), "#{app}: #{inspect(names)}"
      refute ("Elixir." <> Macro.camelize(app)) in names, app
      assert v.observations["call_edges"] == v.call_edges
    end

    v = verdict(ctx, "fx_p_via_clean")
    assert "fx_a_clean" in v.call_edges["reached"]
    # The reached member's module it looked up is a name a drifted member must not define.
    assert "Elixir.FxAClean" in v.call_edges["names"]
    assert v.call_edges["apps"] == %{"fx_a_clean" => "fx_a_clean"}
  end

  test "a host read is never scoped, even when the package never reached it (D2)", ctx do
    for {app, member} <- [{"fx_p_host_none", "fx_d_host"}, {"fx_p_mixed_none", "fx_d_mixed"}] do
      v = verdict(ctx, app)
      assert %{status: :skip} = v, app
      assert tainted?(v, member), "#{app}: #{v.reason}"
      assert %{"complete" => true, "scoped" => [], "reached" => reached} = v.call_edges, app
      refute member in reached, "#{app}: #{inspect(v.call_edges)}"
    end
  end

  test "without call_edges: true the old refusal stands", ctx do
    v = verdict(ctx, "fx_p_none", "shared", call_edges: false)
    assert %{status: :skip, reason: @taint <> "fx_d (" <> _, call_edges: nil} = v
  end

  test "incomplete edges scope nothing", ctx do
    run = ctx.runs["shared"]
    trace_dir = Path.join(Path.dirname(run.proj), "trace")
    copy = Path.join(Path.dirname(run.proj), "trace-no-edges")
    File.rm_rf!(copy)
    File.cp_r!(trace_dir, copy)
    File.rm!(Path.join(copy, "trace-edges-main.jsonl"))
    report = Report.read(copy)
    traced = %{run.traced | report: report}

    v =
      TracerFixtures.judge(
        run.proj,
        "fx_p_none",
        traced,
        [],
        ctx.judge_opts ++ [call_edges: true]
      )

    assert %{status: :skip, reason: @taint <> "fx_d (" <> _} = v
    assert %{"complete" => false, "reason" => reason} = v.call_edges
    assert reason =~ "edge file"
  end

  test "a member whose window left a process or a persistent term behind is loud", ctx do
    for run <- ["agent", "persistent_term"] do
      v = refused(ctx, "fx_p", run)
      assert "fx_d" in v.call_edges["loud"], "#{run}: #{inspect(v.call_edges)}"
    end
  end

  test "state a mix.exs left before the first window scopes nothing", ctx do
    for run <- ["pre_pt", "pre_ets", "pre_proc"] do
      v = verdict(ctx, "fx_p", run)
      assert %{status: :skip} = v, run
      assert v.call_edges["scoped"] in [nil, []], "#{run}: #{inspect(v.call_edges)}"
      assert v.call_edges["complete"] == false, run
      assert v.call_edges["reason"] =~ "before the first window", run
    end
  end

  test "a member whose mix.exs wrote the environment is loud", ctx do
    v = refused(ctx, "fx_p", "env_write")
    assert "fx_d" in v.call_edges["loud"]
  end

  test "a taint that is not confined refuses whatever the package reached", ctx do
    v = verdict(ctx, "fx_p", "write")
    assert %{status: :skip} = v
    assert tainted?(v, "fx_d"), v.reason
    assert v.observations["refusals"] |> Enum.any?(&(&1["reason"] =~ "write outside ebin"))
    assert v.call_edges["complete"] == true
    refute "fx_d" in v.call_edges["reached"]
  end

  test "a rebar3 member fixed by name is scoped despite an absent name; calling it is not",
       ctx do
    v = scoped(ctx, "fx_p", "rebar3", "fx_r3")
    assert "Elixir.FxNotThere" in v.call_edges["names"]

    refused(ctx, "fx_p_calls", "rebar3", "fx_r3")
  end
end
