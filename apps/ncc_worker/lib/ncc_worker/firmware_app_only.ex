defmodule NccWorker.FirmwareAppOnly do
  @moduledoc """
  Whether a firmware target's published files are its `.app` alone, written
  by a `mix.exs` that runs no dependency's code (stream S12, F442): then a
  closure dependency's taint cannot reach them, and the firmware judge
  (`NccWorker.FirmwareInputs`) gives the target no `"taint"` class.

  nerves_pack 0.7.2 has no `lib/`: every firmware build of it publishes one
  file, `ebin/nerves_pack.app`, the same bytes over every closure. The judge
  refused it because nerves_motd, a dependency, probes `Igniter` at compile
  time. That probe changes nerves_motd's own beams, not this file.

  Mix's `compile.app` (Elixir 1.17 to 1.20) writes the `.app` from the
  package's own project, never from the resolved closure:

    * `applications` and `optional_applications` from the package's own
      `deps:` list (`Mix.Utils.project_apps/4` over the project config's
      deps), filtered by `only:` against `Mix.env()` and `targets:` against
      `Mix.target()`. A dependency's `Mix.env()` is its dep env, which the
      client compares (`dep_env`), and `Mix.target()` the target, which the
      system match compares;
    * `vsn` and `description` from `version:` and `description:`;
    * `env`, `mod`, `extra_applications` and the rest from `application/0`;
    * `modules` from its own ebin and `compile_env` from its own compile:
      none, as it compiles no module;
    * `registered: []`.

  So the `.app` the user's Mix writes is this one whenever the package
  compiles no module and its own compile runs no dependency code.

  *No module.* The package has no source to compile: no `lib/` and no `src/`
  in its directory, and no `elixirc_paths:` or `erlc_paths:` in its
  `mix.exs` (S12 fix round 1, review W1). A builder compile that gave no
  module proves nothing about the user's: a dependency's compile-time probe
  can turn one of the package's modules on.

  *No dependency code.* Only its `mix.exs` could run some: by calling a
  dependency's module from `project/0` or `application/0` (the deps are on
  the code path when `compile.app` runs), or through `compilers:` (a
  dependency's Mix compiler) or `aliases:` (a dependency's task in place of
  `compile`). `runs_no_dependency_code?/1` checks the `mix.exs` source,
  parsed and never evaluated: no `compilers:`, `aliases:`, `elixirc_paths:`
  or `erlc_paths:` key, and no
  module named but the file's own and `@modules`, Elixir modules that read
  no other application's code or config and cannot reach a module by name
  (`String` without its atom functions); no Erlang module; no local
  `apply`, `spawn` or `send`. Anything else, or a file that does not parse,
  keeps the class.

  This does not reopen ruling D2 (a dependency's taint is not scoped by
  reachability): a package that compiles no module and runs no dependency
  code reaches nothing.
  """

  @modules [
    [:Mix],
    [:Mix, :Project],
    [:Keyword],
    [:Map],
    [:List],
    [:Enum],
    [:String],
    [:Path],
    [:System],
    [:Version],
    [:Regex]
  ]
  @atom_functions [:to_atom, :to_existing_atom]
  @local_denied [:apply, :spawn, :spawn_link, :spawn_monitor, :send]
  @keys_denied [:compilers, :aliases, :elixirc_paths, :erlc_paths]
  @sources ["lib", "src"]

  @doc """
  Whether `result`'s published files (`beam_scan.footprint.file_manifest`)
  are exactly one `ebin/<app>.app` and nothing in `priv`, the package in
  `dep_dir` has no `lib/` or `src/`, and its `mix.exs` runs no dependency
  code (`runs_no_dependency_code?/1`).
  """
  @spec app_only?(map() | nil, String.t()) :: boolean()
  # The run's own deps dir.
  # sobelow_skip ["Traversal.FileModule"]
  def app_only?(result, dep_dir) do
    app_file_only?(result) and
      not Enum.any?(@sources, &File.exists?(Path.join(dep_dir, &1))) and
      case File.read(Path.join(dep_dir, "mix.exs")) do
        {:ok, source} -> runs_no_dependency_code?(source)
        {:error, _} -> false
      end
  end

  defp app_file_only?(%{beam_scan: %{"footprint" => %{"file_manifest" => %{} = m}}}) do
    case {List.wrap(m["ebin"]), List.wrap(m["priv"])} do
      {[%{"path" => "ebin/" <> file}], []} ->
        Path.extname(file) == ".app" and Path.dirname(file) == "."

      _ ->
        false
    end
  end

  defp app_file_only?(_result), do: false

  @doc """
  Whether a `mix.exs` source, parsed and not evaluated, can run no
  dependency's code (see the moduledoc). `false` for one that does not
  parse.
  """
  @spec runs_no_dependency_code?(String.t()) :: boolean()
  def runs_no_dependency_code?(source) when is_binary(source) do
    case Code.string_to_quoted(source, emit_warnings: false) do
      {:ok, ast} -> clean?(ast, own_modules(ast))
      {:error, _} -> false
    end
  end

  # The modules the file defines, `defmodule Pkg.MixProject`.
  defp own_modules(ast) do
    {_, own} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [{:__aliases__, _, parts} | _]} = node, acc -> {node, [parts | acc]}
        node, acc -> {node, acc}
      end)

    own
  end

  defp clean?(ast, own) do
    {_, ok?} =
      Macro.prewalk(ast, true, fn
        _node, false -> {nil, false}
        node, true -> {node, clean_node?(node, own)}
      end)

    ok?
  end

  defp clean_node?({:__aliases__, _, parts}, own), do: parts in own or parts in @modules

  defp clean_node?({{:., _, [{:__aliases__, _, [:String]}, fun]}, _, _}, _own),
    do: fun not in @atom_functions

  # String interpolation (`"v#{@version}"`) expands to `Kernel.to_string/1`.
  defp clean_node?({{:., _, [Kernel, :to_string]}, _, _}, _own), do: true

  # An Erlang module (`:motd.f()`), or a call on any other term
  # (`mod.f()`, a variable): only an alias names a module here.
  defp clean_node?({{:., _, [target, _fun]}, _, _}, _own),
    do: match?({:__aliases__, _, _}, target) or match?({:__MODULE__, _, _}, target)

  defp clean_node?({name, _, args}, _own) when name in @local_denied and is_list(args), do: false
  defp clean_node?({key, _value}, _own) when key in @keys_denied, do: false
  defp clean_node?(_node, _own), do: true
end
