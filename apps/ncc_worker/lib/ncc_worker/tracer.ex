defmodule NccWorker.Tracer do
  @moduledoc """
  Runs the judge compile under the compile-time trace. Installs the tracer's beams into
  `<trace_dir>/ebin` and runs
  `timeout --kill-after=10 <sec> elixir -pa <ebin> -S mix ncc.trace_compile`, which
  recompiles the closure of `packages` one dependency at a time and writes
  `trace-*.jsonl` (`NccWorker.Tracer.Report`). The recompile replaces
  `_build/host/lib/<dep>`, so what a caller archives afterwards is the traced output.

  `mode: :judge` (default) recompiles the closure only; `:host` also compiles the project
  (`NccWorker.HostTrace`). Any other mode raises before anything runs.

  Invariants:

    * The container is swept after the compile (`sweep/2`), and the driver sweeps before
      each dependency's window closes (`NCC_TRACE_SWEEP`, exit 87). A process alive across
      a window could rewrite what is judged or archived, so survivors, or a sweep that
      cannot run, fail the trace (`left_running/0`).
    * `timeout(1)` bounds the compile and kills its process group, so no orphan rewrites
      `_build` after this returns. Exit 124 is `{:error, :timeout}`, 137
      `{:error, :killed}`; callers treat every error as "portability could not be judged".
    * The timeout is the smaller of `timeout_ms` and what is left of the run
      (`timeout_sec/2`).

  Other builds: a firmware target's trace (`NccWorker.FirmwareInputs`) passes `wrapper:`
  (e.g. `fakeroot`), `argv:` (the compile's `System.argv/0`) and `late_env:`, which is set
  only after every dependency's `mix.exs` is evaluated, where `nerves_bootstrap.init`
  exports its env, and the dependencies then load again. `argv:` and `late_env:` reach the
  driver through `driver.etf`, never the VM env. `plain_args:`
  (`NccWorker.Portability.Differential`) adds words the driver ignores; `first:`
  (`NccWorker.Portability.GuardedProof`) compiles those packages' closure first.
  """

  alias NccWorker.{OptionalDepsTargets, OsKill, ProcessSweep}

  @modules [
    :ncc_tracer,
    :ncc_tracer_channels,
    :ncc_tracer_stack,
    :ncc_tracer_config,
    :ncc_tracer_digest,
    :ncc_tracer_sweep,
    :"Elixir.Mix.Tasks.Ncc.TraceCompile"
  ]
  @default_timeout_ms 30 * 60 * 1000

  # `Portal.Builder` kills the container at 2 h, losing the whole run;
  # past this much of the run the judge compile is cut short, and with less
  # than @min_run_left_sec of it left it does not start at all.
  @run_ceiling_sec 105 * 60
  @min_run_left_sec 60

  @timeout_exit 124
  @killed_exit 137
  # Must match the driver's SWEEP_EXIT (`Elixir.Mix.Tasks.Ncc.TraceCompile`).
  @window_sweep_exit 87

  # Backstop past `timeout(1)`'s own deadline and its 10 s kill-after.
  @backstop_ms 30_000

  @reap_wait_ms 5_000

  # Unkillable processes were left running: one may still write the build.
  @left_running ~w(group_survived cleanup_unverified writers_survived presweep_survived
                   sweep_survived)

  @spec run(String.t(), [String.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def run(project_dir, packages, opts) do
    trace_dir = Keyword.fetch!(opts, :trace_dir)
    mode = mode!(opts)
    words = plain_args(opts)

    with {:ok, timeout_sec} <- budget(opts),
         {:ok, timeout} <- executable("timeout"),
         {:ok, elixir} <- executable("elixir"),
         :ok <- reset(trace_dir),
         :ok <- driver_input(trace_dir, opts),
         :ok <- base_loaded(elixir, trace_dir, Keyword.get(opts, :env, [])),
         {:ok, ebin} <- install(Path.join(trace_dir, "ebin")),
         {:ok, installed} <- digests(ebin) do
      env =
        Keyword.get(opts, :env, []) ++
          trace_env(trace_dir, packages, mode, opts) ++ Keyword.get(opts, :extra_env, [])

      args =
        ["--kill-after=10", "#{timeout_sec}"] ++
          wrapper(opts) ++
          [elixir, "-pa", ebin, "-S", "mix", "ncc.trace_compile"] ++ words

      result = exec(timeout, args, project_dir, env, timeout_sec, opts)
      swept = sweep(opts, :after)
      reaped = reap(env, opts)
      checked = unchanged(ebin, installed)
      :ok = unseal(ebin)
      Enum.find([swept, result, reaped, checked], result, &match?({:error, _}, &1))
    end
  end

  @base_loaded "base-loaded"

  @doc """
  The trace errors (`trace_stats["tracer_error"]`) that mean processes were
  left running around the traced compile that could not be killed, and may
  still write what it built: `NccWorker.HostTrace` and
  `NccWorker.FirmwareInputs` neither remove nor publish anything then.
  """
  @spec left_running() :: [String.t()]
  def left_running, do: @left_running

  @doc """
  Sweeps the container (`NccWorker.ProcessSweep.clear/1`) `:before` or
  `:after` a traced compile: `:ok`, or `{:error, {:presweep_survived |
  :sweep_survived, procs}}` / `{:error, {:presweep_unavailable |
  :sweep_unavailable, why}}`. `sweep:` (tests) replaces `clear/0`; one that
  raises could not show the container clean either.
  """
  @spec sweep(keyword(), :before | :after) ::
          :ok | {:error, {atom(), [ProcessSweep.proc()] | String.t()}}
  def sweep(opts, at) when at in [:before, :after] do
    clear = Keyword.get(opts, :sweep, &ProcessSweep.clear/0)

    case guarded_sweep(clear) do
      :ok -> :ok
      {:error, {:survivors, procs}} -> {:error, {sweep_error(at, :survived), procs}}
      {:error, {:unavailable, why}} -> {:error, {sweep_error(at, :unavailable), why}}
    end
  end

  defp guarded_sweep(clear) do
    case clear.() do
      :ok -> :ok
      {:error, {kind, _}} = error when kind in [:survivors, :unavailable] -> error
      other -> {:error, {:unavailable, "unexpected sweep result #{inspect(other, limit: 5)}"}}
    end
  rescue
    e -> {:error, {:unavailable, "sweep failed: " <> Exception.message(e)}}
  catch
    kind, reason -> {:error, {:unavailable, "sweep failed: #{kind} #{inspect(reason, limit: 5)}"}}
  end

  defp sweep_error(:before, :survived), do: :presweep_survived
  defp sweep_error(:before, :unavailable), do: :presweep_unavailable
  defp sweep_error(:after, :survived), do: :sweep_survived
  defp sweep_error(:after, :unavailable), do: :sweep_unavailable

  @doc """
  How much of a run, in seconds from its start, may pass before no compile
  may run any longer (`Portal.Builder` kills the container at 2 h).
  """
  @spec run_ceiling_sec() :: pos_integer()
  def run_ceiling_sec, do: @run_ceiling_sec

  @doc """
  The judge compile's timeout in seconds: `timeout_ms` rounded up, cut to
  what is left of the run when `run_elapsed_sec` is known. `:exhausted` when
  less than a minute of the run is left.
  """
  @spec timeout_sec(pos_integer(), non_neg_integer() | nil) :: pos_integer() | :exhausted
  def timeout_sec(timeout_ms, nil), do: max(div(timeout_ms + 999, 1000), 1)

  def timeout_sec(timeout_ms, run_elapsed_sec) do
    left = @run_ceiling_sec - run_elapsed_sec

    if left < @min_run_left_sec,
      do: :exhausted,
      else: min(timeout_sec(timeout_ms, nil), left)
  end

  defp budget(opts) do
    elapsed =
      case Keyword.get(opts, :run_started_at) do
        nil -> nil
        started -> max(System.monotonic_time(:second) - started, 0)
      end

    case timeout_sec(Keyword.get(opts, :timeout_ms, @default_timeout_ms), elapsed) do
      :exhausted -> {:error, :run_budget_exhausted}
      sec -> {:ok, sec}
    end
  end

  @doc """
  Writes the tracer's beams into `ebin`, replacing whatever was there, and
  leaves the files and the dir read-only. That stops a package's
  compile-time code from rewriting them by accident; one that deliberately
  makes them writable again is caught by `run/3`, which compares the files
  with what it installed once the compile is over, and by the report
  reader, which compares the md5s each child VM's tracer reports with the
  Mix VM's.
  """
  @spec install(String.t()) :: {:ok, String.t()} | {:error, term()}
  # The worker's own run dir; module names are a fixed list.
  # sobelow_skip ["Traversal.FileModule"]
  def install(ebin) do
    _ = File.chmod(ebin, 0o755)
    File.rm_rf!(ebin)
    File.mkdir_p!(ebin)

    for module <- @modules do
      path = Path.join(ebin, "#{module}.beam")
      File.write!(path, object_code!(module))
      File.chmod!(path, 0o444)
    end

    File.chmod!(ebin, 0o555)
    {:ok, ebin}
  rescue
    e -> {:error, {:install_failed, Exception.message(e)}}
  end

  # Writable again, so the run dir can be removed; the files stay read-only.
  # sobelow_skip ["Traversal.FileModule"]
  defp unseal(ebin) do
    _ = File.chmod(ebin, 0o755)
    :ok
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp digests(ebin) do
    {:ok, Map.new(File.ls!(ebin), &{&1, :crypto.hash(:sha256, File.read!(Path.join(ebin, &1)))})}
  rescue
    e -> {:error, {:tracer_unreadable, Exception.message(e)}}
  end

  defp unchanged(ebin, installed) do
    case digests(ebin) do
      {:ok, ^installed} ->
        :ok

      {:ok, now} ->
        names = Map.keys(installed) ++ Map.keys(now)
        changed = names |> Enum.uniq() |> Enum.sort() |> Enum.reject(&(installed[&1] == now[&1]))
        {:error, {:tracer_modified, changed}}

      {:error, _} = error ->
        error
    end
  end

  # From the code server rather than a path: inside the worker escript the
  # beams live in the escript's archive.
  # sobelow_skip ["Traversal.FileModule"]
  defp object_code!(module) do
    case :code.get_object_code(module) do
      {^module, binary, _file} -> binary
      :error -> module |> :code.which() |> List.to_string() |> File.read!()
    end
  end

  # The modules a bare VM of this toolchain loads, plus Mix's base (`MixBase`).
  # The tracer skips only a module both loaded before it started and in this
  # list; any other is traced and judged. A list that cannot be made fails the trace.
  # sobelow_skip ["CI.System", "Traversal.FileModule"]
  defp base_loaded(elixir, trace_dir, env) do
    script =
      ~S{IO.write(Enum.join([System.version() <> " " <> System.otp_release()] ++ Enum.map(:code.all_loaded(), &Atom.to_string(elem(&1, 0))), "\n"))}

    case System.cmd(elixir, ["-e", script], env: env, cd: trace_dir, stderr_to_stdout: true) do
      {out, 0} ->
        [toolchain | loaded] = String.split(out, "\n", trim: true)
        [version, otp] = String.split(toolchain, " ")
        mix = NccWorker.Tracer.MixBase.modules(NccWorker.Tracer.MixBase.pair(version, otp))
        File.write(Path.join(trace_dir, @base_loaded), Enum.join(loaded ++ mix, "\n"))

      {out, code} ->
        {:error, {:base_loaded, code, String.slice(out, 0, 500)}}
    end
  rescue
    e -> {:error, {:base_loaded, Exception.message(e)}}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp reset(dir) do
    # A sealed ebin left by an earlier run cannot be emptied until writable.
    _ = File.chmod(Path.join(dir, "ebin"), 0o755)
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    :ok
  rescue
    e -> {:error, {:trace_dir, Exception.message(e)}}
  end

  defp executable(name) do
    case System.find_executable(name) do
      nil -> {:error, {:not_found, name}}
      path -> {:ok, path}
    end
  end

  @doc """
  The `mode:` option: `:judge` (the default) or `:host`. Anything else raises
  `ArgumentError`.
  """
  @spec mode!(keyword()) :: :judge | :host
  def mode!(opts) do
    case Keyword.get(opts, :mode, :judge) do
      mode when mode in [:judge, :host] -> mode
      other -> raise ArgumentError, "unknown tracer mode: #{inspect(other)}"
    end
  end

  defp plain_args(opts) do
    case Keyword.get(opts, :plain_args, []) do
      words when is_list(words) ->
        if Enum.all?(words, &(is_binary(&1) and not String.contains?(&1, <<0>>))),
          do: words,
          else: raise(ArgumentError, "plain_args: not a list of strings")

      other ->
        raise ArgumentError, "plain_args: #{inspect(other)}"
    end
  end

  defp wrapper(opts) do
    case Keyword.get(opts, :wrapper) do
      nil -> []
      path when is_binary(path) -> [path]
    end
  end

  @driver_input "driver.etf"

  @doc "The file in `trace_dir` the driver reads `argv:` and `late_env:` from."
  @spec driver_input_file(String.t()) :: String.t()
  def driver_input_file(trace_dir), do: Path.join(trace_dir, @driver_input)

  # The driver reads it with `binary_to_term/2`'s `safe`.
  # sobelow_skip ["Traversal.FileModule"]
  defp driver_input(trace_dir, opts) do
    argv = Keyword.get(opts, :argv)
    late = Keyword.get(opts, :late_env, [])

    cond do
      argv == nil and late == [] ->
        :ok

      not strings?(List.wrap(argv)) or not Enum.all?(late, &env_pair?/1) ->
        {:error, :bad_driver_input}

      true ->
        input = :erlang.term_to_binary(%{argv: argv, late_env: late})

        case File.write(driver_input_file(trace_dir), input) do
          :ok -> :ok
          {:error, why} -> {:error, {:driver_input, why}}
        end
    end
  end

  defp strings?(list), do: Enum.all?(list, &is_binary/1)

  defp env_pair?({name, value}),
    do: Compatibility.CompileInputs.name?(name) and is_binary(value) and not (value =~ <<0>>)

  defp env_pair?(_pair), do: false

  defp trace_env(trace_dir, packages, mode, opts) do
    [
      {"NCC_TRACE_DIR", trace_dir},
      {"NCC_TRACE_PACKAGE", Enum.join(packages, ",")},
      {"NCC_TRACE_NATIVE", opts |> Keyword.get(:native, []) |> Enum.join(",")},
      {"NCC_TRACE_HOLDERS", opts |> Keyword.get(:holders, []) |> holders_env()},
      {"NCC_TRACE_MODE", Atom.to_string(mode)},
      {"NCC_TRACE_SWEEP", Keyword.get_lazy(opts, :window_sweep, &window_sweep/0)},
      {"NCC_TRACE_BASE", Path.join(trace_dir, @base_loaded)},
      # Unset unless asked for, so every other compile's env stays the same.
      {"NCC_TRACE_FIRST", first_env(Keyword.get(opts, :first, []))},
      {"MIX_OS_DEPS_COMPILE_PARTITION_COUNT", nil}
    ]
  end

  defp first_env([]), do: nil
  defp first_env(names), do: Enum.join(names, ",")

  # `holders:`: `[{app, module}]` whose calls later windows record.
  defp holders_env(holders), do: Enum.map_join(holders, ",", fn {app, mod} -> "#{app}:#{mod}" end)

  @doc "The driver's exit status when a sweep at a window boundary failed."
  @spec window_sweep_exit() :: pos_integer()
  def window_sweep_exit, do: @window_sweep_exit

  # pid 1's start time, which the driver's sweep checks before it kills. An
  # unreadable one never matches, so the trace fails rather than goes unswept.
  defp window_sweep do
    if ProcessSweep.environment() == :ok do
      case ProcessSweep.start_time(1) do
        {:ok, start} -> Integer.to_string(start)
        :error -> "unknown"
      end
    end
  end

  # Monitored, not linked: a crash in the compile never takes the worker down.
  defp exec(timeout, args, project_dir, env, timeout_sec, opts) do
    caller = self()
    ref = make_ref()
    log = Keyword.get(opts, :log_file)
    cmd = Keyword.get(opts, :cmd, &cmd/5)

    {pid, monitor} =
      spawn_monitor(fn ->
        send(
          caller,
          {ref, :result, guarded_cmd(cmd, [caller, ref, timeout, [args, project_dir, env], log])}
        )
      end)

    backstop = (timeout_sec + 10) * 1000 + @backstop_ms
    outcome = await(pid, monitor, ref, backstop)

    case kill_group(ref, Keyword.get(opts, :cleanup_find, &System.find_executable/1)) do
      :ok -> exec_result(outcome)
      {:error, _} = error -> error
    end
  end

  defp exec_result(outcome) do
    case outcome do
      {:ok, {:ok, @timeout_exit}} -> {:error, :timeout}
      {:ok, {:ok, @killed_exit}} -> {:error, :killed}
      {:ok, {:ok, @window_sweep_exit}} -> {:error, :window_sweep_failed}
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:exited, reason}}
      nil -> {:error, :timeout}
    end
  end

  defp guarded_cmd(cmd, argv) do
    apply(cmd, argv)
  rescue
    e -> {:error, {:cmd_failed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:cmd_failed, {kind, reason}}}
  end

  defp await(pid, monitor, ref, backstop) do
    receive do
      {^ref, :result, result} ->
        Process.demonitor(monitor, [:flush])
        {:ok, result}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:exit, reason}
    after
      backstop ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end

        # A result sent just before the kill landed is dropped.
        receive do
          {^ref, :result, _result} -> :ok
        after
          0 -> :ok
        end

        nil
    end
  end

  # Port programs get their own process group, out of kill_group's reach, so
  # whatever still carries MIX_BUILD_PATH is killed; a survivor fails the run.
  defp reap(env, opts) do
    find = Keyword.get(opts, :cleanup_find, &System.find_executable/1)
    reap = Keyword.get(opts, :reap, &OptionalDepsTargets.reap_writers(&1, find))

    case List.keyfind(env, "MIX_BUILD_PATH", 0) do
      {_, build_path} when is_binary(build_path) -> reap.(build_path)
      _ -> :ok
    end
  end

  # `timeout(1)` leads a new process group, so its pid is the group id. A
  # member that survives fails the run; without /proc, so does a failed signal.
  defp kill_group(ref, find) do
    receive do
      {^ref, :os_pid, pid} ->
        pgid = Integer.to_string(pid)
        signalled = OsKill.kill({:group, pgid}, find)
        group_gone(pgid, signalled, find, System.monotonic_time(:millisecond) + @reap_wait_ms)
    after
      0 -> :ok
    end
  end

  defp group_gone(pgid, signalled, find, until) do
    case OsKill.group_members(pgid) do
      :no_proc when signalled == :ok ->
        :ok

      :no_proc ->
        {:error, :cleanup_unverified}

      [] ->
        :ok

      pids ->
        if System.monotonic_time(:millisecond) >= until do
          {:error, {:group_survived, pids}}
        else
          _ = OsKill.kill(pids, find)
          Process.sleep(100)
          group_gone(pgid, signalled, find, until)
        end
    end
  end

  # Fixed executables (the image's timeout, elixir); a port for timeout(1)'s pid.
  # sobelow_skip ["CI.System"]
  defp cmd(caller, ref, command, [args, project_dir, env], log) do
    port =
      Port.open({:spawn_executable, command}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args,
        cd: project_dir,
        env: port_env(env)
      ])

    with {:os_pid, pid} <- Port.info(port, :os_pid), do: send(caller, {ref, :os_pid, pid})
    {:ok, with_log(log, &collect(port, &1))}
  rescue
    e -> {:error, {:cmd_failed, Exception.message(e)}}
  end

  defp port_env(env) do
    for {name, value} <- env do
      {String.to_charlist(name), if(value, do: String.to_charlist(value), else: false)}
    end
  end

  defp collect(port, device) do
    receive do
      {^port, {:data, data}} ->
        if device, do: IO.binwrite(device, data)
        collect(port, device)

      {^port, {:exit_status, status}} ->
        status
    end
  end

  # The caller's own log file in the run's output dir.
  defp with_log(nil, fun), do: fun.(nil)

  # sobelow_skip ["Traversal.FileModule"]
  defp with_log(path, fun) do
    File.open!(path, [:append, :binary], fun)
  end
end
