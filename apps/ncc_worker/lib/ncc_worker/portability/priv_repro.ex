defmodule NccWorker.Portability.PrivRepro do
  @moduledoc """
  The second build that lets a package's own compile write into its own
  build `priv`.

  `Events` observes those writes (`priv_writes`) and `File.mkdir_p/1`'s
  probes of the dirs above that `priv` (`priv_probes`) instead of refusing
  them, for the package's own compile only: never its `mix.exs`, a
  dependency's window, or another package writing into this `priv`. What it
  writes there is published, so it must be what a user's compile writes.
  The trace cannot show a value no read returns (the clock, a random
  number, the build path), so the package is built a second time:

    * `hold/2` turns a pass with such an observation into a could-not-judge
      that carries the pass (`priv_repro`), so a caller that judges a trace
      alone (`NccWorker.Portability.judge/5`) never publishes it;
    * `settle/6` waits a little over a second, then runs the traced compile
      again in judge mode under the temp dir, which must share no directory
      with the first build but `/`, else could-not-judge;
    * that second trace must pass the judge, its own priv writes held as the
      first's were;
    * the two `priv` trees must be the same: paths, only dirs and regular
      files, permission bits, bytes. The one exception is a `.tar` or
      `.tar.gz` that differs only in member times and the gzip `MTIME` and
      `OS` (`TarTimes`: `:erl_tar` stamps the wall clock), named in
      `priv_tar_times`; the first build's bytes are published;
    * the first build's package dir must hash the same before and after.

  Then the verdict is the held pass, with `built_priv` for
  `NccWorker.StaticPriv`. Different trees refuse with
  `Compatibility.Portability.priv_not_reproduced/0`; a refused second build
  names its reason; anything else is could-not-judge (transient when the
  second compile did not finish). The second build dir is always removed.
  Never raises.

  Building twice misses values coarser than the gap (a date) and values the
  same on every build of one machine; the trace and `PrivRoots` cover those.
  """

  alias Compatibility.Portability, as: Reasons
  alias NccWorker.Portability.{Context, ForeignPriv, PrivRoots, TarTimes}

  @gap_ms 1_100
  @hold_problem "own priv writes wait for a second build"
  @max_entries 2_000
  @max_bytes 64 * 1024 * 1024

  @doc "The problem a held verdict carries until `settle/6` decides it."
  @spec hold_problem() :: String.t()
  def hold_problem, do: @hold_problem

  @doc """
  A passing `verdict` as it stands when the package's own compile did
  nothing in or above its own build `priv` (`own.observed?` false), with
  `built_priv: []`. Otherwise R2 first (`PrivRoots`, with `own.roots`): a
  file in that `priv` that holds a root refuses as a baked build path, and
  one that cannot be searched is could-not-judge, before any second build.
  Else could-not-judge, holding the pass's `compile_env`, `compile_inputs`
  and `built_priv` (`own.built`) and the package's `priv` and build dirs in
  `priv_repro` for `settle/6`.
  """
  @spec hold(map(), map()) :: map()
  def hold(verdict, %{observed?: false}), do: Map.put(verdict, :built_priv, [])

  def hold(verdict, own) do
    case PrivRoots.check(own.dir, Map.get(own, :roots)) do
      :ok ->
        held(verdict, own)

      {:refuse, reason} ->
        unpassed(verdict, reason)

      {:error, why} ->
        verdict |> unpassed(Reasons.could_not_judge()) |> update_problems(&(&1 ++ [why]))
    end
  end

  defp unpassed(verdict, reason) do
    %{verdict | status: :skip, reason: reason, compile_env: nil}
    |> Map.put(:compile_inputs, nil)
    |> ForeignPriv.unpass()
  end

  defp held(verdict, own) do
    held = %{
      compile_env: verdict.compile_env,
      compile_inputs: verdict.compile_inputs,
      built_priv: own.built,
      dir: own.dir,
      build: own.build,
      trees: Map.get(own, :trees),
      foreign_priv: Map.get(verdict, :foreign_priv),
      foreign_priv_rule: Map.get(verdict, :foreign_priv_rule)
    }

    %{verdict | status: :skip, reason: Reasons.could_not_judge(), compile_env: nil}
    |> Map.put(:compile_inputs, nil)
    |> Map.put(:priv_repro, held)
    |> ForeignPriv.unpass()
    |> update_problems(&(&1 ++ [@hold_problem]))
  end

  @doc """
  Decides a verdict `hold/2` held by building the package again (see the
  moduledoc); any other verdict is returned as it is, and so is every
  verdict when `opts[:priv_repro]` is `false` (the second build itself).
  `run` is `NccWorker.Portability.run/3`; `digest` hashes a build dir
  (`{:ok, digest}` or `{:error, why}`). `opts` are `run/3`'s, plus
  `repro_gap_ms:` and `repro_root:` (tests).
  """
  @spec settle(map(), String.t(), String.t(), keyword(), fun(), fun()) :: map()
  def settle(%{priv_repro: held} = verdict, project_dir, package, opts, run, digest)
      when is_map(held) do
    if Keyword.get(opts, :priv_repro) == false,
      do: verdict,
      else: reproduce(verdict, held, project_dir, package, opts, run, digest)
  rescue
    e -> could_not_judge(verdict, "second build failed: " <> Exception.message(e), false)
  end

  def settle(verdict, _project_dir, _package, _opts, _run, _digest), do: verdict

  # `root` is the only directory this removes.
  # sobelow_skip ["Traversal.FileModule"]
  defp reproduce(verdict, held, project_dir, package, opts, run, digest) do
    base = Keyword.get_lazy(opts, :repro_root, &System.tmp_dir!/0)
    root = Path.join(base, "ncc-priv-repro-#{System.unique_integer([:positive])}")

    if disjoint?(base, held.build),
      do: reproduce_in(verdict, held, project_dir, package, opts, run, digest, root),
      else: could_not_judge(verdict, "second build path shares a directory with the first", false)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp reproduce_in(verdict, held, project_dir, package, opts, run, digest, root) do
    try do
      # So a clock read to the second differs between the two builds.
      Process.sleep(Keyword.get(opts, :repro_gap_ms, @gap_ms))
      before = digest.(held.build)
      second = run.(project_dir, package, second_opts(opts, root, Map.get(held, :trees)))
      later = digest.(held.build)
      app = Path.basename(held.build)

      decide(
        verdict,
        held,
        second,
        {before, later},
        Path.join([root, "build", "lib", app, "priv"])
      )
    after
      File.rm_rf(root)
    end
  end

  # No shared directory but `/`, so a probe the package aims at a path of its
  # own choosing is refused in one of the two builds.
  defp disjoint?(base, build) when is_binary(base) and is_binary(build) do
    case {Context.realpath(base), Context.realpath(build)} do
      {"/" <> a, "/" <> b} -> top(a) != top(b)
      _ -> false
    end
  end

  defp disjoint?(_base, _build), do: false

  defp top(path), do: path |> String.split("/", parts: 2) |> hd()

  # Reuses the first build's `trees`: a snapshot taken now would include the
  # leex and yecc output the first compile wrote into `deps/<d>/src`.
  defp second_opts(opts, root, trees) do
    build_path = Path.join(root, "build")

    opts
    |> Keyword.drop([:trees, :trace_dir, :log_file, :mode, :env, :extra_env])
    |> Keyword.merge(
      env: build_path(Keyword.fetch!(opts, :env), build_path, true),
      extra_env: build_path(Keyword.get(opts, :extra_env, []), build_path, false),
      mode: :judge,
      trees: trees,
      trace_dir: Path.join(root, "trace"),
      log_file: Path.join(root, "compile.log"),
      priv_repro: false
    )
  end

  defp build_path(env, path, always?) do
    if always? or List.keymember?(env, "MIX_BUILD_PATH", 0),
      do: List.keystore(env, "MIX_BUILD_PATH", 0, {"MIX_BUILD_PATH", path}),
      else: env
  end

  defp decide(verdict, held, second, digests, second_priv) do
    cond do
      unfinished?(second) ->
        could_not_judge(verdict, "second build did not finish: #{second_problem(second)}", true)

      not second_passed?(second) ->
        second_refused(verdict, second)

      not same_digest?(digests) ->
        could_not_judge(verdict, "the first build changed while the second ran", false)

      true ->
        compare(verdict, held, held.dir, second_priv)
    end
  end

  defp unfinished?(second),
    do: get_in(second, [:observations, "trace_stats", "judge_compile"]) != "finished"

  # A second build held for its own repro counts as passed.
  defp second_passed?(%{status: :pass}), do: true

  defp second_passed?(%{priv_repro: held} = second) when is_map(held),
    do: (get_in(second, [:observations, "problems"]) || []) == [@hold_problem]

  defp second_passed?(_second), do: false

  defp second_refused(verdict, %{reason: reason} = second) do
    if reason == Reasons.could_not_judge(),
      do: could_not_judge(verdict, "second build: #{second_problem(second)}", false),
      else: refuse(verdict, "a second build refused (#{reason})")
  end

  defp second_problem(second) do
    stats = get_in(second, [:observations, "trace_stats"]) || %{}
    problems = get_in(second, [:observations, "problems"]) || []
    Enum.join([stats["tracer_error"] | problems] |> Enum.filter(&is_binary/1), "; ")
  end

  defp same_digest?({{:ok, digest}, {:ok, digest}}), do: true
  defp same_digest?(_digests), do: false

  defp compare(verdict, held, first_priv, second_priv) do
    with {:ok, first} <- tree(first_priv),
         {:ok, second} <- tree(second_priv) do
      {times, other} =
        first
        |> differences(second)
        |> Enum.split_with(&times_only?(&1, first, second, first_priv, second_priv))

      case other do
        [] -> verdict |> pass(held) |> put_tar_times(times)
        [rel | _] -> refuse(verdict, "priv/#{rel} differs between two builds")
      end
    else
      {:error, why} -> could_not_judge(verdict, "priv could not be compared: #{why}", false)
    end
  end

  defp differences(first, second) do
    (Map.keys(first) ++ Map.keys(second))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.filter(&(Map.get(first, &1) != Map.get(second, &1)))
  end

  defp times_only?(rel, first, second, first_priv, second_priv) do
    with {:file, perm, sum_a} <- Map.get(first, rel),
         {:file, ^perm, sum_b} <- Map.get(second, rel),
         {:ok, a} <- read_hashed(Path.join(first_priv, rel), sum_a),
         {:ok, b} <- read_hashed(Path.join(second_priv, rel), sum_b) do
      TarTimes.same?(rel, a, b)
    else
      _ -> false
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_hashed(path, sum) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <-
           File.lstat(path),
         {:ok, bytes} <- File.read(path),
         true <- :crypto.hash(:sha256, bytes) == sum do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  defp put_tar_times(verdict, []), do: verdict

  defp put_tar_times(%{observations: obs} = verdict, rels) do
    obs =
      obs
      |> Map.put("priv_tar_times", Enum.take(rels, 50))
      |> Map.update("trace_stats", %{}, &Map.put(&1, "priv_repro", "same_but_tar_times"))

    %{verdict | observations: obs}
  end

  # `lstat`, so a link is seen as one and refused.
  # sobelow_skip ["Traversal.FileModule"]
  defp tree(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} -> walk(dir, "", {:ok, %{}, 0})
      {:error, :enoent} -> {:ok, %{}}
      {:ok, _other} -> {:error, "priv is not a directory"}
      {:error, why} -> {:error, "priv: #{inspect(why)}"}
    end
    |> case do
      {:ok, tree, _bytes} -> {:ok, tree}
      other -> other
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp walk(root, rel, acc) do
    case File.ls(Path.join(root, rel)) do
      {:ok, names} ->
        names |> Enum.sort() |> Enum.reduce_while(acc, &entry(root, join(rel, &1), &2))

      {:error, why} ->
        {:error, "#{rel}: #{inspect(why)}"}
    end
  end

  defp entry(_root, _rel, {:ok, tree, _bytes}) when map_size(tree) >= @max_entries,
    do: {:halt, {:error, "over #{@max_entries} entries"}}

  # sobelow_skip ["Traversal.FileModule"]
  defp entry(root, rel, {:ok, tree, bytes}) do
    path = Path.join(root, rel)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        {:cont, walk(root, rel, {:ok, Map.put(tree, rel, {:dir, perm(mode)}), bytes})}
        |> halted()

      {:ok, %File.Stat{type: :regular, size: size, mode: mode}}
      when bytes + size <= @max_bytes ->
        file(path, rel, size, mode, tree, bytes)

      {:ok, %File.Stat{type: :regular}} ->
        {:halt, {:error, "over #{@max_bytes} bytes"}}

      {:ok, %File.Stat{type: type}} ->
        {:halt, {:error, "priv/#{rel} is a #{type}"}}

      {:error, why} ->
        {:halt, {:error, "priv/#{rel}: #{inspect(why)}"}}
    end
  end

  defp halted({:cont, {:error, _} = error}), do: {:halt, error}
  defp halted(cont), do: cont

  # A file that grew since `lstat` is not the file that was walked.
  # sobelow_skip ["Traversal.FileModule"]
  defp file(path, rel, size, mode, tree, bytes) do
    case File.open(path, [:read, :raw, :binary], &IO.binread(&1, size + 1)) do
      {:ok, data} when is_binary(data) and byte_size(data) == size ->
        sum = :crypto.hash(:sha256, data)
        {:cont, {:ok, Map.put(tree, rel, {:file, perm(mode), sum}), bytes + size}}

      {:ok, :eof} when size == 0 ->
        {:cont, {:ok, Map.put(tree, rel, {:file, perm(mode), :crypto.hash(:sha256, "")}), bytes}}

      _ ->
        {:halt, {:error, "priv/#{rel} could not be read"}}
    end
  end

  defp perm(mode), do: Bitwise.band(mode, 0o7777)

  defp join("", name), do: name
  defp join(rel, name), do: rel <> "/" <> name

  defp pass(verdict, held) do
    %{verdict | status: :pass, reason: nil, compile_env: held.compile_env}
    |> Map.put(:compile_inputs, held.compile_inputs)
    |> Map.put(:built_priv, held.built_priv)
    |> restore_foreign(held)
    |> Map.delete(:priv_repro)
    |> update_problems(&List.delete(&1, @hold_problem))
    |> put_repro("same")
  end

  defp restore_foreign(verdict, held) do
    if Map.has_key?(verdict, :foreign_priv),
      do: Map.merge(verdict, Map.take(held, [:foreign_priv, :foreign_priv_rule])),
      else: verdict
  end

  defp refuse(verdict, why) do
    %{verdict | status: :skip, reason: Reasons.priv_not_reproduced() <> why}
    |> Map.delete(:priv_repro)
    |> update_problems(&List.delete(&1, @hold_problem))
    |> put_repro("differs")
  end

  defp could_not_judge(verdict, why, transient?) do
    %{verdict | status: :skip, reason: Reasons.could_not_judge()}
    |> Map.delete(:priv_repro)
    |> update_problems(&(List.delete(&1, @hold_problem) ++ [why]))
    |> put_repro(if(transient?, do: "not_finished", else: "not_judged"))
  end

  defp update_problems(%{observations: obs} = verdict, fun),
    do: %{verdict | observations: Map.put(obs, "problems", fun.(obs["problems"] || []))}

  # `"not_finished"` is transient: the portal builds it again.
  defp put_repro(%{observations: obs} = verdict, outcome) do
    stats = Map.put(obs["trace_stats"] || %{}, "priv_repro", outcome)
    %{verdict | observations: Map.put(obs, "trace_stats", stats)}
  end
end
