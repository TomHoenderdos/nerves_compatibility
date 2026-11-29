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
  the code path when `compile.app` runs), through `compilers:` (a
  dependency's Mix compiler) or `aliases:` (a dependency's task in place of
  `compile`), or through any call that takes a term as a module (a struct, a
  protocol, `apply/3`, `Enum.sort/2` with a module). `runs_no_dependency_code?/1`
  checks the source, parsed and never evaluated, against what nerves_pack's
  file needs and nothing more (review W2): one top-level module whose body
  is `use Mix.Project`, module attributes (no reserved one but `@moduledoc`
  and `@doc`, review G3: the compiler calls the module `@before_compile`,
  `@on_definition` or `@compile {:parse_transform, m}` names) and zero-arity
  `def`/`defp` functions, and whose values are data literals (atoms,
  numbers, strings, lists, keyword lists, tuples, maps with no `__struct__`
  key), attribute reads, `Mix.env()`, the comparison and boolean operators, calls to its own
  zero-arity functions, and string interpolation of a literal atom, number
  or string, or of an attribute every definition of which is one. No other
  call, `alias`, `import`, `require`, `use`, nested module, sigil or atom
  construction may appear. So no call that could reach another module runs:
  an atom names nothing that is called. A keyword key, a tuple's first
  element and a map key are a literal atom, string or number, never an
  attribute, a call or an expression, and no atom Mix reads as a compiler,
  a task, a source path or a module to call (`compilers`, `aliases`,
  `elixirc_paths`, `erlc_paths`, ...), `nerves_package` (a Nerves system
  or toolchain, S12 fix round 3, review N3) or `__struct__` appears
  anywhere as a literal (S12 fix round 2, review G1): as no atom is
  constructed, no key can evaluate to one. A value Mix stringifies into the `.app` or takes as
  a path (`description:`, `version:`, `app:`, `env:`, `mod:`, the `*_path`
  keys, ...) is a literal string, atom or integer, a list of those, or an
  attribute every definition of which is one (review G2): Mix writes
  `to_charlist(description)`, and `List.Chars` on a tuple or a map
  dispatches to an implementation any closure dependency may define. A
  dependency spec's `hex:`, `repo:` and `organization:`, which Hex
  stringifies when Mix converges, are a literal atom or string (S12 fix
  round 3, review N1). Anything else, or a file that does not parse, keeps
  the class.

  This does not reopen ruling D2 (a dependency's taint is not scoped by
  reachability): a package that compiles no module and runs no dependency
  code reaches nothing.

  The exemption assumes that the closure's dependencies are not malicious
  (review O1). Mix compiles them in the VM that then compiles the package,
  so a malicious one can change the `.app` the user's Mix writes, for
  example by redefining a core protocol implementation
  (`List.Chars.BitString`) behind a branch the builder does not take. That
  is out of model: such a dependency is tainted itself, so the user compiles
  it from source, and its compile-time code then runs on the user's machine
  and can rewrite any file under `_build`, an installed precompiled `.app`
  too. Precompiled files add no surface. The zero-false-hit limit is about
  honest packages whose builds differ.
  """

  # Mix 1.20.5 reads these by key when it compiles the package or its
  # dependencies: a Mix compiler or task to run (`compilers`, `aliases`),
  # directories to compile (`*_paths`; `apps_path` and `apps` an umbrella's
  # children), modules to call (`listeners`; `tracers` and
  # `parse_transform` in the compiler options) or a command or build tool to
  # run for a dependency (`compile`, `manager`). `__struct__` makes a map a
  # struct, which a protocol dispatches on. Nerves reads `nerves_package`
  # from every dependency and calls the modules it names: a package that
  # declares it is a Nerves system or toolchain, never an .app-only library
  # (review N3). None may appear as a literal atom anywhere: no atom is
  # constructed, so no key can evaluate to one.
  @atoms_denied [
    :__struct__,
    :aliases,
    :apps,
    :apps_path,
    :compile,
    :compilers,
    :elixirc_options,
    :elixirc_paths,
    :erlc_options,
    :erlc_paths,
    :listeners,
    :manager,
    :nerves_package,
    :test_paths
  ]
  # The project keys (Mix 1.20.5's `compile.app`, `Mix.Project`, the Erlang
  # compiler) and `application/0` keys whose value Mix stringifies into the
  # `.app` (`to_charlist(description)`) or takes as a path, or that the `.app`
  # holds as an application's name, version or modules.
  @literal_keys [
    :app,
    :applications,
    :build_path,
    :config_path,
    :consolidation_path,
    :deps_app_path,
    :deps_build_path,
    :deps_path,
    :description,
    :elixir,
    :env,
    :erlc_include_path,
    :extra_applications,
    :id,
    :included_applications,
    :language,
    :lockfile,
    :maxP,
    :maxT,
    :mod,
    :modules,
    :optional_applications,
    :registered,
    :runtime_dependencies,
    :start_phases,
    :version,
    :vsn
  ]
  # The options of a dependency spec Hex stringifies for every child when
  # Mix converges (`Hex.SCM.accepts_options/2`, Hex 2.7.0): a literal atom
  # or string, no tuple, map or attribute. Review N1.
  @name_keys [:hex, :organization, :repo]
  # Elixir's reserved module attributes (Elixir 1.20.5's, and those of the
  # Elixir that compiles this check), but the two that only document: the
  # compiler calls the modules some of them name while it compiles the file
  # (`@before_compile`, `@on_definition`, `@compile {:parse_transform, m}`,
  # ...). Review G3.
  @attributes_reserved Enum.uniq(
                         [
                           :after_compile,
                           :after_verify,
                           :before_compile,
                           :behaviour,
                           :callback,
                           :compile,
                           :deprecated,
                           :derive,
                           :dialyzer,
                           :enforce_keys,
                           :external_resource,
                           :fallback_to_any,
                           :file,
                           :for,
                           :impl,
                           :macrocallback,
                           :nifs,
                           :on_definition,
                           :on_load,
                           :opaque,
                           :optional_callbacks,
                           :protocol,
                           :spec,
                           :type,
                           :typedoc,
                           :typep,
                           :undefined_impl_description,
                           :vsn
                         ] ++ Map.keys(Module.reserved_attributes())
                       ) -- [:moduledoc, :doc]
  @sources ["lib", "src"]
  @binary_operators [:==, :!=, :===, :!==, :<, :>, :<=, :>=, :and, :or, :&&, :||]
  @unary_operators [:not, :!]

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
      {:ok, {:defmodule, _, [{:__aliases__, _, _}, [do: body]]}} -> clean_body?(statements(body))
      _ -> false
    end
  end

  defp statements({:__block__, _, list}), do: list
  defp statements(statement), do: [statement]

  defp clean_body?(statements) do
    scope = %{
      own: own_functions(statements),
      scalars: attributes(statements, &scalar?/1),
      literals: attributes(statements, &literal_value?/1)
    }

    Enum.all?(statements, &statement?(&1, scope))
  end

  # The module's zero-arity functions, which its values may call.
  defp own_functions(statements) do
    for {kind, _, [{name, _, args}, _]} <- statements,
        kind in [:def, :defp] and is_atom(name) and args in [nil, []],
        do: name
  end

  # The attributes every definition of which `kind` accepts. Only a scalar
  # attribute (a literal atom, number or string) is interpolated, and only a
  # literal one stands where Mix stringifies a value, as `String.Chars` and
  # `List.Chars` dispatch on any other term to an implementation any
  # dependency may define.
  defp attributes(statements, kind) do
    statements
    |> Enum.flat_map(fn
      {:@, _, [{name, _, [value]}]} when is_atom(name) -> [{name, kind.(value)}]
      _ -> []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_name, scalar} -> Enum.all?(scalar) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp statement?({:use, _, [{:__aliases__, _, [:Mix, :Project]}]}, _scope), do: true

  defp statement?({:@, _, [{name, _, [_value]}]}, _scope) when name in @attributes_reserved,
    do: false

  defp statement?({:@, _, [{name, _, [value]}]}, scope) when is_atom(name),
    do: value?(value, scope)

  defp statement?({kind, _, [{name, _, args}, [do: body]]}, scope)
       when kind in [:def, :defp] and is_atom(name) and args in [nil, []],
       do: value?(body, scope)

  defp statement?(_statement, _scope), do: false

  defp value?(atom, _scope) when atom in @atoms_denied, do: false

  defp value?(value, _scope) when is_atom(value) or is_number(value) or is_binary(value),
    do: true

  defp value?(list, scope) when is_list(list), do: Enum.all?(list, &value?(&1, scope))

  defp value?({key, value}, scope),
    do: key?(key) and value?(value, scope) and entry_value?(key, value, scope)

  defp value?({:{}, _, []}, _scope), do: true

  defp value?({:{}, _, [head | _] = elements}, scope),
    do: key?(head) and value?(elements, scope)

  defp value?({:%{}, _, pairs}, scope) when is_list(pairs), do: value?(pairs, scope)

  defp value?({:@, _, [{name, _, context}]}, _scope) when is_atom(name) and is_atom(context),
    do: true

  defp value?({{:., _, [{:__aliases__, _, [:Mix]}, :env]}, _, []}, _scope), do: true

  defp value?({op, _, [a, b]}, scope) when op in @binary_operators,
    do: value?(a, scope) and value?(b, scope)

  defp value?({op, _, [a]}, scope) when op in @unary_operators, do: value?(a, scope)

  defp value?({:<<>>, _, parts}, scope) when is_list(parts),
    do: Enum.all?(parts, &part?(&1, scope))

  defp value?({name, _, []}, scope) when is_atom(name), do: name in scope.own
  defp value?(_value, _scope), do: false

  defp entry_value?(key, value, _scope) when key in @name_keys,
    do: is_atom(value) or is_binary(value)

  defp entry_value?(key, value, scope) when key in @literal_keys, do: literal?(value, scope)
  defp entry_value?(_key, _value, _scope), do: true

  # A keyword key, a tuple's first element or a map key: a literal atom,
  # string or number, never an attribute, a call or an expression (review
  # G1), as Mix finds a key by its atom.
  defp key?(key) when is_atom(key), do: key not in @atoms_denied
  defp key?(key), do: is_binary(key) or is_number(key)

  # A piece of a string: text, or `#{literal}` / `#{@scalar}`.
  defp part?(text, _scope) when is_binary(text), do: true

  defp part?({:"::", _, [{{:., _, [Kernel, :to_string]}, _, [value]}, {:binary, _, ctx}]}, scope)
       when is_atom(ctx),
       do: scalar?(value) or scalar_attribute?(value, scope)

  defp part?(_part, _scope), do: false

  defp scalar?(value), do: is_atom(value) or is_number(value) or is_binary(value)

  # A value Mix stringifies or takes as a path (review G2): a literal
  # string, atom or integer, a list of those, or an attribute every
  # definition of which is one. No tuple, map or own call.
  defp literal?({:@, _, [{name, _, context}]}, scope) when is_atom(name) and is_atom(context),
    do: name in scope.literals

  defp literal?(value, _scope), do: literal_value?(value)

  defp literal_value?(list) when is_list(list), do: Enum.all?(list, &literal_scalar?/1)
  defp literal_value?(value), do: literal_scalar?(value)

  defp literal_scalar?(value), do: is_atom(value) or is_integer(value) or is_binary(value)

  defp scalar_attribute?({:@, _, [{name, _, context}]}, scope)
       when is_atom(name) and is_atom(context),
       do: name in scope.scalars

  defp scalar_attribute?(_value, _scope), do: false
end
