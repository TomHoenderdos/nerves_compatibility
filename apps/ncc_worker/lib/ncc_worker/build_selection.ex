defmodule NccWorker.BuildSelection do
  @moduledoc """
  Selects firmware builds for native or Nerves-specific packages. A successful
  host compile and a fully inspected pure-Elixir dependency closure allow the
  worker to report assumed compatibility without building hardware targets.
  Unavailable or ambiguous evidence always keeps firmware builds enabled.
  """

  alias NccWorker.{BuildCache, NativeBuild, StaticPriv}
  alias NccWorker.Portability.ReviewedNative

  @spec select(String.t(), String.t(), String.t(), map(), [{String.t(), String.t()}]) ::
          :pure_elixir | :firmware
  def select(project, package, description, %{status: :pass}, env) do
    case BuildCache.dep_graph(project, env) do
      {:ok, graph} -> classify(project, package, description, graph)
      _ -> :firmware
    end
  end

  def select(_project, _package, _description, _host, _env), do: :firmware

  @doc "Classifies a resolved package and its transitive dependencies inside the worker."
  @spec classify(String.t(), String.t(), String.t(), map()) :: :pure_elixir | :firmware
  def classify(project, package, description, graph) do
    names = graph |> Enum.flat_map(fn {name, deps} -> [name | deps] end) |> MapSet.new()
    closure = graph |> BuildCache.closure(package) |> MapSet.put(package)

    if MapSet.member?(names, package) and not nerves_description?(description) and
         Enum.all?(closure, &pure_dependency?(project, &1)) do
      :pure_elixir
    else
      :firmware
    end
  rescue
    _ -> :firmware
  end

  @doc """
  Judges whether a package's own beams are portable: identical on every OS and
  architecture for the same Elixir minor and OTP major. Unlike `classify/4` it
  looks only at the package itself, not its dependency closure, and allows
  Erlang beams, because a portable build's consumer compiles native or
  OS-specific dependencies locally. `scan` is the `BeamScanner.analyze/1`
  result for `_build/host/lib/<package>`. Checks run in order and the first
  failure is the reason; anything missing or unreadable fails closed.

  Priv files are portable when they are static data the package's own Hex
  tarball carries byte for byte (`NccWorker.StaticPriv`), so a package that
  ships them needs `tarball:`, the path of that tarball or `{:binary, bytes}`
  for one already read (`nil` for one the caller could not find or trust). Without the option at all the package is
  skipped as "ships priv files", the verdict from before the files were
  judged one by one.

  Rule 1: kept to record what it would have said (`rule1_reason`); the
  precompiled verdict is `static_rules/4` and the trace.
  """
  @spec portable?(String.t(), String.t(), map(), keyword()) :: :ok | {:skip, String.t()}
  def portable?(project, package, scan, opts \\ []) do
    deps = Path.join(project, "deps")
    source = Path.join(deps, package)

    with :ok <- portable_scan(scan),
         :ok <- portable_priv(project, package, scan, opts, []),
         :ok <- nerves_check(source),
         :ok <-
           check(
             BuildCache.dep_target_agnostic?(deps, package),
             "reads the target or ships native code"
           ) do
      case BuildCache.os_agnostic?(source) do
        :ok -> :ok
        {:error, {file, needle}} -> {:skip, "OS-specific (#{file}: #{needle})"}
      end
    end
  rescue
    _ -> {:skip, "portability could not be judged"}
  end

  @portable_languages [:elixir, :erlang]

  @doc """
  The static half of the precompiled verdict (precompiled portability spec,
  R0), which the compile-time trace (`NccWorker.Portability`) does not
  cover: compiled beams in portable languages, no NIF or driver load in
  them, static priv data only (`portable?/4`'s priv rule), and no native
  sources, native build dependencies, target reads or `nerves*` name
  (`BuildCache.dep_target_agnostic?/2`). A mention of Nerves in the sources
  no longer refuses (judge round 2): it reaches no beam on its own, and
  every way the target can reach one is guarded by the target check here,
  the trace, the client's source scan and closure matching. Rule 1
  (`portable?/4`) keeps its plain grep.
  These checks cover the package only, not the dependencies in its closure:
  a dependency that mentions Nerves or reads the target, such as a Mix
  compiler for native code, does not change the package's beams unless its
  code runs inside the package's compile, and a compile-time `Mix.target/0`
  call is the trace's to judge.
  Unlike `portable?/4` it does not refuse program calls, executable lookups
  or a look at the OS type in the sources: a runtime call runs the same from
  a precompiled beam, and the trace refuses one made at compile time. Rebar
  `platform_define` and `rebar.config.script` are the trace's to judge, and
  only for a package rebar3 builds.

  The target check stays because the trace does not see every read of
  `Mix.target/0`: it is Mix state, not the host, and a build compiled for
  `:host` would be served to firmware builds. Reasons are `portable?/4`'s.
  Anything missing or unreadable fails closed.

  Options: `tarball:` as for `portable?/4`; `makefile_rule2: true` and
  `manager:` (the trace's manager for the package) let a native build file
  Mix never runs pass (item 1, `NccWorker.NativeBuild`), judged by the
  `build_tools` in `tarball:`, never by `mix.lock`; with them,
  `native_side: true` reads the target and native-tool grep finer
  (`BuildCache.dep_target_agnostic_rule2?/4`), and `native_clean: true`
  (design S24 A2, exactly `true`: the passing trace's word that no native
  step ran for the package, `NccWorker.Portability`), for a reviewed native
  release only (`NccWorker.Portability.ReviewedNative`, by the tarball's
  outer checksum), leaves out the package's native heuristics: native
  source dirs, native build files, native tool names in its `mix.exs` and
  rebar `port_specs`/`port_env`. The `nerves*` name, the target read, the
  beam scan and the priv rule stay. `built_priv:` (default
  `[]`) lists the paths below `priv` that a passing trace says the package's
  own compile wrote and a second traced build wrote the same (byte for byte,
  or a tar archive but for its times, `NccWorker.Portability.TarTimes`)
  (judge revision 21): such a file is static when the tarball does not carry
  it at all, and is held to every other priv rule
  (`Compatibility.StaticPriv.check/3`). Rule 1 never takes it. `build_path:`
  (default `<project>/_build/host`, here and in `portable?/4`) is the build
  dir whose `lib/<package>/priv` is judged: a deterministic sibling's is its
  own (`NccWorker.Deterministic`).
  """
  @spec static_rules(String.t(), String.t(), map(), keyword()) :: :ok | {:skip, String.t()}
  def static_rules(project, package, scan, opts \\ []) do
    built = Keyword.get(opts, :built_priv, [])

    with :ok <- static_scan(scan),
         :ok <- portable_priv(project, package, scan, opts, built) do
      check(target_agnostic(project, package, opts), "reads the target or ships native code")
    end
  rescue
    _ -> {:skip, "portability could not be judged"}
  end

  defp static_scan(%{beam_count: count, errors: [], languages: languages} = scan)
       when is_integer(count) and count > 0 do
    with :ok <- portable_languages(languages) do
      no_calls(scan, :nif_calls?, :nif_evidence, "calls a NIF or port driver")
    end
  end

  defp static_scan(%{beam_count: 0}), do: {:skip, "no compiled beams"}
  defp static_scan(_scan), do: {:skip, "beam scan incomplete"}

  # Item 1 (rule 2 only, behind `makefile_rule2: true`): a native build file
  # Mix never runs does not count, and with `native_clean: true` (design S24
  # A2: the trace shows no native step ran for the package,
  # `NccWorker.Portability`) no native heuristic does, when the trace's manager for the package
  # (`manager:`, from its closure line) is "mix" or "rebar3" and is the one
  # its `tarball:`'s `build_tools` and its files give
  # (`NativeBuild.manager/2`; no tarball, no declassification). Anything else is
  # `dep_target_agnostic?/2`'s verdict, as before.
  defp target_agnostic(project, package, opts) do
    deps = Path.join(project, "deps")
    trace = Keyword.get(opts, :manager)

    if Keyword.get(opts, :makefile_rule2) == true and trace in ["mix", "rebar3"] and
         NativeBuild.manager(Keyword.get(opts, :tarball), Path.join(deps, package)) == trace do
      BuildCache.dep_target_agnostic_rule2?(deps, package, trace,
        own: true,
        native_side: Keyword.get(opts, :native_side) == true,
        native: if(trace_cleared?(package, opts), do: :trace, else: :sources)
      )
    else
      BuildCache.dep_target_agnostic?(deps, package)
    end
  end

  # Design S24 A2 as ruled after fix round 1: the passing trace's
  # `native_clean` (exactly `true`) counts only for a reviewed native
  # release (`NccWorker.Portability.ReviewedNative`), the tarball judged
  # being one of its pinned releases. `reviewed_native:` replaces the
  # reviews (tests). Every other package keeps its native heuristics, as on
  # main.
  defp trace_cleared?(package, opts) do
    Keyword.get(opts, :native_clean) == true and
      ReviewedNative.tarball?(
        package,
        StaticPriv.tarball_bytes(Keyword.get(opts, :tarball)),
        Keyword.get(opts, :reviewed_native)
      )
  end

  defp portable_scan(scan) do
    with :ok <- static_scan(scan),
         :ok <- no_calls(scan, :shell_calls?, :shell_evidence, "calls a shell"),
         :ok <- no_calls(scan, :os_exec_calls?, :os_exec_evidence, "runs an OS command") do
      no_calls(
        scan,
        :executable_lookup_calls?,
        :executable_lookup_evidence,
        "calls an executable lookup"
      )
    end
  end

  # `built` is `static_rules/4`'s `built_priv:`; `portable?/4` (rule 1)
  # always passes `[]`.
  defp portable_priv(_project, _package, %{footprint: %{priv: %{file_count: 0}}}, _opts, _built),
    do: :ok

  defp portable_priv(project, package, _scan, opts, built) do
    case Keyword.fetch(opts, :tarball) do
      {:ok, tarball} ->
        build_path = Keyword.get(opts, :build_path, Path.join([project, "_build", "host"]))

        StaticPriv.check(
          Path.join([build_path, "lib", package, "priv"]),
          Path.join([project, "deps", package, "priv"]),
          tarball,
          built
        )

      :error ->
        {:skip, "ships priv files"}
    end
  end

  defp portable_languages(languages) do
    case Enum.reject(languages, &(&1 in @portable_languages)) do
      [] -> :ok
      [language | _] -> {:skip, "beam language #{language} is not portable"}
    end
  end

  defp no_calls(scan, flag, evidence_key, generic) do
    case {Map.get(scan, flag), Map.get(scan, evidence_key)} do
      {false, _} -> :ok
      {_, [%{mfa: mfa} | _]} -> {:skip, "calls " <> format_mfa(mfa)}
      _ -> {:skip, generic}
    end
  end

  defp format_mfa({module, function, arity}) do
    case Atom.to_string(module) do
      "Elixir." <> name -> "#{name}.#{function}/#{arity}"
      name -> "#{name}:#{function}/#{arity}"
    end
  end

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:skip, reason}

  defp nerves_description?(description), do: Regex.match?(~r/\bnerves\b/i, description)

  defp pure_dependency?(project, name) do
    deps = Path.join(project, "deps")
    built = Path.join([project, "_build", "host", "lib", name])

    BuildCache.dep_target_agnostic?(deps, name) and
      nerves_mention(Path.join(deps, name)) == :none and pure_beams?(BeamScanner.analyze(built))
  end

  defp pure_beams?(%{
         beam_count: count,
         languages: [:elixir],
         errors: [],
         nif_calls?: false,
         shell_calls?: false,
         os_exec_calls?: false,
         executable_lookup_calls?: false,
         footprint: %{priv: %{file_count: 0}}
       })
       when count > 0,
       do: true

  defp pure_beams?(_), do: false

  # The package's own Nerves check. A missing source is left to
  # `BuildCache.dep_target_agnostic?/2`, the next check, which refuses it as
  # target-specific; a grep that fails on a source that is there cannot be
  # judged. Neither is reported as a mention of Nerves.
  defp nerves_check(dir) do
    case nerves_mention(dir) do
      :found -> {:skip, "nerves-specific source"}
      :none -> :ok
      :missing -> :ok
      :error -> {:skip, "portability could not be judged"}
    end
  end

  # Whether the Elixir and Erlang sources under `dir` mention Nerves, by
  # their contents only. A missing `dir` is answered before grep runs, because
  # grep implementations disagree on it: GNU grep exits 2 for a missing path,
  # BSD grep can exit 1 when `--include` filters it out. Any other grep
  # failure is `:error`.
  defp nerves_mention(dir) do
    if File.dir?(dir), do: grep_nerves(dir), else: :missing
  end

  defp grep_nerves(dir) do
    args = [
      "-r",
      "-q",
      "-i",
      "--include=*.ex",
      "--include=*.exs",
      "--include=*.erl",
      "-e",
      "nerves",
      "--",
      dir
    ]

    case System.cmd("grep", args, stderr_to_stdout: true) do
      {_, 0} -> :found
      {_, 1} -> :none
      _ -> :error
    end
  rescue
    _ -> :error
  end
end
