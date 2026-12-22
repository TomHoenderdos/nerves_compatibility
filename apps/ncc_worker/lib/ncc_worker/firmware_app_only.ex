defmodule NccWorker.FirmwareAppOnly do
  @moduledoc """
  Whether a firmware target's published files are its `.app` alone, written
  by a `mix.exs` that runs no dependency's code. Then a closure dependency's
  taint cannot reach them, and the firmware judge (`NccWorker.FirmwareInputs`)
  gives the target no `"taint"` class. Example: nerves_pack 0.7.2 has no
  `lib/` and publishes only `ebin/nerves_pack.app`.

  Mix's `compile.app` writes the `.app` from the package's own project, never
  from the resolved closure: `applications` from its own `deps:` (filtered by
  `only:`/`targets:`, which the client and system match compare), `vsn` and
  `description` from the project, the rest from `application/0`, and no
  `modules` or `compile_env` when it compiles no module. So the user's Mix
  writes the same `.app` when both of these hold:

    * *No module.* No `lib/` or `src/`, and no `elixirc_paths:` or
      `erlc_paths:`. A builder compile with no module proves nothing: a
      dependency's compile-time probe could turn one on.
    * *No dependency code.* `runs_no_dependency_code?/1` parses (never
      evaluates) `mix.exs` and accepts only: one module whose body is
      `use Mix.Project`, non-reserved attributes, and zero-arity `def`/`defp`
      whose values are data literals (no map with `__struct__`), attribute
      reads, `Mix.env()`, comparison and boolean operators, calls to its own
      zero-arity functions, and interpolation of scalar literals or scalar
      attributes. No other call, `alias`, `import`, `require`, `use`,
      nested module, sigil or atom construction.

  Further rules close the remaining paths:

    * keys (keyword, tuple head, map) are literal atoms, strings or numbers;
    * no atom Mix reads as a compiler, task, path or module to call, and no
      `nerves_package` or `__struct__`, appears anywhere as a literal;
    * a value Mix stringifies or takes as a path is a literal scalar, a list
      of them, or an attribute always defined as one, because `List.Chars` on
      a tuple or map dispatches to code any dependency may define;
    * a dep spec's `hex:`, `repo:` and `organization:` are a literal atom or
      string.

  Anything else, or a file that does not parse, keeps the class.

  The exemption does not scope a dependency's taint by reachability: a
  package that compiles no module and runs no dependency code reaches nothing.

  It assumes closure dependencies are not malicious. Mix compiles them in the
  VM that then compiles the package, so a malicious one could change the
  `.app` the user's Mix writes, for example by redefining a core protocol
  implementation (`List.Chars.BitString`) behind a branch the builder does not
  take. That is out of model: such a dependency is tainted itself, so the user
  compiles it from source, and its compile-time code can then rewrite any file
  under `_build`, an installed precompiled `.app` too. Precompiled files add
  no surface. The zero-false-hit limit is about honest packages whose builds
  differ.
  """

  # Keys Mix or Nerves read as something to run, compile or call. No atom is
  # constructed, so banning the literals bans the keys.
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
  # Keys whose value Mix stringifies into the `.app` or takes as a path.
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
  # Dependency spec options Hex stringifies when Mix converges.
  @name_keys [:hex, :organization, :repo]
  # The compiler calls modules some reserved attributes name; only docs are safe.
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

  defp own_functions(statements) do
    for {kind, _, [{name, _, args}, _]} <- statements,
        kind in [:def, :defp] and is_atom(name) and args in [nil, []],
        do: name
  end

  # The attributes every definition of which `kind` accepts.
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

  defp key?(key) when is_atom(key), do: key not in @atoms_denied
  defp key?(key), do: is_binary(key) or is_number(key)

  # A piece of a string: text, or `#{literal}` / `#{@scalar}`.
  defp part?(text, _scope) when is_binary(text), do: true

  defp part?({:"::", _, [{{:., _, [Kernel, :to_string]}, _, [value]}, {:binary, _, ctx}]}, scope)
       when is_atom(ctx),
       do: scalar?(value) or scalar_attribute?(value, scope)

  defp part?(_part, _scope), do: false

  defp scalar?(value), do: is_atom(value) or is_number(value) or is_binary(value)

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
