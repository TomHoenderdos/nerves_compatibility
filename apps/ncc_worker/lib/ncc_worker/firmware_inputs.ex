defmodule NccWorker.FirmwareInputs do
  @moduledoc """
  A firmware target's compile-time inputs: what a passing target's compile read that a
  client must check, recorded as `compile_inputs` and `compile_env`. A client then
  compares them instead of refusing every package that reads the environment at compile
  time (client rule 8, e.g. circuits_i2c's `CIRCUITS_I2C_I2CDEV`).

  `mix firmware` is not traced. For each passing target whose package's `lib/` reads an
  env variable at module level (`env_reads?/1`), one target at a time, after every
  other pass:

    1. Nerves's build env for the target (`mix ncc.nerves_env`);
    2. a traced compile of the closure from the run's `deps/`
       (`NccWorker.Portability.target_inputs/3`), which passes only when every read
       it saw is recordable;
    3. the binding: the traced beams match the published ones module for module (code
       md5 and attributes chunk) and the `.app` byte for byte.

  The binding cannot see a compile that read differently and wrote the same beams. So
  the trace runs as the build ran, wherever a package could tell the difference:

    * at the build's paths (`in_build_layout/4`), so `__DIR__`, the Mix project paths
      and beam source paths are the build's;
    * in the target's build env, under the build's command (`firmware_command/0`:
      `fakeroot`, argv `["firmware"]`);
    * with Nerves's variables exported only after every dependency's `mix.exs` is
      evaluated (`late_env:`), as `nerves_bootstrap` does;
    * with no node name, each dependency compiled by `Mix.Tasks.Deps.Compile`.

  What still differs records no other input: the tracer's own variables (`NCC_*`,
  `ERL_AFLAGS`, the fakeroot key) read as unrecordable or `env_all`; probes of the
  tracer itself refuse. Not closed: `:persistent_term`, the process list, clocks, the
  resolver and stack depth; a package must look for these on purpose.

  The toolchain and system dirs sit at other paths in the trace (`move/4`), so the
  binding also proves the code does not depend on them; a client then compares such a
  variable with those paths cut out (`set_by: "nerves"`), even on another system
  release. The paths must be artifact dirs of the one `NERVES_ARTIFACTS_DIR`.

  Rollback: `NCC_INPUT.firmware_inputs: false` or `NCC_FIRMWARE_INPUTS=0` (`enabled?/1`).
  Only a target that publishes its own first build is judged; anything that does not
  hold leaves it without `compile_inputs`. Statuses and firmware images never change.

  ## The firmware judge

  With `ctx.judge` (`NCC_INPUT.firmware_judge: true`) every such target is traced and
  gets `firmware_judge: %{status, reason, classes}`:

    * `"pass"`: the trace passed and the beams bind; the files publish, with the
      trace's `compile_inputs` and `compile_env` (`merged_env/2`).
    * `"skipped"`: refused for a probe, a rebar3 plugin or hook, or a dependency's
      taint (`NccWorker.FirmwareJudge.classes/1`): `footprint.file_manifest` is removed,
      so nothing is published. An `.app`-only target takes no `"taint"`
      (`NccWorker.FirmwareAppOnly`). A refusal only by native source trees keeps
      `causes` (`NccWorker.FirmwareJudge.causes/2`), which the portal scopes by.
    * `"unjudged"`: no verdict, unbound beams, a spent budget (`judge_budget/1`,
      default 1800 s from this pass's start) or another closure; the files publish
      and the portal holds them (`Portal.Precompiled.Holds`).
  """

  alias Compatibility.CompileInputs

  alias NccWorker.{
    BeamScan,
    FirmwareAppOnly,
    FirmwareJudge,
    HexHome,
    Portability,
    TargetScan,
    Tracer
  }

  alias NccWorker.Portability.{ConfigReads, Context}
  alias NccWorker.FirmwareInputs.LayoutNotRestored

  @env_task :"Elixir.Mix.Tasks.Ncc.NervesEnv"
  @env_timeout_sec 300
  @trace_timeout_ms 20 * 60 * 1000
  # Set by the trace itself or the worker: never taken from Nerves's env.
  @own_env ~r/\A(MIX_|HEX_|NCC_)/
  @env_read ~r/System\s*\.\s*(get_env|fetch_env!?)\s*\(|:os\s*\.\s*getenv\s*\(/
  @artifact_name ~r/\A[a-z][a-z0-9_]*-[0-9][0-9A-Za-z.+_-]*\z/

  @typedoc """
  What `put/3` needs: `targets` maps a system's name to `{target, env}`
  (the target's build env); `releases`, `trees` and `started_at` are the
  run's lock snapshot, tree snapshot and start (monotonic seconds);
  `work_dir` and `log_dir` where it writes; `enabled` (default true)
  is `enabled?/1` of the run's input; `judge` (default false) is
  `judge_enabled?/1` of it, and `judge_budget_sec` the judge's own budget
  (`judge_budget/1` of it);
  `hex_home` (default this VM's `HEX_HOME`) the Hex cache holding the run's
  tarballs.
  """
  @type ctx :: %{
          optional(:enabled) => boolean(),
          optional(:judge) => boolean(),
          optional(:judge_budget_sec) => non_neg_integer(),
          optional(:hex_home) => String.t() | nil,
          project_dir: String.t(),
          package: String.t(),
          targets: %{String.t() => {String.t(), [{String.t(), String.t()}]}},
          releases: term(),
          trees: term(),
          started_at: integer() | nil,
          work_dir: String.t(),
          log_dir: String.t()
        }

  @doc """
  Puts `compile_inputs` and `compile_env` on every target of `systems` they
  could be recorded for, and, with `ctx.judge`, the target's
  `firmware_judge` (`NccWorker.FirmwareJudge`). Returns the systems and one
  line per target tried, for the run's log, or `{:error,
  {:firmware_inputs_layout_not_restored, why}}` when a target's dirs could
  not be put back after its trace (`in_build_layout/4`) or its trace left
  processes running that may still write them: the run fails (exit 10)
  rather than publish from a project its build did not leave. `record`
  (default `record/4`) is for tests.
  """
  @spec put(%{String.t() => map()}, ctx(), keyword()) ::
          {%{String.t() => map()}, [String.t()]}
          | {:error, {:firmware_inputs_layout_not_restored, String.t()}}
  def put(systems, ctx, opts \\ []) do
    record = Keyword.get(opts, :record, &record/4)
    judge? = Map.get(ctx, :judge, false) == true

    passing =
      for {name, result} <- Enum.sort(systems),
          published_pass?(result),
          {:ok, target_env} <- [Map.fetch(ctx.targets, name)],
          do: {name, target_env, eligible?(result)}

    inputs? = enabled?(%{firmware_inputs: Map.get(ctx, :enabled, true)})

    reader? =
      passing != [] and inputs? and
        env_reads?(Path.join([ctx.project_dir, "deps", ctx.package]))

    if passing == [] or not (judge? or reader?) do
      {systems, []}
    else
      # Probes become compile inputs only when a pass records them.
      ctx = Map.put(ctx, :probe_inputs, inputs?)

      how = %{
        reader?: reader?,
        judge?: judge?,
        inputs?: inputs?,
        deadline: judge_deadline(ctx),
        package: ctx.package,
        dep_dir: Path.join([ctx.project_dir, "deps", ctx.package])
      }

      Enum.reduce(passing, {systems, []}, fn {name, target_env, eligible?}, {acc, lines} ->
        {acc, new_lines} = put_target(acc, name, target_env, eligible?, {record, ctx, how})
        {acc, lines ++ new_lines}
      end)
    end
  rescue
    e in LayoutNotRestored -> {:error, {:firmware_inputs_layout_not_restored, e.message}}
  end

  # The run's `deps/` did not build this target, so the trace cannot speak for it.
  defp put_target(systems, name, _target_env, false, {_record, _ctx, %{judge?: true}}),
    do: unjudged(systems, name, "closure differs from the run's")

  defp put_target(systems, _name, _target_env, false, _how), do: {systems, []}

  defp put_target(systems, name, target_env, true, {record, ctx, how}) do
    if how.reader? or System.monotonic_time(:second) < how.deadline do
      outcome = try_one(record, name, target_env, ctx, systems[name])
      put_one(systems, name, outcome, how)
    else
      unjudged(systems, name, "firmware judge budget spent")
    end
  end

  @judge_budget_sec 1800

  defp judge_deadline(ctx),
    do:
      System.monotonic_time(:second) +
        judge_budget(%{firmware_judge_budget_sec: ctx[:judge_budget_sec]})

  @doc """
  The judge's own budget of a run with `input` (`NCC_INPUT`, atom keys):
  its `firmware_judge_budget_sec` (the portal's
  NCC_FIRMWARE_JUDGE_BUDGET_SEC), a non-negative integer, else
  #{@judge_budget_sec} s.
  """
  @spec judge_budget(map()) :: non_neg_integer()
  def judge_budget(input) when is_map(input) do
    case Map.get(input, :firmware_judge_budget_sec) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @judge_budget_sec
    end
  end

  defp try_one(record, name, target_env, ctx, result) do
    if budget_left?(ctx.started_at),
      do: record.(name, target_env, ctx, result),
      else: {:error, "run budget exhausted"}
  end

  # The tracer's ceiling stays below the 2 h at which `Portal.Builder` kills the run.
  defp budget_left?(nil), do: true

  defp budget_left?(started_at) do
    elapsed = max(System.monotonic_time(:second) - started_at, 0)
    Tracer.timeout_sec(@trace_timeout_ms, elapsed) != :exhausted
  end

  @doc """
  Whether a run with `input` (`NCC_INPUT`, atom keys) records firmware
  targets' inputs: unless its `firmware_inputs` is `false` or the worker's
  own `NCC_FIRMWARE_INPUTS` is `"0"`. An input without the key is on.
  """
  @spec enabled?(map()) :: boolean()
  def enabled?(input) when is_map(input),
    do: Map.get(input, :firmware_inputs) != false and System.get_env("NCC_FIRMWARE_INPUTS") != "0"

  @doc """
  Whether a run with `input` judges every passing firmware target
  (`NccWorker.FirmwareJudge`): only when its `firmware_judge` is `true`,
  which a portal node sends while its NCC_FIRMWARE_JUDGE is `1`. An input
  without the key (an older portal, or the judge off) is off. The
  container sees no env of the host's, so no worker variable turns it on.
  """
  @spec judge_enabled?(map()) :: boolean()
  def judge_enabled?(input) when is_map(input), do: Map.get(input, :firmware_judge) == true

  defp put_one(systems, name, {:ok, %{compile_inputs: inputs, compile_env: env}}, how)
       when is_list(inputs) do
    {systems, inputs_lines} =
      if how.reader? or (how.judge? and how.inputs?),
        do:
          {Map.update!(
             systems,
             name,
             &Map.merge(&1, %{compile_inputs: inputs, compile_env: merged_env(&1, env)})
           ), ["Compile inputs of #{name} recorded"]},
        else: {systems, []}

    {systems, judge_lines} = judged(systems, name, how, {"pass", nil, []})
    {systems, inputs_lines ++ judge_lines}
  end

  defp put_one(systems, name, {:skip, reason, texts, causes}, how) do
    {systems, lines} = put_one(systems, name, {:skip, reason, texts}, how)
    {put_causes(systems, name, causes), lines}
  end

  defp put_one(systems, name, {:skip, reason, texts}, how) do
    lines = not_recorded(name, reason, how)

    classes =
      texts
      |> FirmwareJudge.classes(how.package)
      |> without_foreign_taint(systems[name], how)

    {systems, judge_lines} =
      case classes do
        [] -> judged(systems, name, how, {"unjudged", reason, []})
        classes -> judged(systems, name, how, {"skipped", reason, classes})
      end

    systems =
      if "taint" in classes,
        do: put_taints(systems, name, FirmwareJudge.taints(texts, how.package)),
        else: systems

    {systems, lines ++ judge_lines}
  end

  defp put_one(systems, name, {:error, why}, how) do
    {systems, judge_lines} = judged(systems, name, how, {"unjudged", why, []})
    {systems, not_recorded(name, why, how) ++ judge_lines}
  end

  defp put_one(systems, name, _other, how) do
    {systems, judge_lines} = judged(systems, name, how, {"unjudged", "no inputs", []})
    {systems, not_recorded(name, "no inputs", how) ++ judge_lines}
  end

  # The portal scopes the refusal by these (`Portal.Precompiled.FirmwareRefusal`).
  defp put_taints(systems, name, taints) do
    case systems[name] do
      %{firmware_judge: %{} = judge} = result ->
        Map.put(systems, name, %{result | firmware_judge: Map.put(judge, :taints, taints)})

      _ ->
        systems
    end
  end

  # The portal scopes the refusal by these (`Portal.Precompiled.FirmwareRefusal`).
  defp put_causes(systems, name, causes) do
    case systems[name] do
      %{firmware_judge: %{status: "skipped", classes: ["probe"]} = judge} = result ->
        Map.put(systems, name, %{result | firmware_judge: Map.put(judge, :causes, causes)})

      _ ->
        systems
    end
  end

  # A taint reaches only compiled code; an `.app`-only target cannot carry it.
  defp without_foreign_taint(classes, result, how) do
    if "taint" in classes and FirmwareAppOnly.app_only?(result, how.dep_dir),
      do: classes -- ["taint"],
      else: classes
  end

  # Logger's purge keys come in this way: no `.app` lists them. A `nil` list matches
  # no client.
  defp merged_env(result, env), do: ConfigReads.merge(result[:compile_env], env || [])

  defp not_recorded(name, why, %{reader?: true}),
    do: ["Compile inputs of #{name} not recorded: #{why}"]

  defp not_recorded(_name, _why, _how), do: []

  defp judged(systems, _name, %{judge?: false}, _verdict), do: {systems, []}

  defp judged(systems, name, _how, {"pass", nil, []}) do
    {put_judge(systems, name, "pass", nil, []), ["Firmware judge of #{name}: pass"]}
  end

  defp judged(systems, name, _how, {"unjudged", why, []}), do: unjudged(systems, name, why)

  # Withholds the files as `NccWorker.FirmwareBuildRoot` does; status and image stay.
  defp judged(systems, name, _how, {"skipped", reason, classes}) do
    systems =
      systems
      |> put_judge(name, "skipped", reason, classes)
      |> Map.update!(name, &withhold/1)

    {systems,
     ["Files of #{name} not published: firmware judge (#{Enum.join(classes, ", ")}): #{reason}"]}
  end

  defp unjudged(systems, name, why) do
    {put_judge(systems, name, "unjudged", why, []),
     ["Firmware judge of #{name}: unjudged (#{why})"]}
  end

  defp put_judge(systems, name, status, reason, classes) do
    Map.update!(
      systems,
      name,
      &Map.put(&1, :firmware_judge, %{status: status, reason: reason, classes: classes})
    )
  end

  defp withhold(%{beam_scan: %{"footprint" => footprint} = scan} = result) do
    %{result | beam_scan: Map.put(scan, "footprint", Map.delete(footprint, "file_manifest"))}
  end

  defp eligible?(result) do
    result[:deps_lock] == nil and List.wrap(result[:published_variants]) == []
  end

  defp published_pass?(result),
    do: result[:status] in [:pass, "pass"] and published?(result[:beam_scan])

  defp published?(%{"footprint" => %{"file_manifest" => %{}}}), do: true
  defp published?(_scan), do: false

  @doc """
  Whether the package at `dep_dir` reads an env variable at module level in
  `lib/`: a `System.get_env/fetch_env/fetch_env!` or `:os.getenv` call in
  what `NccWorker.TargetScan` keeps of a source file (function bodies
  dropped). Erring towards yes only costs a trace.
  """
  @spec env_reads?(String.t()) :: boolean()
  # The run's own deps dir.
  # sobelow_skip ["Traversal.FileModule"]
  def env_reads?(dep_dir) do
    dep_dir
    |> Path.join("lib/**/*.ex")
    |> Path.wildcard()
    |> Enum.any?(fn path ->
      case File.read(path) do
        {:ok, contents} ->
          scanned = TargetScan.scanned(path, contents)
          is_binary(scanned) and Regex.match?(@env_read, scanned)

        {:error, _} ->
          true
      end
    end)
  end

  @doc """
  Records one target's inputs: `{:ok, %{compile_inputs, compile_env}}`,
  `{:skip, reason, texts}` when the trace's verdict refused (its texts,
  `NccWorker.FirmwareJudge.texts/1`, whether or not the beams bind),
  `{:skip, reason, texts, causes}` when the source trees of the releases
  `causes` alone refused it (`NccWorker.FirmwareJudge.causes/2`, stream
  S17), or `{:error, why}` when any other step does not hold. `result` is the target's
  system result. Raises only `LayoutNotRestored` (`in_build_layout/4`, or a
  trace that left processes running), which `put/3` returns as the run's
  error. `nerves_env:` and `target_inputs:` (tests) replace step 1 and
  `NccWorker.Portability.target_inputs/3`.
  """
  @spec record(String.t(), {String.t(), list()}, ctx(), map(), keyword()) ::
          {:ok, %{compile_inputs: [map()], compile_env: [map()]}}
          | {:skip, String.t(), [String.t()]}
          | {:skip, String.t(), [String.t()], [FirmwareJudge.cause()]}
          | {:error, String.t()}
  def record(name, target_env, ctx, result, opts \\ [])

  # The run's own work dir.
  # sobelow_skip ["Traversal.FileModule"]
  def record(name, {target, env}, ctx, _result, opts) do
    dir = Path.join(ctx.work_dir, "fw-inputs-#{target}")
    nerves_env = Keyword.get(opts, :nerves_env, &nerves_env/3)
    target_inputs = Keyword.get(opts, :target_inputs, &Portability.target_inputs/3)
    _ = File.rm_rf(dir)
    File.mkdir_p!(dir)
    # A name the traced code cannot know, so it cannot have planted a build there.
    kept = Path.join(dir, "traced-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))

    try do
      with {:ok, layout} <- layout(ctx.project_dir, target, env),
           {:ok, nerves} <- nerves_env.(ctx.project_dir, env, dir),
           {:ok, artifacts, roots} <- roots(nerves),
           {:ok, moved, roots} <- move(nerves, artifacts, roots, dir),
           moved_from = moved_from(layout),
           {:ok, verdict, traced} <-
             in_build_layout(layout, dir, kept, fn ->
               trace(target_inputs, {name, target, env}, moved, roots, {ctx, moved_from}, dir)
             end),
           :ok <- bound(traced, layout.build, ctx.package) |> unbound(verdict) do
        {:ok, %{compile_inputs: verdict.compile_inputs, compile_env: verdict.compile_env}}
      end
    rescue
      e in LayoutNotRestored -> reraise e, __STACKTRACE__
      e -> {:error, "firmware inputs: " <> Exception.message(e)}
    after
      unless lexists?(stash(dir)), do: File.rm_rf(dir)
    end
  end

  # Literal argument list from the PATH, no shell.
  # sobelow_skip ["Traversal.FileModule", "CI.System"]
  defp nerves_env(project_dir, env, dir) do
    ebin = Path.join(dir, "ebin")
    out = Path.join(dir, "nerves_env")
    File.mkdir_p!(ebin)
    {:ok, {@env_task, code}} = object_code(@env_task)
    File.write!(Path.join(ebin, "#{@env_task}.beam"), code)

    with {:ok, timeout} <- executable("timeout"),
         {:ok, elixir} <- executable("elixir"),
         {_output, 0} <-
           System.cmd(
             timeout,
             ["--kill-after=10", "#{@env_timeout_sec}", elixir, "-pa", ebin, "-S", "mix"] ++
               ["ncc.nerves_env", out],
             cd: project_dir,
             env: env,
             stderr_to_stdout: true
           ),
         {:ok, bin} <- File.read(out) do
      pairs(bin)
    else
      {_output, status} when is_integer(status) -> {:error, "Nerves env exited #{status}"}
      {:error, why} -> {:error, "Nerves env: #{inspect(why)}"}
    end
  end

  @doc false
  # `name NUL value NUL` per variable.
  @spec pairs(binary()) :: {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  def pairs(bin) do
    case String.split(bin, <<0>>) do
      [""] -> {:ok, []}
      fields -> pair_up(fields, [])
    end
  end

  defp pair_up([""], acc), do: {:ok, Enum.reverse(acc)}

  defp pair_up([name, value | rest], acc) when name != "" do
    if String.valid?(name) and String.valid?(value),
      do: pair_up(rest, [{name, value} | acc]),
      else: {:error, "Nerves env unreadable"}
  end

  defp pair_up(_fields, _acc), do: {:error, "Nerves env unreadable"}

  defp object_code(module) do
    case :code.get_object_code(module) do
      {^module, code, _file} -> {:ok, {module, code}}
      :error -> :error
    end
  end

  defp executable(name) do
    case System.find_executable(name) do
      nil -> {:error, "no #{name} on the PATH"}
      path -> {:ok, path}
    end
  end

  @doc false
  @spec roots([{String.t(), String.t()}], String.t() | nil) ::
          {:ok, String.t(), [{String.t(), String.t()}]} | {:error, String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def roots(nerves, artifacts_dir \\ System.get_env("NERVES_ARTIFACTS_DIR")) do
    roots = for {name, path} <- nerves, name in CompileInputs.nerves_roots(), do: {name, path}
    parents = roots |> Enum.map(fn {_name, path} -> Path.dirname(path) end) |> Enum.uniq()

    cond do
      roots == [] ->
        {:error, "Nerves set no toolchain or system path"}

      length(parents) != 1 or (artifacts_dir not in [nil, ""] and parents != [artifacts_dir]) ->
        {:error, "the Nerves paths are not in one artifacts dir"}

      not Enum.all?(roots, fn {_name, path} -> artifact_dir?(path) end) ->
        {:error, "a Nerves path is not an artifact dir"}

      true ->
        {:ok, hd(parents), roots}
    end
  end

  defp artifact_dir?(path) do
    Path.type(path) == :absolute and Regex.match?(@artifact_name, Path.basename(path)) and
      File.dir?(path)
  end

  @doc false
  # A client cuts these paths away and may take a build from another system release,
  # so the trace runs with the roots elsewhere and `bound/3` must still match.
  @spec move([{String.t(), String.t()}], String.t(), [{String.t(), String.t()}], String.t()) ::
          {:ok, [{String.t(), String.t()}], [{String.t(), String.t()}]} | {:error, String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def move(nerves, artifacts, roots, dir) do
    base = Path.join(dir, "nerves-moved")
    File.mkdir_p!(base)

    moved_roots =
      roots
      |> Enum.with_index()
      |> Enum.map(fn {{name, path}, index} ->
        link = Path.join(base, Integer.to_string(index))
        :ok = File.ln_s(path, link)
        {name, link}
      end)

    links = Map.new(moved_roots)

    rewrite = fn value ->
      value
      |> CompileInputs.split(roots)
      |> Enum.map_join(fn
        %{"root" => name} -> Map.fetch!(links, name)
        literal -> literal
      end)
    end

    nerves = Enum.map(nerves, fn {name, value} -> {name, rewrite.(value)} end)

    if Enum.any?(nerves, fn {_name, value} -> String.contains?(value, artifacts) end),
      do: {:error, "a Nerves variable names the artifacts dir outside its toolchain and system"},
      else: {:ok, nerves, moved_roots}
  end

  # A process the trace left running could keep writing the build's dirs once they are
  # back, so it fails the run.
  defp trace(target_inputs, {name, target, env}, nerves, roots, {ctx, moved_from}, dir) do
    {wrapper, argv} = firmware_command()

    verdict =
      target_inputs.(ctx.project_dir, ctx.package,
        env: env,
        late_env: Enum.reject(nerves, fn {var, _} -> Regex.match?(@own_env, var) end),
        wrapper: wrapper,
        argv: argv,
        releases: ctx.releases,
        trees: ctx.trees,
        hex_home: Map.get_lazy(ctx, :hex_home, fn -> System.get_env("HEX_HOME") end),
        run_started_at: ctx.started_at,
        timeout_ms: @trace_timeout_ms,
        trace_dir: Path.join(dir, "trace"),
        log_file: Path.join(ctx.log_dir, "#{name}-inputs-trace.log"),
        target: target,
        roots: roots,
        moved_deps: moved_from,
        probe_inputs: Map.get(ctx, :probe_inputs) == true
      )

    HexHome.publish(env_value(env, "HEX_HOME"))

    error = get_in(verdict, [:observations, "trace_stats", "tracer_error"])

    cond do
      error == "presweep_survived" ->
        raise LayoutNotRestored,
              "processes left running before the trace of #{target} could not be stopped " <>
                "(#{error})"

      error in Tracer.left_running() ->
        raise LayoutNotRestored, "the trace of #{target} left processes running (#{error})"

      true ->
        :ok
    end

    outcome(verdict, ctx.package)
  end

  defp outcome(%{status: :pass, compile_inputs: inputs, compile_env: env} = verdict, _package)
       when is_list(inputs),
       do: {:ok, %{compile_inputs: inputs, compile_env: env || [], probes: probe_texts(verdict)}}

  defp outcome(%{status: :skip, reason: reason} = verdict, package) do
    texts = FirmwareJudge.texts(verdict)

    case FirmwareJudge.causes(verdict, package) do
      [_ | _] = causes -> {:skip, reason || "not judged", texts, causes}
      nil -> {:skip, reason || "not judged", texts}
    end
  end

  defp outcome(%{reason: reason}, _package), do: {:error, reason || "not judged"}

  defp probe_texts(verdict),
    do: for(t <- List.wrap(Map.get(verdict, :probe_refusals)), is_binary(t), uniq: true, do: t)

  # Unbound beams publish without inputs, so probes kept as inputs turn back into the
  # refusal they replaced.
  defp unbound(:ok, _verdict), do: :ok
  defp unbound({:error, why}, %{probes: [_ | _] = texts}), do: {:skip, why, texts}
  defp unbound(error, _verdict), do: error

  @doc """
  How the worker runs a target's firmware build (`NccWorker.Worker`):
  `mix` with `argv`, under `wrapper` (`fakeroot`, when the image has one)
  or on its own. A target's trace runs its compile the same way.
  """
  @spec firmware_command() :: {String.t() | nil, [String.t()]}
  def firmware_command, do: {System.find_executable("fakeroot"), ["firmware"]}

  @typedoc "Where a target's firmware build had its dirs, and the run's own `deps/`."
  @type layout :: %{build: String.t(), deps: String.t(), host_deps: String.t()}

  @doc false
  # The deps dir must not be the run's `deps/`: the published `priv` links lead there,
  # so what the trace writes in source would be published.
  @spec layout(String.t(), String.t(), [{String.t(), String.t()}]) ::
          {:ok, layout()} | {:error, String.t()}
  def layout(project_dir, target, env) do
    project = Path.expand(project_dir)
    host_deps = Path.join(project, "deps")
    build = expanded(env, "MIX_BUILD_PATH", project)
    deps = expanded(env, "MIX_DEPS_PATH", project) || host_deps
    layout = %{build: build, deps: deps, host_deps: host_deps}

    case Enum.find(layout_checks(layout, project, target, env), fn {holds?, _} ->
           not holds?.()
         end) do
      nil -> {:ok, layout}
      {_check, why} -> {:error, why}
    end
  end

  # In order: each check may count on the ones before it.
  defp layout_checks(layout, project, target, env) do
    %{build: build, deps: deps, host_deps: host_deps} = layout

    [
      {fn -> env_value(env, "MIX_TARGET") == target end, "the build env is not the target's"},
      {fn -> build != nil end, "no build path"},
      {fn -> inside?(build, project) and inside?(deps, project) end,
       "the target's build or deps dir is outside the project"},
      {fn -> deps != host_deps end, "the target's build used the run's deps/"},
      {fn -> not overlapping?(layout) end, "the target's build and deps dirs overlap"},
      {fn -> dir?(build) and dir?(host_deps) end, "no published build or deps dir to trace"},
      {fn -> not lexists?(deps) or dir?(deps) end, "the target's deps dir is no dir"}
    ]
  end

  # Absolute paths written into `deps/` (rebar3's `prod` plugin links) name its old
  # place, which the trace must know.
  defp moved_from(%{host_deps: host_deps}) do
    Enum.uniq(Enum.reject([host_deps, Context.realpath(host_deps)], &is_nil/1))
  end

  defp overlapping?(%{build: build, deps: deps, host_deps: host_deps}),
    do: nested?(build, deps) or nested?(build, host_deps) or nested?(deps, host_deps)

  defp expanded(env, name, project) do
    case env_value(env, name) do
      nil -> nil
      path -> Path.expand(path, project)
    end
  end

  defp inside?(path, dir), do: String.starts_with?(path, dir <> "/")
  defp nested?(a, b), do: a == b or inside?(a, b) or inside?(b, a)

  # sobelow_skip ["Traversal.FileModule"]
  defp dir?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

  # sobelow_skip ["Traversal.FileModule"]
  defp lexists?(path), do: match?({:ok, _}, File.lstat(path))

  defp stash(dir), do: Path.join(dir, "published")

  @doc false
  # Renames only. A move that cannot be undone raises `LayoutNotRestored`: nothing may
  # publish from a project laid out otherwise than the build left it.
  @spec in_build_layout(layout(), String.t(), String.t(), (-> result)) ::
          {:ok, term(), String.t()} | result | {:error, String.t()}
        when result: term()
  # sobelow_skip ["Traversal.FileModule"]
  def in_build_layout(layout, dir, kept, fun) do
    File.mkdir_p!(stash(dir))

    case move_all(moves(layout, dir), []) do
      {:ok, done} ->
        try do
          with {:ok, result} <- fun.(), do: {:ok, result, kept}
        after
          keep_trace_build(layout.build, kept)
          undo!(done)
          File.rmdir(stash(dir))
        end

      {:error, why} ->
        File.rmdir(stash(dir))
        {:error, why}
    end
  end

  defp moves(layout, dir) do
    own_deps =
      if lexists?(layout.deps), do: [{layout.deps, Path.join(stash(dir), "deps")}], else: []

    [{layout.build, Path.join(stash(dir), "build")}] ++
      own_deps ++ [{layout.host_deps, layout.deps}]
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp move_all([], done), do: {:ok, done}

  defp move_all([{from, to} | rest], done) do
    case File.rename(from, to) do
      :ok ->
        move_all(rest, [{from, to} | done])

      {:error, why} ->
        undo!(done)
        {:error, "could not lay out the build's dirs: #{from}: #{inspect(why)}"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp keep_trace_build(build, kept) do
    if lexists?(build) and File.rename(build, kept) != :ok, do: File.rm_rf(build)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp undo!(done) do
    Enum.each(done, fn {from, to} ->
      _ = if lexists?(from), do: File.rm_rf(from)

      case File.rename(to, from) do
        :ok -> :ok
        {:error, why} -> raise LayoutNotRestored, "#{to} -> #{from}: #{inspect(why)}"
      end
    end)
  end

  defp bound(kept, build_path, package) do
    traced = Path.join([kept, "lib", package, "ebin"])

    published =
      case BeamScan.package_dir(build_path, package) do
        {:ok, app_dir} -> Path.join(app_dir, "ebin")
        _ -> nil
      end

    if published != nil and fingerprints(traced) != %{} and
         fingerprints(traced) == fingerprints(published) and
         app_file(traced, package) == app_file(published, package),
       do: :ok,
       else: {:error, "the traced compile's beams differ from the published ones"}
  end

  @doc false
  # The md5 skips `Attr`, so it is compared too. `CInf`, `Dbgi` and `Docs` are not:
  # nothing running reads them.
  @spec fingerprints(String.t()) :: %{atom() => {binary(), binary() | :missing_chunk}}
  def fingerprints(ebin) do
    ebin
    |> Path.join("*.beam")
    |> Path.wildcard()
    |> Enum.reduce_while(%{}, fn path, acc ->
      file = String.to_charlist(path)

      with {:ok, {module, md5}} <- :beam_lib.md5(file),
           {:ok, {^module, [{~c"Attr", attrs}]}} <-
             :beam_lib.chunks(file, [~c"Attr"], [:allow_missing_chunks]) do
        {:cont, Map.put(acc, module, {md5, attrs})}
      else
        _ -> {:halt, %{}}
      end
    end)
  end

  # Its env defaults are compile-time values too.
  # sobelow_skip ["Traversal.FileModule"]
  defp app_file(ebin, package) do
    case File.read(Path.join(ebin, package <> ".app")) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _} -> :missing
    end
  end

  defp env_value(env, name) do
    case List.keyfind(env, name, 0) do
      {_, value} when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end
end

defmodule NccWorker.FirmwareInputs.LayoutNotRestored do
  @moduledoc """
  A firmware target's dirs could not be put back after its trace
  (`NccWorker.FirmwareInputs.in_build_layout/4`), or the trace left
  processes running that may still write them: the run must stop rather
  than publish from them.
  """
  defexception [:message]
end
