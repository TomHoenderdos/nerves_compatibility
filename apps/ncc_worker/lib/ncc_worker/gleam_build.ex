defmodule NccWorker.GleamBuild do
  @moduledoc """
  The toolchain build of a Gleam package (`NCC_INPUT.judge.gleam`), made
  the way Mix builds a Gleam dependency once it has a `:gleam` manager
  (elixir-lang/elixir#14262, Elixir 1.22): one `gleam compile-package` per
  closure package, dependencies first, with Mix's argv (`argv/2`), the
  dependency's dir as cwd, `ERL_LIBS` at the build lib, and the image's
  pinned gleam, whose release becomes the build's compile input
  (`Compatibility.Gleam.compile_input/1`). That build of lustre 5.7.1's
  closure equals the one Mix at that PR's head makes in every beam chunk
  but `CInf`, `Dbgi`, `Docs` and `Line`, and its `.app` files byte for byte.

  A gleam compile runs no package code: Gleam has no macros and no build
  scripts, and the gleam binary reads no host value that reaches its code.
  Two things in a closure could run code at compile time, and both refuse:
  Elixir FFI (`src/**/*.ex`, compiled by Elixir's compiler, macros and
  all) and an Erlang FFI file or header that names a parse or core
  transform. The closure must be Gleam packages only (`NccWorker.Gleam`),
  each tree exactly its checksum-verified Hex tarball. Mix 1.20 fetches
  only the top-level Gleam dependency, so the rest of the locked closure is
  declared at its locked version and fetched first.

  The closure is then built a second time in another root
  (`second_root/1`), with another `HOME` and one scheduler, and every beam
  must be the first one's in every chunk but those four metadata chunks,
  each `.app` and `include/` file byte for byte. A host value, a path, a
  scheduler count or a time that reaches the code makes the two differ.
  Gleam's `_gleam_artefacts` (module caches holding the source path and
  mtimes) are not compared and not served.

  `compile/4` returns `{:ok, %{host: host, verdict: verdict}}` for a build to
  judge as any other (`verdict` a pass with manager `"gleam"`), `{:ok,
  %{gleam_skip: reason, observations: map}}` for a refusal, or `{:error,
  reason}` for a worker failure (no usable gleam, an unreadable lock).
  """

  alias Compatibility.Gleam, as: Reasons
  alias NccWorker.{DepsLock, Gleam, Portability, Project}

  @timeout_sec 300
  @max_beam_bytes 256 * 1024 * 1024
  @metadata_chunks ["CInf", "Dbgi", "Docs", "Line"]
  @transforms ~r/\b(?:parse_transform|core_transform)\b/
  @unset ~w(ERL_COMPILER_OPTIONS ERL_FLAGS ERL_ZFLAGS GLEAM_LOG GLEAM_LOG_NOCOLOUR FORCE_COLOR)

  @doc "The argv Mix's `:gleam` manager runs for the dependency in `dest`, building into `lib`."
  @spec argv(String.t(), String.t()) :: [String.t()]
  def argv(dest, lib) do
    out = Path.join(lib, Path.basename(dest))

    [
      "compile-package",
      "--no-dev",
      "--target",
      "erlang",
      "--package",
      dest,
      "--out",
      out,
      "--lib",
      lib
    ]
  end

  @doc "The root of the second build of `project_dir`'s closure, removed when the build is done."
  @spec second_root(String.t()) :: String.t()
  def second_root(project_dir),
    do: Path.join(Path.dirname(project_dir), "gleam-second-build-root/proj")

  @doc """
  Builds and judges the Gleam package `package` in `project_dir` (see the
  moduledoc). `opts`: `env:` the host env the commands extend, `deps_get:`
  (`Project.run_deps_get/2`'s shape), and for tests `gleam:` (a
  `(args, cmd_opts) -> {output, status}` stand-in for the binary) and
  `trees:` (a `project_dir -> trees` stand-in for the tree snapshot).
  """
  @spec compile(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def compile(project_dir, package, paths, opts) do
    gleam = Keyword.get(opts, :gleam, &run_gleam/2)

    with {:ok, version} <- version(gleam),
         {:ok, lock} <- lock(project_dir),
         {:ok, lock} <- fetch(project_dir, package, lock, opts) do
      order = order(lock, package)
      observations = observations(version, order)

      case refusal(project_dir, lock, order, opts) do
        nil -> build(project_dir, order, gleam, version, paths, observations, opts)
        reason -> {:ok, %{gleam_skip: reason, observations: observations}}
      end
    end
  end

  defp version(gleam) do
    {output, status} = gleam.(["--version"], [])

    with 0 <- status, {:ok, version} <- Reasons.parse_version(output) do
      {:ok, version}
    else
      _ -> {:error, {:gleam_unavailable, String.slice(output, 0, 200)}}
    end
  end

  defp lock(project_dir) do
    case DepsLock.lock(project_dir) do
      {:ok, lock} when is_map(lock) -> {:ok, lock}
      _ -> {:error, :gleam_lock_unreadable}
    end
  end

  # The locked closure apps Mix did not fetch, declared at their locked
  # versions and fetched with one `deps.get`; the lock is read again after.
  # sobelow_skip ["Traversal.FileModule"]
  defp fetch(project_dir, package, lock, opts) do
    missing =
      for app <- closure(lock, package),
          not File.dir?(Path.join([project_dir, "deps", app])),
          {:hex, hex, version, _, _, _, _, _} <- [lock[app]],
          do: %{"name" => app, "hex" => Atom.to_string(hex), "version" => version}

    if missing == [] do
      {:ok, lock}
    else
      deps_get = Keyword.get(opts, :deps_get, &Project.run_deps_get/2)
      mix_exs = Path.join(project_dir, "mix.exs")

      with {:ok, content} <- File.read(mix_exs),
           {:ok, content} <- Project.inject_pins(content, missing),
           :ok <- File.write(mix_exs, content),
           :ok <- deps_get.(project_dir, Keyword.get(opts, :env, [])) do
        lock(project_dir)
      end
    end
  end

  # The package and every lock entry it reaches, by app name.
  defp closure(lock, package), do: lock |> graph() |> reach([package], MapSet.new())

  defp reach(_graph, [], seen), do: seen

  defp reach(graph, [app | rest], seen) do
    if MapSet.member?(seen, app),
      do: reach(graph, rest, seen),
      else: reach(graph, Map.get(graph, app, []) ++ rest, MapSet.put(seen, app))
  end

  defp graph(lock) do
    Map.new(lock, fn {app, entry} ->
      deps = for {dep, _req, _opts} <- lock_deps(entry), key = Atom.to_string(dep), do: key
      {app, Enum.filter(deps, &Map.has_key?(lock, &1))}
    end)
  end

  defp lock_deps({:hex, _, _, _, _, deps, _, _}) when is_list(deps), do: deps
  defp lock_deps(_entry), do: []

  # The closure in build order: every app after the apps it depends on,
  # ties by name.
  defp order(lock, package) do
    graph = graph(lock)
    closure = closure(lock, package)
    sort(Enum.sort(closure), Map.take(graph, MapSet.to_list(closure)), [])
  end

  defp sort([], _graph, done), do: Enum.reverse(done)

  defp sort(pending, graph, done) do
    ready = Enum.filter(pending, fn app -> Enum.all?(graph[app], &(&1 in done)) end)

    case ready do
      # A cycle (Hex resolves none): the rest in name order.
      [] -> Enum.reverse(done) ++ pending
      [app | _] -> sort(List.delete(pending, app), graph, [app | done])
    end
  end

  defp refusal(project_dir, lock, order, opts) do
    trees = Keyword.get(opts, :trees, &default_trees/1)

    Enum.find_value(order, fn app ->
      unless Gleam.gleam_dep?(project_dir, app, lock[app]), do: Reasons.mixed(app)
    end) ||
      Enum.find_value(order, &source_refusal(project_dir, &1)) ||
      tree_refusal(trees.(project_dir), order)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp source_refusal(project_dir, app) do
    dir = Path.join([project_dir, "deps", app])

    cond do
      Path.wildcard(Path.join(dir, "src/**/*.{ex,exs}")) != [] ->
        Reasons.elixir(app)

      file = Enum.find(erlang_files(dir), &(File.read!(&1) =~ @transforms)) ->
        Reasons.transform(app, Path.relative_to(file, dir))

      true ->
        nil
    end
  end

  defp erlang_files(dir), do: Enum.sort(Path.wildcard(Path.join(dir, "**/*.{erl,hrl}")))

  defp tree_refusal(trees, order) do
    Enum.find_value(order, fn app ->
      case Map.get(trees, app) do
        {:ok, _members} -> nil
        {:differs, detail} -> Compatibility.Portability.tree_differs() <> "#{app} (#{detail})"
        {:unverified, why} -> Reasons.unverified(app, why)
        nil -> Reasons.unverified(app, "not checked")
      end
    end)
  end

  defp default_trees(project_dir) do
    Portability.tree_snapshot(project_dir,
      releases: Portability.lock_snapshot(project_dir),
      hex_home: System.get_env("HEX_HOME")
    )
  end

  defp build(project_dir, order, gleam, version, paths, observations, opts) do
    env = Keyword.get(opts, :env, [])
    {first_ms, first} = timed(fn -> build_root(project_dir, order, gleam, env, [], paths) end)

    case first do
      :ok ->
        root = second_root(project_dir)

        try do
          {second_ms, second} =
            timed(fn -> second_build(project_dir, root, order, gleam, env) end)

          stats = %{"build_ms" => first_ms, "second_build_ms" => second_ms}
          observations = update_in(observations["gleam"], &Map.merge(&1, stats))
          judged(second, project_dir, root, order, version, observations)
        after
          File.rm_rf(Path.dirname(root))
        end

      {:fail, app, status, output} ->
        {:ok,
         %{
           host: %{
             status: :fail,
             error: "gleam compile-package of #{app} exited with code #{status}",
             log_tail: String.slice(output, -4000, 4000)
           },
           verdict: nil
         }}
    end
  end

  defp judged({:fail, app, status, _output}, _project_dir, _root, _order, _version, observations),
    do:
      {:ok,
       %{
         gleam_skip: Reasons.differs("#{app} (second build exited #{status})"),
         observations: observations
       }}

  defp judged(:ok, project_dir, root, order, version, observations) do
    case Enum.find_value(order, &differs(lib(project_dir), lib(root), &1)) do
      nil ->
        verdict = %{
          status: :pass,
          reason: nil,
          manager: "gleam",
          compile_env: [],
          compile_inputs: [Reasons.compile_input(version)],
          observations: observations
        }

        {:ok, %{host: %{status: :pass, error: nil, log_tail: ""}, verdict: verdict}}

      path ->
        {:ok, %{gleam_skip: Reasons.differs(path), observations: observations}}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp second_build(project_dir, root, order, gleam, env) do
    File.rm_rf!(Path.dirname(root))
    home = Path.join(Path.dirname(root), "home")
    File.mkdir_p!(home)

    File.mkdir_p!(Path.join(root, "deps"))

    for app <- order do
      File.cp_r!(Path.join([project_dir, "deps", app]), Path.join([root, "deps", app]))
    end

    build_root(root, order, gleam, env, [{"HOME", home}, {"ERL_AFLAGS", "+S 1"}], nil)
  end

  defp build_root(root, order, gleam, env, extra, paths) do
    lib = lib(root)
    File.mkdir_p!(lib)

    Enum.reduce_while(order, :ok, fn app, :ok ->
      dest = Path.join([root, "deps", app])
      cmd_env = command_env(env, [{"ERL_LIBS", lib} | extra])
      {output, status} = gleam.(argv(dest, lib), cd: dest, env: cmd_env)
      log(paths, "gleam compile-package #{app}: exit #{status}\n" <> output)

      if status == 0, do: {:cont, :ok}, else: {:halt, {:fail, app, status, output}}
    end)
  end

  defp lib(root), do: Path.join([root, "_build", "host", "lib"])

  # The host env with the compiler's inputs pinned: every value `@unset`
  # names unset, ERL_AFLAGS unset unless `extra` sets it.
  defp command_env(env, extra) do
    names = Enum.map(extra, &elem(&1, 0))
    base = Enum.reject(env, fn {k, _} -> k in @unset or k == "ERL_AFLAGS" or k in names end)
    unset = for k <- ["ERL_AFLAGS" | @unset], k not in names, do: {k, nil}
    base ++ unset ++ extra
  end

  # The first file of `app` whose code differs between the two builds, as
  # `<app>/<path>`; nil when none does.
  # sobelow_skip ["Traversal.FileModule"]
  defp differs(lib_a, lib_b, app) do
    a = Path.join(lib_a, app)
    b = Path.join(lib_b, app)
    files_a = files(a)
    files_b = files(b)

    if files_a != files_b do
      extra = (files_a -- files_b) ++ (files_b -- files_a)
      "#{app}/#{hd(Enum.sort(extra))}"
    else
      Enum.find_value(files_a, &differing(a, b, app, &1))
    end
  end

  defp differing(a, b, app, rel),
    do: unless(same_file?(Path.join(a, rel), Path.join(b, rel)), do: "#{app}/#{rel}")

  # What a build serves or a dependent's Erlang reads, relative to the app's
  # build dir: `ebin/` and `include/`, sorted.
  defp files(dir) do
    for sub <- ["ebin", "include"],
        path <- Path.wildcard(Path.join([dir, sub, "**"]), match_dot: true),
        File.regular?(path),
        do: Path.relative_to(path, dir)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp same_file?(a, b) do
    if Path.extname(a) == ".beam" do
      with {:ok, x} <- code_chunks(a), {:ok, y} <- code_chunks(b), do: x == y, else: (_ -> false)
    else
      File.read(a) == File.read(b)
    end
  end

  # A beam's chunks other than the metadata ones, by id, read with a bounded
  # IFF reader: nothing is decompressed.
  # sobelow_skip ["Traversal.FileModule"]
  defp code_chunks(path) do
    with {:ok, %File.Stat{size: size}} when size <= @max_beam_bytes <- File.stat(path),
         {:ok, <<"FOR1", len::32, "BEAM", rest::binary>>} when len == byte_size(rest) + 4 <-
           File.read(path) do
      chunks(rest, [])
    else
      _ -> :error
    end
  end

  defp chunks(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp chunks(<<id::binary-size(4), len::32, rest::binary>>, acc) when byte_size(rest) >= len do
    data = binary_part(rest, 0, len)
    # Chunks are padded to four bytes; the last one may end without its pad.
    next = min(len + rem(4 - rem(len, 4), 4), byte_size(rest))
    acc = if id in @metadata_chunks, do: acc, else: [{id, data} | acc]
    chunks(binary_part(rest, next, byte_size(rest) - next), acc)
  end

  defp chunks(_rest, _acc), do: :error

  defp observations(version, order) do
    %{
      "trace_stats" => %{"judge_compile" => "finished"},
      "gleam" => %{"version" => version, "closure" => order}
    }
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp log(nil, _text), do: :ok

  defp log(paths, text),
    do: File.write(Path.join(paths.logs_dir, "host.log"), text <> "\n", [:append])

  # The image's gleam, bounded by `timeout` where the image has it.
  defp run_gleam(args, cmd_opts) do
    case System.find_executable("gleam") do
      nil ->
        {"gleam: not found", 127}

      gleam ->
        {cmd, argv} =
          case System.find_executable("timeout") do
            nil -> {gleam, args}
            timeout -> {timeout, ["--kill-after=10", "#{@timeout_sec}", gleam | args]}
          end

        System.cmd(cmd, argv, [stderr_to_stdout: true] ++ cmd_opts)
    end
  end
end
