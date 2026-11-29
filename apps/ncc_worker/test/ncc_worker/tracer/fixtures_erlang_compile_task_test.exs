defmodule NccWorker.Tracer.FixturesErlangCompileTaskTest do
  # Starts real `elixir` and `mix` VMs (the :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.{BuildIdentity, TracerFixtures}

  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  # S19: opentelemetry_process_propagator 0.4.0's `lib/task.ex` asks
  # `function_exported?(Task, :completed, 1)` at compile time. Alone,
  # `mix deps.compile` of a pure-Elixir dependency leaves Task unloaded
  # there and 1.20's `mix compile` does not, so the loaded-now rule refuses
  # it. But a dependency with a `src/*.erl` has Mix's Erlang compiler run
  # first, in the same VM, and its `compile_entries/6` calls
  # Task.async_stream/3 whenever a source is stale, as every one is in a
  # fresh compile.
  @refusal "compile-time probe of whether a module is loaded: "
  @probe "function_exported?(Task, :completed, 1)"

  defp fixture(dir, opts) do
    lib = %{"lib/fx_probe.ex" => TracerFixtures.attr_module("FxProbe", opts[:expr] || "1")}

    erl =
      if Keyword.get(opts, :erl, true),
        do: %{"src/fx_probe_erl.erl" => TracerFixtures.erl_module("fx_probe_erl")},
        else: %{}

    spec = %{files: Map.merge(lib, erl)}
    spec = if opts[:mix_exs], do: Map.put(spec, :mix_exs, opts[:mix_exs]), else: spec
    TracerFixtures.project(dir, ["fx_probe"], %{"fx_probe" => spec})
  end

  # An untraced compile as a user makes it, from a fresh `_build`.
  defp untraced(proj, args) do
    File.rm_rf!(Path.join(proj, "_build"))

    {out, status} =
      System.cmd("mix", args, cd: proj, env: TracerFixtures.env(proj), stderr_to_stdout: true)

    assert status == 0, out
    {built_value(proj), published(proj)}
  end

  defp traced(proj, opts \\ []) do
    File.rm_rf!(Path.join(proj, "_build"))
    traced = TracerFixtures.trace(proj, ["fx_probe"], opts)
    assert {:ok, 0} = traced.result, traced.log
    assert traced.report.problems == []
    traced
  end

  # What `FxProbe.x/0` returns in the build under `_build/host`.
  defp built_value(proj) do
    ebin = Path.join([proj, "_build", "host", "lib", "fx_probe", "ebin"])
    {out, 0} = System.cmd("elixir", ["-pa", ebin, "-e", "IO.write(inspect(FxProbe.x()))"])
    out
  end

  # The dependency's build: `mix compile` builds the wrapper's app too.
  defp published(proj) do
    lib = Path.join([proj, "_build", "host", "lib"])

    for path <- Path.wildcard(Path.join(lib, "fx_probe/{ebin,priv}/**")),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, lib), File.read!(path)}
  end

  defp compiles(traced, ext \\ "erl"),
    do: Enum.filter(traced.report.erlang_compiles, &(&1["ext"] == ext))

  test "Task's loaded-now probe after the dependency's own Erlang compile passes",
       %{tmp_dir: dir} do
    proj = fixture(dir, expr: @probe)

    # Every way a user compiles the dependency fresh loads Task first: the
    # Erlang compiler did (pinned on this toolchain).
    {"true", deps_compile} = untraced(proj, ["deps.compile"])
    {"true", compile} = untraced(proj, ["compile"])
    assert BuildIdentity.differences(compile, deps_compile) == []

    traced = traced(proj, mode: :host)
    assert built_value(proj) == "true"
    # The trace builds what the user builds.
    assert BuildIdentity.differences(published(proj), deps_compile) == []

    verdict = TracerFixtures.judge(proj, "fx_probe", traced)
    assert %{status: :pass} = verdict, inspect(Map.take(verdict, [:reason, :observations]))

    # The witness: one return of the dependency's own Erlang compile, with
    # its stale source, before the probe, in its window.
    assert [%{"stale" => 1, "result" => "ok"} = line] = compiles(traced)
    [window] = Enum.filter(traced.report.windows, &(&1.app == "fx_probe"))
    assert window.open < line["call_ts"] and line["call_ts"] < line["ts"]

    probe =
      Enum.find(
        traced.report.events,
        &(&1["channel"] == "probe" and &1["arg"]["module"] == "Elixir.Task")
      )

    assert %{"mfa" => "erlang:function_exported/3", "arg" => %{"by_package" => true}} = probe
    assert line["ts"] < probe["ts"] and probe["ts"] < window.close
  end

  # The report's control case: without a `src/*.erl` nothing in the
  # dependency's own compile loads Task, so whether it is loaded is the
  # user's compile order.
  test "the same dependency without its Erlang source still refuses", %{tmp_dir: dir} do
    proj = fixture(dir, expr: @probe, erl: false)
    assert {"false", _} = untraced(proj, ["deps.compile"])
    # 1.20's `deps.loadpaths` checks the locks through Task.async_stream/3 first; 1.19's does not.
    compile_value = if Version.match?(System.version(), ">= 1.20.0"), do: "true", else: "false"
    assert {^compile_value, _} = untraced(proj, ["compile"])

    traced = traced(proj)
    # `compile.erlang` finds no source and never calls the compiler.
    assert compiles(traced) == []

    assert %{status: :skip, reason: reason} = TracerFixtures.judge(proj, "fx_probe", traced)
    assert reason == @refusal <> "Elixir.Task via erlang:function_exported/3"
  end

  # Only Task: Registry is loaded by nothing here, and Task.Supervised by
  # the Erlang compiler's own Task.async_stream/3, which no pin holds. Agent
  # is loaded before any dependency's `mix.exs` in every user compile
  # (`NccWorker.Tracer.MixBase`), so its probe is never traced.
  for module <- ["Registry", "Task.Supervised"] do
    @module module
    test "a loaded-now probe of #{module} after the Erlang compile still refuses",
         %{tmp_dir: dir} do
      proj = fixture(dir, expr: "function_exported?(#{@module}, :start_link, 1)")
      traced = traced(proj)
      assert [%{"stale" => 1, "result" => "ok"}] = compiles(traced)

      assert %{status: :skip, reason: reason} = TracerFixtures.judge(proj, "fx_probe", traced)

      assert reason ==
               @refusal <> "Elixir.#{@module} via erlang:function_exported/3"
    end
  end

  # A dependency's `application/0` runs in `compile.app`, after its Erlang
  # compile, in its window: from `mix.exs` the probe refuses all the same.
  test "Task's loaded-now probe in mix.exs still refuses", %{tmp_dir: dir} do
    mix_exs = """
    defmodule FxProbe.MixProject do
      use Mix.Project
      def project, do: [app: :fx_probe, version: "0.1.0", deps: []]
      def application, do: [extra_applications: [:logger], env: [t: #{@probe}]]
    end
    """

    proj = fixture(dir, mix_exs: mix_exs)
    traced = traced(proj)
    assert [%{"stale" => 1, "result" => "ok"} = line] = compiles(traced)

    # One of its probes comes after the Erlang compile's return, from mix.exs.
    assert Enum.any?(traced.report.events, fn e ->
             e["channel"] == "probe" and e["arg"]["module"] == "Elixir.Task" and
               e["ts"] > line["ts"] and Path.basename(e["user"]["file"] || "") == "mix.exs"
           end)

    assert %{status: :skip, reason: reason} = TracerFixtures.judge(proj, "fx_probe", traced)
    assert reason == @refusal <> "Elixir.Task via erlang:function_exported/3"
  end
end
