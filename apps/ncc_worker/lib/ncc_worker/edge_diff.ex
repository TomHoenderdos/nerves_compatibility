defmodule NccWorker.EdgeDiff do
  @moduledoc """
  The call-edge differentials (spec #108, sections 8.2 and 8.3): evidence,
  on real packages, that a closure member the trace says the package's
  compile never reached cannot change the package's files.

  Every case recompiles the traced build's own project in place, untraced
  (`mix deps.compile --force`, no tracer, no build cache), so the package's
  own sources stay at the paths the build compiled them from (an Elixir
  beam records its source path), and changes one member only:

    * `control/2`, the determinism control: nothing changed;
    * `relocated/3` (8.3, host perturbation): the member compiled from a
      copy of its sources in another dir, as a path dependency with
      `override: true`, so whatever it bakes from its build or source path
      (the only taint the edges scope) differs;
    * `swapped/4` (8.2): the member moved to another Hex release with
      `override: true`, the case discarded when resolution moved any member
      the package reached.

  `files/1` hashes what the package left in its build dir (`ebin` and
  `priv`, regular files) for `diff/2` against the traced build's. A false
  hit is any case that changes a file of the package while its control does
  not. Each case restores the project's `mix.exs`, `mix.lock` and `deps/`
  before it returns. Nothing here raises: a compile or fetch that fails is
  `{:error, reason}`.
  """

  @type files :: %{String.t() => String.t()}

  @doc """
  The package's files under `app_dir` (`ebin/...`, `priv/...`) by path, as
  sha256 hex. `normalize: true` hashes a beam with its `Dbgi` chunk
  re-encoded deterministically: since OTP 26 a small map with atom keys is
  ordered by atom index, which differs between VMs that created their atoms
  in another order (the traced compile loads the tracer first), so the
  same debug info can encode to other bytes. Every other chunk is compared
  byte for byte.
  """
  @spec files(String.t(), keyword()) :: files()
  # The harness's own project dirs.
  # sobelow_skip ["Traversal.FileModule"]
  def files(app_dir, opts \\ []) do
    normalize? = Keyword.get(opts, :normalize, false)

    for sub <- ["ebin", "priv"],
        path <- Path.wildcard(Path.join([app_dir, sub, "**"]), match_dot: true),
        File.regular?(path),
        into: %{} do
      bytes = File.read!(path)

      hash =
        if normalize? and Path.extname(path) == ".beam",
          do: normalized(bytes),
          else: sha256(bytes)

      {Path.relative_to(path, app_dir), hash}
    end
  end

  # The beams the harness's own untraced and traced compiles wrote.
  # sobelow_skip ["Misc.BinToTerm"]
  defp normalized(bytes) do
    case :beam_lib.all_chunks(bytes) do
      {:ok, _module, chunks} ->
        chunks
        |> Enum.map(fn
          {~c"Dbgi", data} ->
            {~c"Dbgi", :erlang.term_to_binary(:erlang.binary_to_term(data), [:deterministic])}

          chunk ->
            chunk
        end)
        |> :erlang.term_to_binary()
        |> sha256()

      _ ->
        sha256(bytes)
    end
  rescue
    _ -> sha256(bytes)
  end

  @doc "The paths whose hashes differ, or that only one side has, sorted."
  @spec diff(files(), files()) :: [String.t()]
  def diff(a, b) do
    (Map.keys(a) ++ Map.keys(b))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(a, &1) != Map.get(b, &1)))
    |> Enum.sort()
  end

  @doc """
  A plain project in `dir` whose only dependencies are `deps`
  (`[{name, requirement}]` or `[{name, requirement, opts}]`, opts as Elixir
  source such as `"override: true"`). Returns `dir`.
  """
  @spec project(String.t(), list()) :: String.t()
  # sobelow_skip ["Traversal.FileModule"]
  def project(dir, deps) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "mix.exs"), mix_exs(deps))
    dir
  end

  defp mix_exs(deps) do
    entries =
      Enum.map_join(deps, ", ", fn
        {name, opts} when is_list(opts) -> "{:#{name}, #{inspect(opts)}}"
        {name, req} -> "{:#{name}, #{inspect(req)}}"
        {name, req, opts} -> "{:#{name}, #{inspect(req)}, #{opts}}"
      end)

    """
    defmodule EdgeDiff.MixProject do
      use Mix.Project
      def project, do: [app: :edge_diff, version: "0.1.0", deps: [#{entries}]]
    end
    """
  end

  @doc "The env a compile in `dir` runs with (the worker's host compile env)."
  @spec env(String.t()) :: [{String.t(), String.t()}]
  def env(dir), do: NccWorker.HostTrace.env(dir)

  @doc "The control: the project recompiled as it is. The package's files."
  @spec control(String.t(), String.t()) :: {:ok, files()} | {:error, term()}
  def control(dir, package) do
    with :ok <- mix(dir, ["deps.compile", "--force"]), do: {:ok, files(app_dir(dir, package))}
  end

  @doc "The package's files now, normalized (`files/2`): to hold a control against the traced build."
  @spec normalized_files(String.t(), String.t()) :: files()
  def normalized_files(dir, package), do: files(app_dir(dir, package), normalize: true)

  @doc """
  8.3: `member` compiled from a copy of `deps/<member>` at `elsewhere`, as
  a path dependency with `override: true`, the package pinned at `version`
  as before. The package's files, and whether the member's own files
  differ from the build's (the perturbation took).
  """
  @spec relocated(String.t(), {String.t(), String.t()}, String.t(), String.t()) ::
          {:ok, files(), boolean()} | {:error, term()}
  # sobelow_skip ["Traversal.FileModule"]
  def relocated(dir, {package, version}, member, elsewhere) do
    before = files(app_dir(dir, member))
    File.rm_rf!(elsewhere)
    File.mkdir_p!(Path.dirname(elsewhere))
    File.cp_r!(Path.join([dir, "deps", member]), elsewhere)

    in_place(
      dir,
      [{package, "== " <> version}, {member, [path: elsewhere, override: true]}],
      fn ->
        with :ok <- mix(dir, ["deps.compile", "--force"]) do
          {:ok, files(app_dir(dir, package)), files(app_dir(dir, member)) != before}
        end
      end
    )
  end

  @doc """
  8.2: `member` moved to `member_version` with `override: true`.
  Discarded (`{:discarded, moved}`) when resolution moved any member of
  `keep` (`%{app => version}`, the reached members at the build's
  versions); otherwise the package's files.
  """
  @spec swapped(String.t(), {String.t(), String.t()}, {String.t(), String.t()}, map()) ::
          {:ok, files()} | {:discarded, [String.t()]} | {:error, term()}
  def swapped(dir, {package, version}, {member, member_version}, keep) do
    deps = [{package, "== " <> version}, {member, "== " <> member_version, "override: true"}]

    in_place(dir, deps, fn ->
      with :ok <- mix(dir, ["deps.get"]),
           [] <- moved(dir, keep),
           :ok <- mix(dir, ["deps.compile", "--force"]) do
        {:ok, files(app_dir(dir, package))}
      else
        [_ | _] = moved -> {:discarded, moved}
        other -> other
      end
    end)
  end

  # Runs `fun` with `deps` as the project's dependencies, then puts the
  # project's `mix.exs`, `mix.lock` and `deps/` back as they were.
  # sobelow_skip ["Traversal.FileModule"]
  defp in_place(dir, deps, fun) do
    saved = Path.join(Path.dirname(dir), Path.basename(dir) <> ".saved")
    File.rm_rf!(saved)
    File.mkdir_p!(saved)
    for f <- ["mix.exs", "mix.lock"], do: File.cp!(Path.join(dir, f), Path.join(saved, f))
    File.cp_r!(Path.join(dir, "deps"), Path.join(saved, "deps"))
    File.write!(Path.join(dir, "mix.exs"), mix_exs(deps))

    try do
      fun.()
    after
      for f <- ["mix.exs", "mix.lock"], do: File.cp!(Path.join(saved, f), Path.join(dir, f))
      File.rm_rf!(Path.join(dir, "deps"))
      File.cp_r!(Path.join(saved, "deps"), Path.join(dir, "deps"))
      File.rm_rf!(saved)
    end
  end

  @doc "The Hex versions in `dir`'s `mix.lock`, by app."
  @spec locked(String.t()) :: %{String.t() => String.t()}
  def locked(dir) do
    case NccWorker.DepsLock.hex_releases(dir) do
      {:ok, releases} -> Map.new(releases, fn {app, r} -> {to_string(app), r.version} end)
      _ -> %{}
    end
  end

  defp moved(dir, keep) do
    now = locked(dir)
    for {name, version} <- keep, Map.get(now, name) != version, do: name
  end

  @doc "The package's build dir in project `dir`."
  @spec app_dir(String.t(), String.t()) :: String.t()
  def app_dir(dir, package), do: Path.join([dir, "_build", "host", "lib", package])

  # sobelow_skip ["CI.System"]
  defp mix(dir, args) do
    case System.cmd("mix", args, cd: dir, env: env(dir), stderr_to_stdout: true) do
      {_out, 0} -> :ok
      {out, status} -> {:error, {Enum.join(args, " "), status, String.slice(out, -2000, 2000)}}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
