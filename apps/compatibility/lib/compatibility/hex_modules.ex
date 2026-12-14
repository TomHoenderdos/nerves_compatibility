defmodule Compatibility.HexModules do
  @moduledoc """
  The modules a Hex tarball's sources define, shared by the worker's judge
  (`NccWorker.Portability.Declared`: a declared-absent dependency's
  modules) and the portal's module index (`Portal.Catalog.ModuleIndex`: the
  modules each popular package's latest release defines).

  Finds every literal `defmodule`, `defprotocol` and `defimpl` name
  (`Protocol.For`) in the `.ex` sources Mix compiles, parsed without creating
  atoms, and names each `.erl` source by its base name (`compile:file`
  refuses a `-module` that differs, and a regex on the form is easy to
  defeat). A module a macro defines is not found. Bounded in tarball size,
  inflated size, file count and parsed source. Never raises.
  """

  @max_contents_bytes 64 * 1024 * 1024
  # Room for generated SDKs (aws ships 45 MiB of Elixir).
  @max_source_bytes 64 * 1024 * 1024
  @max_files 5_000

  @doc """
  The modules the Hex tarball `bytes` defines, as their atom names
  (`Elixir.Foo`, `foo_erl`); `[]` for anything `read/2` cannot read.
  """
  @spec modules(binary() | nil) :: [String.t()]
  def modules(bytes) do
    case read(bytes) do
      {:ok, %{modules: modules}} -> modules
      {:error, _why} -> []
    end
  end

  @doc """
  The modules the Hex tarball `bytes` defines and the application its
  `metadata.config` names, with the ones a `defprotocol` names
  (`protocols`) and the ones a `defimpl` makes (`impls`, S10 round 3), or
  why they cannot be known in full: a tarball
  or its contents over the caps, more files or more source than the caps
  allow, or a `.ex` file read that does not parse (an EEx template outside
  `lib/` aside). A leex or yecc
  file (`.xrl`, `.yrl`) defines the module of its base name. Options:
  `:max_tarball` (bytes, default `Compatibility.StaticPriv.max_tarball_bytes/0`).
  """
  @spec read(binary() | nil, keyword()) ::
          {:ok,
           %{
             modules: [String.t()],
             protocols: [String.t()],
             impls: [String.t()],
             app: String.t() | nil
           }}
          | {:error, term()}
  def read(bytes, opts \\ [])

  # `tar` is `inflate/1`'s, capped at 64 MiB, of a tarball within `:max_tarball`.
  # sobelow_skip ["DOS.Tar"]
  def read(bytes, opts) when is_binary(bytes) do
    max = Keyword.get_lazy(opts, :max_tarball, &Compatibility.StaticPriv.max_tarball_bytes/0)

    with :ok <- if(byte_size(bytes) <= max, do: :ok, else: {:error, :tarball_too_large}),
         {:ok, outer} <- outer(bytes),
         {:ok, gz} <- Map.fetch(outer, "contents.tar.gz") |> found(:no_contents),
         {:ok, tar} <- inflate(gz),
         {:ok, files} <- :erl_tar.extract({:binary, tar}, [:memory]) |> tar_files(),
         {mode, named} = compiled_dirs(files),
         files = Enum.filter(files, &(source_file?(&1) and (mode == :all or named?(&1, named)))),
         :ok <- if(length(files) <= @max_files, do: :ok, else: {:error, :too_many_files}),
         {:ok, found} <- sources(files) do
      found = Enum.uniq(found)

      {:ok,
       %{
         modules: found |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
         protocols: for({:protocol, name} <- found, do: name),
         impls: for({:impl, name} <- found, do: name),
         app: app(Map.get(outer, "metadata.config"))
       }}
    end
  rescue
    e -> {:error, {:unreadable, Exception.message(e)}}
  end

  def read(_bytes, _opts), do: {:error, :not_a_tarball}

  # The outer Hex tar is not compressed, and `read/2` capped `bytes` first.
  # sobelow_skip ["DOS.Tar"]
  defp outer(bytes) do
    case :erl_tar.extract({:binary, bytes}, [:memory]) do
      {:ok, files} -> {:ok, Map.new(files, fn {name, body} -> {List.to_string(name), body} end)}
      _ -> {:error, :not_a_tarball}
    end
  end

  defp found({:ok, value}, _why), do: {:ok, value}
  defp found(:error, why), do: {:error, why}

  defp inflate(gz) do
    case Compatibility.StaticPriv.inflate(gz, @max_contents_bytes) do
      {:ok, tar} -> {:ok, tar}
      _ -> {:error, :contents_too_large}
    end
  end

  defp tar_files({:ok, files}), do: {:ok, files}
  defp tar_files(_error), do: {:error, :contents_unreadable}

  defp sources(files) do
    Enum.reduce_while(files, {:ok, [], 0}, fn {name, body}, {:ok, acc, used} ->
      case source(List.to_string(name), body, used) do
        {:ok, found, used} -> {:cont, {:ok, found ++ acc, used}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, modules, _used} -> {:ok, modules}
      {:error, _} = error -> error
    end
  end

  # Only `lib/`, `src/` and dirs a string literal in `mix.exs` or
  # `rebar.config` names, so bundled examples do not count. Every source is
  # read when a build script, hook, compiler list or computed path can
  # compile more than those name (gpb's hook compiles `descr_src/`).
  @build_scripts ["rebar.config.script", "Makefile", "makefile", "GNUmakefile", "erlang.mk"]

  defp compiled_dirs(files) do
    names = for {name, _body} <- files, do: List.to_string(name)

    texts =
      for {name, body} <- files,
          List.to_string(name) in ["mix.exs", "rebar.config"],
          is_binary(body),
          do: body

    named =
      for text <- texts,
          [_, dir] <- Regex.scan(~r/"([A-Za-z0-9_\-\.\/]+)"/, text),
          not String.starts_with?(dir, "."),
          do: String.trim_trailing(dir, "/")

    named = Enum.uniq(["lib", "src" | named])

    if Enum.any?(names, &(&1 in @build_scripts)) or Enum.any?(texts, &builds_more?/1),
      do: {:all, named},
      else: {:named, named}
  end

  @builds_more ~r/Path\.(join|wildcard|expand)|filename:join|filelib:wildcard|\b(pre|post|provider)_hooks\b|\bcompilers\s*:|"compile[".]|\bcompile\s*:\s*[\[&"]|Mix\.Task\.run|(elixirc|erlc)_paths\b[^\n]*(~[wWcCsS]|'|#\{|@[a-z])/

  defp builds_more?(text), do: Regex.match?(@builds_more, text)

  defp named?({name, _body}, dirs) do
    path = List.to_string(name)
    Enum.any?(dirs, &(path == &1 or String.starts_with?(path, &1 <> "/")))
  end

  # Hidden paths are skipped as Mix skips them (macOS `._x.ex` files).
  defp source_file?({name, _body}) do
    path = List.to_string(name)

    String.ends_with?(path, [".ex", ".erl", ".xrl", ".yrl"]) and
      not Enum.any?(Path.split(path), &String.starts_with?(&1, "."))
  end

  defp source(name, body, used) do
    cond do
      String.ends_with?(name, ".ex") and used + byte_size(body) > @max_source_bytes ->
        {:error, :source_too_large}

      String.ends_with?(name, ".ex") ->
        elixir_source(name, body, used)

      String.ends_with?(name, ".erl") ->
        {:ok, [{:module, Path.basename(name, ".erl")}], used}

      String.ends_with?(name, [".xrl", ".yrl"]) ->
        {:ok, [{:module, Path.basename(name, Path.extname(name))}], used}

      true ->
        {:ok, [], used}
    end
  end

  # An unparsable `.ex` makes the result unknown (a newer Elixir may parse
  # it), except an EEx template outside `lib/`, which nothing compiles.
  defp elixir_source(name, body, used) do
    case elixir_modules(body) do
      {:ok, modules} ->
        {:ok, modules, used + byte_size(body)}

      :error ->
        if String.starts_with?(name, "lib/") or not String.contains?(body, "<%"),
          do: {:error, {:unparsed, name}},
          else: {:ok, [], used}
    end
  end

  # `{<<"app">>,<<"name">>}.`, read without creating atoms.
  defp app(meta) when is_binary(meta) do
    case Regex.run(~r/\{\s*<<"app">>\s*,\s*<<"([a-z][a-z0-9_]*)">>\s*\}/, meta) do
      [_, app] -> app
      _ -> nil
    end
  end

  defp app(_meta), do: nil

  defp elixir_modules(body) do
    with true <- String.valid?(body),
         {:ok, ast} <-
           Code.string_to_quoted(body,
             static_atoms_encoder: fn name, _meta -> {:ok, {:atom, name}} end,
             existing_atoms_only: true,
             columns: false,
             emit_warnings: false
           ) do
      {:ok, ast |> walk(nil, []) |> Enum.uniq()}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp walk({{:atom, kind}, _, [name_ast | rest]}, outer, acc)
       when kind in ["defmodule", "defprotocol"] do
    tag = if kind == "defprotocol", do: :protocol, else: :module

    case alias_name(name_ast, outer) do
      nil -> walk(rest, outer, acc)
      name -> walk(rest, name, [{tag, name} | acc])
    end
  end

  defp walk({{:atom, "defimpl"}, _, [proto_ast | rest]}, outer, acc) do
    proto = alias_name(proto_ast, nil)
    fors = rest |> Enum.filter(&is_list/1) |> Enum.flat_map(&for_option/1)
    fors = if fors == [] and outer, do: [outer], else: Enum.map(fors, &alias_name(&1, nil))

    impls =
      for f <- fors,
          is_binary(proto) and is_binary(f),
          do: {:impl, proto <> "." <> String.replace_prefix(f, "Elixir.", "")}

    walk(rest, outer, impls ++ acc)
  end

  defp walk({a, _meta, args}, outer, acc), do: walk(args, outer, walk(a, outer, acc))
  defp walk({l, r}, outer, acc), do: walk(r, outer, walk(l, outer, acc))
  defp walk(list, outer, acc) when is_list(list), do: Enum.reduce(list, acc, &walk(&1, outer, &2))
  defp walk(_other, _outer, acc), do: acc

  defp for_option(kw) do
    Enum.flat_map(kw, fn
      {key, value} when key in [:for, {:atom, "for"}] -> List.wrap(value)
      _ -> []
    end)
  end

  defp alias_name({:__aliases__, _, parts}, outer) do
    names = for {:atom, p} <- parts, do: p

    cond do
      length(names) != length(parts) -> nil
      hd(names) == "Elixir" -> Enum.join(names, ".")
      is_binary(outer) -> outer <> "." <> Enum.join(names, ".")
      true -> "Elixir." <> Enum.join(names, ".")
    end
  end

  defp alias_name({:atom, name}, _outer), do: name
  defp alias_name(_other, _outer), do: nil
end
