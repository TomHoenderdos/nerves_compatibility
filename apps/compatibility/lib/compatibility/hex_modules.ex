defmodule Compatibility.HexModules do
  @moduledoc """
  The modules a Hex tarball's sources define, shared by the worker's judge
  (`NccWorker.Portability.Declared`: a declared-absent dependency's
  modules) and the portal's module index (`Portal.Catalog.ModuleIndex`: the
  modules each popular package's latest release defines).

  Every literal `defmodule`, `defprotocol` and `defimpl` name in the
  tarball's `.ex` sources that Mix compiles (S10 review U9: `lib/` and the
  dirs `mix.exs` names, not bundled examples; every source where a build
  script or hook can compile more, re-review R5-2) (an implementation is
  `Protocol.For`), parsed
  without creating atoms, and the module of every `.erl` source, its file's
  base name (S10 review S5: `compile:file` refuses a `-module` other than
  the file's name, and `-module (x).`, `-module(?M).` or a `-module` in an
  included `.hrl` defeat a regex on the form). A
  module a macro defines is not found. Bounded: the tarball at
  `Compatibility.StaticPriv.max_tarball_bytes/0` (or `:max_tarball`), its
  contents at 64 MiB inflated, 5,000 source files and 64 MiB of parsed
  Elixir source (an Erlang source is named by its file, not read).
  Never raises.
  """

  @max_contents_bytes 64 * 1024 * 1024
  # Elixir source parsed per tarball: aws 1.0.16 ships 45 MiB of generated
  # Elixir in 442 files (the largest 1.7 MiB), parsed one file at a time.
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

  # S10 review U9: only the dirs Mix or rebar3 compiles. Elixir sources:
  # `lib/`, and every dir a string literal in `mix.exs` names (an
  # `elixirc_paths` clause names its dirs so, in any env: a superset of
  # what a dep compiles). Erlang, leex and yecc sources: `src/`, and every
  # dir a literal in `mix.exs` or `rebar.config` names (`erlc_paths`,
  # `src_dirs`). Bundled examples (`examples/x/deps/postgrex`) are no
  # source. Every source is read (re-review R5-2) when the build can compile
  # what those files do not name: a build script (`rebar.config.script`, a
  # Makefile, `erlang.mk`: gpb's post-compile hook compiles
  # `descr_src/gpb_compile_descr.erl` into its ebin), a rebar3 hook, a Mix
  # compiler list or a compile alias, a computed path (`Path.join/2`,
  # `Path.wildcard/1`, `filename:join`), or paths that are no string
  # literals (a sigil, a charlist, an interpolation, an attribute).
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

  # A source file Mix would read: `.ex`, `.erl`, `.xrl`, `.yrl`, under no
  # hidden directory and not hidden itself (Mix's `lib/**/*.ex` never
  # matches macOS's `._x.ex` AppleDouble files). Only these count against
  # the file cap: a package of icons is not a package of sources.
  defp source_file?({name, _body}) do
    path = List.to_string(name)

    String.ends_with?(path, [".ex", ".erl", ".xrl", ".yrl"]) and
      not Enum.any?(Path.split(path), &String.starts_with?(&1, "."))
  end

  # Only Elixir sources count against the parse cap: an Erlang source is
  # named by its file and not read.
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

  # A `.ex` file read here that does not parse makes the tarball unreadable
  # (re-review R5-2: what a newer Elixir compiles, this one may not parse),
  # unless it is an EEx template outside `lib/` (`<%`: phoenix's
  # `priv/templates`, nerves_bootstrap's `templates/`), which nothing
  # compiles as it is.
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

  # No atom is created: every atom of the source comes back as {:atom, name}.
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

  # A literal alias, nested under the enclosing module unless it starts at
  # `Elixir`; `__MODULE__` or anything dynamic names nothing.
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
