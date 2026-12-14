defmodule NccWorker.Portability.Differential do
  @moduledoc """
  Differential builds (`NCC_INPUT.judge.differential`): a compile-time read the
  trace cannot follow, but the worker can vary, is settled by building the
  package's closure again with that value changed and comparing the output.

  `NccWorker.Portability.Events` records these reads as `varied_reads`, each with
  the refusal it would be: the scheduler count and HOME anywhere, and the plain
  arguments only as Mix's evaluation of a rebar3 dependency's
  `rebar.config.script` reads them.

    * `hold/2` turns a pass with such reads into a could-not-judge that carries
      the pass (`differential`), so a caller that judges a trace alone never
      publishes it. A verdict `PrivRepro` holds as well stays could-not-judge:
      the two are not settled together.
    * `settle/6` accepts a plain-arguments read only when every scripted release
      of the lock is in `NccWorker.Portability.ReviewedScripts` (Hex name,
      version, sha256 of every script file), since the trace cannot tell which
      script read them. No script runs a second time.
    * Then two variant builds, each a traced judge compile at a fresh,
      exclusively made build root of the first root's length (so a root in a
      literal reads as the first's), after a gap of over a second: `low` with
      `+S 1:1`, a short HOME and no extra plain arguments; `high` with
      `+S 240:240`, a long HOME and `@words`. Each must pass and read nothing
      the first build did not (inputs, config items, varied, env and config
      reads, by name, never value; declared-absent probes and rebar3 plugins,
      which the portal and the client decide on; a truncated probe list
      refuses).
    * The package's app in each must be the first build's
      (`NccWorker.Portability.DifferentialBeams.compare_app/3`), and the first
      build must hash the same before and after.

  A pass gets `observations["differential"]` and `trace_stats["differential"]`
  `"same"`. A difference refuses with the first read's own refusal, then what
  differed. A variant that did not finish is `"not_finished"`; anything else
  unjudged is `"not_judged"`. Variant dirs are removed either way. Never raises.

  Residual: no finite set of values proves a value cannot reach a build. 1
  against 240 catches a copied value, monotone uses that change at or below
  240, parity, a power-of-two test and divisibility by 2, 3, 4, 5, 6, 8, 10,
  12, 15 and 16. It misses anything that answers the same at 1, 240 and the
  builder's own count (an exact value, a threshold above 240, a window holding
  none of the three, a bit test, primality), an exact HOME, and a condition
  that pairs one read's low end with another's high end. Two varied reads at
  one site count as one, so a new caller reaching it is not "read more".
  """

  alias Compatibility.Portability, as: Reasons
  alias NccWorker.Portability.{Context, DifferentialBeams, ForeignPriv}

  @gap_ms 1_100
  @hold_problem "varied host reads wait for differential builds"
  @together "varied host reads and own priv writes are not settled together"
  @max_reads 50
  @max_recorded 20
  # Words a Mix user's command line can hold. No proof of anything: the
  # reviewed scripts are.
  @words ~w(compile test deps.compile deps.get release docs run xref dialyzer eunit ct
            escript.build phx.server prod --force iex +iex --no-halt)

  # 240 = 2^4 x 3 x 5: parity, a power-of-two test and small divisibilities
  # answer for 240 what they do not for 1. The short HOME is shorter than
  # `/home/nerves`.
  @variants [
    low: %{schedulers: 1, home: :short, plain_args: []},
    high: %{schedulers: 240, home: "home-of-a-much-longer-name", plain_args: @words}
  ]
  @short_root "/tmp"

  @doc "The problem a held verdict carries until `settle/6` decides it."
  @spec hold_problem() :: String.t()
  def hold_problem, do: @hold_problem

  @doc """
  Holds a passing `verdict` that has varied reads (see the moduledoc).
  `varied` holds the reads (`reads:`), the package's build dir (`build:`),
  the tree snapshot it was judged on (`trees:`) and the lock's scripted
  releases (`scripts:`, `[%{app, release, status}]`, status `:reviewed`,
  `:unreviewed` or `:unverified`: `NccWorker.Portability.script_releases/1`).
  """
  @spec hold(map(), map()) :: map()
  def hold(verdict, %{reads: []}), do: verdict

  def hold(%{priv_repro: held} = verdict, %{reads: [_ | _]}) when is_map(held) do
    verdict
    |> Map.delete(:priv_repro)
    |> Map.merge(%{status: :skip, reason: Reasons.could_not_judge(), compile_env: nil})
    |> Map.put(:compile_inputs, nil)
    |> update_problems(&(List.delete(&1, priv_hold()) ++ [@together]))
    |> put_stat("not_judged")
  end

  def hold(%{status: :pass} = verdict, %{reads: [_ | _]} = varied) do
    held = %{
      compile_env: verdict.compile_env,
      compile_inputs: verdict.compile_inputs,
      built_priv: Map.get(verdict, :built_priv),
      foreign_priv: Map.get(verdict, :foreign_priv),
      foreign_priv_rule: Map.get(verdict, :foreign_priv_rule),
      reads: Enum.take(varied.reads, @max_reads),
      build: varied.build,
      trees: varied.trees,
      scripts: Map.get(varied, :scripts, []),
      observed: observed(verdict)
    }

    %{verdict | status: :skip, reason: Reasons.could_not_judge(), compile_env: nil}
    |> Map.put(:compile_inputs, nil)
    |> Map.put(:differential, held)
    |> ForeignPriv.unpass()
    |> update_problems(&(&1 ++ [@hold_problem]))
  end

  def hold(verdict, _varied), do: verdict

  defp priv_hold, do: NccWorker.Portability.PrivRepro.hold_problem()

  @doc """
  Decides a verdict `hold/2` held (see the moduledoc); any other verdict,
  and every verdict of a variant build itself (`differential: :variant`) or
  of `PrivRepro`'s second build (`priv_repro: false`), is returned as it
  is. `run` is `NccWorker.Portability.run/3`; `digest` hashes a build dir.
  `opts` are `run/3`'s, plus `differential_gap_ms:`, `differential_root:`,
  `differential_short_root:` and `differential_name:` (tests).
  """
  @spec settle(map(), String.t(), String.t(), keyword(), fun(), fun()) :: map()
  def settle(%{differential: held} = verdict, project_dir, package, opts, run, digest)
      when is_map(held) do
    if Keyword.get(opts, :differential) == true and Keyword.get(opts, :priv_repro) != false,
      do: decide(verdict, held, project_dir, package, opts, run, digest),
      else: verdict
  rescue
    e -> could_not_judge(verdict, "differential build failed: " <> Exception.message(e), false)
  end

  def settle(verdict, _project_dir, _package, _opts, _run, _digest), do: verdict

  defp decide(verdict, held, project_dir, package, opts, run, digest) do
    before = digest.(held.build)

    with :ok <- scripts(held),
         :ok <- variants(held, project_dir, package, opts, run),
         :ok <- unchanged(before, digest.(held.build)) do
      pass(verdict, held)
    else
      {:refuse, why} -> refuse(verdict, held, why, nil)
      {:refuse, why, read} -> refuse(verdict, held, why, read)
      {:unjudged, why, transient?} -> could_not_judge(verdict, why, transient?)
    end
  end

  # The trace cannot tell which script read the plain arguments, so one
  # unreviewed scripted release refuses the read.
  defp scripts(held) do
    cond do
      not Enum.any?(held.reads, &(&1["read"] == "plain_args")) ->
        :ok

      held.scripts == [] ->
        {:refuse, "no rebar.config.script of the lock read them", "plain_args"}

      entry = Enum.find(held.scripts, &(&1.status != :reviewed)) ->
        {:refuse, not_reviewed(entry), "plain_args"}

      true ->
        :ok
    end
  end

  defp not_reviewed(%{status: :unverified, app: app} = entry),
    do: "#{app}'s scripts cannot be verified: #{Map.get(entry, :why, "no verified tarball")}"

  defp not_reviewed(%{release: release}),
    do: "#{release}'s rebar.config.script is not a reviewed one"

  defp variants(held, project_dir, package, opts, run) do
    Enum.reduce_while(@variants, :ok, fn {name, values}, :ok ->
      case variant(held, project_dir, package, opts, run, name, values) do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  # Dirs are made exclusively: one that exists (a planted stale build Mix
  # would not recompile) is never used nor removed.
  # sobelow_skip ["Traversal.FileModule"]
  defp variant(held, project_dir, package, opts, run, name, values) do
    # The real path: Mix links a build dir's `include`, `priv` and `src` by
    # relative paths, which a link above the dir (macOS's `/var`) breaks.
    base = Keyword.get_lazy(opts, :differential_root, &System.tmp_dir!/0)
    base = Context.realpath(base) || base
    random = Keyword.get(opts, :differential_name, &random_name/0).()
    dir = Path.join(base, "ncc-dv#{random}#{name}")
    first_root = first_root(held.build)
    root = variant_root(base, "v#{random}#{name}", first_root)

    with :ok <- fresh(dir),
         :ok <- fresh(root, dir) do
      try do
        # So a clock read to the second differs between the builds.
        Process.sleep(Keyword.get(opts, :differential_gap_ms, @gap_ms))

        with_home(values.home, dir, opts, fn home ->
          built =
            run.(project_dir, package, variant_opts(opts, dir, root, home, values, held.trees))

          app = Path.join([root, "lib", Path.basename(held.build)])

          judged(built, name, fn ->
            with :ok <- ran_with(built, name, values.schedulers),
                 :ok <- read_no_more(held, built, name),
                 do: compared(held.build, app, {first_root, root}, name)
          end)
        end)
      after
        File.rm_rf(dir)
        File.rm_rf(root)
      end
    end
  end

  # 12 hex digits: short enough for a variant root of the worker's
  # `/work/proj/_build/host` length under `/tmp`.
  defp random_name, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  # sobelow_skip ["Traversal.FileModule"]
  defp fresh(path, made \\ nil) do
    case File.mkdir(path) do
      :ok ->
        :ok

      {:error, why} ->
        if made, do: File.rm_rf(made)
        {:unjudged, "a variant dir is not fresh: #{Path.basename(path)} (#{inspect(why)})", false}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp with_home(:short, _dir, opts, fun) do
    base = Keyword.get(opts, :differential_short_root, @short_root)

    home =
      Enum.find_value(1..8, fn _ ->
        home = Path.join(base, "h" <> Base.encode16(:crypto.strong_rand_bytes(2), case: :lower))
        if File.mkdir(home) == :ok, do: home
      end) || raise "no fresh short HOME under #{base}"

    try do
      fun.(home)
    after
      File.rm_rf(home)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp with_home(name, dir, _opts, fun) do
    home = Path.join(dir, name)
    File.mkdir_p!(home)
    fun.(home)
  end

  defp first_root(build), do: build |> Path.dirname() |> Path.dirname()

  # The first root's byte length when it fits, so a root in a literal reads
  # as the first's.
  defp variant_root(base, stem, first) do
    pad = byte_size(first) - byte_size(base) - 1 - byte_size(stem)

    if pad >= 0,
      do: Path.join(base, stem <> String.duplicate("b", pad)),
      else: Path.join(base, stem <> "-build")
  end

  defp variant_opts(opts, dir, root, home, values, trees) do
    env = Keyword.fetch!(opts, :env)

    env =
      env
      |> keep_home("MIX_HOME", ".mix")
      |> keep_home("HEX_HOME", ".hex")
      |> List.keystore("MIX_BUILD_PATH", 0, {"MIX_BUILD_PATH", root})
      |> List.keystore("HOME", 0, {"HOME", home})
      |> zflags(values.schedulers)

    extra =
      opts
      |> Keyword.get(:extra_env, [])
      |> then(fn extra ->
        if List.keymember?(extra, "MIX_BUILD_PATH", 0),
          do: List.keystore(extra, "MIX_BUILD_PATH", 0, {"MIX_BUILD_PATH", root}),
          else: extra
      end)

    opts
    |> Keyword.drop([
      :trees,
      :trace_dir,
      :log_file,
      :mode,
      :env,
      :extra_env,
      :plain_args,
      :fresh,
      :relocate
    ])
    |> Keyword.merge(
      env: env,
      extra_env: extra,
      mode: :judge,
      trees: trees,
      trace_dir: Path.join(dir, "trace"),
      log_file: Path.join(dir, "compile.log"),
      plain_args: values.plain_args,
      fresh: [root],
      priv_repro: false,
      differential: :variant
    )
  end

  # Pin Mix and Hex homes to the first build's HOME, which the variant's
  # HOME would move.
  defp keep_home(env, name, dir) do
    cond do
      value(env, name) != nil -> env
      System.get_env(name) not in [nil, ""] -> env
      true -> keep_under_home(env, name, dir)
    end
  end

  defp keep_under_home(env, name, dir) do
    case value(env, "HOME") || System.get_env("HOME") do
      home when is_binary(home) and home != "" ->
        List.keystore(env, name, 0, {name, Path.join(home, dir)})

      _ ->
        env
    end
  end

  # `ERL_ZFLAGS` comes last, so its `+S` wins over the builder's `ERL_FLAGS`.
  # No busy-wait: 240 spinning schedulers on a few vCPUs only cost CPU.
  defp zflags(env, n) do
    own = "+S #{n}:#{n} +sbwt none +sbwtdcpu none +sbwtdio none"
    flags = Enum.join(Enum.reject([value(env, "ERL_ZFLAGS"), own], &is_nil/1), " ")
    List.keystore(env, "ERL_ZFLAGS", 0, {"ERL_ZFLAGS", flags})
  end

  # A variant that did not run with the asked count varied nothing.
  defp ran_with(built, name, asked) do
    case get_in(built, [:observations, "trace_stats", "schedulers_online"]) do
      ^asked ->
        :ok

      other ->
        {:refuse,
         "a differential build (#{name}) ran with #{inspect(other)} schedulers, not #{asked}"}
    end
  end

  defp value(env, name) do
    case List.keyfind(env, name, 0) do
      {_, value} when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp judged(built, name, compare) do
    cond do
      get_in(built, [:observations, "trace_stats", "judge_compile"]) != "finished" ->
        {:unjudged, "differential build did not finish (#{name}): #{problem(built)}", true}

      passed?(built) ->
        compare.()

      Reasons.could_not_judge?(built[:reason]) ->
        {:unjudged, "differential build (#{name}): #{problem(built)}", false}

      true ->
        {:refuse, "a differential build refused (#{built[:reason]})"}
    end
  end

  # A varied value may gate another read, so a variant that reads more
  # refuses; never add its read with the builder's value. Probes and plugins
  # count too: the pass keeps the first build's lists for the portal gates.
  defp read_no_more(held, built, name) do
    case variant_reads(built) do
      {:ok, theirs} -> read_no_more(more(held, theirs), name)
      :error -> {:unjudged, "differential build (#{name}) recorded no compile inputs", false}
    end
  end

  defp read_no_more({:extra, what}, name),
    do: {:refuse, "a differential build (#{name}) read what the first did not: #{what}"}

  defp read_no_more({:capped, kind}, name),
    do:
      {:unjudged, "#{kind} over their cap: a differential build (#{name}) cannot be compared",
       false}

  defp read_no_more({:truncated, kind}, name),
    do: {:refuse, "#{kind} over their cap: a differential build (#{name}) cannot be compared"}

  defp read_no_more(:ok, _name), do: :ok

  defp variant_reads(%{status: :pass} = built),
    do: reads_of(built[:compile_inputs], built[:compile_env], [], built)

  defp variant_reads(%{differential: held} = built) when is_map(held),
    do: reads_of(held[:compile_inputs], held[:compile_env], held[:reads] || [], built)

  defp variant_reads(_built), do: :error

  defp reads_of(inputs, env, reads, built) when is_list(inputs) and is_list(env) do
    {:ok, %{inputs: inputs, env: env, reads: reads, observed: observed(built)}}
  end

  defp reads_of(_inputs, _env, _reads, _built), do: :error

  @value_keys ["value", "seen", "matched", :value]
  @env_cap 50
  @config_cap 200

  # Caps match `NccWorker.Portability`'s observation lists.
  defp observed(verdict) do
    obs = Map.get(verdict, :observations) || %{}
    env = list(obs["env_reads"])
    config = list(obs["config_reads"])
    declared = list(obs["declared_absent"])

    %{
      env: MapSet.new(env, &{&1["name"], &1["all"]}),
      config: MapSet.new(config, &config_read/1),
      env_capped: length(env) >= @env_cap,
      config_capped: length(config) >= @config_cap,
      declared: MapSet.new(declared, &probe_identity/1),
      declared_truncated: Enum.any?(declared, &(&1["kind"] == "truncated")),
      plugins: MapSet.new(list(obs["rebar3_plugins"]), &Map.take(&1, ~w(name version sha256)))
    }
  end

  defp probe_identity(item) do
    Map.new(item, fn
      {key, value} when is_list(value) -> {key, Enum.sort(value)}
      pair -> pair
    end)
  end

  defp list(items) when is_list(items), do: Enum.filter(items, &is_map/1)
  defp list(_items), do: []

  defp config_read(item) do
    arg = if is_map(item["arg"]), do: item["arg"], else: %{}
    Map.take(arg, ["app", "key", "all"])
  end

  defp more(held, theirs) do
    Enum.find_value(
      [
        fn -> extra_input(held, theirs) end,
        fn -> extra_config_item(held, theirs) end,
        fn -> extra_varied(held, theirs) end,
        fn ->
          extra_observed(
            theirs.observed.env,
            held.observed.env,
            held.observed.env_capped,
            "env reads",
            &"env read #{elem(&1, 0) || "(all)"}"
          )
        end,
        fn ->
          extra_observed(
            theirs.observed.config,
            held.observed.config,
            held.observed.config_capped,
            "config reads",
            &"config read #{&1["app"]} #{&1["key"]}"
          )
        end,
        fn -> extra_probe(held.observed, theirs.observed) end,
        fn ->
          extra_observed(
            theirs.observed.plugins,
            held.observed.plugins,
            false,
            "rebar3 plugins",
            &"rebar3 plugin #{&1["name"]} #{&1["version"]}"
          )
        end
      ],
      :ok,
      & &1.()
    )
  end

  defp extra_probe(%{declared_truncated: true}, _theirs),
    do: {:truncated, "declared-absent probes"}

  defp extra_probe(_first, %{declared_truncated: true}),
    do: {:truncated, "declared-absent probes"}

  defp extra_probe(first, theirs) do
    extra_observed(
      theirs.declared,
      first.declared,
      false,
      "declared-absent probes",
      &"declared-absent probe #{&1["module"] || &1["kind"]}"
    )
  end

  defp extra_input(held, theirs) do
    first = MapSet.new(held.compile_inputs || [], &identity/1)
    item = Enum.find(theirs.inputs, &(identity(&1) not in first))
    if item, do: {:extra, describe_input(item)}
  end

  defp extra_config_item(held, theirs) do
    first = MapSet.new(held.compile_env || [], &identity/1)

    case Enum.find(theirs.env, &(identity(&1) not in first)) do
      nil ->
        nil

      item ->
        {:extra, "config #{item[:app] || item["app"]} #{inspect(item[:path] || item["path"])}"}
    end
  end

  defp extra_varied(held, theirs) do
    first = MapSet.new(held.reads, &read_identity/1)
    read = Enum.find(theirs.reads, &(read_identity(&1) not in first))
    if read, do: {:extra, "#{read["read"]} in #{read["owner"]}"}
  end

  defp extra_observed(theirs, first, capped?, kind, describe) do
    case Enum.find(theirs, &(&1 not in first)) do
      nil -> nil
      _extra when capped? -> {:capped, kind}
      extra -> {:extra, describe.(extra)}
    end
  end

  defp identity(item) when is_map(item), do: Map.drop(item, @value_keys)
  defp identity(item), do: item

  # By site, never module: a module body's `elixir_compiler_<n>` follows the
  # compile order, which another scheduler count changes.
  defp read_identity(read) when is_map(read),
    do: Map.take(read, ~w(owner read mfa arg file line))

  defp read_identity(read), do: read

  defp describe_input(%{"kind" => "env", "name" => name}), do: "env #{name}"

  defp describe_input(%{"kind" => "config_order", "app" => app, "path" => path}),
    do: "config #{app} #{inspect(path)}"

  defp describe_input(%{"kind" => "probe", "name" => name}) when is_binary(name),
    do: "probe #{name}"

  defp describe_input(%{"kind" => kind}), do: "#{kind} input"
  defp describe_input(_item), do: "an input"

  # A variant gets no differential builds of its own: held with only the
  # hold as problem counts as passed.
  defp passed?(%{status: :pass}), do: true

  defp passed?(%{differential: held} = built) when is_map(held),
    do: (get_in(built, [:observations, "problems"]) || []) == [@hold_problem]

  defp passed?(_built), do: false

  defp compared(first, app, roots, name) do
    case DifferentialBeams.compare_app(first, app, roots) do
      :ok -> :ok
      {:differs, why} -> {:refuse, "a differential build differs: #{why}"}
      {:error, why} -> {:unjudged, "differential build (#{name}) not compared: #{why}", false}
    end
  end

  defp problem(built) do
    stats = get_in(built, [:observations, "trace_stats"]) || %{}
    problems = get_in(built, [:observations, "problems"]) || []
    Enum.join(Enum.filter([stats["tracer_error"] | problems], &is_binary/1), "; ")
  end

  defp unchanged({:ok, digest}, {:ok, digest}), do: :ok

  defp unchanged(_before, _after),
    do: {:unjudged, "the first build changed while the differential builds ran", false}

  defp pass(verdict, held) do
    record = %{
      "reads" => Enum.take(held.reads, @max_recorded),
      "variants" => Enum.map(@variants, fn {name, _} -> Atom.to_string(name) end),
      "scripts" => for(%{release: release} <- held.scripts, do: release)
    }

    %{verdict | status: :pass, reason: nil, compile_env: held.compile_env}
    |> Map.put(:compile_inputs, held.compile_inputs)
    |> put_built_priv(held)
    |> restore_foreign(held)
    |> Map.delete(:differential)
    |> update_problems(&List.delete(&1, @hold_problem))
    |> Map.update!(:observations, &Map.put(&1, "differential", record))
    |> put_stat("same")
  end

  defp put_built_priv(verdict, %{built_priv: nil}), do: verdict
  defp put_built_priv(verdict, %{built_priv: built}), do: Map.put(verdict, :built_priv, built)

  defp restore_foreign(verdict, held) do
    if Map.has_key?(verdict, :foreign_priv),
      do: Map.merge(verdict, Map.take(held, [:foreign_priv, :foreign_priv_rule])),
      else: verdict
  end

  defp refuse(verdict, held, why, kind) do
    first = Enum.find(held.reads, hd(held.reads), &(kind == nil or &1["read"] == kind))
    reason = if why, do: first["refusal"] <> "; " <> why, else: first["refusal"]

    %{verdict | status: :skip, reason: reason}
    |> Map.delete(:differential)
    |> update_problems(&List.delete(&1, @hold_problem))
    |> put_stat("differs")
  end

  defp could_not_judge(verdict, why, transient?) do
    %{verdict | status: :skip, reason: Reasons.could_not_judge()}
    |> Map.delete(:differential)
    |> update_problems(&(List.delete(&1, @hold_problem) ++ [why]))
    |> put_stat(if(transient?, do: "not_finished", else: "not_judged"))
  end

  defp update_problems(%{observations: obs} = verdict, fun),
    do: %{verdict | observations: Map.put(obs, "problems", fun.(obs["problems"] || []))}

  defp update_problems(verdict, fun),
    do: update_problems(Map.put(verdict, :observations, %{}), fun)

  defp put_stat(%{observations: obs} = verdict, outcome) do
    stats = Map.put(obs["trace_stats"] || %{}, "differential", outcome)
    %{verdict | observations: Map.put(obs, "trace_stats", stats)}
  end
end
