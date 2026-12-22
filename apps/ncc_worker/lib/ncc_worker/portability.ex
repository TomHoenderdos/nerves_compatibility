defmodule NccWorker.Portability do
  @moduledoc """
  The compile-time half of the precompiled portability verdict (spec R1-R4). It only adds
  refusals: callers AND it with rule 1 (`NccWorker.BuildSelection.portable?/4`). `run/3` runs
  the traced judge compile (`NccWorker.Tracer`); `judge/5` reads its `NccWorker.Tracer.Report`.

  Order, first failure wins:

    1. an incomplete trace: any `Report` problem, a missing or failed start, closure, stats
       or end, an unjudged event, or a closure dependency whose `ebin`/`priv` no longer match
       the digest taken when its window closed (fails closed);
    1b. a declassified closure dependency built by another manager than its tarball gives;
    1c. a closure dependency whose source tree was not its verified Hex tarball's before the
       compile;
    2. a refusal outside every window (it counts against everything);
    3. a refusal in the package's window (R1, R4 through `Events`);
    4. the package's window broken (missing, lowered depth, failed integrity, no sentinel);
    5. R2 on the package's `ebin` (`BuildRoot`);
    6. the rebar3 rules on the package (`Rebar`);
    7. host taint of a closure dependency (R3), the first in compile order: its window
       broken, a refusal in it, a compile-time call into a natively built dependency, R2,
       or the rebar3 rules.

  Steps 1, 4, an unreadable `ebin` and the package's own rebar3 coverage are "portability
  could not be judged" (details in `observations["problems"]`); everything else is a
  refusal with its own reason.

  Only the package's closure counts (`Context.closure_of/2`), so a verdict never passes or
  fails on another package's refusal. An unjudged event or an integrity refusal is never
  dropped. `erlang:load_nif/2` is not call-traceable, so mapped native libraries are checked
  from `/proc/self/maps` snapshots (`MappedLibs`); no maps is could-not-judge unless
  `NCC_TRACE_ALLOW_NO_NIF_CHECK=1` (tests on macOS only, never the worker).

  Job flags in `NCC_INPUT.judge` (`foreign_priv`, `native_side`, `relocate`, `differential`,
  `makefile_rule2`) each open one reviewed exception, settled by its own module
  (`ForeignPriv`, `Relocate`, `Differential`, ...); without a flag nothing changes. Holds
  (`PrivRepro`, `Differential`, `GuardedProof`) make a would-be pass could-not-judge until
  `run/3` settles it with a second build. Verdicts record which flags applied in
  `trace_stats`.

  A pass carries `compile_env` (closure config reads, `ConfigReads`), `compile_inputs`
  (`CompileInputs`), `built_priv` and, when the trace proves no native step ran for a
  reviewed native release, `native_clean`. Any verdict that is no pass once every hold
  settled loses `native_clean`.

  Every change to what the judge accepts bumps `@judge_revision`.

  Never raises: anything unexpected is "portability could not be judged", which publishes
  nothing and changes no status.
  """

  alias Compatibility.{Elf, NifOrigin}
  alias Compatibility.Portability, as: Reasons
  alias NccWorker.{BuildCache, DepsLock, NativeBuild, ProcessSweep}

  alias NccWorker.Portability.{
    BuildRoot,
    CompileInputs,
    ConfigReads,
    Context,
    Declared,
    DefinedModules,
    Differential,
    ElixirVersion,
    Events,
    ForeignPriv,
    Guarded,
    GuardedProof,
    MappedLibs,
    PrivRepro,
    Probes,
    Rebar,
    RebarPlugins,
    Relocate,
    ReviewedDownloaders,
    ReviewedHostReads,
    ReviewedNative,
    ReviewedScripts,
    Trees
  }

  alias NccWorker.Tracer
  alias NccWorker.Tracer.Report

  @type verdict :: %{
          required(:status) => :pass | :skip,
          required(:reason) => String.t() | nil,
          required(:observations) => map(),
          optional(:compile_env) => [ConfigReads.item()] | nil,
          optional(:compile_inputs) => [map()] | nil,
          optional(:manager) => String.t() | nil,
          optional(:foreign_priv) => [map()] | nil,
          optional(:foreign_priv_rule) => String.t() | nil,
          optional(:native_causes) => [%{app: String.t(), version: String.t()}] | nil
        }

  @default_timeout_ms 30 * 60 * 1000
  @caps %{
    "config_reads" => 200,
    "elixir_version" => 50,
    "native_calls" => 50,
    "native_beam_reads" => 50,
    "mix_exs_allowed" => 50,
    "build_root_source_path" => 50,
    "build_root_recompile_dir" => 50,
    "mix_project_paths" => 50,
    "mix_state_writes" => 50,
    "deferred_calls" => 50,
    "env_reads" => 50,
    "endian_reads" => 50,
    "os_type_reads" => 50,
    "env_writes" => 50,
    "config_writes" => 50,
    "native_build" => 50,
    "target_reads" => 50,
    "priv_writes" => 50,
    "priv_probes" => 50,
    "own_priv_reads" => 50,
    "own_tree_copies" => 50,
    "foreign_priv" => 50,
    "holder_calls" => 50,
    "declared_absent" => 200,
    "varied_reads" => 50,
    "probe_inputs" => 64
  }
  # A native tool's `system_info` reads that pick a host-native archive. Each is recorded as a
  # `system_info` compile input, valued from the tracer's start line, which a client compares
  # exactly.
  @selection_keys Compatibility.CompileInputs.system_info_keys()
  @max_refusals 100
  @max_problems 20
  @integrity "compile-time tracing or system flag: "
  # The built check's recompute: all digests together, and one digest
  # (`ncc_tracer_digest`'s own default).
  @built_budget_ms 5 * 60 * 1000
  @digest_timeout_ms 60_000

  # Bump on every change to what the judge accepts: each toolchain build records it, and the
  # portal reopens skipped rows by it (`Portal.Catalog`). Never key anything on reason text.
  # While the `makefile_rule2` and `native_side` flags exist, bump by four
  # (`judge_revision/1`).
  @judge_revision 43

  @doc "The judge revision a toolchain build made with `opts` records."
  # `makefile_rule2` adds one and `native_side` adds two, so each flag combination is its own
  # revision and a row judged without a flag never shares a revision with one judged with it.
  @spec judge_revision(keyword()) :: pos_integer()
  def judge_revision(opts \\ []),
    do:
      @judge_revision + if(makefile_rule2?(opts), do: 1, else: 0) +
        if(native_side?(opts), do: 2, else: 0)

  @doc """
  The project's Hex releases from its `mix.lock`, for `run/3`'s `releases:`.
  Take it right after `deps.get` and before any compile: an untraced build
  step could rewrite the lock and a tarball together later.
  """
  @spec lock_snapshot(String.t()) :: {:ok, map()} | :error
  def lock_snapshot(project_dir) do
    case DepsLock.hex_releases(project_dir) do
      {:ok, releases} when is_map(releases) -> {:ok, releases}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  @doc """
  Runs the traced compile of `package` in `project_dir` and judges it. In
  `:judge` mode that compile recompiles the package's closure only; in
  `:host` mode it is the run's host compile, which also compiles the project
  (`NccWorker.Tracer`). Options:

    * `env:` (required), the host compile's env;
    * `releases:` (required), `lock_snapshot/1` taken before any compile;
      without it nothing runs and the verdict is could-not-judge;
    * `hex_home:`, the run's verified Hex cache (default: `HEX_HOME` in
      `env`; without either no dependency source file is readable);
    * `run_started_at:`, the run's start in monotonic seconds, which bounds
      the compile by what is left of the run (`NccWorker.Tracer`);
    * `mode:`, `:judge` (default) or `:host`, passed to `NccWorker.Tracer.run/3`;
      any other value runs nothing and the verdict is could-not-judge;
    * `trees:`, item 5e: the `tree_snapshot/2` taken before the closure's
      first compile, or `:off` for no tree check (today's verdict). Without
      it (or with `nil`, `first_tree_snapshot/3`'s "too late") `run/3` takes the snapshot itself, which is right only before any
      compile: when the build dir already holds one of the closure's apps it
      checks nothing and the verdict is could-not-judge;
    * `makefile_rule2:`, item 1 of the judge refinements (see
      `NccWorker.NativeBuild`): `true` takes off the native list the
      dependencies whose native build file Mix never runs, and the judge
      holds them to the trace's manager (`judge/5`'s `declassified:`); a
      `deps/` that cannot be listed is then could-not-judge. Anything but
      `true` is off;
    * `native_side:`, `true` sets a natively built closure dependency's
      native side apart (see above) on the toolchain judge and reads rule
      2's target and native-tool grep finer (`NativeBuild.split/4`);
      anything but `true`, or with `target:`, is off;
    * `target:` and `host_native: true`, a host-native build's verdict
      (`NccWorker.HostNative`, `target: "host"`): judged as a firmware
      target's inputs are (`target_inputs/3`), with rustler_precompiled set
      apart too (`host_native_tools/0`; its quote's expansion of Rustler's
      macro and its unpack's ram_file port included, judge revision 25),
      the package's own priv libraries allowed to be mapped, with the
      system libraries their `DT_NEEDED` maps alongside them (judge
      revision 25), and R2 on the package's ebin; `host_native:` without
      `target:` is off;
    * `trace_dir:` (default `<project_dir>/../trace`), `log_file:`,
      `timeout_ms:`, `extra_env:`, `reap:`, `cmd:`, `sweep:` (tests);
      `declared_fetch:` replaces the declared fetch (`Declared.fetch/4`'s
      `fetch:`, tests).

  Before anything else it sweeps the container (`NccWorker.Tracer.sweep/2`):
  every process but the worker's own is killed, so nothing an untraced step
  before it left running can change what the judge checks or the compile
  reads; `NccWorker.Tracer.run/3` sweeps again once the compile is over.

  Never raises. Adds `observations["trace_stats"]["wall_ms"]` and
  `observations["trace_stats"]["judge_compile"]`, which names the traced
  compile in either mode: `"finished"` when it exited 0, `"not_run"` when it
  never started for want of `releases:`, for an unknown `mode:` or because
  the sweep before it left survivors or could not run in a portal build
  (`tracer_error` `"presweep_survived"` or `"presweep_unavailable"`) (in
  `:judge` mode the build is the host compile's, untouched; in `:host` mode
  nothing was built), and
  `"not_finished"` otherwise (a crash, a timeout, a non-zero exit, an
  exhausted budget, the judge itself raising): the build under `_build` may
  then be half-written, and callers must not judge it.

  Also adds `observations["trace_stats"]["transient"]`: `true` when the
  verdict says nothing about the package, because the judge compile did not
  finish (`judge_compile` other than `"finished"`: a timeout, a kill, an
  exhausted run budget, processes that survived the cleanup or a sweep, a
  crash) or its
  report was over the read budget (`"report_over_budget"`,
  `NccWorker.Tracer.Report`). A later run may judge it, so the portal retries
  such a build. Also `true` when a probe of what may be a module of a
  declared-absent dependency the fetch could not get decided the verdict
  (`trace_stats["declared_unknown"]`, `settle_declared/1`). `false`
  otherwise: a pass, a refusal, or a could-not-judge the
  same package and lock would get again (a missing or unverified tarball, a
  rebar3 parent's script, a beam R2 cannot read, a missing `ebin`).

  `compile_ms`, `report_ms` and `judge_ms` split `wall_ms` into the traced
  compile, reading its report and judging it (the last two only when the
  compile finished); `tracer_error` names why a compile did not finish (`nil`
  when it exited 0): the error `NccWorker.Tracer.run/3` returned (`"timeout"`,
  `"killed"`, `"run_budget_exhausted"`, `"group_survived"`,
  `"cleanup_unverified"`, `"writers_survived"`, `"sweep_survived"`,
  `"sweep_unavailable"`, `"window_sweep_failed"`, `"tracer_modified"`,
  `"exited"`, `"cmd_failed"`, ...) or `"exit_<n>"` for a non-zero exit.
  `trace_mode` (only when the compile finished) is the mode the report's start
  line names (`NccWorker.Tracer.Report.mode/1`, `"judge"` without one): a
  caller that asked for `:host` takes `_build` as the build only when it says
  `"host"` (`NccWorker.HostTrace`).
  """
  @spec run(String.t(), String.t(), keyword()) :: verdict()
  def run(project_dir, package, opts) do
    started = System.monotonic_time(:millisecond)

    project_dir
    |> guarded_run(package, opts)
    |> PrivRepro.settle(project_dir, package, opts, &run/3, &build_digest/1)
    |> Relocate.settle(project_dir, package, opts, &run/3, &build_digest/1)
    |> Differential.settle(project_dir, package, opts, &run/3, &build_digest/1)
    |> put_differential_flag(opts)
    |> GuardedProof.settle(project_dir, package, guarded_opts(opts, project_dir), &build_digest/1)
    |> settle_declared()
    |> settle_native_clean()
    |> put_stat("wall_ms", System.monotonic_time(:millisecond) - started)
    |> put_transient()
  end

  # `"on"` on every verdict judged with `differential: true`, whatever its outcome: the
  # requeue's pilot check reads it.
  defp put_differential_flag(verdict, opts) do
    if Keyword.get(opts, :differential) == true,
      do: put_stat(verdict, "differential_flag", "on"),
      else: verdict
  end

  defp guarded_opts(opts, project_dir) do
    trace_dir = Keyword.get_lazy(opts, :trace_dir, fn -> default_trace_dir(project_dir) end)
    Keyword.put(opts, :guarded_trace_dir, trace_dir <> "-guarded")
  end

  @doc false
  # Public for tests. A declared-absent dependency the fetch could not get holds no known
  # module, so a probe of it refuses. When such a probe decides the verdict, the verdict says
  # nothing about the package: it becomes the transient could-not-judge, which the portal
  # retries up to its cap. A retry judges afresh and never passes on what this one did not
  # know.
  @spec settle_declared(verdict()) :: verdict()
  def settle_declared(%{status: :skip, reason: reason, observations: obs} = verdict)
      when is_binary(reason) do
    case unfetched(get_in(obs, ["trace_stats", "declared_fetch"])) do
      [] ->
        verdict

      names ->
        if declared_probe?(reason) do
          problem =
            "declared dependencies could not be fetched: #{Enum.join(names, ", ")} " <>
              "(the probe that decided: #{reason})"

          verdict
          |> unsplit(problem)
          |> put_stat("declared_unknown", names)
        else
          verdict
        end
    end
  end

  def settle_declared(verdict), do: verdict

  defp unfetched(%{"failed" => [_ | _] = failed}), do: failed
  defp unfetched(%{"error" => ":off"}), do: []
  defp unfetched(%{"error" => why}) when is_binary(why), do: [why]
  defp unfetched(_fetch), do: []

  defp declared_probe?("closure dependency observed the host: " <> rest) do
    case :binary.match(rest, " (") do
      {at, 2} ->
        inner = binary_part(rest, at + 2, byte_size(rest) - at - 2)
        String.ends_with?(inner, ")") and declared_probe?(String.slice(inner, 0..-2//1))

      :nomatch ->
        false
    end
  end

  defp declared_probe?(reason) do
    String.starts_with?(reason, Reasons.dependency_probe()) and
      not String.ends_with?(reason, " in mix.exs")
  end

  # Retaken now: the first build must not change while the second one runs (`PrivRepro`).
  defp build_digest(dir) when is_binary(dir) do
    case digest_now(dir, @digest_timeout_ms) do
      {:ok, digest, _files} -> {:ok, digest}
      {:error, why} -> {:error, why}
    end
  end

  defp build_digest(_dir), do: {:error, :no_build_dir}

  @doc """
  A firmware target's compile-time inputs (`NccWorker.FirmwareInputs`): the
  traced judge compile of `package`'s closure, as `run/3` runs it, in a
  project whose env (`env:`, `extra_env:`) is the target's own, Nerves's
  build env included, judged by what a firmware build needs a client to
  check rather than by R1 to R4. `target:` (required) is the `MIX_TARGET`
  it compiled for, recorded for every `Mix.target/0` read; `roots:` the
  builder's `NERVES_TOOLCHAIN` and `NERVES_SYSTEM`
  (`NccWorker.Portability.CompileInputs`). `wrapper:`, `argv:` and
  `late_env:` go to `NccWorker.Tracer.run/3`, and the env's `MIX_DEPS_PATH`
  names the dir whose trees, native build files and hook scripts are
  checked. The reviewed native build tool's
  own activity (`native_tools/0`) is set apart, never an input. Passing
  means every other compile-time read was recorded: the verdict then
  carries `compile_inputs` and `compile_env`. Anything else is `:skip`,
  and so is a `target:` that is not a target name. Never raises.
  """
  @spec target_inputs(String.t(), String.t(), keyword()) :: verdict()
  def target_inputs(project_dir, package, opts) do
    if Compatibility.CompileInputs.name?(Keyword.get(opts, :target)),
      do: run(project_dir, package, Keyword.put(opts, :mode, :judge)),
      else: not_run("no target to judge a firmware build's inputs for")
  end

  defp put_transient(%{status: :pass} = verdict), do: put_stat(verdict, "transient", false)

  defp put_transient(%{observations: obs} = verdict) do
    stats = Map.get(obs, "trace_stats") || %{}

    transient =
      stats["judge_compile"] != "finished" or stats["report_over_budget"] == true or
        stats["priv_repro"] == "not_finished" or stats["differential"] == "not_finished" or
        match?([_ | _], stats["declared_unknown"])

    put_stat(verdict, "transient", transient)
  end

  defp guarded_run(project_dir, package, opts) do
    case {releases(opts), Keyword.get(opts, :mode, :judge)} do
      {_releases, mode} when mode not in [:judge, :host] ->
        not_run("unknown tracer mode: #{inspect(mode)}")

      {{:ok, releases}, _mode} ->
        traced_run(project_dir, package, opts, releases)

      {:error, _mode} ->
        not_run("no mix.lock snapshot taken before the compile")
    end
  rescue
    e -> unfinished("judge failed: " <> Exception.message(e))
  catch
    kind, reason -> unfinished("judge failed: #{kind} #{inspect(reason, limit: 20)}")
  end

  # The traced compile never started: `_build` is as it was.
  defp not_run(why), do: why |> not_judged() |> put_stat("judge_compile", "not_run")

  # Nothing says the judge compile ran to its end, so `_build` may hold a
  # half-written build no caller may judge.
  defp unfinished(why), do: why |> not_judged() |> put_stat("judge_compile", "not_finished")

  defp releases(opts) do
    case Keyword.get(opts, :releases) do
      {:ok, map} when is_map(map) -> {:ok, map}
      map when is_map(map) -> {:ok, map}
      _ -> :error
    end
  end

  # Sweep the container first, so nothing but the traced compile can change the files read
  # below. A container that cannot be shown clean runs no compile.
  defp traced_run(project_dir, package, opts, releases) do
    case Tracer.sweep(opts, :before) do
      :ok ->
        case not_fresh(Keyword.get(opts, :fresh, [])) do
          nil -> swept_run(project_dir, package, opts, releases)
          path -> not_run("a variant build path is not fresh: " <> path)
        end

      {:error, {_kind, detail}} = error ->
        detail
        |> sweep_problem()
        |> not_run()
        |> put_stat("tracer_error", tracer_error(error))
    end
  end

  # `fresh:` dirs must still be empty after the sweep; returns the first that is not.
  # sobelow_skip ["Traversal.FileModule"]
  defp not_fresh(paths) do
    Enum.find(paths, fn path -> File.ls(path) != {:ok, []} end)
  end

  defp sweep_problem(procs) when is_list(procs), do: ProcessSweep.describe({:survivors, procs})
  defp sweep_problem(why), do: ProcessSweep.describe({:unavailable, why})

  defp swept_run(project_dir, package, opts, releases) do
    env = Keyword.fetch!(opts, :env)
    trace_dir = Keyword.get_lazy(opts, :trace_dir, fn -> default_trace_dir(project_dir) end)
    home = hex_home(opts, env)
    deps = deps_path(project_dir, env)

    {native, declassified, split_problem} =
      native_split(project_dir, deps, Keyword.put(opts, :package, package), releases, home)

    {trees_ms, {trees, tree_problem}} =
      timed(fn -> trees(project_dir, deps, opts, env, releases, home, native) end)

    hooks =
      hook_scripts(
        project_dir,
        env ++ Keyword.get(opts, :extra_env, []) ++ Keyword.get(opts, :late_env, [])
      )

    {compile_ms, traced} =
      timed(fn ->
        Tracer.run(project_dir, [package], tracer_opts(opts, env, trace_dir, native))
      end)

    # Read once: the fetch below runs only when a probe `Declared` decides was traced.
    read = read_report(traced, trace_dir)

    # After the traced compile, so the compile never sees what this fetches.
    fetch_opts =
      [relevant: declared_relevant?(read)] ++
        Enum.map(Keyword.take(opts, [:declared_fetch]), fn {_, fun} -> {:fetch, fun} end)

    {fetch_ms, fetched} = timed(fn -> Declared.fetch(home, releases, env, fetch_opts) end)

    ctx_opts =
      [
        releases: releases,
        hex_home: home,
        declassified: declassified,
        trees: trees,
        hook_scripts: hooks,
        rebar_cache:
          rebar_cache(
            env ++ Keyword.get(opts, :extra_env, []) ++ Keyword.get(opts, :late_env, [])
          ),
        rebar_base:
          rebar_base(env ++ Keyword.get(opts, :extra_env, []) ++ Keyword.get(opts, :late_env, [])),
        deps_path: deps,
        build_path: build_path(project_dir, env)
      ] ++
        Keyword.take(opts, [
          :moved_deps,
          :target,
          :roots,
          # A firmware target that records its inputs keeps probes answered "absent" as inputs.
          :probe_inputs,
          :host_native,
          :foreign_priv,
          # `native_clean` in `judge/5` needs it.
          :makefile_rule2,
          :native_side,
          :relocate,
          :holders,
          :differential
        ])

    project_dir
    |> verdict(package, traced, read, native, ctx_opts)
    |> unsplit(split_problem)
    |> unsplit(tree_problem)
    |> put_stat("judge_compile", judge_compile(traced))
    |> put_stat("trees_ms", trees_ms)
    |> put_stat("compile_ms", compile_ms)
    |> put_stat("declared_fetch", declared_fetch(fetched, fetch_ms))
    |> put_stat("tracer_error", tracer_error(traced))
    |> put_stat("makefile_rule2", makefile_rule2?(opts))
  end

  defp declared_fetch({:ok, %{fetched: fetched, failed: failed}}, ms),
    do: %{"fetched" => fetched, "failed" => failed, "ms" => ms}

  defp declared_fetch({:error, why}, ms), do: %{"error" => inspect(why, limit: 5), "ms" => ms}

  defp read_report({:ok, 0}, trace_dir), do: timed(fn -> Report.read(trace_dir) end)
  defp read_report(_traced, _trace_dir), do: nil

  defp declared_relevant?({_ms, report}),
    do: Enum.any?(all_events(report), &Probes.declared_relevant?/1)

  defp declared_relevant?(nil), do: false

  # Behind `makefile_rule2`: the native list without the dependencies whose native build file
  # Mix never runs. Their `build_tools` come from tarballs verified against the lock snapshot,
  # never from `mix.lock`. With the flag on, an unlistable `deps/` fails closed (`unsplit/2`).
  # sobelow_skip ["Traversal.FileModule"]
  defp native_split(project_dir, deps, opts, releases, home) do
    cond do
      not makefile_rule2?(opts) ->
        {native_deps(project_dir, deps), %{}, nil}

      match?({:ok, _}, File.ls(deps)) ->
        {native, declassified} =
          NativeBuild.split(
            project_dir,
            &Context.release_tarball(home, releases, &1),
            deps,
            Keyword.take(opts, [:package, :native_side])
          )

        {native, declassified, nil}

      true ->
        {[], %{}, "deps/ could not be listed for rule 2 (makefile_rule2)"}
    end
  end

  defp makefile_rule2?(opts), do: Keyword.get(opts, :makefile_rule2) == true

  @doc false
  # Public for tests. A hook script that is not a regular file, or whose variable is set (even
  # empty), leaves the app out: its hook then counts.
  @spec hook_scripts(String.t(), [{String.t(), String.t() | nil}]) :: %{String.t() => String.t()}
  def hook_scripts(project_dir, env) do
    deps = deps_path(project_dir, env)

    for {app, {file, var}} <- Rebar.reviewed_hooks(),
        System.get_env(var) == nil,
        not Enum.any?(env, &match?({^var, value} when is_binary(value), &1)),
        sha = regular_sha256(Path.join([deps, app, file])),
        sha != nil,
        into: %{},
        do: {app, sha}
  end

  @max_hook_script_bytes 1024 * 1024

  # sobelow_skip ["Traversal.FileModule"]
  defp regular_sha256(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_hook_script_bytes <-
           File.lstat(path),
         {:ok, bytes} <- File.read(path) do
      :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
    else
      _ -> nil
    end
  end

  @doc """
  Item 5e's tree snapshot (`NccWorker.Portability.Trees.snapshot/5`) of
  `project_dir` for `run/3`'s `trees:`, with the native list `run/3` would
  use for the same `opts` (`releases:`, `hex_home:` (default `HEX_HOME`),
  `makefile_rule2:`, `deps_path:`, the dependencies' dir, default
  `<project_dir>/deps`, and `package:`, the package `run/3` is given;
  without it the package's tree may be left unchecked). The package under
  test and every app of a dependency-scoped host-read review
  (`ReviewedHostReads.dependency_apps/0`) are checked even when natively
  built (`Trees.snapshot/5`'s `keep:`, design S24): `Context` keeps those
  trees apart as `native_trees`. Take it before the first compile of the closure,
  right after the `deps.get` that fetched it: a compile writes into a
  dependency's own source dir (Mix's leex and yecc compilers put the `.erl`
  they generate in `src/`). Never raises; `%{}` (nothing checked) when it
  cannot be taken.
  """
  @spec tree_snapshot(String.t(), keyword()) :: %{String.t() => Trees.tree()}
  def tree_snapshot(project_dir, opts) do
    case releases(opts) do
      {:ok, releases} ->
        home = Keyword.get_lazy(opts, :hex_home, fn -> System.get_env("HEX_HOME") end)
        deps = Keyword.get(opts, :deps_path) || Path.join(project_dir, "deps")
        {native, _declassified, _problem} = native_split(project_dir, deps, opts, releases, home)
        Trees.snapshot(project_dir, releases, home, native, deps_path: deps, keep: keep(opts))

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  @doc """
  `tree_snapshot/2` for a run whose first compile is still to come (the
  full run's, taken after `Project.add_package/3`'s `deps.get`), or `nil`
  when the build dir `env` names already holds one of the locked apps: some
  step compiled the closure before it (a `deps.get` hook such as Nerves 1's
  nerves_bootstrap), so the trees may already hold what that compile wrote
  (leex and yecc output in `src/`). `nil` passed on as `run/3`'s `trees:`
  is could-not-judge, as no `trees:` at all is once the closure is
  compiled, never a refusal. The trees are the ones under the dir `env`
  names for the dependencies (`MIX_DEPS_PATH`, else `deps/`). Never raises.
  """
  @spec first_tree_snapshot(String.t(), [{String.t(), String.t()}], keyword()) ::
          %{String.t() => Trees.tree()} | nil
  def first_tree_snapshot(project_dir, env, opts) do
    opts = Keyword.put(opts, :deps_path, deps_path(project_dir, env))

    case releases(opts) do
      {:ok, releases} ->
        if compiled_apps(project_dir, env, releases) == [],
          do: tree_snapshot(project_dir, opts)

      :error ->
        tree_snapshot(project_dir, opts)
    end
  rescue
    _ -> nil
  end

  # A snapshot taken after a compile would refuse what the compile wrote, so with no
  # pre-compile snapshot and closure apps already built, nothing is checked and the verdict is
  # could-not-judge. Natively built apps are set apart (`native_trees`).
  defp trees(project_dir, deps, opts, env, releases, home, native) do
    case Keyword.get(opts, :trees) do
      trees when is_map(trees) ->
        {trees, nil}

      :off ->
        {%{}, nil}

      _none ->
        case compiled_apps(project_dir, env, releases) do
          [] ->
            {Trees.snapshot(project_dir, releases, home, native,
               deps_path: deps,
               keep: keep(opts)
             ), nil}

          apps ->
            {%{},
             "no tree snapshot taken before the closure was compiled: " <>
               Enum.join(Enum.take(apps, 5), ", ")}
        end
    end
  end

  # Natively built apps a tree snapshot still checks: the package (`native_clean`) and the apps
  # of dependency-scoped host-read reviews.
  defp keep(opts) do
    case Keyword.get(opts, :package) do
      package when is_binary(package) -> [package | ReviewedHostReads.dependency_apps()]
      _ -> ReviewedHostReads.dependency_apps()
    end
  end

  # `MIX_DEPS_PATH` (a firmware target sets `deps_<target>`), else `deps/`, as Mix reads it.
  defp deps_path(project_dir, env) do
    case env_value(env, "MIX_DEPS_PATH") do
      nil -> Path.join(project_dir, "deps")
      path -> Path.expand(path, project_dir)
    end
  end

  # `nil` when the env names no `MIX_BUILD_PATH`: Mix's default then depends on env and target.
  defp build_path(project_dir, env) do
    case env_value(env, "MIX_BUILD_PATH") do
      nil -> nil
      path -> Path.expand(path, project_dir)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp compiled_apps(project_dir, env, releases) do
    build =
      env_value(env, "MIX_BUILD_PATH") ||
        Path.join([project_dir, "_build", env_value(env, "MIX_ENV") || "dev"])

    releases
    |> Map.keys()
    |> Enum.sort()
    |> Enum.filter(&File.dir?(Path.join([build, "lib", &1, "ebin"])))
  end

  @doc false
  # Public for tests: a finished compile's verdict is not passed when
  # `native_split/5` could not list `deps/`.
  @spec unsplit(verdict(), String.t() | nil) :: verdict()
  def unsplit(verdict, nil), do: verdict

  def unsplit(%{observations: obs} = verdict, problem) do
    %{
      verdict
      | status: :skip,
        reason: Reasons.could_not_judge(),
        observations: Map.put(obs, "problems", [problem | Map.get(obs, "problems") || []])
    }
    |> Map.put(:compile_env, nil)
    |> Map.put(:compile_inputs, nil)
    |> ForeignPriv.unpass()
  end

  defp judge_compile({:ok, 0}), do: "finished"
  defp judge_compile(_traced), do: "not_finished"

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  # Stable short codes for `trace_stats`; `Tracer.run/3` already maps exits 124 and 137 to
  # `:timeout` and `:killed`.
  defp tracer_error({:ok, 0}), do: nil
  defp tracer_error({:ok, status}) when is_integer(status), do: "exit_#{status}"
  defp tracer_error({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)

  defp tracer_error({:error, reason}) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: Atom.to_string(elem(reason, 0))

  defp tracer_error(_other), do: "other"

  defp default_trace_dir(project_dir), do: Path.join(Path.dirname(project_dir), "trace")

  defp hex_home(opts, env) do
    case Keyword.get(opts, :hex_home) do
      home when is_binary(home) -> home
      _ -> env_value(env, "HEX_HOME")
    end
  end

  defp env_value(env, name) do
    case List.keyfind(env, name, 0) do
      {_, value} when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp tracer_opts(opts, env, trace_dir, native) do
    [
      trace_dir: trace_dir,
      native: native,
      env: env,
      log_file: Keyword.get(opts, :log_file),
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      extra_env: Keyword.get(opts, :extra_env, []),
      run_started_at: Keyword.get(opts, :run_started_at),
      mode: Keyword.get(opts, :mode, :judge)
    ] ++
      Keyword.take(opts, [
        :reap,
        :cmd,
        :wrapper,
        :argv,
        :late_env,
        :sweep,
        :window_sweep,
        :holders,
        :plain_args
      ])
  end

  defp verdict(project_dir, package, {:ok, 0}, {report_ms, report}, native, ctx_opts) do
    {judge_ms, verdict} =
      timed(fn ->
        judge(project_dir, package, report, native, ctx_opts ++ [built_check: true])
      end)

    verdict
    |> put_stat("report_over_budget", report.over_budget)
    |> put_stat("trace_mode", Atom.to_string(Report.mode(report)))
    |> put_stat("report_ms", report_ms)
    |> put_stat("judge_ms", judge_ms)
  end

  defp verdict(_project_dir, _package, {:ok, status}, _trace_dir, _native, _ctx_opts),
    do: not_judged("traced compile exited #{inspect(status)}")

  defp verdict(_project_dir, _package, {:error, :window_sweep_failed}, _dir, _native, _ctx),
    do:
      not_judged("processes left running in a window of the traced compile could not be stopped")

  defp verdict(_project_dir, _package, {:error, {:sweep_survived, procs}}, _dir, _native, _ctx),
    do: not_judged("after the traced compile: " <> sweep_problem(procs))

  defp verdict(_project_dir, _package, {:error, {:sweep_unavailable, why}}, _dir, _native, _ctx),
    do: not_judged("after the traced compile: " <> sweep_problem(why))

  defp verdict(_project_dir, _package, {:error, reason}, _trace_dir, _native, _ctx_opts),
    do: not_judged("tracer: " <> inspect(reason, limit: 20))

  defp verdict(_project_dir, _package, other, _trace_dir, _native, _ctx_opts),
    do: not_judged("tracer: " <> inspect(other, limit: 20))

  defp not_judged(why),
    do: %{status: :skip, reason: Reasons.could_not_judge(), observations: %{"problems" => [why]}}

  defp put_stat(%{observations: obs} = verdict, key, value) do
    stats = Map.get(obs, "trace_stats") || %{}
    %{verdict | observations: Map.put(obs, "trace_stats", Map.put(stats, key, value))}
  end

  @doc """
  The dependencies under `deps/` (or `deps`, the dir the compile reads them
  from) that build native code or read the target (spec R3 native taint).
  """
  @spec native_deps(String.t(), String.t() | nil) :: [String.t()]
  # sobelow_skip ["Traversal.FileModule"]
  def native_deps(project_dir, deps \\ nil) do
    deps = deps || Path.join(project_dir, "deps")

    case File.ls(deps) do
      {:ok, names} ->
        names |> Enum.sort() |> Enum.reject(&BuildCache.dep_target_agnostic?(deps, &1))

      {:error, _reason} ->
        []
    end
  end

  @doc """
  Judges one read trace. `opts` go to `Context.build/5` (`releases:`,
  `hex_home:`); without them the context reads the project's `mix.lock` and
  this process's `HEX_HOME` now, which only tests should rely on.
  Every closure dependency's build dir must also match the digest the tracer
  took when its window closed, all of them recomputed within
  `built_budget_ms:` (default 5 minutes; `built_clock:` for tests);
  `built_check: false` turns that off for a hand-built report with no
  `built` lines (`run/3` always checks). `declassified:` is what
  `NativeBuild.split/2` declassified (`%{app => manager}`, item 1, default
  none): each such dependency in the package's closure must have been built
  by that manager, as the trace's closure line records. `trees:` is the
  `NccWorker.Portability.Trees.snapshot/5` taken before the compile (item
  5e, default none, so no tree is checked): a closure dependency whose tree
  differed from its tarball refuses, and the files and listings the compile
  read are re-checked. The verdict's
  `manager` is the package's own manager from that line (nil when unknown).
  Never raises.
  """
  @spec judge(String.t(), String.t(), Report.t(), [String.t()], keyword()) :: verdict()
  def judge(project_dir, package, report, native, opts \\ [])

  def judge(project_dir, package, %Report{} = report, native, opts) do
    Context.with_link_cache(fn ->
      facts = facts(project_dir, package, report, native, opts)

      if target(opts),
        do: target_verdict_of(facts),
        else:
          facts
          |> verdict_of()
          |> put_stat("native_side", on_off(native_side?(opts)))
          |> put_stat("relocate", on_off(Relocate.enabled(opts) != false))
    end)
  rescue
    e -> not_judged("judge failed: " <> Exception.message(e))
  catch
    kind, reason -> not_judged("judge failed: #{kind} #{inspect(reason, limit: 20)}")
  end

  def judge(_project_dir, _package, other, _native, _opts),
    do: not_judged("not a trace report: " <> inspect(other, limit: 5))

  # --- gathering ---------------------------------------------------------------

  # Read only when a probe it decides was traced: the declared-absent
  # dependencies' tarballs are parsed for their modules.
  defp declared(ctx, report) do
    if Enum.any?(all_events(report), &Probes.declared_relevant?/1),
      do: Declared.index(ctx),
      else: ctx.declared
  end

  defp all_events(report),
    do:
      Stream.concat(report.events, Stream.flat_map(report.children, fn {_app, c} -> c.events end))

  defp facts(project_dir, package, report, native, opts) do
    ctx = Context.build(project_dir, package, report, native, opts)
    scope = MapSet.new(Context.closure_of(ctx, ctx.package))
    gate = ForeignPriv.gate(ctx, scope, opts)

    ctx = %{
      ctx
      | foreign_priv: gate,
        declared: declared(ctx, report),
        differential: differential?(opts)
    }

    side = side_mode(opts, ctx, scope, native)

    {decided, guarded_tags, judged} =
      decide_all(
        report,
        ctx,
        scope,
        target_mode(opts, ctx, scope, native),
        side,
        Keyword.get(opts, :reviewed_host_reads)
      )

    decided = tool_events(decided, ctx.package)

    host_native = host_native?(opts)
    # A probe's text names its window (`keep/3`); the portal's reason cause
    # leaves the owner out (`Compatibility.Portability.unowned/1`).
    unjudged = for {_owner, {:unjudged, why}} <- decided, do: why
    decided = for {owner, decision} <- decided, in_scope?(owner, scope), do: {owner, decision}

    libs =
      mapped_libs(
        report,
        ctx,
        scope,
        Keyword.get_lazy(opts, :nif_waiver, &MappedLibs.waived?/0),
        host_native
      )

    decided = decided ++ libs.decided
    elixir = elixir_of(report)

    config =
      ConfigReads.judge(
        decided,
        elixir,
        report.config_env,
        ConfigReads.trees(ctx),
        ctx.nested,
        ConfigReads.app_defaults(ctx)
      )

    version =
      ElixirVersion.judge(
        decided,
        elixir,
        ElixirVersion.reviewed_apps(elem(ctx.hex, 1), ctx.trees)
      )

    decided =
      (decided ++ config.refusals ++ version.refusals)
      |> own_priv_reads(ctx)
      |> own_tree_copies(ctx)

    {decided, settled} = ForeignPriv.settle(decided, ctx)

    package_r2 = package_build_root(ctx)

    # A firmware target's or host-native verdict refuses on any refusal of
    # the closure (`target_verdict_of/1`): no taint is waived there.
    waivers = if target(opts), do: %{}, else: Guarded.waivers(ctx, report, guarded_tags)
    {decided, waived} = waived_inputs(decided, waivers)

    {decided, deps} =
      dep_results(ctx, report, decided, libs, {target(opts) != nil, side != nil}, waivers)

    {package_rebar, package_inputs} = rebar(ctx, report, ctx.package)
    rebar_inputs = Enum.uniq(package_inputs ++ Enum.flat_map(deps, &elem(&1, 1).inputs))
    endian = endian_of(report)
    os_type = os_type_of(report)
    system_info = system_info_of(report)

    input_opts =
      [system_info: system_info] ++ Keyword.take(opts, [:roots, :target, :probe_inputs])

    {native_output, native_causes} =
      if target(opts), do: native_output(ctx, scope), else: {nil, nil}

    %{
      ctx: ctx,
      scope: scope,
      report: report,
      decided: decided,
      config: config,
      inputs:
        CompileInputs.build(decided, config.inputs ++ rebar_inputs, endian, os_type, input_opts),
      defined_modules: DefinedModules.of(ctx, report.ending),
      fallback_inputs:
        waived &&
          CompileInputs.build(
            decided ++ waived,
            config.inputs ++ rebar_inputs,
            endian,
            os_type,
            input_opts
          ),
      trace_problems:
        trace_problems(report, ctx) ++
          built_problems(ctx, report, opts, settled.exclude) ++
          unjudged ++
          libs.problems ++
          config.problems ++
          version.problems ++
          endian_problems(decided, endian) ++
          os_type_problems(decided, os_type) ++ system_info_problems(decided, system_info),
      libs: libs,
      plugins: plugin_record(ctx, scope),
      package_window: window_problem(report, ctx.package),
      guarded: waivers,
      package_r2: package_r2,
      package_rebar: package_rebar,
      deps: deps,
      manager_mismatch: manager_mismatch(ctx, scope, Keyword.get(opts, :declassified, %{})),
      tree_refusal: tree_refusal(ctx, scope),
      native_output: native_output,
      native_causes: native_causes,
      host_native: host_native,
      unreviewed_downloader: unreviewed_downloader(ctx, scope, opts),
      clean_flags: [
        rule2: makefile_rule2?(opts),
        side: native_side?(opts),
        window_paths: judged.window_paths?
      ],
      reviewed_native: %{
        table: Keyword.get(opts, :reviewed_native),
        project_modules: project_modules(report),
        first_window: first_window(report),
        tampers: tamper_times(report, ctx)
      },
      reviewed_reads: judged.reviewed,
      relocate: Relocate.enabled(opts),
      slots: Relocate.slots(ctx, opts),
      foreign: %{
        stat: ForeignPriv.stat(opts, gate),
        gate: gate,
        flag: Keyword.get(opts, :foreign_priv) == true,
        entries: settled.entries,
        exclude: settled.exclude
      }
    }
  end

  # A firmware target's trace sets the native build tool apart and `make` is untraced, so
  # nothing it wrote may reach the package's beams: every natively built closure dependency's
  # tree must still be its verified tarball's, and every package beam must compile from its
  # source dir. The refusal names every dependency whose tree differs (`native_causes/2`).
  defp native_output(ctx, scope) do
    native =
      scope |> Enum.filter(&(Context.dep?(ctx, &1) and ctx.deps[&1].native?)) |> Enum.sort()

    case Enum.reject(native, &tree_clean?(ctx, &1)) do
      [] -> {foreign_beam(ctx), nil}
      [app | _] = dirty -> {native_tree_reason(app), native_causes(ctx, dirty)}
    end
  end

  @doc false
  # The refusal `native_output/2` writes for `app`'s source tree, which
  # `NccWorker.FirmwareJudge.causes/2` checks a verdict's reason against.
  @spec native_tree_reason(String.t()) :: String.t()
  def native_tree_reason(app),
    do: "natively built dependency's source tree is not its verified tarball's: #{app}"

  # The releases whose trees refused, when the trees alone refused: each a locked Hex release
  # of a dependency and no foreign beam in the package's ebin. nil otherwise.
  defp native_causes(%Context{hex: {_home, releases}} = ctx, dirty) when is_map(releases) do
    own? = ctx.package in dirty

    causes =
      for app <- dirty do
        case Map.get(releases, app) do
          %{version: version} when is_binary(version) -> %{app: app, version: version}
          _ -> nil
        end
      end

    if not own? and Enum.all?(causes, &is_map/1) and foreign_beam(ctx) == nil, do: causes
  end

  defp native_causes(_ctx, _dirty), do: nil

  defp foreign_beam(ctx) do
    with ebin when is_binary(ebin) <- Context.ebin(ctx, ctx.package),
         dest when is_binary(dest) <- Context.dest(ctx, ctx.package) do
      ebin
      |> Path.join("*.beam")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.find_value(&foreign_beam(&1, dest))
    else
      _ -> "no build of the package to check its beams' sources"
    end
  end

  defp foreign_beam(beam, dest) do
    unless compiled_in?(beam, dest),
      do: "beam not compiled from the package's own sources: #{Path.basename(beam)}"
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp compiled_in?(beam, dest) do
    with {:ok, {_module, [compile_info: info]}} <-
           :beam_lib.chunks(String.to_charlist(beam), [:compile_info]),
         source when is_list(source) <- Keyword.get(info, :source),
         real when is_binary(real) <- Context.realpath(List.to_string(source)) do
      Context.under?(real, dest) and File.regular?(real)
    else
      _ -> false
    end
  end

  # A closure dependency whose tree was not its verified tarball's before the compile refuses,
  # the first by app name.
  defp tree_refusal(ctx, scope) do
    ctx.trees
    |> Enum.sort()
    |> Enum.find_value(fn
      {app, {:differs, detail}} ->
        if MapSet.member?(scope, app), do: Reasons.tree_differs() <> "#{app} (#{detail})"

      _ ->
        nil
    end)
  end

  # A dependency rule 2 took off the native list must have been built by exactly the manager
  # its verified tarball gives. Another, or none recorded, refuses: its Makefile may have run.
  defp manager_mismatch(ctx, scope, declassified) do
    declassified
    |> Enum.sort()
    |> Enum.find_value(fn {app, computed} ->
      traced = Context.manager(ctx, app)

      if MapSet.member?(scope, app) and traced != computed,
        do:
          Reasons.manager_mismatch() <>
            "#{app} (trace #{traced || "none"}, tarball #{computed})"
    end)
  end

  # A child VM runs on the same machine, so disagreeing or missing start-line values mean the
  # trace cannot say what a byte-order read returned.
  defp endian_of(%Report{start: start, children: children}) do
    values = [start | Enum.map(children || %{}, fn {_app, child} -> child.start end)]

    case values |> Enum.map(&endian_value/1) |> Enum.uniq() do
      [endian] when endian in ["little", "big"] -> endian
      _ -> nil
    end
  end

  defp endian_value(%{"endian" => endian}), do: endian
  defp endian_value(_start), do: nil

  # An unvalued byte-order read is could-not-judge: as `config_unrecorded` it would be a miss
  # for every client.
  defp endian_problems(decided, endian) do
    read? = Enum.any?(decided, &match?({_owner, {:observe, "endian_reads", _}}, &1))
    if read? and endian == nil, do: ["byte order read but not recorded by the tracer"], else: []
  end

  defp os_type_of(%Report{start: start, children: children}) do
    values = [start | Enum.map(children || %{}, fn {_app, child} -> child.start end)]

    case values |> Enum.map(&os_type_value/1) |> Enum.uniq() do
      [[family, name] = os_type] ->
        if family in Compatibility.CompileInputs.os_families() and
             Compatibility.CompileInputs.os_name?(name),
           do: os_type,
           else: nil

      _ ->
        nil
    end
  end

  defp os_type_value(%{"os_type" => os_type}), do: os_type
  defp os_type_value(_start), do: nil

  defp system_info_of(%Report{start: start, children: children}) do
    starts = [start | Enum.map(children || %{}, fn {_app, child} -> child.start end)]

    Map.new(@selection_keys, fn key ->
      case starts |> Enum.map(&start_value(&1, key)) |> Enum.uniq() do
        [value] when is_binary(value) -> {key, value}
        _ -> {key, nil}
      end
    end)
  end

  defp start_value(%{} = start, key), do: start[key]
  defp start_value(_start, _key), do: nil

  # An unvalued selection read is could-not-judge, as for the byte order.
  defp system_info_problems(decided, system_info) do
    for {_owner, {:observe, "native_build", %{"selection" => key}}} <- decided,
        not Compatibility.CompileInputs.system_info_value?(system_info[key]),
        uniq: true,
        do: "system_info #{key} read but not recorded by the tracer"
  end

  defp os_type_problems(decided, os_type) do
    read? = Enum.any?(decided, &match?({_owner, {:observe, "os_type_reads", _}}, &1))
    if read? and os_type == nil, do: ["OS type read but not recorded by the tracer"], else: []
  end

  # A child VM has none of the Mix VM's compiler returns or module loads, so no patch-invariant
  # version mark there.
  defp child_ctx(ctx), do: %{ctx | erlang_compiled: %{}, forms_kept: false}

  defp elixir_of(%Report{start: %{"elixir" => elixir}}) when is_binary(elixir), do: elixir
  defp elixir_of(_report), do: nil

  # Child VM clocks do not align with the Mix VM's windows, so a child's events belong to its
  # app. Each VM's events are decided with its own ensure_loaded probes: pids and times mean
  # nothing in another VM.
  defp decide_all(report, ctx, scope, target_mode, side, table) do
    main = for event <- report.events, do: {Context.owner(ctx, event), event}

    children =
      for {app, child} <- Enum.sort(report.children),
          Context.dep?(ctx, app),
          do: {"child:" <> app, for(event <- child.events, do: {app, event})}

    vms = [{"main", main} | children]
    owned = Enum.flat_map(vms, &elem(&1, 1))
    slices = Events.mix_exs_slices(ctx, Enum.reject(owned, &match?({:quiet, _}, &1)))
    reviewed = reviewed_apps(ctx, report, table, tamper_times(report, ctx))

    decided =
      for {vm_name, vm} <- vms,
          vm_ctx = %{ctx | ensured: Probes.ensured(vm)},
          vm_ctx = if(vm_name == "main", do: vm_ctx, else: child_ctx(vm_ctx)),
          {owner, event} <- vm,
          decision =
            event
            |> Events.decide(vm_ctx, owner, slices)
            |> reviewed_host_read(event, owner, vm_name, {reviewed, ctx})
            |> in_vm(vm_name)
            |> targeted(event, vm_name, target_mode)
            |> probe_refusal(target_mode)
            |> sided(event, owner, vm_name, side),
          kept = keep(owner, decision, scope),
          kept != nil,
          do: {kept, guarded_site(kept, event, vm_ctx)}

    # Each refusal with its reviewed guarded site, if any, and each recorded probe by the
    # refusal it replaces: a waiver may cover it, and a waived one needs no input.
    tags =
      for {{owner, decision}, site} <- decided,
          reason = tag_reason(decision),
          reason != nil,
          do: {owner, reason, site}

    dropped =
      for {owner, event} <- main,
          ReviewedHostReads.reviewed?(owner, event, reviewed, ctx),
          uniq: true,
          do: owner

    # A Mix state read in the package's own window counts for `native_clean`, whoever's frame
    # made it.
    window_paths? =
      Enum.any?(main, fn {_owner, event} ->
        event["channel"] == "mix_state" and Context.window_of(ctx, event["ts"]) == ctx.package
      end)

    {Enum.map(decided, &elem(&1, 0)), tags,
     %{reviewed: Enum.sort(dropped), window_paths?: window_paths?}}
  end

  # The times at which package code in the Mix VM (not our wrapper) could change what a
  # reviewed release runs; `nil` is a time unknown. A reviewed release's code is what ran
  # only when none came before its window closed (`tampered?/3`). The conditions:
  #
  #   1. a write to Mix's state: its project cache (where Mix finds a project module
  #      before it compiles a mix.exs), its table, or a read of the table's id;
  #   2. a module with a second version (the end line's `reloaded`: defined again, a
  #      nested compile, a load, or another package's compile of the same name), at the
  #      second version's time; `reloaded_over` or no list counts for the whole trace;
  #   3. a `Module.create/3` of a module another closure app's build holds, or of a
  #      `*.MixProject` or `*.Mixfile`;
  #   4. a package load that is not a `code:load_abs` of a closure app's ebin;
  #   5. a `Mix.ProjectStack.prepend_after_compiler/2` call;
  #   6. code the package left to run later (`deferred`: a timer, a handler, a replaced
  #      process state);
  #   7. a write to the compiler options, Mix's own included, that installs a hook
  #      (`compiler_option` with `hook`: a global tracer, which Mix merges into every
  #      later compile, or a fun in the parser options);
  #   8. a window open or close that saw a compiler hook in force, a package process
  #      alive or telemetry handlers attached, or said neither (`Report`), at that time;
  #   9. for the whole trace (`nil`): code loaded under a module the Elixir install or
  #      OTP ships (`foreign_loads`), or Mix's state table at the end not the one the
  #      tracer saw at the start (`mix_state_table`), or either fact missing.
  #
  # A nested compile or a package load alone is not a condition: it can change a reviewed
  # read only through a module it gives a second version. Counted alone, postgrex's own
  # `Module.create/3` would refuse oban in every Postgres closure.
  defp tamper_times(report, ctx) do
    times =
      for event <- report.events,
          Context.owner(ctx, event) != :wrapper,
          tamper?(event, ctx),
          do: if(is_integer(event["ts"]), do: event["ts"])

    hooks =
      for %{} = line <- report.compiler_options || [],
          line["hook"] != false,
          do: if(is_integer(line["ts"]), do: line["ts"])

    facts = Enum.flat_map(report.windows, &window_tampers/1)
    defined = reloaded_times(report) ++ early_times(report) ++ duplicate_times(ctx)
    all = times ++ hooks ++ facts ++ defined
    if trace_kept?(report), do: all, else: [nil | all]
  end

  # Elixir 1.19+ loads a compiled module only on demand, so code loaded before its app's window
  # opened can stay the code that runs. `:unknown` counts for the whole trace.
  defp early_times(%Report{built: built}) when is_map(built),
    do: Enum.flat_map(built, fn {_app, entry} -> built_early(entry) end)

  defp early_times(_report), do: []

  defp built_early(%{early: list}) when is_list(list), do: Enum.map(list, &first_time/1)
  defp built_early(%{early: _unknown}), do: [nil]
  defp built_early(_entry), do: []

  defp first_time(%{"first" => first}) when is_integer(first), do: first
  defp first_time(_entry), do: nil

  # The same module name in two closure apps' builds: which one runs depends
  # on the code path. For the whole trace.
  defp duplicate_times(ctx) do
    names =
      for app <- Map.keys(ctx.deps),
          ebin = Context.ebin(ctx, app),
          is_binary(ebin),
          beam <- Path.wildcard(Path.join(ebin, "*.beam")),
          do: Path.basename(beam)

    if length(names) == length(Enum.uniq(names)), do: [], else: [nil]
  end

  defp reloaded_times(%Report{ending: %{"reloaded" => list, "reloaded_over" => false}})
       when is_list(list) do
    for entry <- list, do: if(is_map(entry) and is_integer(entry["second"]), do: entry["second"])
  end

  defp reloaded_times(_report), do: [nil]

  defp window_tampers(window) do
    facts = Map.get(window, :facts) || %{}

    for {side, ts} <- [open: window[:open], close: window[:close]],
        not clean_facts?(Map.get(facts, side)),
        do: if(is_integer(ts), do: ts)
  end

  defp clean_facts?(%{"compiler_hooks" => false, "package_processes" => 0, "handlers" => 0}),
    do: true

  defp clean_facts?(_facts), do: false

  defp tamper?(%{"channel" => "deferred"}, _ctx), do: true
  defp tamper?(%{"channel" => "mix_state", "arg" => %{"fun" => "write"}}, _ctx), do: true

  defp tamper?(%{"channel" => "nested_compile", "mfa" => mfa} = event, ctx) do
    case mfa do
      "Mix.ProjectStack.prepend_after_compiler/2" -> true
      "Module.create/3" -> reserved_module?(get_in(event, ["arg", "module"]), event, ctx)
      _ -> false
    end
  end

  defp tamper?(%{"channel" => "module_compile", "arg" => %{"load" => true} = arg} = event, ctx),
    do: not closure_ebin_load?(event["mfa"], arg["file"], ctx)

  defp tamper?(_event, _ctx), do: false

  # A module name a `Module.create/3` may not take without changing what Mix
  # compiles: a mix.exs project module, or a module of another closure app's
  # build. A name that is not a string counts.
  defp reserved_module?(module, event, ctx) when is_binary(module) do
    String.ends_with?(module, [".MixProject", ".Mixfile"]) or
      case Map.get(ctx.modules, module) do
        nil -> false
        app -> app != Context.owner(ctx, event)
      end
  end

  defp reserved_module?(_module, _event, _ctx), do: true

  # A `code:load_abs/1,2` of a beam in a closure app's own ebin (an absolute
  # path whose dir is that ebin); any other load is from elsewhere.
  defp closure_ebin_load?("code:load_abs/" <> _, file, ctx) when is_binary(file) do
    Path.type(file) == :absolute and
      Enum.any?(Map.keys(ctx.deps), fn app ->
        ebin = Context.ebin(ctx, app)
        is_binary(ebin) and Context.realpath(Path.dirname(file)) == ebin
      end)
  end

  defp closure_ebin_load?(_mfa, _file, _ctx), do: false

  defp trace_kept?(%Report{ending: %{"foreign_loads" => [], "mix_state_table" => "same"}}),
    do: true

  defp trace_kept?(_report), do: false

  # Whether any time in `times` (`tamper_times/2`) is at or before the close
  # of `app`'s window, or unknown; true when `app` has no closed window.
  defp tampered?(times, %Context{windows: windows}, app) do
    case Enum.find(windows, &(&1.app == app and is_integer(Map.get(&1, :close)))) do
      %{close: close} -> Enum.any?(times, &(not is_integer(&1) or &1 <= close))
      nil -> true
    end
  end

  # A reviewed release's own host reads in its own Mix VM window are dropped before any rule
  # sees them (`ReviewedHostReads`). An unjudged event stays unjudged.
  defp reviewed_host_read({:unjudged, _} = decision, _event, _owner, _vm, _reviewed),
    do: decision

  defp reviewed_host_read(decision, event, owner, "main", {reviewed, ctx}) do
    if ReviewedHostReads.reviewed?(owner, event, reviewed, ctx), do: :ignore, else: decision
  end

  defp reviewed_host_read(decision, _event, _owner, _vm, _reviewed), do: decision

  # A dependency-scoped review applies only in a dependent's build, to a natively built
  # dependency whose tree is its tarball's before and after the compile.
  defp reviewed_apps(%Context{hex: {_home, releases}} = ctx, report, table, tampers) do
    ReviewedHostReads.reviewed_apps(
      releases,
      ctx.trees,
      [
        package: ctx.package,
        native_trees: ctx.native_trees,
        clean_tree: &clean_tree(ctx, &1),
        native?: &(Context.dep?(ctx, &1) and ctx.deps[&1].native?),
        project_modules: project_modules(report),
        first_window: first_window(report),
        window_of: &Context.window_of(ctx, &1),
        tampered?: &tampered?(tampers, ctx, &1)
      ] ++ if(table, do: [table: table], else: [])
    )
  end

  # The tracer's load history of the mix.exs project modules (its end
  # line's `project_modules`), `%{module => versions | :overflow}`; nil when
  # the line has none or the tracer cut the list.
  defp project_modules(%Report{
         ending: %{"project_modules" => list, "project_modules_over" => false}
       })
       when is_list(list) do
    for %{"module" => module} = entry <- list, is_binary(module), into: %{} do
      case entry do
        %{"versions" => versions} when is_list(versions) -> {module, versions}
        _ -> {module, :overflow}
      end
    end
  end

  defp project_modules(_report), do: nil

  defp first_window(%Report{windows: [_ | _] = windows}) do
    case windows |> Enum.map(& &1[:open]) |> Enum.filter(&is_integer/1) do
      [] -> nil
      opens -> Enum.min(opens)
    end
  end

  defp first_window(_report), do: nil

  defp tag_reason({:refuse, reason}), do: reason
  defp tag_reason({:observe, "probe_inputs", %{"refusal" => reason}}), do: reason
  defp tag_reason(_decision), do: nil

  defp guarded_site({owner, {:refuse, _reason}}, event, ctx) when is_binary(owner),
    do: Guarded.site(event, ctx, owner)

  defp guarded_site({owner, {:observe, "probe_inputs", _item}}, event, ctx)
       when is_binary(owner),
       do: Guarded.site(event, ctx, owner)

  defp guarded_site(_kept, _event, _ctx), do: nil

  # A probe input in a dependency's window whose refusal a guarded waiver covers is no input:
  # the waiver's proof build decides it. Also returns those dropped, for a refused proof to
  # fall back to.
  defp waived_inputs(decided, waivers) when map_size(waivers) == 0, do: {decided, nil}

  defp waived_inputs(decided, waivers) do
    {kept, dropped} =
      Enum.split_with(decided, fn
        {owner, {:observe, "probe_inputs", %{"refusal" => reason}}} ->
          not (Map.has_key?(waivers, owner) and MapSet.member?(waivers[owner].reasons, reason))

        _ ->
          true
      end)

    covered =
      MapSet.new(dropped, fn {owner, {:observe, _, %{"refusal" => reason}}} -> {owner, reason} end)

    every =
      Enum.all?(waivers, fn {owner, %{reasons: reasons}} ->
        Enum.all?(reasons, &MapSet.member?(covered, {owner, &1}))
      end)

    {kept, if(every, do: dropped)}
  end

  # A probe answered "absent" is an input only where a client checks it against the user's
  # project: a host-native trace refuses it, and a firmware target keeps it only with
  # `probe_inputs:` (`mix firmware` compiles on the host; a device misses every one).
  defp probe_refusal({:observe, "probe_inputs", _item} = decision, %{probe_inputs: true}),
    do: decision

  defp probe_refusal({:observe, "probe_inputs", %{"refusal" => refusal}}, mode)
       when mode != nil and is_binary(refusal),
       do: {:refuse, refusal}

  defp probe_refusal(decision, _mode), do: decision

  # Timestamps compare only within one VM, so env reads and writes and native beam reads keep
  # their VM.
  defp in_vm({:observe, kind, item}, vm)
       when kind in ["env_reads", "env_writes", "native_beam_reads"],
       do: {:observe, kind, Map.put(item, "vm", vm)}

  defp in_vm(decision, _vm), do: decision

  # --- a firmware target's inputs ---------------------------------------------

  # Reviewed native build tools: their host reads decide only what they write to `priv`, which
  # the target's system and toolchain match covers. Each needs its modules named by its own
  # `.app` and no other.
  @native_tools ["elixir_make"]

  # A host-native build also sets the downloaders apart: what they read and fetch is covered by
  # the build's triple, NIF version and `Compatibility.NifOrigin` check. Only releases
  # `ReviewedDownloaders` pins by outer checksum count, and a closure locking any other release
  # of one is refused. A package fun a tool runs stays the package's.
  @host_native_tools ["rustler_precompiled", "cc_precompiler"]

  # `use RustlerPrecompiled` calls `__using__/2` from the package's module body; any other call
  # into the tool stays a `native_closure` refusal.
  @host_native_entries MapSet.new([
                         "RustlerPrecompiled.MACRO-__using__/2",
                         "RustlerPrecompiled.__using__/2"
                       ])

  # The tool's quote expands `use Rustler` whenever Rustler is loaded. Rustler's `__using__/2`
  # is a `bind_quoted` quote that reads and runs nothing; the force-build path's calls keep
  # their refusal. `tool_events/2` allows one expansion per tool macro before it, in the same
  # process and the package's window.
  @tool_macro "RustlerPrecompiled.MACRO-__using__/2"
  @host_native_expansions MapSet.new(["Rustler.MACRO-__using__/2"])
  @expanded_tools ["rustler"]

  # The tool unpacks its download through OTP's ram_file driver port, which runs no program and
  # reads nothing of the host. Only that port, right under the tool's unpack, in the package's
  # window. A cached archive is unpacked via `raw_file_io_inflate`, which no tool frame owns,
  # so it stays refused. elixir_make always unpacks in memory.
  @reviewed_unpacks [
    {"Elixir.RustlerPrecompiled", "download_or_reuse_nif_file", 2},
    {"Elixir.ElixirMake.Artefact", "verify_and_decompress", 4}
  ]
  @ram_file_port ~s({spawn,"ram_file_drv"})

  # What a host-native tool's frame may read and stay set apart. The OS type is no input: on
  # glibc Linux, the only host-native triples, it only tells unix from win32 and darwin, which
  # the exact `system_architecture` compare decides. Darwin must not inherit that: there
  # `system_architecture` carries the kernel version. Any other OS read or program from its
  # frame refuses, since it would pick a NIF the triple does not cover.
  @host_tool_reads ~w(system_architecture nif_version otp_release version wordsize os_type)

  @tool_never_writes ["env_write", "config_write"]

  # A host-native tool's env read is a `compile_inputs` item unless its release's review lists
  # the variable as a source (cache dir, proxy, CA file, IP family): those choose only where
  # the checksum-pinned archive comes from.

  @doc "The native build tools whose activity a firmware target's trace sets apart."
  @spec native_tools() :: [String.t()]
  def native_tools, do: @native_tools

  @doc "The native build tools a host-native build's trace also sets apart."
  @spec host_native_tools() :: [String.t()]
  def host_native_tools, do: @host_native_tools

  defp target(opts), do: Keyword.get(opts, :target)

  # Only in target mode: a host-native build is a target build for the
  # host's own triple.
  defp host_native?(opts), do: target(opts) != nil and Keyword.get(opts, :host_native) == true

  # elixir_make, and in a host-native build only the downloaders `ReviewedDownloaders` pins.
  defp tools(opts, ctx),
    do:
      if(host_native?(opts),
        do: Enum.filter(@native_tools ++ @host_native_tools, &downloader_review(ctx, opts, &1)),
        else: @native_tools
      )

  # The review of the closure's locked release of a downloader app, or nil.
  defp downloader_review(%Context{hex: {_home, releases}}, opts, app) when is_map(releases),
    do: ReviewedDownloaders.release(app, Map.get(releases, app), opts[:reviewed_downloaders])

  defp downloader_review(_ctx, _opts, _app), do: nil

  # Host-native only: the first closure downloader whose locked release no review pins, or nil.
  defp unreviewed_downloader(ctx, scope, opts) do
    if host_native?(opts) do
      ReviewedDownloaders.apps()
      |> Enum.filter(&MapSet.member?(scope, &1))
      |> Enum.find(&(downloader_review(ctx, opts, &1) == nil))
      |> then(&(&1 && "#{&1} #{locked_version(ctx, &1)}"))
    end
  end

  defp locked_version(%Context{hex: {_home, releases}}, app) when is_map(releases),
    do: get_in(releases, [app, :version]) || "unknown"

  defp locked_version(_ctx, _app), do: "unknown"

  # --- a natively built dependency's native side ------------------------------

  # Under `native_side: true` on the toolchain judge, these tools' own activity in a
  # dependency's window is set apart: it decides only the native files, which no dependent may
  # read. A call into the dependency, or a read of its `priv` or non-beam build files, still
  # refuses. A dependency's own precompiler is its own code, not set apart.
  @side_tools ["elixir_make", "cc_precompiler"]

  # Trusted by the Hex package the lock resolved, never by app name alone (`hex: :other` can
  # name any package), and only in versions whose sources were reviewed. A pre-release matches
  # no range.
  @side_tool_versions %{
    "elixir_make" => ">= 0.7.8 and <= 0.10.1",
    "cc_precompiler" => ">= 0.1.10 and <= 0.1.11"
  }

  defp native_side?(opts), do: target(opts) == nil and Keyword.get(opts, :native_side) == true

  defp on_off(true), do: "on"
  defp on_off(false), do: "off"

  # nil unless `native_side: true` on the toolchain judge. Nothing is set apart unless every
  # tool in the closure is traced (so a dependency's own call into one is its own event) and is
  # a reviewed release.
  defp side_mode(opts, ctx, scope, native) do
    if native_side?(opts) do
      tools =
        if reviewed_tools?(ctx, scope),
          do: tool_modules(ctx, scope, native, @side_tools),
          else: MapSet.new()

      %{tool_modules: tools, package: ctx.package}
    end
  end

  defp reviewed_tools?(%Context{hex: {_home, releases}}, scope) when is_map(releases),
    do:
      Enum.all?(@side_tools, fn tool ->
        not MapSet.member?(scope, tool) or reviewed_release?(tool, Map.get(releases, tool))
      end)

  defp reviewed_tools?(_ctx, _scope), do: false

  defp reviewed_release?(tool, %{name: tool, version: version}) when is_binary(version) do
    case Version.parse(version) do
      {:ok, parsed} ->
        Version.match?(parsed, Map.fetch!(@side_tool_versions, tool), allow_pre: false)

      :error ->
        false
    end
  end

  defp reviewed_release?(_tool, _release), do: false

  # Only a dependency's window, never the package's: the package's native files are what it
  # would publish.
  defp sided(decision, _event, _owner, _vm, nil), do: decision
  defp sided({:unjudged, _} = decision, _event, _owner, _vm, _side), do: decision
  defp sided(:ignore, _event, _owner, _vm, _side), do: :ignore

  defp sided(decision, event, owner, vm, %{tool_modules: tools, package: package}) do
    if is_binary(owner) and owner != package and tool_event?(event, tools) and
         not package_fun_frame?(event),
       do: side_decision(decision, event, vm),
       else: decision
  end

  # As in a firmware target's trace: an integrity call keeps its refusal and an env or app-env
  # write from the tool's frame refuses; anything else is `native_build`.
  defp side_decision(decision, event, vm) do
    cond do
      event["channel"] == "integrity" -> decision
      event["channel"] in @tool_never_writes -> tool_write_refusal(event)
      true -> native_build(event, vm)
    end
  end

  defp tool_write_refusal(event),
    do: {:refuse, "compile-time write from the native build tool's frame: #{event["mfa"]}"}

  # A tool is set apart only when the tracer put call patterns on its modules: then every
  # package call into it is its own event, which refuses.
  defp target_mode(opts, ctx, scope, native) do
    if target(opts) do
      tools = tool_modules(ctx, scope, native, tools(opts, ctx))
      host_native = host_native?(opts)
      entries = if host_native, do: @host_native_entries, else: MapSet.new()

      # Every reviewed downloader, so its ram_file port and env reads follow its review.
      host_apps = if host_native, do: tools(opts, ctx), else: []

      host_tools =
        if host_native and MapSet.size(tools) > 0,
          do: traced_tool_modules(ctx, scope, host_apps),
          else: MapSet.new()

      expanded =
        if MapSet.size(host_tools) > 0,
          do: traced_tool_modules(ctx, scope, @expanded_tools),
          else: MapSet.new()

      %{
        tool_modules: tools,
        entries: entries,
        host_tools: host_tools,
        env_sources: env_sources(ctx, scope, opts, host_apps, host_tools),
        expanded: expanded,
        host_native: host_native,
        # A firmware target with recorded inputs keeps probes answered "absent" as inputs.
        probe_inputs: Keyword.get(opts, :probe_inputs) == true and not host_native
      }
    end
  end

  # Each set-apart downloader module's source variables, from its release's
  # review: `%{module => MapSet}`.
  defp env_sources(ctx, scope, opts, apps, host_tools) do
    for app <- apps,
        MapSet.member?(scope, app),
        review = downloader_review(ctx, opts, app),
        module <- Context.app_modules(ctx, app),
        MapSet.member?(host_tools, module),
        into: %{},
        do: {module, MapSet.new(review.env_sources)}
  end

  defp tool_modules(ctx, scope, native, tools) do
    if Enum.any?(tools, &(MapSet.member?(scope, &1) and &1 not in native)),
      do: MapSet.new(),
      else: traced_tool_modules(ctx, scope, tools)
  end

  defp traced_tool_modules(ctx, scope, tool_apps) do
    listed =
      for app <- scope,
          Context.dep?(ctx, app),
          into: %{},
          do: {app, Context.app_modules(ctx, app)}

    {tools, others} = Enum.split_with(listed, fn {app, _mods} -> app in tool_apps end)
    other = others |> Enum.map(&elem(&1, 1)) |> Enum.reduce(MapSet.new(), &MapSet.union/2)

    tools
    |> Enum.map(&elem(&1, 1))
    |> Enum.reduce(MapSet.new(), &MapSet.union/2)
    |> MapSet.difference(other)
  end

  # In target mode a native tool's own activity is `native_build` and a target read is a
  # `mix_target` input. A package fun the tool runs that tail-calls a wrapper leaves the tool's
  # frame first, so its integrity calls and env writes keep their refusal.
  defp targeted(decision, _event, _vm, nil), do: decision
  defp targeted({:unjudged, _} = decision, _event, _vm, _mode), do: decision
  defp targeted(:ignore, _event, _vm, _mode), do: :ignore

  defp targeted(decision, event, vm, %{tool_modules: tools} = mode) do
    if tool_event?(event, tools) and not package_fun_frame?(event),
      do: tool_decision(decision, event, vm, mode),
      else: package_decision(decision, event, vm, mode)
  end

  # `variant_suffix/2` tail-calls the package's variant funs, so a read a variant fun
  # tail-calls leaves this frame on top. That read picks the NIF, so it is the package's.
  @package_fun_frames [{"Elixir.RustlerPrecompiled", "variant_suffix", 2}]

  defp package_fun_frame?(%{"user" => %{"module" => module, "function" => fun}})
       when is_binary(module) and is_binary(fun),
       do: Enum.any?(@package_fun_frames, &package_fun_frame?(&1, module, fun))

  defp package_fun_frame?(_event), do: false

  defp package_fun_frame?({module, name, arity}, module, fun),
    do: fun == name or String.starts_with?(fun, "-#{name}/#{arity}-")

  defp package_fun_frame?(_frame, _module, _fun), do: false

  defp package_decision(decision, event, vm, mode) do
    cond do
      target_read?(event) and match?({:refuse, _}, decision) ->
        {:observe, "target_reads", %{"mfa" => event["mfa"], "ts" => event["ts"], "vm" => vm}}

      own_priv?(decision) ->
        {:refuse, elem(decision, 2)["refusal"]}

      tool_entry?(event, mode) ->
        event |> native_build(vm) |> entry_pid(event)

      tool_expansion?(event, mode) ->
        held("tool_expansions", event, vm, decision)

      true ->
        decision
    end
  end

  # An event `tool_events/2` settles once every event is decided, with the
  # decision it keeps when it is not let through.
  defp held(kind, event, vm, decision),
    do:
      {:observe, kind,
       %{
         "mfa" => event["mfa"],
         "module" => user_module(event),
         "ts" => event["ts"],
         "vm" => vm,
         "pid" => event["pid"],
         "decision" => decision
       }}

  # The tool macro's process, which `tool_events/2` pairs Rustler's
  # expansion with and then drops.
  defp entry_pid({:observe, kind, item}, %{"mfa" => @tool_macro, "pid" => pid})
       when is_binary(pid),
       do: {:observe, kind, Map.put(item, "pid", pid)}

  defp entry_pid(decision, _event), do: decision

  # A firmware target's trace has no second build (`PrivRepro`), so own priv writes and the
  # probes above them refuse there, and the foreign priv gate stays closed.
  defp own_priv?({:observe, kind, %{"refusal" => refusal}})
       when kind in ["priv_writes", "priv_probes", "foreign_priv"] and is_binary(refusal),
       do: true

  defp own_priv?(_decision), do: false

  defp tool_decision(decision, event, vm, mode) do
    cond do
      event["channel"] == "integrity" ->
        decision

      event["channel"] in @tool_never_writes ->
        tool_write_refusal(event)

      host_tool?(event, mode) and reviewed_unpack?(event) ->
        held("tool_unpacks", event, vm, decision)

      kept?(event, mode) ->
        decision

      true ->
        event |> native_build(vm) |> selection_read(event, mode)
    end
  end

  # In a host-native build, a tool's read of a `system_info` selection key is marked with it.
  defp selection_read({:observe, "native_build", item}, event, %{host_native: true}) do
    case event do
      %{"mfa" => "erlang:system_info/1", "arg" => %{"key" => key}} when key in @selection_keys ->
        {:observe, "native_build", Map.put(item, "selection", key)}

      _ ->
        {:observe, "native_build", item}
    end
  end

  defp selection_read(decision, _event, _mode), do: decision

  # A native tool's own event that keeps the decision it had instead of being
  # set apart: a host-native tool's read of the env that overrides its
  # triple, an unreviewed host read, and in a host-native build a config read.
  defp kept?(event, mode),
    do:
      (host_tool?(event, mode) and tool_env_input?(event, mode)) or
        unreviewed_host_read?(event, mode) or tool_config_read?(event, mode)

  # A request's URL (never its headers) stays on the item, for the build's `selection_urls`.
  defp native_build(event, vm) do
    item = %{
      "mfa" => event["mfa"],
      "module" => user_module(event),
      "ts" => event["ts"],
      "vm" => vm
    }

    case event do
      %{"channel" => "network", "arg" => %{"url" => url, "url_stripped" => true}}
      when is_binary(url) ->
        {:observe, "native_build", Map.merge(item, %{"url" => url, "url_stripped" => true})}

      %{"channel" => "network", "arg" => %{"url" => url}} when is_binary(url) ->
        {:observe, "native_build", Map.put(item, "url", url)}

      _ ->
        {:observe, "native_build", item}
    end
  end

  # The tool's own code (its frame is the topmost one that is not the
  # toolchain's), or Mix's task runner calling into it with no package frame
  # on the stack (Mix running its compiler). A call the package's own code
  # makes into it has the package's frame on top and is not the tool's.
  defp tool_event?(event, tools) do
    case user_module(event) do
      nil -> MapSet.member?(tools, mfa_module(event["mfa"]) || "") and run_by_mix?(event)
      module -> MapSet.member?(tools, module)
    end
  end

  defp run_by_mix?(%{"caller" => %{"module" => "Elixir.Mix.Task", "function" => fun}})
       when is_binary(fun),
       do: String.starts_with?(fun, "-run_task/")

  defp run_by_mix?(_event), do: false

  # A host-native package's own call into a reviewed tool's entry point
  # (`@host_native_entries`), when the tool's modules are set apart.
  defp tool_entry?(%{"channel" => "native_closure", "mfa" => mfa}, %{entries: entries} = mode)
       when is_binary(mfa),
       do: MapSet.member?(entries, mfa) and MapSet.member?(mode.tool_modules, mfa_module(mfa))

  defp tool_entry?(_event, _mode), do: false

  # The expander calling Rustler's macro with no package frame on the stack expands a quote the
  # tool returned; a call from package code, or into any other Rustler function, is not one.
  # Only a module rustler's own `.app` lists.
  defp tool_expansion?(
         %{
           "channel" => "native_closure",
           "mfa" => mfa,
           "extent" => "dispatcher",
           "user" => nil,
           "caller_kind" => "toolchain",
           "caller" => %{"module" => "elixir_dispatch", "function" => "expand_macro_fun"},
           "pid" => pid
         },
         %{expanded: expanded}
       )
       when is_binary(mfa) and is_binary(pid),
       do:
         MapSet.member?(@host_native_expansions, mfa) and
           MapSet.member?(expanded, mfa_module(mfa))

  defp tool_expansion?(_event, _mode), do: false

  # Package window only, where the tool picks and unpacks the served NIF: a Rustler expansion
  # needs an unused tool macro before it in the same VM and process, the ram_file port nothing
  # more. Either is then `native_build`; elsewhere each keeps its decision. Events are in trace
  # order.
  defp tool_events(decided, package) do
    {decided, _open} =
      Enum.map_reduce(decided, %{}, fn
        {owner, {:observe, "native_build", %{"mfa" => @tool_macro, "pid" => pid} = item}}, open ->
          key = {owner, item["vm"], pid}

          {{owner, {:observe, "native_build", Map.delete(item, "pid")}},
           Map.update(open, key, 1, &(&1 + 1))}

        {owner, {:observe, "tool_expansions", item}}, open ->
          key = {owner, item["vm"], item["pid"]}

          case {owner == package, Map.get(open, key, 0)} do
            {true, n} when n > 0 -> {{owner, tool_build(item)}, Map.put(open, key, n - 1)}
            _ -> {{owner, item["decision"]}, open}
          end

        {owner, {:observe, "tool_unpacks", item}}, open ->
          {{owner, if(owner == package, do: tool_build(item), else: item["decision"])}, open}

        entry, open ->
          {entry, open}
      end)

    decided
  end

  defp tool_build(item), do: {:observe, "native_build", Map.drop(item, ["pid", "decision"])}

  # In a host-native build this holds for elixir_make too: a priv library is served only when
  # the checksum file pins it, and an untraced `make` could pick the archive itself.
  defp unreviewed_host_read?(event, mode) do
    (host_tool?(event, mode) or Map.get(mode, :host_native) == true) and
      (event["channel"] == "programs" or
         (event["channel"] == "os_identity" and not reviewed_host_read?(event)))
  end

  # Host-native: a tool's own config read is a `compile_env` item, since a user whose config
  # forces a source build must never get the downloaded library. OTP's reads under the tool
  # (inets, ssl) stay set apart.
  defp tool_config_read?(%{"channel" => "config", "first_kind" => kind}, %{host_native: true}),
    do: kind != "toolchain"

  defp tool_config_read?(_event, _mode), do: false

  defp host_tool?(event, %{host_tools: host_tools}) do
    module = user_module(event) || mfa_module(event["mfa"])
    MapSet.member?(host_tools, module || "")
  end

  defp reviewed_unpack?(%{
         "channel" => "programs",
         "mfa" => "erlang:open_port/2",
         "arg" => %{"port" => @ram_file_port},
         "first_kind" => "toolchain",
         "first" => %{"module" => "ram_file", "function" => "ll_open", "arity" => 3},
         "user" => %{"module" => module, "function" => fun, "arity" => arity}
       }),
       do: {module, fun, arity} in @reviewed_unpacks

  defp reviewed_unpack?(_event), do: false

  # A host tool's env read stays an input unless its review lists the variable or OTP's
  # `filename:basedir/2,3` makes it; a whole-env read stays `env_all`.
  defp tool_env_input?(%{"channel" => "env"} = event, mode) do
    module = user_module(event) || mfa_module(event["mfa"])
    sources = Map.get(Map.get(mode, :env_sources, %{}), module, MapSet.new())

    case event do
      %{"arg" => %{"name" => name}} when is_binary(name) ->
        not (MapSet.member?(sources, name) or basedir_read?(event))

      _ ->
        true
    end
  end

  defp tool_env_input?(_event, _mode), do: false

  # Downloaders resolve their cache dir with `filename:basedir(:user_cache, ...)`, which reads
  # `HOME`, `XDG_CACHE_HOME` or `LOCALAPPDATA`/`APPDATA`. Those choose only where the pinned
  # archive is cached; as inputs, every client with another `HOME` would miss. The tool's own
  # read of the same variable stays an input.
  @basedir_readers [
    {"filename", "getenv", 2},
    {"filename", "basedir_join_home", 1},
    {"filename", "basedir_windows_appdata", 0}
  ]

  defp basedir_read?(%{
         "first_kind" => "toolchain",
         "first" => %{"module" => module, "function" => fun, "arity" => arity}
       }),
       do: {module, fun, arity} in @basedir_readers

  defp basedir_read?(_event), do: false

  defp reviewed_host_read?(%{"mfa" => "os:type/0"}), do: true

  defp reviewed_host_read?(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => key}}),
    do: key in @host_tool_reads

  defp reviewed_host_read?(_event), do: false

  defp user_module(%{"user" => %{"module" => module}}) when is_binary(module), do: module
  defp user_module(_event), do: nil

  defp target_read?(%{"channel" => "mix_state", "arg" => %{"fun" => "target"}}), do: true
  defp target_read?(_event), do: false

  # The module of a tracer `mfa` string as an atom's text: `"os:getenv/1"`
  # is `"os"`, `"Mix.Tasks.Compile.ElixirMake.run/1"` is
  # `"Elixir.Mix.Tasks.Compile.ElixirMake"`.
  @doc false
  @spec mfa_module(term()) :: String.t() | nil
  def mfa_module(mfa) when is_binary(mfa) do
    case String.split(mfa, "/", parts: 2) do
      [call, _arity] -> call_module(String.split(call, ":", parts: 2))
      _ -> nil
    end
  end

  def mfa_module(_mfa), do: nil

  defp call_module([module, _fun]), do: module

  defp call_module([call]) do
    case call |> String.split(".") |> Enum.drop(-1) do
      [] -> nil
      parts -> "Elixir." <> Enum.join(parts, ".")
    end
  end

  # Unjudged events and integrity refusals (a tampered trace) count wherever they fell. A
  # probe's text names its window (an app, or `outside`), so the firmware judge and the
  # withhold snippets tell a dependency's probe from the package's.
  defp keep(owner, {:unjudged, why}, _scope), do: {:any, {:unjudged, owned_problem(owner, why)}}

  defp keep(owner, {:refuse, @integrity <> _} = decision, scope),
    do: if(in_scope?(owner, scope), do: {owner, decision}, else: {:outside, decision})

  defp keep(:quiet, _decision, _scope), do: nil
  defp keep(_owner, :ignore, _scope), do: nil
  defp keep(owner, decision, _scope), do: {owner, decision}

  defp in_scope?(:outside, _scope), do: true
  defp in_scope?(owner, scope), do: MapSet.member?(scope, owner)

  # Mix compiles one dependency at a time, so a library first seen at a window's close belongs
  # to that window's app, and one first seen at the end counts against everything. Allowed: the
  # OTP root, the Elixir install and a native closure dependency's own dirs (never the
  # package's).
  defp mapped_libs(report, ctx, scope, waiver, host_native) do
    own = if host_native, do: own_priv_dirs(ctx), else: []
    allowed? = &lib_allowed?(ctx, scope, own, &1)
    snapshots = main_snapshots(report)

    needed =
      if host_native,
        do: needed_libs(report.start, own),
        else: fn _prev, _snap -> MapSet.new() end

    children =
      for {app, child} <- Enum.sort(report.children), Context.dep?(ctx, app) do
        {app, MappedLibs.check(child.start, child_snapshots(child), allowed?)}
      end

    main = main_libs(report.start, snapshots, allowed?, needed)
    results = Enum.filter(main ++ children, &in_scope?(elem(&1, 0), scope))
    by_owner = Enum.group_by(results, &elem(&1, 0), &elem(&1, 1))
    acc = %{decided: [], problems: [], native: [], waived: false, by_owner: by_owner}

    Enum.reduce(results, acc, fn
      {owner, {:refuse, reason}}, acc ->
        %{acc | decided: acc.decided ++ [{owner, {:refuse, reason}}]}

      {_owner, {:ok, libs}}, acc ->
        %{acc | native: Enum.uniq(acc.native ++ libs)}

      {_owner, :unavailable}, acc when waiver ->
        %{acc | waived: true}

      {_owner, :unavailable}, acc ->
        %{acc | problems: Enum.uniq(acc.problems ++ ["native library check unavailable"])}
    end)
  end

  defp child_snapshots(%{libs: [_ | _] = libs}), do: libs
  defp child_snapshots(%{compiles: [_ | _]}), do: []
  defp child_snapshots(child), do: [child.start]

  defp main_snapshots(report) do
    closes =
      report.windows
      |> Enum.filter(&is_integer(&1.close))
      |> Enum.sort_by(& &1.close)
      |> Enum.map(&{&1.app, Map.get(&1, :libs)})

    closes ++ [{:outside, report.ending}]
  end

  defp main_libs(start, snapshots, allowed?, needed) do
    {_last, results} =
      Enum.reduce(snapshots, {start, []}, fn {owner, snap}, {prev, acc} ->
        here = needed.(prev, snap)
        check = MappedLibs.check(prev, [snap], &(allowed?.(&1) or MapSet.member?(here, &1)))
        {snap, [{owner, check} | acc]}
      end)

    Enum.reverse(results)
  end

  # Host-native Mix VM only: loading the package's own priv library maps the libraries its
  # `DT_NEEDED` names (glibc's `libdl.so.2` and `libpthread.so.0` on glibc 2.34+). Such a
  # library is allowed only when it first shows in the same snapshot as an own priv library
  # that names its soname, directly or transitively, and lives in the VM's C library dir. A
  # client resolves the same sonames (`elf.needs`). The allowance holds for that snapshot only.
  defp needed_libs(start, own) do
    dirs =
      case MappedLibs.libs(start) do
        {:ok, before} -> libc_dirs(before)
        :error -> MapSet.new()
      end

    fn prev, snap ->
      with {:ok, before} <- MappedLibs.libs(prev),
           {:ok, libs} <- MappedLibs.libs(snap) do
        needed_by_own(Enum.uniq(libs) -- before, own, dirs)
      else
        :error -> MapSet.new()
      end
    end
  end

  defp libc_dirs(libs) do
    for path <- libs,
        real = Context.realpath(path),
        is_binary(real),
        Regex.match?(~r/^libc(\.so(\.\d+)*|-\d+\.\d+\.so)$/, Path.basename(real)),
        into: MapSet.new(),
        do: Path.dirname(real)
  end

  defp needed_by_own(added, own, dirs) do
    {roots, rest} = Enum.split_with(added, &own_lib?(&1, own))

    candidates =
      for path <- rest,
          real = Context.realpath(path),
          is_binary(real) and MapSet.member?(dirs, Path.dirname(real)),
          {:ok, %{type: :dyn} = info} <- [Elf.read_file(real)],
          do: {info.soname || Path.basename(real), path, info.needed}

    roots |> Enum.flat_map(&elf_needed/1) |> take_needed(candidates, MapSet.new())
  end

  defp own_lib?(path, own) do
    real = Context.realpath(path)
    is_binary(real) and Enum.any?(own, &Context.under?(real, &1))
  end

  defp elf_needed(path) do
    case Elf.read_file(Context.realpath(path) || path) do
      {:ok, %{needed: needed}} -> needed
      _ -> []
    end
  end

  # Each soname takes every candidate it names, whose own `DT_NEEDED` then
  # joins the list; a candidate is taken once.
  defp take_needed([], _candidates, acc), do: acc

  defp take_needed([soname | rest], candidates, acc) do
    {hits, others} = Enum.split_with(candidates, &(elem(&1, 0) == soname))
    acc = Enum.reduce(hits, acc, &MapSet.put(&2, elem(&1, 1)))
    take_needed(rest ++ Enum.flat_map(hits, &elem(&1, 2)), others, acc)
  end

  defp lib_allowed?(ctx, scope, own, path) do
    real = Context.realpath(path) || path
    under? = &(is_binary(&1) and String.starts_with?(real, &1 <> "/"))

    dirs =
      [ctx.otp_root, ctx.elixir_root] ++
        for app <- scope,
            app != ctx.package,
            Context.dep?(ctx, app),
            ctx.deps[app].native?,
            do: [ctx.deps[app].build, ctx.deps[app].dest]

    dirs |> List.flatten() |> Enum.any?(under?) or own_published?(own, real, under?)
  end

  # Only while the mapped file is still there: one removed or replaced since (`(deleted)`) is
  # not a file the build publishes.
  # sobelow_skip ["Traversal.FileModule"]
  defp own_published?(own, real, under?),
    do: Enum.any?(own, under?) and File.regular?(real)

  # A host-native build publishes the package's priv libraries, and rustler's `@on_load` maps
  # them during the compile. Nothing else of the package's may be mapped.
  defp own_priv_dirs(ctx) do
    if Context.dep?(ctx, ctx.package) do
      dep = ctx.deps[ctx.package]

      for dir <- [dep.build, dep.dest],
          is_binary(dir),
          priv = Path.join(dir, "priv"),
          path <- Enum.uniq([priv, Context.realpath(priv) || priv]),
          do: path
    else
      []
    end
  end

  # A report built some other way (tests) is held to the same checks; each passes only by an
  # explicit value.
  defp trace_problems(report, ctx) do
    ending = report.ending || %{}

    [
      {report.refused_start != nil, "tracer refused to start"},
      {report.start == nil, "no start line"},
      {report.closure == nil, "no closure line"},
      {report.ending == nil, "no end line"},
      {report.ending != nil and ending["status"] != "ok",
       "traced compile ended #{inspect(ending["status"])}"},
      {ending != %{} and not clean_end?(ending), "the end failed its checks"},
      {report.overflow != [], "trace overflowed"},
      {not match?(%{"unjudged" => 0}, report.stats), "stats missing or unjudged events"},
      {report.closure != nil and not Context.dep?(ctx, ctx.package),
       "package not in the traced closure"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
    |> Kernel.++(report.problems)
  end

  # R3: the ebin and priv digests the tracer took at each window close must match the build dir
  # now, or the files judged are not the ones the trace saw compiled. Fails closed: a missing
  # digest, build dir or time budget is never a match.
  defp built_problems(ctx, report, opts, exclude) do
    if Keyword.get(opts, :built_check, true) do
      clock = Keyword.get(opts, :built_clock, fn -> System.monotonic_time(:millisecond) end)
      deadline = clock.() + Keyword.get(opts, :built_budget_ms, @built_budget_ms)

      ctx
      |> Context.closure_of(ctx.package)
      |> Enum.map(
        &built_mismatch(ctx, report, &1, deadline - clock.(), excluded(ctx, &1, exclude))
      )
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&("built outside the trace: " <> &1))
    else
      []
    end
  end

  # Kino's digest leaves out exactly the dirs that settled in another window; matching the
  # window-close digest shows nothing else changed.
  defp excluded(%Context{foreign_priv: %{target: app}}, app, exclude), do: exclude
  defp excluded(_ctx, _app, _exclude), do: []

  defp built_mismatch(_ctx, _report, app, left_ms, _exclude) when left_ms <= 0,
    do: "#{app} (no time left)"

  defp built_mismatch(ctx, report, app, left_ms, exclude) do
    recorded = Map.get(report.built || %{}, app)

    case {recorded, Map.get(ctx.deps, app)} do
      {%{digest: want}, %{build: dir}} when is_binary(want) and is_binary(dir) ->
        compare_built(app, want, digest_now(dir, left_ms, exclude))

      {%{error: why}, _dep} when is_binary(why) ->
        "#{app} (digest failed at window close: #{why})"

      {%{digest: want}, _dep} when is_binary(want) ->
        "#{app} (no build dir)"

      _ ->
        "#{app} (no digest recorded)"
    end
  end

  defp compare_built(_app, want, {:ok, want, _files}), do: nil
  defp compare_built(app, _want, {:ok, _other, _files}), do: app

  defp compare_built(app, _want, {:error, why}),
    do: "#{app} (digest failed now: #{inspect(why, limit: 5, printable_limit: 200)})"

  defp digest_now(dir, left_ms, exclude \\ []) do
    opts = %{timeout_ms: min(left_ms, @digest_timeout_ms)}
    opts = if exclude == [], do: opts, else: Map.put(opts, :exclude, exclude)

    case :ncc_tracer_digest.dir(dir, opts) do
      {:ok, digest, files} when is_binary(digest) -> {:ok, digest, files}
      {:error, why} -> {:error, why}
      other -> {:error, {:unexpected, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp clean_end?(ending) do
    ending["overflow"] == false and
      Enum.all?(~w(depth_ok final_sentinel integrity_ok delivered), &(ending[&1] == true))
  end

  defp window_problem(report, app) do
    case Enum.filter(report.windows, &match?(%{app: ^app}, &1)) do
      [window] -> window_checks(report, window)
      [] -> "no window for #{inspect(app)}"
      _ -> "#{app}'s window is broken (more than one)"
    end
  end

  defp window_checks(report, %{app: app, open: open, close: close} = window) do
    cond do
      not (is_integer(open) and is_integer(close)) ->
        "#{app}'s window is broken"

      not intact?(window) ->
        "#{app}'s window is broken"

      not Enum.any?(report.sentinels, &sentinel_in?(&1, app, open, close)) ->
        "sentinel missing in #{app}'s window"

      true ->
        nil
    end
  end

  defp intact?(window) do
    Map.get(window, :depth_ok) == true and Map.get(window, :integrity_ok) == true and
      Map.get(window, :delivered) == true
  end

  defp sentinel_in?(%{app: app, ts: ts} = sentinel, app, open, close) when is_integer(ts),
    do: ts >= open and ts <= close and Map.get(sentinel, :integrity_ok) == true

  defp sentinel_in?(_sentinel, _app, _open, _close), do: false

  # R2: `nil` (clean), `{:observe, list}`, `{:refuse, reason}` or
  # `{:error, why}`.
  defp build_root(ctx, app) do
    case Context.ebin(ctx, app) do
      nil ->
        {:error, "no ebin for #{inspect(app)}"}

      ebin ->
        ebin
        |> BuildRoot.check(Context.roots(ctx), &Context.closure_file?(ctx, &1), r2_opts(ctx))
        |> r2()
    end
  end

  # R2 for the package's own beams only: closure dependencies are not published by this build.
  defp package_build_root(ctx) do
    case Context.ebin(ctx, ctx.package) do
      nil ->
        {:error, "R2: no ebin for #{inspect(ctx.package)}"}

      ebin ->
        ebin
        |> BuildRoot.program_source_paths(
          Context.roots(ctx),
          &Context.closure_file?(ctx, &1),
          r2_opts(ctx)
        )
        |> r2()
    end
  end

  # A template root only `__mix_recompile__?/0` holds is an observation
  # (`BuildRoot`, "build_root_recompile_dir").
  defp r2_opts(ctx), do: [closure_dir?: &Context.closure_dir?(ctx, &1)]

  defp r2(:ok), do: nil
  defp r2({:observe, list}) when is_list(list), do: {:observe, list}
  defp r2({:refuse, reason}) when is_binary(reason), do: {:refuse, reason}
  defp r2({:error, why}), do: {:error, "R2: #{why}"}
  defp r2(other), do: {:error, "R2: unexpected #{inspect(other, limit: 5)}"}

  # The rebar3 rules, with the compile inputs they record (`platform_define`
  # items, `Rebar`): `{nil, []}` for a Mix-built app, else the result,
  # `{:refuse, reason}`, `{:error, why}` (coverage, taint for a dependency),
  # `{:unjudged, why}` (could not be judged), `{:gap, module}` or `:ok`.
  defp rebar(ctx, report, app) do
    if Context.manager(ctx, app) == "rebar3", do: rebar3(ctx, report, app), else: {nil, []}
  end

  defp rebar3(ctx, report, app) do
    case Context.dest(ctx, app) do
      nil -> {{:unjudged, "rebar3 source dir missing"}, []}
      dest -> rebar3(static_rebar(ctx, report, app, dest), ctx, report, app)
    end
  end

  defp rebar3({:refuse, _} = refusal, _ctx, _report, _app), do: {refusal, []}
  defp rebar3({:unjudged, _} = unjudged, _ctx, _report, _app), do: {unjudged, []}
  defp rebar3(:ok, ctx, report, app), do: rebar3({:inputs, []}, ctx, report, app)

  defp rebar3({:inputs, items}, ctx, report, app),
    do: {Rebar.coverage(Context.ebin(ctx, app), Map.get(report.children, app)), items}

  # The tarball's rebar.config with its rebar3 parents' overrides, then the mix.rebar.config
  # rebar3 read. A script on disk counts as one in the tarball.
  defp static_rebar(ctx, report, app, dest) do
    parents = Context.rebar3_parents(ctx, app)

    with {:ok, own} <- Rebar.tarball_sources(Context.tarball(ctx, app)),
         {:ok, inherited} <- parent_sources(ctx, parents) do
      own = %{own | script?: own.script? or disk_script?(dest)}

      own = Map.put(own, :reviewed, reviewed_hooks(ctx, report, app))

      own =
        Map.put(
          own,
          :reviewed_scripts,
          Rebar.allowed_app_src_scripts(Context.tarball(ctx, app), Map.get(ctx.trees, app))
        )

      mix_config = mix_rebar_config(ctx, app)

      own
      |> Rebar.check_sources(inherited, mix_config)
      |> installed_plugins(ctx, dest, Rebar.named_plugins(own, mix_config), mix_config)
    end
  end

  # Every plugin rebar3 installed for the app, and every one it names, must be a reviewed
  # release, under `_build` and the app's rebar3 `base_dir`. An unjudgeable base dir is
  # could-not-judge.
  defp installed_plugins(result, ctx, dest, named, mix_config)
       when result == :ok or elem(result, 0) == :inputs do
    with {:ok, bases} <- Rebar.base_dirs(mix_config, ctx.rebar_base),
         :ok <-
           RebarPlugins.check(
             dest,
             ctx.rebar_cache,
             named,
             RebarPlugins.pins(),
             ctx.moved_deps,
             bases
           ) do
      result
    end
  end

  defp installed_plugins(result, _ctx, _dest, _named, _mix_config), do: result

  # The compile's `REBAR_BASE_DIR`, the last value `env` gives it, else this
  # VM's, which the compile inherits (as `rebar_cache/1` reads its names).
  defp rebar_base(env) do
    case env |> Enum.reverse() |> List.keyfind("REBAR_BASE_DIR", 0) do
      {_name, value} -> value
      nil -> System.get_env("REBAR_BASE_DIR")
    end
  end

  # rebar3's `global_cache_dir`: `REBAR_CACHE_DIR`, else `$HOME/.cache/rebar3`, each the last
  # value `env` gives, else this VM's (the compile inherits it). A name `env` unsets is unset.
  @doc false
  @spec rebar_cache([{String.t(), String.t() | nil}]) :: String.t() | nil
  def rebar_cache(env) do
    get = fn name ->
      case env |> Enum.reverse() |> List.keyfind(name, 0) do
        {^name, value} -> value
        nil -> System.get_env(name)
      end
    end

    case {get.("REBAR_CACHE_DIR"), get.("HOME")} do
      {dir, _home} when is_binary(dir) and dir != "" -> dir
      {_dir, home} when is_binary(home) and home != "" -> Path.join([home, ".cache", "rebar3"])
      _ -> nil
    end
  end

  # The reviewed compile hooks `app` may run (`Rebar.allowed_hooks/3`):
  # none when the compile wrote the hook's variable anywhere it was traced,
  # as rebar3 inherits the Mix VM's environment.
  defp reviewed_hooks(ctx, report, app) do
    case Map.get(Rebar.reviewed_hooks(), app) do
      {_file, var} ->
        if env_written?(report, var),
          do: [],
          else: Rebar.allowed_hooks(app, Context.tarball(ctx, app), ctx.hook_scripts[app])

      nil ->
        []
    end
  end

  defp env_written?(report, var) do
    events = report.events ++ Enum.flat_map(report.children, fn {_app, c} -> c.events end)

    # A write whose name the trace did not record as a string counts.
    Enum.any?(events, fn
      %{"channel" => "env_write", "arg" => %{"name" => name}} when is_binary(name) -> name == var
      %{"channel" => "env_write"} -> true
      _ -> false
    end)
  end

  # A scripted parent's overrides are what its script evaluated to: Mix
  # wrote them into the parent's own mix.rebar.config (`Rebar`).
  defp parent_sources(ctx, parents) do
    Enum.reduce_while(parents, {:ok, []}, fn parent, {:ok, acc} ->
      case Rebar.tarball_sources(Context.tarball(ctx, parent)) do
        {:ok, %{script?: true} = sources} ->
          {:cont, {:ok, acc ++ [Map.put(sources, :mix_config, mix_rebar_config(ctx, parent))]}}

        {:ok, sources} ->
          {:cont, {:ok, acc ++ [sources]}}

        {:unjudged, why} ->
          {:halt, {:unjudged, "rebar3 parent #{parent}: #{why}"}}
      end
    end)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp disk_script?(dest), do: File.exists?(Path.join(dest, "rebar.config.script"))

  # The config Mix wrote for rebar3 (`REBAR_CONFIG`), next to the ebin.
  defp mix_rebar_config(ctx, app) do
    case Context.ebin(ctx, app) do
      nil -> {:unjudged, "rebar3 build dir missing"}
      ebin -> Path.join(Path.dirname(ebin), "mix.rebar.config")
    end
  end

  # Dependencies in compile order with their R3 result. A dependency's own beam reads settle
  # before its R3 result, since a refused one taints it.
  defp dep_results(ctx, report, decided, libs, {target?, side?}, waivers) do
    scope = Context.closure_of(ctx, ctx.package)

    order =
      for %{"app" => app} <- closure_deps(report), app != ctx.package, app in scope, do: app

    sided = if side?, do: side_built(decided, ctx.package), else: MapSet.new()

    decided =
      cond do
        target? -> Enum.map(decided, &native_file_read/1)
        side? -> Enum.map(decided, &side_file_read(&1, sided))
        true -> decided
      end

    {decided, results} =
      Enum.reduce(order, {decided, %{}}, fn app, {decided, results} ->
        decided = beam_reads(decided, ctx, report, {results, libs}, &(&1 == app))
        result = dep_result(ctx, report, decided, app, {libs, sided, Map.get(waivers, app)})
        {decided, Map.put(results, app, result)}
      end)

    decided =
      decided
      |> own_beam_reads(ctx, target?)
      |> beam_reads(ctx, report, {results, libs}, &(&1 not in order))

    {decided, Enum.map(order, &{&1, results[&1]})}
  end

  # Firmware target: the package reading a beam its own compile wrote reads only output the
  # target publishes as is. Only beams: other ebin files are the untraced native build's.
  defp own_beam_reads(decided, _ctx, false), do: decided

  defp own_beam_reads(decided, ctx, true) do
    Enum.map(decided, fn
      {owner, {:observe, "native_beam_reads", %{"app" => app, "vm" => "main"} = item}} = entry
      when owner == ctx.package and app == ctx.package ->
        if beam_path?(item), do: {owner, {:observe, "own_beam_reads", item}}, else: entry

      entry ->
        entry
    end)
  end

  # Firmware target: `make` is untraced, so a non-beam file in a native dependency's ebin may
  # come from unrecorded inputs; reading one refuses in any window.
  defp native_file_read({owner, {:observe, "native_beam_reads", item}} = entry) do
    if beam_path?(item), do: entry, else: {owner, {:refuse, item["refusal"]}}
  end

  defp native_file_read(entry), do: entry

  defp beam_path?(%{"arg" => %{"path" => path}}) when is_binary(path),
    do: Path.extname(path) == ".beam"

  defp beam_path?(_item), do: false

  # A read in a natively built dependency's `ebin` (Elixir 1.20's type checker) is allowed only
  # from the Mix VM after its window closed (the built check pins the beam) and when it is
  # clean (`clean_native?/3`). Judged per dependency, not per module: a host value can reach
  # later compiles untraced through a persistent term, ETS or a process.
  defp beam_reads(decided, ctx, report, {results, libs}, owner?) do
    calls = for {owner, {:observe, "native_calls", _}} <- decided, into: MapSet.new(), do: owner
    known = %{results: results, libs: libs, calls: calls}

    {decided, _memo} =
      Enum.map_reduce(decided, %{}, fn
        {owner, {:observe, "native_beam_reads", item}} = entry, memo ->
          if owner?.(owner) do
            {allowed?, memo} = beam_read(item, ctx, report, known, memo)
            {if(allowed?, do: entry, else: {owner, {:refuse, item["refusal"]}}), memo}
          else
            {entry, memo}
          end

        entry, memo ->
          {entry, memo}
      end)

    decided
  end

  defp beam_read(%{"app" => app} = item, ctx, report, known, memo) do
    cond do
      app == ctx.package or not is_binary(item["refusal"]) ->
        {false, memo}

      not Map.has_key?(known.results, app) ->
        {false, memo}

      item["vm"] != "main" or not after_window?(report, app, item["ts"]) ->
        {false, memo}

      Map.has_key?(memo, app) ->
        {memo[app], memo}

      true ->
        clean = clean_native?(ctx, app, known)
        {clean, Map.put(memo, app, clean)}
    end
  end

  defp beam_read(_item, _ctx, _report, _known, memo), do: {false, memo}

  defp after_window?(report, app, ts) when is_integer(ts) do
    Enum.any?(report.windows, fn
      %{app: ^app, close: close} when is_integer(close) -> ts > close
      _window -> false
    end)
  end

  defp after_window?(_report, _app, _ts), do: false

  # Beams equal to what Mix compiles on the user's side: clean by R3, built by Mix itself (no
  # untraced `make`), no native code ran in its window, and its tree still its verified
  # tarball's, since a native build may generate sources and these trees are not checked before
  # the compile.
  defp clean_native?(ctx, app, known) do
    result = known.results[app]

    result.taint == nil and not match?({:error, _}, result.r2) and
      not match?({:unjudged, _}, result.rebar) and
      Context.manager(ctx, app) in ["mix", "rebar3"] and
      (libs_clean?(known.libs, app) or result.side == true) and
      not MapSet.member?(known.calls, app) and
      tree_clean?(ctx, app)
  end

  # After the compile, against the verified tarball: nothing generated or changed. No tarball,
  # no source dir or no time left is not clean.
  defp tree_clean?(ctx, app), do: clean_tree(ctx, app) != nil

  defp clean_tree(%Context{project_dir: project, hex: {home, releases}} = ctx, app)
       when is_binary(project) do
    deps = Context.deps_path(ctx)

    with %{} = release <- Map.get(releases, app),
         true <- is_binary(deps) and Context.dest(ctx, app) == Path.join(deps, app),
         %{^app => {:ok, members}} <-
           Trees.snapshot(project, %{app => release}, home, [], deps_path: deps) do
      members
    else
      _ -> nil
    end
  end

  defp clean_tree(_ctx, _app), do: nil

  # A dependency's own compile reading its own source `priv` through Mix's link reads the
  # tarball's bytes when its tree is still exactly its verified tarball's after the compile and
  # the tarball holds the file; otherwise it refuses in that window, before its R3 result. Not
  # in a window the native build tool ran in: an untraced `make` could rewrite and restore the
  # file around the read.
  defp own_priv_reads(decided, ctx) do
    built =
      for {owner, {:observe, "native_build", _item}} <- decided, into: MapSet.new(), do: owner

    {decided, _memo} =
      Enum.map_reduce(decided, %{}, fn
        {owner, {:observe, "own_priv_reads", item}} = entry, memo ->
          {members, memo} = clean_members(ctx, item["app"], memo)

          allowed? =
            owner == item["app"] and not MapSet.member?(built, owner) and is_map(members) and
              is_binary(item["source"]) and Map.has_key?(members, item["source"])

          {if(allowed?, do: entry, else: {owner, {:refuse, own_priv_refusal(item)}}), memo}

        entry, memo ->
          {entry, memo}
      end)

    decided
  end

  defp clean_members(ctx, app, memo) do
    case memo do
      %{^app => members} ->
        {members, memo}

      _ ->
        members = if Context.dep?(ctx, app), do: clean_tree(ctx, app)
        {members, Map.put(memo, app, members)}
    end
  end

  defp own_priv_refusal(%{"refusal" => refusal}) when is_binary(refusal), do: refusal
  defp own_priv_refusal(item), do: "compile-time host read: #{item["mfa"]}"

  # A dependency's Mix alias copying a file of its own tree onto another (phoenix's
  # `copy_core_components/1`) changed no byte when the verified tarball holds both with the
  # same bytes and the tree is still the tarball's after the compile. The follow-up `File.cp/3`
  # mode write is allowed only onto such a copy's destination. Source and destination must be
  # two files (`one_name?/3`): a copy onto itself empties it. Anything else is a refused write
  # in that dependency's window.
  defp own_tree_copies(decided, ctx) do
    items = for {owner, {:observe, "own_tree_copies", item}} <- decided, do: {owner, item}

    trees =
      for app <- Enum.uniq(for({_owner, %{"app" => app}} <- items, do: app)),
          into: %{},
          do: {app, if(Context.dep?(ctx, app), do: clean_tree(ctx, app))}

    copied =
      for {owner, item} <- items,
          unchanged_copy?(owner, item, trees, ctx),
          into: MapSet.new(),
          do: {owner, item["path"]}

    Enum.map(decided, fn
      {owner, {:observe, "own_tree_copies", item}} = entry ->
        allowed? =
          if is_binary(item["source"]),
            do: unchanged_copy?(owner, item, trees, ctx),
            else: owner == item["app"] and MapSet.member?(copied, {owner, item["path"]})

        if allowed?, do: entry, else: {owner, {:refuse, copy_refusal(item)}}

      entry ->
        entry
    end)
  end

  defp unchanged_copy?(owner, %{"app" => app, "path" => path, "source" => source}, trees, ctx)
       when owner == app and is_binary(path) and is_binary(source) and path != source do
    case Map.get(trees, app) do
      %{^path => sha, ^source => sha} -> one_name?(ctx, app, path) and one_name?(ctx, app, source)
      _ -> false
    end
  end

  defp unchanged_copy?(_owner, _item, _trees, _ctx), do: false

  # A copy onto a hard link of its source empties it, and the byte-only tree check cannot see a
  # link made before the snapshot.
  # sobelow_skip ["Traversal.FileModule"]
  defp one_name?(ctx, app, rel) do
    match?(
      {:ok, %File.Stat{type: :regular, links: 1}},
      File.lstat(Path.join(Context.dest(ctx, app), rel))
    )
  end

  defp copy_refusal(%{"refusal" => refusal}) when is_binary(refusal), do: refusal
  defp copy_refusal(item), do: "compile-time write outside ebin: #{item["mfa"]}"

  defp libs_clean?(libs, app) do
    case Map.get(libs.by_owner, app, []) do
      [] -> false
      checks -> Enum.all?(checks, &(&1 == {:ok, []} or (&1 == :unavailable and libs.waived)))
    end
  end

  defp closure_deps(%Report{closure: %{"deps" => deps}}) when is_list(deps),
    do: Enum.filter(deps, &match?(%{"app" => app} when is_binary(app), &1))

  defp closure_deps(_report), do: []

  defp dep_result(ctx, report, decided, app, {libs, sided, waiver}) do
    r2 = build_root(ctx, app)
    {rebar, inputs} = rebar(ctx, report, app)
    side? = MapSet.member?(sided, app)

    taint =
      Enum.find_value(
        [
          fn -> window_problem(report, app) end,
          fn -> first_refusal(unwaived(decided, app, waiver), app) end,
          fn -> native_call(decided, app) end,
          fn -> holder_call(decided, app) end,
          fn -> refusal_of(r2) end,
          fn -> unless match?({:error, _}, r2), do: rebar_taint(rebar) end,
          fn -> if side?, do: side_problem(ctx, libs, app) end
        ],
        & &1.()
      )

    %{taint: taint, r2: r2, rebar: rebar, inputs: inputs, side: side?}
  end

  # --- a natively built dependency's native side, settled ---------------------

  # The closure dependencies (never the package) whose window ran the
  # reviewed native build tool under `native_side: true` (`sided/5`).
  defp side_built(decided, package) do
    for {owner, {:observe, "native_build", _item}} <- decided,
        is_binary(owner) and owner != package,
        into: MapSet.new(),
        do: owner
  end

  # A read of a file other than a beam in the ebin of a dependency whose
  # native build ran: one `make` may have written, from inputs nobody
  # records, as in a firmware target's trace (`native_file_read/1`).
  defp side_file_read({_owner, {:observe, "native_beam_reads", %{"app" => app}}} = entry, sided) do
    if MapSet.member?(sided, app), do: native_file_read(entry), else: entry
  end

  defp side_file_read(entry, _sided), do: entry

  # With `native_side: true` the tool's activity in this dependency's window was set apart
  # (`sided/5`), so its beams, which a dependent compiles against, must come from its own
  # sources alone. The first check that fails is its taint:
  #
  #   1. it is on the native list (its build dir unreadable to a dependent);
  #   2. Mix built it (the tool is a Mix compiler);
  #   3. no NIF of a closure dependency was mapped by its window's close (its module
  #      bodies ran no native code; an OTP library, such as the download's `crypto`, may
  #      be mapped);
  #   4. its source tree is exactly its verified tarball's after the compile
  #      (`tree_clean?/2`: no source the native build generated was compiled);
  #   5. every beam in its ebin was compiled from a file of that tree (`compiled_in?/2`:
  #      no module the native build put there);
  #   6. every checksum file elixir_make evaluates from it is a literal map
  #      (`Compatibility.NifOrigin.parse/1`: evaluating it runs nothing).
  defp side_problem(ctx, libs, app) do
    Enum.find_value(
      [
        fn -> unless native?(ctx, app), do: side_refusal("not on the native list") end,
        fn -> side_manager(Context.manager(ctx, app)) end,
        fn ->
          if lib = side_lib(ctx, libs, app), do: "compile-time native library load: " <> lib
        end,
        fn ->
          unless tree_clean?(ctx, app),
            do: side_refusal("source tree is not its verified tarball's")
        end,
        fn ->
          if beam = foreign_dep_beam(ctx, app),
            do: side_refusal("beam not compiled from its own sources: " <> beam)
        end,
        fn ->
          if file = evaluated_checksum(ctx, app),
            do: side_refusal("checksum file is not a literal map: " <> file)
        end,
        fn ->
          if file = beam_build_file(ctx, app),
            do: side_refusal("native build file compiles BEAM code: " <> file)
        end
      ],
      & &1.()
    )
  end

  defp side_manager("mix"), do: nil

  defp side_manager(manager),
    do: side_refusal("built by #{manager || "an unknown manager"}, not Mix")

  # A native build file naming `erlc`, `elixirc` or `.beam` may rewrite a Mix-compiled beam and
  # keep its compile info, which `compiled_in?/2` cannot detect. One too large or unreadable
  # counts. Writing `$(MIX_COMPILE_PATH)/../priv` is no mention.
  @beam_build_files ~r/\A(?:GNUmakefile|[Mm]akefile(?:\..+)?|CMakeLists\.txt|.+\.mk|.+\.cmake)\z/
  @beam_build_words ~r/\berlc\b|\belixirc\b|\.beam\b/i
  @beam_build_skip ~w(.git _build node_modules)
  @beam_build_max_depth 8
  @beam_build_max_entries 20_000
  @beam_build_max_bytes 4 * 1024 * 1024

  defp beam_build_file(ctx, app) do
    with dest when is_binary(dest) <- Context.dest(ctx, app),
         {:ok, files, _seen} <- build_files(dest, "", 0, {[], 0}) do
      files |> Enum.sort() |> Enum.find(&beam_build?(Path.join(dest, &1)))
    else
      nil -> "(no source dir)"
      :too_large -> "(source tree too large to scan)"
    end
  end

  # `:too_large` past the depth or entry bounds or for an unlistable dir. Links are not
  # followed.
  # sobelow_skip ["Traversal.FileModule"]
  defp build_files(_root, _rel, depth, _acc) when depth > @beam_build_max_depth, do: :too_large

  defp build_files(root, rel, depth, {found, seen}) do
    case File.ls(Path.join(root, rel)) do
      {:ok, names} when seen + length(names) <= @beam_build_max_entries ->
        names
        |> Enum.sort()
        |> Enum.reduce_while(
          {:ok, found, seen + length(names)},
          &build_step(root, rel, depth, &1, &2)
        )

      _too_large_or_unlistable ->
        :too_large
    end
  end

  defp build_step(root, rel, depth, name, {:ok, found, seen}) do
    case build_entry(root, Path.join(rel, name), name, depth, {found, seen}) do
      {:ok, _found, _seen} = acc -> {:cont, acc}
      :too_large -> {:halt, :too_large}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp build_entry(root, rel, name, depth, {found, seen}) do
    case File.lstat(Path.join(root, rel)) do
      {:ok, %File.Stat{type: :directory}} ->
        if name in @beam_build_skip,
          do: {:ok, found, seen},
          else: build_files(root, rel, depth + 1, {found, seen})

      {:ok, %File.Stat{type: :regular}} ->
        if Regex.match?(@beam_build_files, name),
          do: {:ok, [rel | found], seen},
          else: {:ok, found, seen}

      _other ->
        {:ok, found, seen}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp beam_build?(path) do
    with {:ok, %File.Stat{size: size}} when size <= @beam_build_max_bytes <- File.stat(path),
         {:ok, text} <- File.read(path) do
      BuildCache.match_or_error?(@beam_build_words, text)
    else
      _ -> true
    end
  end

  defp side_refusal(why), do: Reasons.native_side() <> why

  # A native list member's build dir is unreadable to every other compile, so `make` output
  # there cannot reach a dependent.
  defp native?(ctx, app), do: Context.dep?(ctx, app) and ctx.deps[app].native? == true

  # The first library mapped at the close of `app`'s window that lies under
  # a closure dependency's build or source dir (`MappedLibs` lets one
  # through there: a natively built dependency's own NIF).
  defp side_lib(ctx, libs, app) do
    dirs =
      for {_app, dep} <- ctx.deps,
          dir <- [dep.build, dep.dest],
          is_binary(dir),
          path <- Enum.uniq([dir, Context.realpath(dir) || dir]),
          do: path

    libs.by_owner
    |> Map.get(app, [])
    |> Enum.find_value(fn
      {:ok, added} -> Enum.find(added, &under_any?(Context.realpath(&1) || &1, dirs))
      _check -> nil
    end)
  end

  defp under_any?(path, dirs), do: Enum.any?(dirs, &String.starts_with?(path, &1 <> "/"))

  defp foreign_dep_beam(ctx, app) do
    with ebin when is_binary(ebin) <- Context.ebin(ctx, app),
         dest when is_binary(dest) <- Context.dest(ctx, app) do
      ebin
      |> Path.join("*.beam")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.find_value(&unless(compiled_in?(&1, dest), do: Path.basename(&1)))
    else
      _ -> "(no build dir)"
    end
  end

  # Checksum files `ElixirMake.Artefact` evaluates: the first that is not a literal map.
  # sobelow_skip ["Traversal.FileModule"]
  defp evaluated_checksum(ctx, app) do
    with dest when is_binary(dest) <- Context.dest(ctx, app),
         {:ok, names} <- File.ls(dest) do
      names
      |> Enum.filter(&NifOrigin.checksum_file?/1)
      |> Enum.sort()
      |> Enum.find(&(not literal_checksum?(Path.join(dest, &1))))
    else
      _ -> "(no source dir)"
    end
  end

  # With a dependency's native side set apart, its untraced `make` could put a module in the
  # package's ebin before the package compiled, so every package beam must compile from the
  # package's own sources.
  defp side_output(%{deps: deps, ctx: ctx}) do
    if Enum.any?(deps, fn {_app, result} -> Map.get(result, :side) == true end) do
      case foreign_beam(ctx) do
        "beam not compiled from the package's own sources: " <> _ = why -> side_refusal(why)
        nil -> nil
        _no_build -> side_refusal("no build of the package to check its beams' sources")
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp literal_checksum?(path) do
    case File.read(path) do
      {:ok, source} -> NifOrigin.parse(source) != :error
      {:error, _} -> false
    end
  end

  defp refusal_of({:refuse, reason}), do: reason
  defp refusal_of(_result), do: nil

  # A compile-time call into a natively built dependency taints this one: the callee's NIF
  # return is untraced, so a host value (CPU features, the target) can land in these beams.
  # Whether the callee is clean says nothing about what its NIF returns.
  defp native_call(decided, owner) do
    Enum.find_value(decided, fn
      {^owner, {:observe, "native_calls", %{"mfa" => mfa}}} ->
        "calls natively built dependency at compile time: " <> to_string(mfa)

      {^owner, {:observe, "native_calls", _item}} ->
        "calls natively built dependency at compile time"

      _ ->
        nil
    end)
  end

  # A call into a holder module taints the dependency: what it made of the path it was handed
  # is no literal the rewrite reaches.
  defp holder_call(decided, owner) do
    Enum.find_value(decided, fn
      {^owner, {:observe, "holder_calls", item}} ->
        "calls a build-path holder at compile time: " <> to_string(item["mfa"])

      _ ->
        nil
    end)
  end

  # For a dependency, a rebar3 coverage error is host taint (spec R3: its
  # rebar3 sentinel missing), unless R2 could not read its ebin, which makes
  # the whole verdict could-not-judge instead.
  defp rebar_taint({:refuse, reason}), do: reason
  defp rebar_taint({:error, why}), do: why
  defp rebar_taint(_result), do: nil

  # A dependency's refusals but those a guarded-module waiver covers
  # (`Guarded.waivers/3`).
  defp unwaived(decided, _app, nil), do: decided

  defp unwaived(decided, app, %{reasons: reasons}) do
    Enum.reject(decided, fn
      {^app, {:refuse, reason}} -> MapSet.member?(reasons, reason)
      _ -> false
    end)
  end

  defp first_refusal(decided, owner) do
    Enum.find_value(decided, fn
      {^owner, {:refuse, reason}} -> reason
      _ -> nil
    end)
  end

  # --- the verdict -------------------------------------------------------------

  defp verdict_of(facts) do
    problems = problems(facts)

    reason =
      Enum.find_value(
        [
          fn -> if facts.trace_problems != [], do: Reasons.could_not_judge() end,
          fn -> facts.manager_mismatch end,
          fn -> facts.tree_refusal end,
          fn -> first_refusal(facts.decided, :outside) end,
          fn -> plugin_refusal(facts) end,
          fn -> first_refusal(facts.decided, facts.ctx.package) end,
          fn -> if facts.package_window, do: Reasons.could_not_judge() end,
          fn -> package_r2(facts.package_r2) end,
          fn -> package_rebar(facts.package_rebar) end,
          fn -> closure(facts.deps) end,
          fn -> side_output(facts) end
        ],
        & &1.()
      )

    status = if reason, do: :skip, else: :pass

    verdict =
      %{
        status: status,
        reason: reason,
        observations: observations(facts, problems),
        compile_env: if(status == :pass, do: facts.config.items),
        compile_inputs: if(status == :pass, do: facts.inputs),
        defined_modules: if(status == :pass, do: facts.defined_modules),
        manager: Context.manager(facts.ctx, facts.ctx.package)
      }
      |> ForeignPriv.put_verdict(facts.foreign, status, facts.ctx.package)
      |> put_native_clean(native_clean(facts, status))

    if status == :pass,
      do:
        verdict
        |> PrivRepro.hold(own_priv(facts))
        |> Differential.hold(varied(facts))
        |> GuardedProof.hold(facts.guarded, guarded_context(facts)),
      else: Relocate.hold(verdict, facts, &verdict_of(relocation_facts(facts, &1)))
  end

  # Whether the trace shows no native step ran for the natively built package, so the static
  # rule may skip its native heuristics. Stat: `"n/a"` off the native list, `"yes"`, or `"no:
  # <first failed condition>"`.
  defp native_clean(%{ctx: ctx} = facts, status) do
    cond do
      not (Context.dep?(ctx, ctx.package) and ctx.deps[ctx.package].native?) ->
        {false, "n/a"}

      status != :pass ->
        {false, "no: not a pass"}

      why = reviewed_problem(ctx, facts.reviewed_native) ->
        {false, "no: " <> why}

      why = native_clean_problem(ctx, facts.decided, facts.libs.native, facts.clean_flags) ->
        {false, "no: " <> why}

      true ->
        {true, "yes"}
    end
  end

  # Only a release-pinned `ReviewedNative` release is cleared, with exactly its reviewed
  # closure and its own mix.exs module the one Mix compiled.
  defp reviewed_problem(%Context{package: package, hex: {_home, releases}} = ctx, reviewed) do
    case ReviewedNative.release(package, Map.get(releases || %{}, package), reviewed.table) do
      nil ->
        "not a reviewed release"

      release ->
        cond do
          Enum.sort(Context.closure_of(ctx, package) -- [package]) != Enum.sort(release.deps) ->
            "closure not as reviewed"

          not ReviewedHostReads.compiled_once?(:mix_exs, release, package,
            project_modules: reviewed.project_modules,
            first_window: reviewed.first_window,
            window_of: &Context.window_of(ctx, &1)
          ) ->
            "mix.exs module not the one Mix compiled"

          tampered?(reviewed.tampers, ctx, package) ->
            "package code changed Mix or the compiler, compiled, loaded or left code to run before its window closed"

          true ->
            nil
        end
    end
  end

  defp put_native_clean(verdict, {clean, stat}),
    do: verdict |> Map.put(:native_clean, clean) |> put_stat("native_clean", stat)

  @doc false
  # Public for tests. The first failing `native_clean` condition, nil when none. Cheapest
  # first; the post-compile tree check last.
  @spec native_clean_problem(Context.t(), list(), [String.t()], keyword()) :: String.t() | nil
  def native_clean_problem(%Context{package: package} = ctx, decided, libs, flags) do
    Enum.find_value(
      [
        fn -> flags_problem(flags) end,
        # quic's reviewed hook runs its native build when `QUIC_BUILD_NIF=1`,
        # which no input records (`Rebar.reviewed_hooks/0`).
        fn -> if Map.has_key?(Rebar.reviewed_hooks(), package), do: "reviewed rebar3 hook" end,
        fn -> unless own_manager?(ctx), do: "manager" end,
        fn -> if owned?(decided, package, "native_build"), do: "native build" end,
        fn -> if package_lib?(ctx, libs), do: "native library mapped" end,
        fn -> if build_path_read?(decided, package, flags), do: "build path read" end,
        fn ->
          if foreign_beam(ctx) != nil, do: "beam not compiled from the package's own sources"
        end,
        fn -> own_tree_problem(ctx) end
      ],
      & &1.()
    )
  end

  # Both judge flags, exactly `true`.
  defp flags_problem(flags) do
    cond do
      flags[:rule2] != true -> "makefile_rule2 off"
      flags[:side] != true -> "native_side off"
      true -> nil
    end
  end

  # A Mix state read of the package's own, or one made in its window by anyone's frame.
  defp build_path_read?(decided, package, flags),
    do: owned?(decided, package, "mix_project_paths") or flags[:window_paths] == true

  # The trace's manager is mix or rebar3 and matches the verified tarball's.
  defp own_manager?(%Context{package: package} = ctx) do
    traced = Context.manager(ctx, package)

    case Context.tarball(ctx, package) do
      bytes when is_binary(bytes) and traced in ["mix", "rebar3"] ->
        NativeBuild.manager({:binary, bytes}, Context.dest(ctx, package)) == traced

      _ ->
        false
    end
  end

  defp owned?(decided, owner, kind),
    do: Enum.any?(decided, &match?({^owner, {:observe, ^kind, _item}}, &1))

  # No library under the package's source or build dir was mapped.
  defp package_lib?(%Context{package: package} = ctx, libs) do
    dirs = [ctx.deps[package].dest, ctx.deps[package].build]

    Enum.any?(libs, fn lib ->
      real = Context.realpath(lib) || lib
      Enum.any?(dirs, &(is_binary(&1) and Context.under?(real, &1)))
    end)
  end

  # The tree was its verified tarball's right after `deps.get` and still is after the compile.
  defp own_tree_problem(%Context{package: package} = ctx) do
    case Map.get(ctx.native_trees, package) do
      {:ok, members} ->
        if clean_tree(ctx, package) == members, do: nil, else: "tree after the compile"

      _ ->
        "tree before the compile"
    end
  end

  @doc false
  # Public for tests. A verdict that is no pass once every hold settled is never native_clean.
  @spec settle_native_clean(verdict()) :: verdict()
  def settle_native_clean(%{status: :pass} = verdict), do: verdict

  def settle_native_clean(%{native_clean: true} = verdict),
    do: put_native_clean(verdict, {false, "no: not a pass"})

  def settle_native_clean(verdict), do: verdict

  # What `GuardedProof.hold/3` needs of the first build.
  defp guarded_context(%{ctx: ctx, deps: deps} = facts) do
    %{
      build: Context.dep?(ctx, ctx.package) && ctx.deps[ctx.package].build,
      order: Enum.map(deps, &elem(&1, 0)),
      fallback_inputs: Map.get(facts, :fallback_inputs)
    }
  end

  # `facts` as if R2 had not refused `apps` (their only refusal a baked path), relocation off.
  defp relocation_facts(facts, apps) do
    package_r2 = if facts.ctx.package in apps, do: nil, else: facts.package_r2

    deps =
      Enum.map(facts.deps, fn {app, result} ->
        if app in apps, do: {app, %{result | taint: nil, r2: nil}}, else: {app, result}
      end)

    %{facts | package_r2: package_r2, deps: deps, relocate: false}
  end

  # Toolchain judge only (never `target:`). The variant builds observe and hold varied reads
  # but never settle them.
  defp differential?(opts),
    do: Keyword.get(opts, :differential) in [true, :variant] and target(opts) == nil

  # For a varied read of the plain arguments, also the tarballs holding a `rebar.config.script`
  # of each locked release Mix may have evaluated: Mix evaluates every dependency's script on
  # project load, outside every window.
  defp varied(%{ctx: ctx, decided: decided}) do
    reads =
      for {owner, {:observe, "varied_reads", item}} <- decided,
          do: Map.put(item, "owner", owner_name(owner))

    build = Context.dep?(ctx, ctx.package) && ctx.deps[ctx.package].build
    plain? = Enum.any?(reads, &(&1["read"] == "plain_args"))

    %{
      reads: Enum.uniq(reads),
      build: build,
      trees: Context.snapshot_trees(ctx),
      scripts: if(plain?, do: script_releases(ctx), else: [])
    }
  end

  @doc false
  # Public for tests. Locked releases whose verified tarball holds a `rebar.config.script` Mix
  # may have evaluated (Mix-built closure dependencies left out), as `%{app, release, status}`:
  # `:reviewed` for a `ReviewedScripts` release that passed the tree check, `:unreviewed`, or
  # `:unverified` with `why` when the tarball, its script member (Mix follows links), a script
  # on disk without one in the tarball, or the tree check cannot be trusted.
  @spec script_releases(Context.t()) :: [map()]
  def script_releases(%Context{hex: {home, releases}} = ctx) do
    for app <- releases |> Map.keys() |> Enum.sort(),
        not (Context.dep?(ctx, app) and Context.manager(ctx, app) == "mix"),
        entry =
          script_release(ctx, app, releases[app], Context.release_tarball(home, releases, app)),
        entry != nil,
        do: entry
  end

  defp script_release(_ctx, app, _release, nil),
    do: unverified(app, "no verified tarball")

  defp script_release(ctx, app, %{name: name, version: version} = release, bytes) do
    case ReviewedScripts.script_members(bytes) do
      {:ok, :scripted} ->
        entry = %{app: app, release: "#{name} #{version}"}

        cond do
          not ReviewedScripts.reviewed?(name, version, Map.get(release, :checksum)) ->
            Map.put(entry, :status, :unreviewed)

          match?({:ok, _}, Map.get(ctx.trees, app)) ->
            Map.put(entry, :status, :reviewed)

          true ->
            Map.merge(entry, %{
              status: :unverified,
              why: "its tree was not its verified tarball's"
            })
        end

      {:ok, :none} ->
        if script_on_disk?(ctx, app),
          do: unverified(app, "a rebar.config.script on disk its tarball does not hold")

      {:unverified, why} ->
        unverified(app, why)
    end
  end

  defp unverified(app, why), do: %{app: app, release: nil, status: :unverified, why: why}

  # Mix's own test (`File.exists?` in `Mix.Rebar.load_config/1`), without following a link.
  # sobelow_skip ["Traversal.FileModule"]
  defp script_on_disk?(%Context{deps_path: deps}, app) when is_binary(deps),
    do: match?({:ok, _}, File.lstat(Path.join([deps, app, "rebar.config.script"])))

  defp script_on_disk?(_ctx, _app), do: false

  # What the package's own compile did in and above its build `priv`. No file there may hold an
  # R2 root (`PrivRoots`); the second build is judged on the same tree snapshot.
  defp own_priv(%{ctx: ctx, decided: decided}) do
    items =
      for {owner, {:observe, kind, item}} <- decided,
          owner == ctx.package,
          kind in ["priv_writes", "priv_probes"],
          do: item

    dir = Context.own_priv(ctx, ctx.package)

    built =
      for %{"written" => rel} <- items,
          is_binary(rel) and rel != "" and is_binary(dir),
          regular_file?(Path.join(dir, rel)),
          uniq: true,
          do: rel

    %{
      observed?: items != [],
      dir: dir,
      build: Context.dep?(ctx, ctx.package) && ctx.deps[ctx.package].build,
      built: Enum.sort(built),
      roots: Context.roots(ctx),
      trees: Context.snapshot_trees(ctx)
    }
  end

  # Checked without following a link.
  # sobelow_skip ["Traversal.FileModule"]
  defp regular_file?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  # Firmware target: only whether the trace recorded every compile-time input. Nothing may
  # refuse, a dependency's window included, since any other host read is an input no client
  # could check. R2 is the firmware build's own (`NccWorker.FirmwareBuildRoot`), except in a
  # host-native build. Only a verdict the native output check alone refuses names
  # `native_causes`.
  defp target_verdict_of(facts) do
    {reason, native_causes} = target_reason(facts)
    status = if reason, do: :skip, else: :pass
    facts = if status == :skip, do: probe_taints(facts), else: facts
    problems = problems(facts)

    %{
      status: status,
      reason: reason,
      observations: observations(facts, problems),
      compile_env: if(status == :pass, do: facts.config.items),
      compile_inputs: if(status == :pass, do: facts.inputs),
      manager: Context.manager(facts.ctx, facts.ctx.package),
      refusal_texts: refusal_texts(facts),
      probe_refusals: probe_refusals(facts),
      native_causes: native_causes
    }
  end

  defp target_reason(facts) do
    reason =
      Enum.find_value(
        [
          fn -> if facts.trace_problems != [], do: Reasons.could_not_judge() end,
          fn -> unreviewed_downloader_reason(facts) end,
          fn -> facts.manager_mismatch end,
          fn -> facts.tree_refusal end,
          fn -> any_refusal(facts.decided) end,
          fn -> if facts.package_window, do: Reasons.could_not_judge() end,
          fn -> if facts.host_native, do: package_r2(facts.package_r2) end,
          fn -> package_rebar(facts.package_rebar) end,
          fn -> closure(facts.deps) end
        ],
        & &1.()
      )

    cond do
      reason -> {reason, nil}
      facts.native_output -> {facts.native_output, facts.native_causes}
      true -> {nil, nil}
    end
  end

  # Host-native only: a downloader release no review pins refuses.
  defp unreviewed_downloader_reason(%{unreviewed_downloader: app}) when is_binary(app),
    do: "host-native build with a downloader release no review pins: " <> app

  defp unreviewed_downloader_reason(_facts), do: nil

  # A refused firmware trace keeps no inputs, so a kept probe is its refusal again and can
  # taint its dependency. Every probe also reaches the judge's classes as `probe_refusals`.
  defp probe_taints(facts) do
    deps =
      Map.new(facts.deps, fn {app, result} ->
        {app, %{result | taint: result.taint || first_probe(facts.decided, app)}}
      end)

    %{facts | deps: deps}
  end

  defp first_probe(decided, owner) do
    Enum.find_value(decided, fn
      {^owner, {:observe, "probe_inputs", %{"refusal" => refusal}}} when is_binary(refusal) ->
        refusal

      _ ->
        nil
    end)
  end

  # Every rebar3 refusal by app: a dependency's taint keeps only its first reason, and the
  # package's rule runs only on an otherwise clean trace.
  defp rebar_refusals(facts) do
    for {app, {:refuse, reason}} <-
          [{facts.ctx.package, facts.package_rebar} | dep_rebar(facts.deps)],
        is_binary(reason),
        into: %{},
        do: {app, reason}
  end

  # Every refusal text uncut, for `NccWorker.FirmwareJudge`: `reason` names only the first and
  # `observations["problems"]` is cut.
  defp refusal_texts(facts) do
    decided =
      for {owner, {:refuse, reason}} <- facts.decided, do: "#{owner_name(owner)}: #{reason}"

    deps =
      Enum.flat_map(facts.deps, fn {app, result} ->
        for text <- [result.taint, refusal_of(result.rebar)],
            is_binary(text),
            do: "closure dependency observed the host: #{app} (#{text})"
      end)

    [
      facts.manager_mismatch,
      facts.tree_refusal,
      facts.package_window,
      package_r2(facts.package_r2),
      refusal_of(facts.package_rebar),
      facts.native_output
    ]
    |> Kernel.++(facts.trace_problems ++ problems(facts) ++ decided ++ deps)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # The refusal each kept probe replaced, as `"<app>: <refusal>"`. Observations never publish
  # it, so a firmware target whose inputs cannot bind refuses with these.
  defp probe_refusals(facts) do
    for {owner, {:observe, "probe_inputs", %{"refusal" => refusal}}} <- facts.decided,
        is_binary(refusal),
        uniq: true,
        do: "#{owner_name(owner)}: #{refusal}"
  end

  defp any_refusal(decided) do
    Enum.find_value(decided, fn
      {_owner, {:refuse, reason}} -> reason
      _ -> nil
    end)
  end

  defp package_r2({:refuse, reason}), do: reason
  defp package_r2({:error, _why}), do: Reasons.could_not_judge()
  defp package_r2(_result), do: nil

  defp package_rebar({:refuse, reason}), do: reason
  defp package_rebar({:error, _why}), do: Reasons.could_not_judge()
  defp package_rebar({:unjudged, _why}), do: Reasons.could_not_judge()
  defp package_rebar(_result), do: nil

  # The first dependency in compile order that is host-tainted, or whose
  # beams R2 cannot read or whose rebar3 build could not be judged.
  defp closure(deps) do
    Enum.find_value(deps, fn
      {app, %{taint: taint}} when is_binary(taint) ->
        "closure dependency observed the host: #{app} (#{taint})"

      {_app, %{r2: {:error, _}}} ->
        Reasons.could_not_judge()

      {_app, %{rebar: {:unjudged, _}}} ->
        Reasons.could_not_judge()

      _ ->
        nil
    end)
  end

  defp problems(facts) do
    package = facts.ctx.package

    facts.trace_problems ++
      List.wrap(facts.package_window) ++
      error_text(package, facts.package_r2) ++
      error_text(package, facts.package_rebar) ++
      Enum.flat_map(facts.deps, fn {app, result} ->
        error_text(app, result.r2) ++ unjudged_text(app, result.rebar)
      end)
  end

  defp error_text(app, {:error, why}), do: ["#{app}: #{why}"]
  defp error_text(app, {:unjudged, why}), do: ["#{app}: #{why}"]
  defp error_text(_app, _result), do: []

  defp unjudged_text(app, {:unjudged, why}), do: ["#{app}: #{why}"]
  defp unjudged_text(_app, _result), do: []

  # --- observations ------------------------------------------------------------

  defp observations(facts, problems) do
    observed =
      for {owner, {:observe, kind, item}} <- facts.decided,
          do: {kind, Map.put(item, "owner", owner_name(owner))}

    # Kino's own window alone exceeds the cap (each `File.mkdir_p!/1` probes from `/` down) and
    # is inert, so it sorts last and the cap keeps the writers'.
    observed = Enum.sort_by(observed, &kino_own_call?(&1, facts.ctx.foreign_priv))

    refusals =
      for {owner, {:refuse, reason}} <- facts.decided,
          do: %{"owner" => owner_name(owner), "reason" => reason}

    facts
    |> caps()
    |> differential_caps(facts.ctx.differential)
    |> Map.new(fn {kind, cap} -> {kind, collect(observed ++ r2_observed(facts), kind, cap)} end)
    |> Map.merge(%{
      "trace_stats" => stats(facts),
      "refusals" => refusals |> Enum.uniq() |> Enum.take(@max_refusals),
      "taint" => for({app, %{taint: t}} when is_binary(t) <- facts.deps, into: %{}, do: {app, t}),
      "guarded_taint" => guarded_taint(facts.guarded),
      "rebar" => rebar_refusals(facts),
      "native_libs" => Enum.take(facts.libs.native, 50),
      "config_unreviewed" => Enum.take(facts.config.unreviewed, 50),
      "nif_check" => if(facts.libs.waived, do: "waived", else: "ok"),
      "tree_check" => tree_summary(facts),
      "rebar3_plugins" => rebar3_plugins(facts),
      "problems" => problems |> Enum.uniq() |> Enum.take(@max_problems)
    })
    |> put_selection_urls(facts)
  end

  defp put_selection_urls(observations, %{host_native: true} = facts),
    do: Map.put(observations, "selection_urls", selection_urls(facts))

  defp put_selection_urls(observations, _facts), do: observations

  # URLs a native tool fetched in the package's window, at most 16; the selection names the
  # archive's.
  @max_selection_urls 16

  defp selection_urls(%{decided: decided, ctx: ctx}) do
    package = ctx.package

    decided
    |> Enum.flat_map(fn
      {_owner, {:observe, "native_build", %{"url_stripped" => true}}} -> []
      {^package, {:observe, "native_build", %{"url" => url}}} when is_binary(url) -> [url]
      _ -> []
    end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_selection_urls)
  end

  # The dependencies whose reviewed guarded-module refusals were waived
  # (`Guarded`), each with the entries and the refusal texts.
  defp guarded_taint(waivers) do
    for {app, %{reasons: reasons, entries: entries}} <- Enum.sort(waivers) do
      %{"app" => app, "entries" => Enum.sort(entries), "reasons" => Enum.sort(reasons)}
    end
  end

  # Each installed rebar3 plugin release with the apps that ran it, so the portal can find the
  # builds that ran one (`Portal.Precompiled.PluginWatch`). Never cut: past
  # `RebarPlugins.max_releases/0` it is `{:over, record}`, which refuses the build.
  defp plugin_record(ctx, scope) do
    scope
    |> Enum.sort()
    |> Enum.filter(&(Context.manager(ctx, &1) == "rebar3" and is_binary(Context.dest(ctx, &1))))
    |> Enum.map(
      &{&1,
       RebarPlugins.releases(
         Context.dest(ctx, &1),
         ctx.rebar_cache,
         ctx.moved_deps,
         record_bases(ctx, &1)
       )}
    )
    |> RebarPlugins.record()
  end

  # The dirs a rebar3 app's record reads its plugins from: `Rebar.base_dirs/2`'s,
  # or `_build` alone when they cannot be judged (the check refuses then).
  defp record_bases(ctx, app) do
    case Rebar.base_dirs(mix_rebar_config(ctx, app), ctx.rebar_base) do
      {:ok, bases} -> bases
      _ -> ["_build"]
    end
  end

  defp rebar3_plugins(%{plugins: {_ok_or_over, record}}), do: record

  defp plugin_refusal(%{plugins: {:over, _record}}),
    do: "rebar3 build runs more than #{RebarPlugins.max_releases()} plugin releases"

  defp plugin_refusal(_facts), do: nil

  defp tree_summary(%{ctx: ctx, scope: scope}) do
    for {app, tree} <- ctx.trees, MapSet.member?(scope, app), into: %{} do
      case tree do
        {:ok, _members} -> {app, "ok"}
        {:differs, detail} -> {app, "differs: " <> detail}
        {:unverified, why} -> {app, "unverified: " <> why}
      end
    end
  end

  defp r2_observed(facts) do
    results = [
      {facts.ctx.package, facts.package_r2} | Enum.map(facts.deps, &{elem(&1, 0), elem(&1, 1).r2})
    ]

    for {app, {:observe, list}} <- results,
        {:observe, kind, path} <- list,
        do: {kind, %{"owner" => owner_name(app), "path" => path}}
  end

  # Without the job's flag there is no `foreign_priv` list, not even an empty one; no
  # `holder_calls` without relocation.
  defp caps(facts) do
    caps = if facts.foreign.flag, do: @caps, else: Map.delete(@caps, "foreign_priv")
    if facts.relocate, do: caps, else: Map.delete(caps, "holder_calls")
  end

  # Likewise without the differential flag: no `varied_reads` list.
  defp differential_caps(caps, true), do: caps
  defp differential_caps(caps, _off), do: Map.delete(caps, "varied_reads")

  defp kino_own_call?({"foreign_priv", %{"owner" => owner}}, %{target: owner}), do: true
  defp kino_own_call?(_observed, _gate), do: false

  # `declared_absent` is a list the portal decides on: past its cap one `truncated` item
  # refuses there. Each item once, whichever window saw it.
  defp collect(observed, "declared_absent" = kind, cap) do
    items =
      observed
      |> Enum.filter(&(elem(&1, 0) == kind))
      |> Enum.map(
        &(&1
          |> elem(1)
          |> Map.take(["kind", "module", "declared", "declared_apps", "namespace", "via"]))
      )
      |> Enum.uniq()
      |> Enum.sort()

    if length(items) > cap,
      do: Enum.take(items, cap - 1) ++ [%{"kind" => "truncated"}],
      else: items
  end

  defp collect(observed, kind, cap) do
    observed
    |> Enum.filter(&(elem(&1, 0) == kind))
    |> Enum.map(&(&1 |> elem(1) |> public_item()))
    |> Enum.uniq()
    |> Enum.take(cap)
  end

  # No read or written values here: they go only to `compile_env` and `compile_inputs`, which
  # never record a private name. No write time: a re-evaluated `mix.exs` makes the same write.
  defp public_item(item) do
    item = Map.drop(item, ["returned", "value", "ts", "refusal"])

    case item do
      %{"arg" => %{} = arg} -> %{item | "arg" => Map.delete(arg, "value")}
      _ -> item
    end
  end

  defp stats(%{report: report} = facts) do
    gaps =
      for {app, {:gap, module}} <- [
            {facts.ctx.package, facts.package_rebar} | dep_rebar(facts.deps)
          ],
          into: %{},
          do: {app, module}

    (report.stats || %{})
    |> Map.delete("kind")
    |> Map.merge(%{
      "windows" => length(report.windows),
      "sentinels" => length(report.sentinels),
      "events_read" => length(report.events),
      "children" => map_size(report.children),
      "rebar3_untraced_last" => gaps,
      "config_items" => length(facts.config.items),
      "config_dropped" => facts.config.dropped,
      "reviewed_host_reads" => facts.reviewed_reads
    })
    |> put_schedulers_stat(facts.ctx.differential, report.start)
    |> put_foreign_stat(facts)
  end

  # Only with the differential flag; `Differential` holds a variant to it.
  defp put_schedulers_stat(stats, true, start),
    do: Map.put(stats, "schedulers_online", schedulers_online(start))

  defp put_schedulers_stat(stats, _off, _start), do: stats

  defp schedulers_online(%{"schedulers_online" => n}) when is_integer(n) and n > 0, do: n
  defp schedulers_online(_start), do: nil

  defp put_foreign_stat(stats, %{foreign: %{stat: nil}}), do: stats

  defp put_foreign_stat(stats, %{foreign: %{stat: stat}}),
    do: Map.put(stats, "foreign_priv", stat)

  defp dep_rebar(deps), do: Enum.map(deps, fn {app, result} -> {app, result.rebar} end)

  defp owned_problem(owner, why) do
    if Compatibility.Portability.probe_text?(why),
      do: "#{window_name(owner)}: #{why}",
      else: why
  end

  defp window_name(owner) when is_binary(owner), do: owner
  defp window_name(_quiet_or_outside), do: "outside"

  defp owner_name(owner) when is_binary(owner), do: owner
  defp owner_name(owner) when is_atom(owner), do: Atom.to_string(owner)
  defp owner_name(owner), do: inspect(owner)
end
