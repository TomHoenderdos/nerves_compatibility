defmodule NccWorker.BuildCache do
  @moduledoc """
  Cross-run cache of compiled dependency artifacts. Compiling the dependency
  tree is most of a package build, and the same tree is rebuilt for package
  after package; restoring `_build/<target>/lib/<dep>` skips that work. Mix
  accepts a restored dependency because it decides staleness from the lock
  entry and file contents, not mtimes.

  ## Who writes it

  The shared root (`NCC_BUILD_CACHE`, `/build-cache`) is read-only in the
  container, which runs untrusted code. A run-local tier under tmp lets a
  later target of the same run restore what an earlier one compiled.
  Restores try the shared root first. The only thing a run offers the shared
  root is the package under test, as a candidate under `/out/build-cache`
  that `Portal.BuildCache.Promotion` verifies and promotes after the run.

  ## The key

  A dependency may compile differently depending on what else is loadable
  (`jason`'s `Decimal` encoder, Spark DSL extensions), so the key is the
  dependency plus its whole resolved subtree from `mix deps.tree`, not
  `(name, version)`. The worker image is not in the key: the portal mounts a
  per-image directory.

  ## Sharing across targets

  Elixir dependencies compile to the same beams on every Nerves target
  (measured: only `CInf`, `Dbgi` and `Docs` differ, by the `deps_<target>`
  path), and `.mix/compile.elixir_scm` holds no target. So a dependency that
  passes the guard gets `target=any` and one artifact serves every target.
  The guard holds out, failing closed:

    * a native build (`c_src`, `Makefile`, `elixir_make`, `rustler`, rebar
      port specs, ...);
    * a compile-time target read (`Mix.target()`, `MIX_TARGET`), by grep;
    * anything named `nerves*`;
    * anything whose transitive closure fails the above, since a dependency
      can inline values from a target-sensitive one.

  `host` never shares: the generated `config.exs` branches on host vs target.
  Non-host targets share one `target.exs`, so `compile_env` is not guarded.
  A shared artifact's `Dbgi`/`CInf` name the first target's path; nothing in
  the build reads them.

  Two dependencies that declare each other optionally (`jason`, `decimal`)
  compile differently by order, cache or not. The cache pins the first
  promoted variant, which makes the result stable rather than adding variance.
  """

  alias NccWorker.TargetScan

  @cache_env "NCC_BUILD_CACHE"
  @local_root_dir "ncc-build-cache"

  @type entry :: %{
          name: String.t(),
          key: String.t(),
          dir: String.t(),
          shared: boolean(),
          restore?: boolean(),
          inputs: Compatibility.BuildCacheKey.inputs()
        }
  @type plan :: %{root: String.t(), local_root: String.t() | nil, entries: [entry()]}
  @type candidate :: %{String.t() => String.t() | [%{String.t() => String.t()}]}

  @doc """
  Works out which dependency build directories are cacheable and under what key.

  Returns `:disabled` when no cache is mounted, which is the default and leaves
  the build byte-for-byte as it was before this module existed.

  Must run after `mix deps.get` (the lock has to be final) and while nothing
  else is using the project directory: `mix deps.tree --format dot` writes
  `deps_tree.dot` into the project root, so two targets doing this at once would
  race. The callers do it in the serial preparation phase for that reason.

  `opts`:
    * `:exclude` - names to drop from the plan entirely (the generated wrapper
      app, which is not a dependency of anything and is rewritten per package).
    * `:package` - the package under test's name, required. It still gets an
      entry (so its key is computed the same way), but that entry is marked
      `restore?: false`: nothing restores a build of the package under test
      from an earlier run, because that is exactly the package this run is
      supposed to be building and checking.
    * `:local_root` - overrides the run-local tier's directory, for tests.

  When the run-local tier's directory cannot be created the plan has
  `local_root: nil`: no local tier, everything else unchanged.
  """
  @spec plan(String.t(), String.t(), String.t(), String.t(), keyword(), keyword()) ::
          plan() | :disabled
  def plan(project_dir, deps_path, build_path, target, env, opts) do
    with root when is_binary(root) <- cache_root(),
         {:ok, lock} <- read_lock(project_dir),
         {:ok, graph} <- dep_graph(project_dir, env) do
      excluded = MapSet.new(Keyword.get(opts, :exclude, []))
      package = Keyword.fetch!(opts, :package)
      local_root = opts |> Keyword.get(:local_root, default_local_root()) |> local_tier()

      agnostic = agnostic_deps(deps_path, graph, lock, target)

      entries =
        lock
        |> Map.keys()
        |> Enum.reject(&MapSet.member?(excluded, &1))
        |> Enum.map(fn name ->
          closure = closure(graph, name)
          component = target_component(name, closure, target, agnostic)
          inputs = inputs_for(name, component, closure, lock)
          {:ok, key} = Compatibility.BuildCacheKey.key(inputs)

          %{
            name: name,
            key: key,
            dir: Path.join([build_path, "lib", name]),
            shared: component == "any",
            restore?: name != package,
            inputs: inputs
          }
        end)

      %{root: root, local_root: local_root, entries: entries}
    else
      _ -> :disabled
    end
  end

  defp default_local_root, do: Path.join(System.tmp_dir!(), @local_root_dir)

  @doc false
  # A missing local tier is a cache problem, never a build failure.
  # `path` is the fixed default or a test override, never package input.
  # sobelow_skip ["Traversal.FileModule"]
  @spec local_tier(String.t()) :: String.t() | nil
  def local_tier(path) do
    case File.mkdir_p(path) do
      :ok -> path
      {:error, _reason} -> nil
    end
  end

  # `nil` means sharing is off for this target and every key stays target-scoped.
  defp agnostic_deps(_deps_path, _graph, _lock, "host"), do: nil

  defp agnostic_deps(deps_path, graph, lock, _target) do
    graph
    |> Enum.flat_map(fn {from, tos} -> [from | tos] end)
    |> Enum.concat(Map.keys(lock))
    |> Enum.uniq()
    |> Enum.filter(&dep_target_agnostic?(deps_path, &1))
    |> MapSet.new()
  end

  # Not proven safe means not shared.
  defp target_component(_name, _closure, target, nil), do: target

  defp target_component(name, closure, target, agnostic) do
    if MapSet.member?(agnostic, name) and Enum.all?(closure, &MapSet.member?(agnostic, &1)) do
      "any"
    else
      target
    end
  end

  @doc """
  Copies every restorable cached dependency build into place.

  Skips the package under test (`restore?: false`): nothing restores a build
  of the package this run exists to check. For the rest, prefers the shared
  root, falling back to the run-local tier a target earlier in this same run
  may have stored into (see `store/2`).

  Also skips a dependency whose build directory already exists: this runs
  before the compile, so anything already there was put there by
  `mix deps.get` and is not ours to overwrite.

  Returns `{restored, total}` for reporting. A copy that fails is not an error
  worth failing the build over. The compiler simply rebuilds that dependency.
  """
  @spec restore(plan() | :disabled) :: {non_neg_integer(), non_neg_integer()}
  def restore(:disabled), do: {0, 0}

  def restore(%{root: root, entries: entries} = plan) do
    local_root = Map.get(plan, :local_root)

    restored =
      Enum.count(entries, fn %{key: key, dir: dir} = entry ->
        Map.get(entry, :restore?, true) and not File.dir?(dir) and
          case cache_source(root, local_root, key) do
            nil -> false
            source -> copy_tree(source, dir) == :ok
          end
      end)

    {restored, length(entries)}
  end

  @doc """
  Counts the target-independent entries present in neither tier, leaving out
  the package under test (`restore?: false`), which is never restored from
  either.

  Each of these is compiled by every target that cannot restore it, so this is
  the work that building one target first, and letting the rest restore what it
  stored, would save.
  """
  @spec missing_shared(plan() | :disabled) :: non_neg_integer()
  def missing_shared(:disabled), do: 0

  def missing_shared(%{root: root, entries: entries} = plan) do
    local_root = Map.get(plan, :local_root)

    Enum.count(entries, fn entry ->
      Map.get(entry, :shared, false) and Map.get(entry, :restore?, true) and
        is_nil(cache_source(root, local_root, entry.key))
    end)
  end

  defp cache_source(root, local_root, key) do
    shared = Path.join(root, key)

    cond do
      File.dir?(shared) ->
        shared

      is_binary(local_root) and File.dir?(Path.join(local_root, key)) ->
        Path.join(local_root, key)

      true ->
        nil
    end
  end

  @doc """
  Stores what a successful build compiled: the package under test as a
  candidate for the host to promote, everything else into the run-local tier.

  The cache root is read-only inside the build container: a candidate is never
  written there directly. Only the package under test (`restore?: false`)
  produces a candidate at all, written under `out_root` for the host-side
  `Portal.BuildCache.Promotion` to verify (by recomputing the key) and promote
  into the shared cache. Everything else this run compiled (`restore?: true`)
  goes into the run-local tier instead, so a later target in the same run can
  restore it without ever compiling it twice, and skips entries the cache
  already holds in either tier.

  Written to a temporary directory and moved into place, so a reader never sees
  a half-copied entry and two workers racing on the same key both end up with a
  complete one. Only ever called for a successful build: a failed one can leave
  a dependency directory that Mix abandoned partway through.
  """
  @spec store(plan() | :disabled, String.t()) :: [candidate()]
  def store(:disabled, _out_root), do: []

  def store(%{root: root, entries: entries} = plan, out_root) do
    local_root = Map.get(plan, :local_root)

    Enum.flat_map(entries, &store_one(&1, root, local_root, out_root))
  end

  defp store_one(%{dir: dir} = entry, root, local_root, out_root) do
    cond do
      not File.dir?(dir) -> []
      Map.get(entry, :restore?, true) -> store_shared(entry, root, local_root)
      true -> store_candidate(entry, out_root)
    end
  end

  defp store_shared(%{key: key, dir: dir}, root, local_root) do
    if is_binary(local_root) and is_nil(cache_source(root, local_root, key)) do
      store_entry(dir, Path.join(local_root, key))
    end

    []
  end

  # out_root is the worker's own output mount; never package-controlled.
  # sobelow_skip ["Traversal.FileModule"]
  defp store_candidate(%{key: key, dir: dir} = entry, out_root) do
    with :ok <- File.mkdir_p(out_root),
         true <- store_entry(dir, Path.join(out_root, key)) do
      [candidate_for(entry)]
    else
      _ -> []
    end
  end

  defp candidate_for(%{key: key, inputs: inputs}) do
    %{
      "key" => key,
      "dep" => inputs.dep,
      "dep_lock" => inputs.dep_lock,
      "target" => inputs.target,
      "elixir" => inputs.elixir,
      "otp" => inputs.otp,
      "closure" =>
        Enum.map(inputs.closure, fn {name, lock} -> %{"name" => name, "lock" => lock} end)
    }
  end

  # The destination is a `plan/6` key under the local tier or the out dir.
  # sobelow_skip ["Traversal.FileModule"]
  defp store_entry(dir, target) do
    staging = target <> ".tmp." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    with :ok <- copy_tree(dir, staging),
         :ok <- File.rename(staging, target) do
      true
    else
      _ ->
        File.rm_rf(staging)
        false
    end
  end

  # `cp -a` keeps permissions and symlinks and is one process, not one call per file.
  # Worker build/cache trees only; the container is the package-code boundary.
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_tree(source, dest) do
    with :ok <- File.mkdir_p(dest),
         {_, 0} <- System.cmd("cp", ["-a", Path.join(source, "."), dest], stderr_to_stdout: true) do
      :ok
    else
      _ ->
        File.rm_rf(dest)
        :error
    end
  end

  defp cache_root do
    case System.get_env(@cache_env) do
      root when is_binary(root) and root != "" ->
        if File.dir?(root), do: root, else: nil

      _ ->
        nil
    end
  end

  # Evaluated as Mix does, inside the disposable container after deps.get has
  # already run package code. Never call this on the portal host.
  # sobelow_skip ["RCE.CodeModule"]
  defp read_lock(project_dir) do
    path = Path.join(project_dir, "mix.lock")

    if File.regular?(path) do
      {lock, _bindings} = Code.eval_file(path)

      {:ok,
       lock
       |> Enum.flat_map(fn
         {name, {:hex, _app, version, checksum, _managers, _deps, _repo, outer}} ->
           [{to_string(name), "#{version} #{checksum} #{outer}"}]

         {name, {:hex, _app, version, checksum, _managers, _deps, _repo}} ->
           [{to_string(name), "#{version} #{checksum}"}]

         _other ->
           []
       end)
       |> Map.new()}
    else
      :error
    end
  rescue
    _ -> :error
  end

  # deps_tree.dot is a fixed filename in the generated worker project.
  # sobelow_skip ["Traversal.FileModule"]
  @doc false
  def dep_graph(project_dir, env) do
    dot_file = Path.join(project_dir, "deps_tree.dot")

    try do
      case System.cmd("mix", ["deps.tree", "--format", "dot"],
             cd: project_dir,
             env: env,
             stderr_to_stdout: true
           ) do
        {_, 0} -> {:ok, parse_dot(File.read!(dot_file))}
        _ -> :error
      end
    rescue
      _ -> :error
    after
      File.rm(dot_file)
    end
  end

  defp parse_dot(contents) do
    ~r/"([^"]+)"\s*->\s*"([^"]+)"/
    |> Regex.scan(contents)
    |> Enum.reduce(%{}, fn [_, from, to], graph ->
      Map.update(graph, from, [to], &[to | &1])
    end)
  end

  # The graph, not the lock: optional deps a sibling satisfied are edges here.
  # Cycles are real (`jason` and `decimal`).
  @doc false
  def closure(graph, name) do
    graph
    |> reachable(Map.get(graph, name, []), MapSet.new([name]))
    |> MapSet.delete(name)
  end

  defp reachable(_graph, [], visited), do: visited

  defp reachable(graph, [node | rest], visited) do
    if MapSet.member?(visited, node) do
      reachable(graph, rest, visited)
    else
      reachable(graph, Map.get(graph, node, []) ++ rest, MapSet.put(visited, node))
    end
  end

  @native_dirs ~w(c_src native zig_src go_src)
  @native_files ~w(Makefile Makefile.win GNUmakefile CMakeLists.txt build.zig Cargo.toml)
  @native_deps ~w(elixir_make rustler rustler_precompiled zigler cc_precompiler)
  @rebar_native ~w(port_specs port_env)

  # For the dependency alone; the caller applies it across the closure. Fails
  # closed: an unreadable dependency is target-specific, which costs a cache hit.
  @doc false
  @spec dep_target_agnostic?(String.t(), String.t()) :: boolean()
  def dep_target_agnostic?(deps_path, name) do
    dir = Path.join(deps_path, name)

    File.dir?(dir) and not String.starts_with?(name, "nerves") and not native?(dir) and
      not reads_target?(dir)
  end

  defp native?(dir), do: native_build?(dir, :rule1)

  # Shared by rule 1 (cache keys) and rule 2 (judge). Rule 2 counts a tool
  # name only as a whole word (`rustler_crates:` is not rustler). Rule 1 keeps
  # the substring match so cache keys do not move.
  defp native_build?(dir, rule, tools \\ @native_deps) do
    mix_exs = Path.join(dir, "mix.exs")

    Enum.any?(@native_dirs, &File.dir?(Path.join(dir, &1))) or
      (rule == :rule1 and Enum.any?(@native_files, &File.regular?(Path.join(dir, &1)))) or
      native_tool_named?(mix_exs, rule, tools) or
      mentions?(Path.join(dir, "rebar.config"), @rebar_native)
  end

  defp native_tool_named?(mix_exs, :rule1, _tools), do: mentions?(mix_exs, @native_deps)

  defp native_tool_named?(mix_exs, :rule2, tools),
    do: tools != [] and mentions_regex?(mix_exs, native_deps_word(tools))

  # Escaped literals with no quantifier, so no catastrophic backtracking.
  # sobelow_skip ["DOS.Regex"]
  defp native_deps_word(tools) do
    names = Enum.map_join(tools, "|", &Regex.escape/1)
    Regex.compile!("(?<!\\w)(?:" <> names <> ")(?!\\w)")
  end

  # Rule 2, the judge's (`NccWorker.NativeBuild`); `apps/ncc_worker/README.md`
  # documents each option. Native build files count only for a manager other
  # than mix or rebar3; the cache keys keep `dep_target_agnostic?/2`.
  #
  #   * `own: true` (package under test): its own name leaves the tool grep,
  #     and only text that can run at compile time is scanned (`TargetScan`).
  #   * `docs: false`: a target read in a doc file does not count.
  #   * `native: :trace` (reviewed native release, with `own: true`): the
  #     clean trace replaces the native heuristics. Rebar port keys are inert
  #     only while `NccWorker.Portability.Rebar` refuses port plugins and hooks.
  #   * `native_side: true`: `function_exported` checks and a bare `alias Mix`
  #     are no target read; for the own package, tools named only as dep
  #     tuples are not its native build, and `.erl` text is skipped unless it
  #     has a parse or core transform.
  @doc false
  @spec dep_target_agnostic_rule2?(String.t(), String.t(), String.t() | nil, keyword()) ::
          boolean()
  def dep_target_agnostic_rule2?(deps_path, name, manager, opts \\ []) do
    dir = Path.join(deps_path, name)
    own? = Keyword.get(opts, :own) == true
    side? = Keyword.get(opts, :native_side) == true
    pattern = if side?, do: :side, else: target_read_pattern_rule2()

    File.dir?(dir) and not String.starts_with?(name, "nerves") and
      not (native_heuristics?(own?, dir, opts) and
             native_rule2?(dir, manager, rule2_tools(dir, name, own?, side?))) and
      not reads_target?(dir, pattern, rule2_scan(dir, opts, own?, side?), opts)
  end

  # A package naming Mix project state keeps its heuristics even under `:trace`.
  defp native_heuristics?(true, dir, opts),
    do: Keyword.get(opts, :native) != :trace or names_mix_state?(dir, opts)

  defp native_heuristics?(_own?, _dir, _opts), do: true

  # Build paths name the target (`_build/rpi4_prod`) and Mix hands them out
  # through functions the trace cannot all see, so a native step gated on one
  # is gated on the target. `use Mix.Project` is no such mention.
  @mix_state_text ~r/\bMix\s*\.\s*(?:Project\s*\.|ProjectStack\b|Dep\b|State\b)|\b(?:import|alias)\s*\(?\s*:?["']?(?:Elixir\.)?Mix\s*\.\s*Project\b|["']Elixir\.Mix\.(?:Project|ProjectStack|Dep|State)\b|\b(?:deps_app_path|deps_build_path|consolidation_path|build_path|app_path|compile_path|manifest_path|deps_config|deps_paths?)\b/

  defp names_mix_state?(dir, opts),
    do: reads_target?(dir, @mix_state_text, :code, opts, ["Mix", "_path", "deps_config"])

  defp rule2_tools(dir, name, true, true),
    do: (@native_deps -- [name]) -- dependency_only_tools(Path.join(dir, "mix.exs"))

  defp rule2_tools(dir, name, true, false),
    do: (@native_deps -- [name]) -- optional_only_tools(Path.join(dir, "mix.exs"))

  defp rule2_tools(_dir, _name, false, _side?), do: @native_deps

  defp rule2_scan(dir, opts, own?, side?) do
    cond do
      own? and side? and not transforms?(dir) -> :compile_time_elixir
      own? -> :compile_time
      Keyword.get(opts, :docs) == false -> :code
      true -> :whole
    end
  end

  # Tools named only as optional deps (`{:rustler, ..., optional: true}`);
  # any other mention, or an unparsable file, keeps the tool. The optional
  # dep itself is judged where it is in a closure.
  defp optional_only_tools(mix_exs), do: only_dep_tools(mix_exs, &optional?/1)

  defp dependency_only_tools(mix_exs), do: only_dep_tools(mix_exs, fn _opts -> true end)

  # sobelow_skip ["Traversal.FileModule"]
  defp only_dep_tools(mix_exs, counts?) do
    with {:ok, source} <- File.read(mix_exs),
         {:ok, ast} <- Code.string_to_quoted(source, emit_warnings: false) do
      counted = dep_counts(ast, counts?)

      Enum.filter(@native_deps, fn tool ->
        mentions = length(Regex.scan(native_deps_word([tool]), source))
        mentions > 0 and mentions == Map.get(counted, tool, 0)
      end)
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp dep_counts(ast, counts?) do
    {_ast, counts} =
      Macro.prewalk(ast, %{}, fn
        {:{}, _, [app, _req, opts]} = node, acc when is_atom(app) ->
          {node, count(acc, app, opts, counts?)}

        {app, opts} = node, acc when is_atom(app) and is_list(opts) ->
          {node, count(acc, app, opts, counts?)}

        {app, req} = node, acc when is_atom(app) and is_binary(req) ->
          {node, count(acc, app, [], counts?)}

        node, acc ->
          {node, acc}
      end)

    counts
  end

  defp count(acc, app, opts, counts?) do
    if Keyword.keyword?(opts) and counts?.(opts),
      do: Map.update(acc, Atom.to_string(app), 1, &(&1 + 1)),
      else: acc
  end

  defp optional?(opts), do: Keyword.get(opts, :optional) == true

  # A transform runs code at compile time, and a non-OTP `-include_lib`
  # header can name one the package's text never does. Grep failure counts.
  defp transforms?(dir) do
    excludes = Enum.map(~w(.git _build node_modules), &"--exclude-dir=#{&1}")
    args = ["-r", "-I", "-F", "--exclude=*.beam"] ++ excludes

    named? =
      grep_listed?(["-l" | args] ++ ["-e", "parse_transform", "-e", "core_transform", "--", dir])

    named? or foreign_include?(["-h", "-o", "-E" | args -- ["-F"]], dir)
  rescue
    _ -> true
  end

  defp grep_listed?(args) do
    case System.cmd("grep", args, stderr_to_stdout: true) do
      {_, 1} -> false
      _ -> true
    end
  end

  # OTP headers bring only OTP's transforms (`ms_transform`, `qlc`), which
  # read no Mix state. Names compare as strings: no atom is made.
  defp foreign_include?(args, dir) do
    case System.cmd("grep", args ++ ["-e", "include_lib[^)]*", "--", dir], stderr_to_stdout: true) do
      {_, 1} ->
        false

      {output, 0} ->
        otp = otp_apps()
        output |> String.split("\n", trim: true) |> Enum.any?(&foreign_app?(&1, otp))

      _ ->
        true
    end
  end

  defp foreign_app?(match, otp) do
    case Regex.run(~r/\Ainclude_lib\s*\(\s*"([A-Za-z0-9_]+)\//, match) do
      [_, app] -> not MapSet.member?(otp, app)
      _ -> true
    end
  end

  defp otp_apps do
    [:code.root_dir() |> List.to_string(), "lib", "*"]
    |> Path.join()
    |> Path.wildcard()
    |> MapSet.new(&(&1 |> Path.basename() |> String.replace(~r/-[^-]*\z/, "")))
  end

  @doc false
  @spec native_build_files?(String.t(), String.t() | nil) :: boolean()
  def native_build_files?(dir, manager),
    do:
      manager not in ["mix", "rebar3"] and
        Enum.any?(@native_files, &File.regular?(Path.join(dir, &1)))

  defp native_rule2?(dir, manager, tools),
    do: native_build?(dir, :rule2, tools) or native_build_files?(dir, manager)

  # Read-only inspection of mix.exs/rebar.config in the worker dependency tree.
  # sobelow_skip ["Traversal.FileModule"]
  defp mentions?(path, needles) do
    case File.read(path) do
      {:ok, contents} -> Enum.any?(needles, &String.contains?(contents, &1))
      _ -> false
    end
  end

  # An unreadable existing file counts as a mention.
  # sobelow_skip ["Traversal.FileModule"]
  defp mentions_regex?(path, regex) do
    case File.read(path) do
      {:ok, contents} -> match_or_error?(regex, contents)
      {:error, :enoent} -> false
      {:error, _} -> true
    end
  end

  @os_needles [":os.type(", "os:type(", "system_architecture"]

  # Fails closed on grep errors and on any `rebar.config.script`, which can
  # add a `platform_define` no grep of the files on disk will see.
  @doc false
  @spec os_agnostic?(String.t()) :: :ok | {:error, {String.t(), String.t()}}
  def os_agnostic?(dir) do
    cond do
      # grep with --include exits 1 for a missing path, which reads as no match.
      not File.dir?(dir) ->
        {:error, {".", "grep failed"}}

      mentions?(Path.join(dir, "rebar.config"), ["platform_define"]) ->
        {:error, {"rebar.config", "platform_define"}}

      File.exists?(Path.join(dir, "rebar.config.script")) ->
        {:error, {"rebar.config.script", "present"}}

      true ->
        grep_os_needles(dir)
    end
  end

  defp grep_os_needles(dir) do
    includes = Enum.map(~w(*.ex *.exs *.erl *.hrl *.src), &"--include=#{&1}")
    needles = Enum.flat_map(@os_needles, &["-e", &1])
    args = ["-r", "-o", "-F", "--null"] ++ includes ++ needles ++ ["--", dir]

    case System.cmd("grep", args, stderr_to_stdout: true) do
      {_, 1} -> :ok
      {output, 0} -> first_match(output, dir)
      _ -> {:error, {".", "grep failed"}}
    end
  rescue
    _ -> {:error, {".", "grep failed"}}
  end

  # `--null` because a needle (`os:type(`) contains a colon.
  defp first_match(output, dir) do
    match =
      output
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split(&1, <<0>>, parts: 2))
      |> Enum.filter(&match?([_, _], &1))
      |> Enum.sort()
      |> List.first()

    case match do
      [file, needle] -> {:error, {Path.relative_to(file, dir), needle}}
      nil -> {:error, {".", "grep failed"}}
    end
  end

  # Any Elixir or Erlang spelling of a target read, plus anything that lets a
  # later call drop the `Mix` name (import, alias, the atom, a variable).
  # Erring towards a match only costs a cache hit or a precompiled build.
  defp target_read_pattern,
    do:
      ~r/Mix['"]?\s*[.:,]\s*\[?\s*:?['"]?target(?!\w)|MIX_TARGET|\b(?:import|alias)\b\s*\(?\s*:?['"]?(?:Elixir\.)?Mix\b(?![.\w])|['"]Elixir\.Mix['"](?!\.)|\b\w+\s*=\s*Mix\b(?![.\w])/

  # `x = Mix in ...` is no binding (erlang.mk prose). Rule 1 keeps the old
  # pattern so the cache keys do not move.
  defp target_read_pattern_rule2,
    do:
      ~r/Mix['"]?\s*[.:,]\s*\[?\s*:?['"]?target(?!\w)|MIX_TARGET|\b(?:import|alias)\b\s*\(?\s*:?['"]?(?:Elixir\.)?Mix\b(?![.\w])|['"]Elixir\.Mix['"](?!\.)|\b\w+\s*=\s*Mix\b(?![.\w])(?![ \t]+in\b)/

  # `alias Mix` counts only with options (`as:`).
  defp target_read_pattern_side,
    do:
      ~r/Mix['"]?\s*[.:,]\s*\[?\s*:?['"]?target(?!\w)|MIX_TARGET|\bimport\b\s*\(?\s*:?['"]?(?:Elixir\.)?Mix\b(?![.\w])|\balias\b\s*\(?\s*:?['"]?(?:Elixir\.)?Mix\b(?![.\w])['"]?\s*,|['"]Elixir\.Mix['"](?!\.)|\b\w+\s*=\s*Mix\b(?![.\w])(?![ \t]+in\b)/

  @function_exported ~r/\berlang\s*:\s*function_exported\s*\(\s*'Elixir\.Mix'\s*,\s*(?!'?target'?\s*,)(?:[a-z]\w*|'[^'\\\n]*')\s*,\s*\d+\s*\)/

  # Larger files count as a target read without being read.
  @target_scan_max_bytes 4 * 1024 * 1024
  # The package's own big files are scanned in a bounded process; a file past
  # the cap, the time or the heap counts as a target read.
  @own_scan_max_bytes 64 * 1024 * 1024
  @big_scan_timeout_ms 10_000
  @big_scan_budget_ms 60_000
  @big_scan_heap_bytes 1024 * 1024 * 1024

  # grep pre-filters; the regex then spans lines where grep cannot. Any error
  # counts as a match, so the dependency stays target-scoped.
  defp reads_target?(
         dir,
         pattern \\ target_read_pattern(),
         scan \\ :whole,
         opts \\ [],
         needles \\ nil
       ) do
    excludes = Enum.map(~w(.git _build node_modules), &"--exclude-dir=#{&1}")
    case_flag = if needles, do: [], else: ["-i"]
    args = ["-r", "-l", "-I"] ++ case_flag ++ ["-F", "--null", "--exclude=*.beam"] ++ excludes
    needle_args = Enum.flat_map(needles || ["target", "mix"], &["-e", &1])
    args = args ++ needle_args ++ ["--", dir]

    case System.cmd("grep", args, stderr_to_stdout: true) do
      {_, 1} ->
        false

      {output, 0} ->
        limits = scan_limits(scan, opts)

        output
        |> String.split(<<0>>, trim: true)
        |> Enum.any?(&target_read?(&1, pattern, scan, limits))

      _ ->
        true
    end
  rescue
    _ -> true
  end

  defp scan_limits(scan, opts) do
    %{
      cap: if(scan == :whole, do: @target_scan_max_bytes, else: @own_scan_max_bytes),
      timeout_ms: Keyword.get(opts, :scan_timeout_ms, @big_scan_timeout_ms),
      deadline: now_ms() + Keyword.get(opts, :scan_budget_ms, @big_scan_budget_ms),
      heap_bytes: Keyword.get(opts, :scan_heap_bytes, @big_scan_heap_bytes),
      hook: Keyword.get(opts, :scan_hook)
    }
  end

  defp target_read?(file, pattern, scan, limits) do
    if skipped?(scan, file), do: false, else: sized_match?(file, pattern, scan, limits)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp sized_match?(file, pattern, scan, limits) do
    case File.stat(file) do
      {:ok, %File.Stat{size: size}} when size <= @target_scan_max_bytes ->
        read_match?(file, pattern, scan)

      {:ok, %File.Stat{size: size}} when size <= limits.cap ->
        bounded_match?(file, pattern, scan, limits)

      _ ->
        true
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_match?(file, pattern, scan) do
    case File.read(file) do
      {:ok, contents} -> scanned_match?(pattern, scanned(scan, file, contents))
      _ -> true
    end
  end

  defp bounded_match?(file, pattern, scan, limits) do
    timeout = min(limits.timeout_ms, limits.deadline - now_ms())

    if timeout <= 0 do
      true
    else
      {pid, ref} =
        spawn_monitor(fn ->
          cap_heap(limits.heap_bytes)
          if limits.hook, do: limits.hook.()
          exit({:scanned, read_match?(file, pattern, scan)})
        end)

      receive do
        {:DOWN, ^ref, :process, ^pid, {:scanned, match?}} -> match? != false
        {:DOWN, ^ref, :process, ^pid, _other} -> true
      after
        timeout ->
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _} -> true
          end
      end
    end
  end

  # The file and regex copies are off-heap binaries, so count them too.
  defp cap_heap(bytes) do
    words = div(bytes, :erlang.system_info(:wordsize))

    Process.flag(:max_heap_size, %{
      size: words,
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    })
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp skipped?(:whole, _file), do: false
  defp skipped?(:code, file), do: TargetScan.doc_file?(file)
  defp skipped?(:compile_time, file), do: TargetScan.skipped?(file)
  defp skipped?(:compile_time_elixir, file), do: TargetScan.skipped?(file, erlang: :runtime)

  defp scanned(:whole, _file, contents), do: contents
  defp scanned(:code, file, contents), do: if(TargetScan.doc_file?(file), do: nil, else: contents)
  defp scanned(:compile_time, file, contents), do: TargetScan.scanned(file, contents)

  defp scanned(:compile_time_elixir, file, contents),
    do: TargetScan.scanned(file, contents, erlang: :runtime)

  defp scanned_match?(_pattern, nil), do: false

  defp scanned_match?(:side, text) do
    match_or_error?(target_read_pattern_side(), Regex.replace(@function_exported, text, " "))
  rescue
    _ -> true
  end

  defp scanned_match?(pattern, text), do: match_or_error?(pattern, text)

  # `Regex.match?/2` reads an engine limit error as no match, which would pass
  # a dependency nobody checked; here it counts as a match.
  @doc false
  @spec match_or_error?(Regex.t(), binary()) :: boolean()
  def match_or_error?(%Regex{} = regex, subject) when is_binary(subject) do
    opts = Regex.opts(regex) ++ [:report_errors, {:capture, :none}]
    :re.run(subject, Regex.source(regex), opts) != :nomatch
  rescue
    _ -> true
  end

  @doc false
  def key_for(name, target, closure, lock) do
    {:ok, key} = name |> inputs_for(target, closure, lock) |> Compatibility.BuildCacheKey.key()
    key
  end

  # Built once so an entry and its key cannot drift apart.
  @spec inputs_for(String.t(), String.t(), MapSet.t() | [String.t()], map()) ::
          Compatibility.BuildCacheKey.inputs()
  defp inputs_for(name, component, closure, lock) do
    %{
      elixir: System.version(),
      otp: to_string(:erlang.system_info(:otp_release)),
      target: component,
      dep: name,
      dep_lock: Map.get(lock, name, "unlocked"),
      closure: Enum.map(closure, &{&1, Map.get(lock, &1, "unlocked")})
    }
  end
end
