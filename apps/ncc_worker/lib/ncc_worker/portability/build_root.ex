defmodule NccWorker.Portability.BuildRoot do
  @moduledoc """
  Spec R2: the build root may appear in a package's beams only as diagnostic
  metadata. Searches `LitT`, `StrT`, `AtU8`/`Atom` and `Attr` of every beam in an
  `ebin`, and the `.app`, for the roots (project dir, OTP root, Elixir install,
  `HOME`, `MIX_HOME`, `HEX_HOME`).

  Allowed shapes: a string that is a closure file, its own real path and
  outside every `priv/`, inside `{:keep, {file, line}}`, a `file` map key, a
  `{:file, value}` pair, or `{module, {fun, arity}, file, line}`. In `Attr`, an
  `external_resource` entry may also reach a closure file through Mix's
  `_build/<env>/lib/<d>/priv` link: it only drives Mix's own recompilation.
  Anything else refuses: a root in an atom, a bitstring, a file list
  (`__mix_recompile__?/0`), the string or atom table, or the `.app`. `CInf`,
  `Dbgi`, `Docs` and `Line` are metadata and are not read.

  Beams are untrusted: read with a bounded IFF reader (not `:beam_lib`, which
  gunzips without a bound) and `NccWorker.Portability.Etf` (no atoms made). An
  unreadable beam or `.app`, a missing `ebin`, or a compressed term is
  `{:error, reason}`, which the judge reports as "could not be judged", never a
  pass.

  Exceptions, returned as observations rather than refusals:

    * a literal that is exactly the real path of a closure source file (`.ex`,
      `.exs`, `.erl`, `.hrl`, not under the dependency's `priv/` or `test/`).
      Ecto's query macros build `%{file: __ENV__.file}` at runtime.
    * with `closure_dir?:`, the real path of a source directory of a closure
      dependency (`build_root_recompile_dir`), when only the module's
      `__mix_recompile__?/0` holds it (Phoenix `embed_templates`) and no other
      function or beam refers to that function. Mix calls it only while
      compiling that dependency's own project, and a served build ships no
      manifest, so the path never runs on a user's machine.

  The substring scan finds a root in a binary, atom, charlist or any run of
  code points in a list, but not one split across separate terms (such as
  `Path.split/1` parts).
  """

  alias NccWorker.Portability.{Context, Etf}

  @max_literal_bytes 64 * 1024 * 1024
  @max_file_bytes 256 * 1024 * 1024
  @chunks ~w(StrT AtU8 Atom LitT Attr)

  @source_extensions ~w(.ex .exs .erl .hrl)

  @type observation :: {:observe, String.t(), String.t()}

  @doc """
  `:ok` when no root appears outside the allowed shapes, `{:observe,
  observations}` when the only other occurrences are bare closure source
  paths (each `{:observe, "build_root_source_path", "<root>/..."}`, once),
  else the first refusal or error.
  """
  @pattern {__MODULE__, :pattern}

  @spec check(String.t(), [String.t()], (String.t() -> boolean()), keyword()) ::
          :ok | {:observe, [observation()]} | {:refuse, String.t()} | {:error, String.t()}
  def check(ebin, roots, closure_file?, opts \\ []) do
    roots = needles(roots)

    with {:ok, by_module} <- scan_ebin(ebin, roots, closure_file?, opts),
         do: observations(by_module, roots)
  end

  @doc """
  The beams of `ebin` (by file name, `"Elixir.Foo"` or `"foo"`) whose
  literal table holds a bare closure source path, the observation of
  `check/3`, sorted. Errors and refusals as `check/3`'s.
  """
  @spec source_path_modules(String.t(), [String.t()], (String.t() -> boolean())) ::
          {:ok, [String.t()]} | {:refuse, String.t()} | {:error, String.t()}
  def source_path_modules(ebin, roots, closure_file?) do
    with {:ok, by_module} <- scan_ebin(ebin, needles(roots), closure_file?, []),
         do: {:ok, by_module |> Enum.map(&elem(&1, 0)) |> Enum.sort()}
  end

  @doc """
  S4 (`NccWorker.Portability.Relocate`): the beams of `ebin` (by file name,
  `"Elixir.Foo"`) that `check/4` refuses on their own, sorted: the modules
  whose beams hold a root outside every allowed shape. A template root is
  judged across the `ebin` (`build_root_recompile_dir`): a module whose only
  root is one counts when that cross-check refuses. Errors as `check/4`'s.
  """
  @spec refusing_modules(String.t(), [String.t()], (String.t() -> boolean()), keyword()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def refusing_modules(ebin, roots, closure_file?, opts \\ []) do
    roots = needles(roots)
    dir? = Keyword.get(opts, :closure_dir?, fn _ -> false end)

    with :ok <- ebin_dir(ebin) do
      ebin
      |> files("*.beam")
      |> Enum.reduce_while({:ok, [], []}, &judged_beam(&1, &2, roots, closure_file?, dir?))
      |> recompile_refusals(ebin)
    end
  end

  defp judged_beam(path, {:ok, refusing, observed}, roots, closure_file?, dir?) do
    name = Path.basename(path, ".beam")

    case check_beam(path, roots, closure_file?, dir?) do
      {:ok, []} -> {:cont, {:ok, refusing, observed}}
      {:ok, list} -> {:cont, {:ok, refusing, [{name, list} | observed]}}
      {:refuse, _} -> {:cont, {:ok, [name | refusing], observed}}
      {:error, _} = error -> {:halt, error}
    end
  end

  defp recompile_refusals({:ok, refusing, observed}, ebin) do
    holders =
      for {name, list} <- observed,
          dirs = for({:recompile_dir, dir} <- list, do: dir),
          dirs != [],
          into: %{},
          do: {name, dirs}

    code =
      if holders == %{},
        do: %{},
        else: ebin |> files("*.beam") |> Map.new(&{Path.basename(&1, ".beam"), disasm(&1)})

    refs =
      for {name, _} <- holders, {:ok, {module, _}} <- [code[name]], into: MapSet.new() do
        {module, :__mix_recompile__?, 0}
      end

    unattributed =
      for {name, dirs} <- holders, not attributed?(name, dirs, code, refs), do: name

    {:ok, Enum.sort(Enum.uniq(refusing ++ unattributed))}
  end

  defp recompile_refusals(error, _ebin), do: error

  defp scan_ebin(ebin, roots, closure_file?, opts) do
    dir? = Keyword.get(opts, :closure_dir?, fn _ -> false end)

    with :ok <- ebin_dir(ebin),
         {:ok, by_module} <-
           each(files(ebin, "*.beam"), &observed_beam(&1, roots, closure_file?, dir?)),
         {:ok, []} <- each(files(ebin, "*.app"), &check_app(&1, roots)),
         :ok <- attribute_recompile_dirs(ebin, by_module, roots),
         do: {:ok, by_module}
  end

  defp observed_beam(path, roots, closure_file?, dir?) do
    case check_beam(path, roots, closure_file?, dir?) do
      {:ok, []} -> :ok
      {:ok, observed} -> {:ok, [{Path.basename(path, ".beam"), observed}]}
      other -> other
    end
  end

  defp observations(by_module, roots) do
    by_module
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.map(fn
      {:recompile_dir, dir} -> {:observe, "build_root_recompile_dir", snippet_text(dir, roots)}
      path -> {:observe, "build_root_source_path", snippet_text(path, roots)}
    end)
    |> Enum.uniq()
    |> then(&if(&1 == [], do: :ok, else: {:observe, &1}))
  end

  @program_evidence [:shell_evidence, :os_exec_evidence, :executable_lookup_evidence]

  @doc """
  `check/3` on a package's `ebin`, where a bare closure source path, there
  otherwise an observation, refuses when the same module runs programs,
  opens ports or looks up executables.

  A bare source path is cosmetic only while no code hands it to something
  outside the BEAM. A module that holds one and also runs a program could
  pass it to that program at runtime, where a local compile would pass the
  user's own path: refused as a baked build path, naming the first module
  (sorted) that holds a path and makes such a call. Judged per module, by
  `BeamScanner`'s evidence, which names the beam each call is in: a path
  held in one module and run from another, in the package or a dependency,
  stays an observation, unless any module of the package itself (not the
  closure) runs a shell, `:os.cmd/1,2` or `System.shell/1,2`: they return
  the shell's error text rather than raising, so a missing path handed to it from another module fails
  silently (`foo_paths` returning `filename:dirname(?FILE)`, `foo_build`
  running `os:cmd("cd " ++ Dir ++ " && make helper")` and ignoring the
  output). Then any bare source path refuses, naming the first module
  (sorted) that holds one. Ecto's query metadata (`file: __ENV__.file` in
  a struct built at runtime) and log lines that carry the path are the
  usual holders.

  The `ebin` is read once, and scanned with `BeamScanner.analyze/1` for the
  calls only when a path was found; a beam that scan cannot read is an
  error, never a pass.
  """
  @spec program_source_paths(String.t(), [String.t()], (String.t() -> boolean()), keyword()) ::
          :ok | {:observe, [observation()]} | {:refuse, String.t()} | {:error, String.t()}
  def program_source_paths(ebin, roots, closure_file?, opts \\ []) do
    roots = needles(roots)

    case scan_ebin(ebin, roots, closure_file?, opts) do
      {:ok, []} ->
        :ok

      {:ok, by_module} ->
        holders = MapSet.new(by_module, &elem(&1, 0))

        with :ok <- runs_programs(ebin, holders),
             do: observations(by_module, roots)

      other ->
        other
    end
  end

  defp runs_programs(ebin, holders) do
    scan = BeamScanner.analyze(Path.dirname(ebin))

    if scan.errors != [] do
      {:error, "beam scan: " <> (scan.errors |> Enum.take(3) |> Enum.join("; "))}
    else
      same_module =
        @program_evidence
        |> Enum.flat_map(&Map.fetch!(scan, &1))
        |> Enum.map(&Path.basename(&1.file, ".beam"))
        |> Enum.filter(&MapSet.member?(holders, &1))
        |> Enum.sort()

      shell? = scan.shell_evidence != []

      cond do
        same_module != [] ->
          {:refuse,
           "bakes the build path: #{hd(same_module)} (a source path in a module that runs programs)"}

        shell? ->
          {:refuse,
           "bakes the build path: #{holders |> Enum.sort() |> hd()} " <>
             "(a source path in a package that runs a shell)"}

        true ->
          :ok
      end
    end
  end

  @recompile :__mix_recompile__?

  # A template root is allowed only in Phoenix's generated `__mix_recompile__?/0`,
  # which a served build never runs. Anything unreadable refuses.
  defp attribute_recompile_dirs(ebin, by_module, roots) do
    holders =
      for {module, observed} <- by_module,
          dirs = for({:recompile_dir, dir} <- observed, do: dir),
          dirs != [],
          into: %{},
          do: {module, dirs}

    if holders == %{}, do: :ok, else: attribute(files(ebin, "*.beam"), holders, roots)
  end

  defp attribute(paths, holders, roots) do
    code = Map.new(paths, &{Path.basename(&1, ".beam"), disasm(&1)})

    refs =
      for {name, _dirs} <- holders, {:ok, {module, _}} <- [code[name]], into: MapSet.new() do
        {module, @recompile, 0}
      end

    Enum.find_value(Enum.sort(holders), :ok, fn {name, dirs} ->
      if attributed?(name, dirs, code, refs), do: nil, else: refusal(name, hd(dirs), roots)
    end)
  end

  defp attributed?(name, dirs, code, refs) do
    with {:ok, {module, functions}} <- code[name],
         true <- MapSet.member?(refs, {module, @recompile, 0}),
         true <- Enum.any?(functions, &match?({:function, @recompile, 0, _, _}, &1)) do
      Enum.all?(code, fn
        {^name, {:ok, {_, fs}}} ->
          not Enum.any?(fs, &(not recompile?(&1) and mentions?(&1, dirs, refs)))

        {_other, {:ok, {_, fs}}} ->
          not Enum.any?(fs, &mentions?(&1, [], refs))

        {_other, :error} ->
          false
      end)
    else
      _ -> false
    end
  end

  defp recompile?(function), do: match?({:function, @recompile, 0, _, _}, function)

  # A longer literal holding the dir (a template under it) is judged by the
  # literal scan on its own.
  defp mentions?(term, dirs, _refs) when is_binary(term), do: term in dirs

  defp mentions?({:extfunc, m, f, a}, _dirs, refs), do: MapSet.member?(refs, {m, f, a})

  defp mentions?(term, dirs, refs) when is_tuple(term) do
    MapSet.member?(refs, term) or mentions?(Tuple.to_list(term), dirs, refs)
  end

  defp mentions?([head | tail], dirs, refs),
    do: mentions?(head, dirs, refs) or mentions?(tail, dirs, refs)

  defp mentions?(term, dirs, refs) when is_map(term),
    do: mentions?(Map.to_list(term), dirs, refs)

  defp mentions?(term, dirs, refs) when is_function(term) do
    info = Function.info(term)

    MapSet.member?(refs, {info[:module], info[:name], info[:arity]}) or
      mentions?(Keyword.get(info, :env, []), dirs, refs)
  end

  defp mentions?(_term, _dirs, _refs), do: false

  defp disasm(path) do
    name = Path.basename(path, ".beam")

    with {:ok, binary} <- read(path, name),
         {:ok, plain} <- container(binary, name),
         {:beam_file, module, _exports, _attrs, _info, functions} when is_atom(module) <-
           :beam_disasm.file(plain) do
      {:ok, {module, functions}}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  # A missing ebin means the caller looked in the wrong place: never a pass.
  # sobelow_skip ["Traversal.FileModule"]
  defp ebin_dir(ebin) when is_binary(ebin) do
    if File.dir?(ebin), do: :ok, else: {:error, "no ebin #{Path.basename(ebin)}"}
  end

  defp ebin_dir(ebin), do: {:error, "no ebin #{inspect(ebin)}"}

  defp each(paths, fun) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      case fun.(path) do
        :ok -> {:cont, {:ok, acc}}
        {:ok, observed} -> {:cont, {:ok, acc ++ observed}}
        other -> {:halt, other}
      end
    end)
  end

  defp files(ebin, pattern), do: ebin |> Path.join(pattern) |> Path.wildcard() |> Enum.sort()

  # The Latin-1 reading catches a charlist of a path's UTF-8 bytes.
  defp needles(roots) do
    roots
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.flat_map(&[&1, :unicode.characters_to_binary(&1, :latin1)])
    |> Enum.uniq()
  end

  defp check_beam(path, roots, closure_file?, dir?) do
    module = Path.basename(path, ".beam")

    with {:ok, binary} <- read(path, module),
         {:ok, chunks} <- chunks(binary, module),
         :ok <- search_bytes(chunks["StrT"], roots, module, "string table"),
         :ok <- search_bytes(chunks["AtU8"], roots, module, "atom table"),
         :ok <- search_bytes(chunks["Atom"], roots, module, "atom table"),
         {:ok, observed} <- literals(chunks["LitT"], roots, {closure_file?, dir?}, module),
         :ok <- attributes(chunks["Attr"], roots, closure_file?, module) do
      {:ok, observed}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read(path, name) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file_bytes <-
           File.stat(path),
         {:ok, binary} <- File.read(path) do
      {:ok, binary}
    else
      _ -> {:error, "unreadable beam #{name}"}
    end
  end

  # A `-compile(compressed)` beam is inflated once, to at most 64 MiB; a nested
  # gzip is refused.
  defp chunks(<<31, 139, _::binary>> = gz, module) do
    with {:ok, inflated} <- container(gz, module), do: chunks(inflated, module)
  end

  # A chunk this module reads may appear only once.
  defp chunks(<<"FOR1", size::32, "BEAM", body::binary>>, module)
       when size == byte_size(body) + 4,
       do: chunk_list(body, %{}, module)

  defp chunks(_binary, module), do: {:error, "unreadable beam #{module} (not a beam container)"}

  defp container(<<31, 139, _::binary>> = gz, module) do
    case Etf.gunzip(gz, @max_literal_bytes) do
      {:ok, <<"FOR1", _::binary>> = inflated} -> {:ok, inflated}
      {:ok, _other} -> {:error, "unreadable beam #{module} (not a beam container)"}
      {:error, why} -> {:error, "unreadable beam #{module} (gzip #{why})"}
    end
  end

  defp container(binary, _module), do: {:ok, binary}

  defp chunk_list(<<>>, acc, _module), do: {:ok, acc}

  defp chunk_list(
         <<id::binary-size(4), len::32, data::binary-size(len), rest::binary>>,
         acc,
         module
       ) do
    pad = rem(4 - rem(len, 4), 4)

    cond do
      id in @chunks and Map.has_key?(acc, id) ->
        {:error, "unreadable beam #{module} (duplicate #{id})"}

      byte_size(rest) < pad and rest != <<>> ->
        {:error, "unreadable beam #{module} (truncated)"}

      true ->
        chunk_list(skip(rest, pad), keep(acc, id, data), module)
    end
  end

  defp chunk_list(_rest, _acc, module), do: {:error, "unreadable beam #{module} (truncated)"}

  defp skip(rest, pad) when byte_size(rest) < pad, do: <<>>
  defp skip(rest, pad), do: binary_part(rest, pad, byte_size(rest) - pad)

  defp keep(acc, id, data) when id in @chunks, do: Map.put(acc, id, data)
  defp keep(acc, _id, _data), do: acc

  defp search_bytes(data, roots, module, where) when is_binary(data) do
    case Enum.find(roots, &(:binary.match(data, &1) != :nomatch)) do
      nil -> :ok
      _root -> {:refuse, "bakes the build path: #{module} #{where} \"<root>\""}
    end
  end

  defp search_bytes(nil, _roots, _module, _where), do: :ok

  defp literals(nil, _roots, _closure_file?, _module), do: {:ok, []}

  # One entry at a time, so only one decoded literal is in memory.
  defp literals(chunk, roots, closure_file?, module) do
    result =
      fold_literal_table(chunk, {:ok, []}, fn tree, {:ok, observed} ->
        literal_outcome(tree, observed, roots, closure_file?, module)
      end)

    case result do
      {:ok, outcome} -> outcome
      {:error, _} = error -> error
    end
  end

  defp literal_outcome({:string, s} = tree, observed, roots, {closure_file?, dir?}, module) do
    cond do
      not contains_root?(s, roots) -> scan_outcome(tree, observed, roots, closure_file?, module)
      source_path?(s, roots, closure_file?) -> {:cont, {:ok, [s | observed]}}
      source_dir?(s, roots, dir?) -> {:cont, {:ok, [{:recompile_dir, s} | observed]}}
      true -> scan_outcome(tree, observed, roots, closure_file?, module)
    end
  end

  defp literal_outcome(tree, observed, roots, {closure_file?, _dir?}, module),
    do: scan_outcome(tree, observed, roots, closure_file?, module)

  defp scan_outcome(tree, observed, roots, closure_file?, module) do
    case scan(tree, false, roots, closure_file?) do
      nil -> {:cont, {:ok, observed}}
      offending -> {:halt, refusal(module, offending, roots)}
    end
  end

  # The string itself must be the real path: a `_build` or other symlinked path
  # that only resolves into the closure does not count.
  defp source_path?(s, roots, closure_file?) do
    Path.type(s) == :absolute and Path.extname(s) in @source_extensions and
      not priv_or_test?(s, roots) and Context.realpath(s) == s and closure_file?.(s)
  end

  # A candidate only: `attribute_recompile_dirs/3` decides.
  defp source_dir?(s, roots, dir?) do
    Path.type(s) == :absolute and not priv_or_test?(s, roots) and Context.realpath(s) == s and
      dir?.(s)
  end

  defp priv_or_test?(s, roots) do
    parts = Path.split(s)
    Enum.any?(roots, &priv_or_test_under?(parts, Path.split(&1)))
  end

  defp priv_or_test_under?(parts, root_parts) do
    List.starts_with?(parts, root_parts) and
      priv_or_test_rel?(Enum.drop(parts, length(root_parts)))
  end

  defp priv_or_test_rel?(["deps", _dep, top | _]), do: top in ["priv", "test"]
  defp priv_or_test_rel?(["deps_" <> _target, _dep, top | _]), do: top in ["priv", "test"]
  defp priv_or_test_rel?([top | _]), do: top in ["priv", "test"]
  defp priv_or_test_rel?([]), do: true

  @doc """
  Decodes a `LitT` chunk into its literals, in order. The header is the
  inflated size (`0` for an uncompressed table, which OTP 28 writes); either
  size over 64 MiB is an error. Public for tests.
  """
  @spec literal_table(binary() | nil) :: {:ok, [Etf.tree()]} | {:error, String.t()}
  def literal_table(nil), do: {:ok, []}

  def literal_table(chunk) do
    with {:ok, trees} <- fold_literal_table(chunk, [], &{:cont, [&1 | &2]}),
         do: {:ok, Enum.reverse(trees)}
  end

  defp fold_literal_table(<<size::32, _rest::binary>>, _acc, _fun) when size > @max_literal_bytes,
    do: {:error, "literal table larger than 64 MiB"}

  defp fold_literal_table(<<0::32, table::binary>>, _acc, _fun)
       when byte_size(table) > @max_literal_bytes,
       do: {:error, "literal table larger than 64 MiB"}

  defp fold_literal_table(<<0::32, table::binary>>, acc, fun), do: entries(table, acc, fun)

  defp fold_literal_table(<<size::32, compressed::binary>>, acc, fun) do
    case Etf.inflate(compressed, size) do
      {:ok, table} -> entries(table, acc, fun)
      {:error, why} -> {:error, "literal table " <> why}
    end
  end

  defp fold_literal_table(_chunk, _acc, _fun), do: {:error, "literal table truncated"}

  defp entries(<<count::32, rest::binary>>, acc, fun) when count * 4 <= byte_size(rest),
    do: entries(rest, count, acc, fun)

  defp entries(_table, _acc, _fun), do: {:error, "literal table truncated"}

  defp entries(<<>>, 0, acc, _fun), do: {:ok, acc}

  defp entries(<<len::32, term::binary-size(len), rest::binary>>, n, acc, fun) when n > 0 do
    with {:ok, tree} <- literal(term),
         {:cont, acc} <- fun.(tree, acc) do
      entries(rest, n - 1, acc, fun)
    else
      {:halt, acc} -> {:ok, acc}
      {:error, _} = error -> error
    end
  end

  defp entries(_rest, _n, _acc, _fun), do: {:error, "literal table truncated"}

  defp literal(<<131, 80, _::binary>>), do: {:error, "literal table: compressed literal"}

  defp literal(term) do
    case Etf.decode(term) do
      {:ok, tree} -> {:ok, tree}
      {:error, why} -> {:error, "literal table: " <> why}
    end
  end

  defp attributes(nil, _roots, _closure_file?, _module), do: :ok

  defp attributes(<<131, 80, _::binary>>, _roots, _closure_file?, module),
    do: {:error, "attributes of #{module}: compressed term"}

  defp attributes(chunk, roots, closure_file?, module) do
    case Etf.decode(chunk) do
      {:ok, tree} ->
        case scan(tree, false, roots, closure_file?) do
          nil -> :ok
          offending -> refusal(module, offending, roots)
        end

      {:error, why} ->
        {:error, "attributes of #{module}: " <> why}
    end
  end

  defp refusal(module, offending, roots),
    do: {:refuse, "bakes the build path: #{module} #{snippet(offending, roots)}"}

  # The first offending string, or nil. `allowed?` is `:file` for the metadata
  # shapes and `:resource` for `external_resource`, where a symlinked path is fine.
  defp scan({:string, s}, allowed?, roots, ok?) do
    if contains_root?(s, roots) and not allowed_file?(s, allowed?, ok?), do: s
  end

  defp scan({:atom, name}, _allowed?, roots, _ok?), do: if(contains_root?(name, roots), do: name)

  defp scan({:bits, bytes}, _allowed?, roots, _ok?),
    do: if(contains_root?(bytes, roots), do: bytes)

  # Each run of code points is scanned on its own, so a root in iodata or
  # before an improper tail is found.
  defp scan({:list, items, tail} = node, allowed?, roots, ok?) do
    case charlist(node) do
      nil -> runs(items, roots) || any([tail | items], roots, ok?)
      string -> scan({:string, string}, allowed?, roots, ok?)
    end
  end

  defp scan({:tuple, [{:atom, "keep"}, {:tuple, [file, {:int, _}]}]}, _a, roots, ok?),
    do: scan(file, :file, roots, ok?)

  defp scan({:tuple, [{:atom, "file"}, file]}, _a, roots, ok?), do: scan(file, :file, roots, ok?)

  defp scan(
         {:tuple, [{:atom, _} = m, {:tuple, [{:atom, _} = f, {:int, _}]}, file, {:int, _}]},
         _a,
         roots,
         ok?
       ),
       do: any([m, f], roots, ok?) || scan(file, :file, roots, ok?)

  defp scan({:tuple, [{:atom, "external_resource"}, {:list, files, tail}]}, _a, roots, ok?),
    do: scan(tail, false, roots, ok?) || Enum.find_value(files, &scan(&1, :resource, roots, ok?))

  defp scan({:tuple, items}, _a, roots, ok?), do: any(items, roots, ok?)

  defp scan({:map, pairs}, _a, roots, ok?) do
    Enum.find_value(pairs, fn {key, value} ->
      scan(key, false, roots, ok?) || scan(value, key == {:atom, "file"} && :file, roots, ok?)
    end)
  end

  defp scan({:export, m, f, _arity}, _a, roots, ok?), do: any([m, f], roots, ok?)
  defp scan({:fun, m, vars}, _a, roots, ok?), do: any([m | vars], roots, ok?)

  defp scan({kind, node}, _a, roots, ok?) when kind in [:pid, :port, :ref],
    do: scan(node, false, roots, ok?)

  defp scan(_other, _allowed?, _roots, _ok?), do: nil

  defp allowed_file?(s, :resource, ok?), do: ok?.(s)

  defp allowed_file?(s, :file, ok?),
    do: "priv" not in Path.split(s) and Context.realpath(s) == s and ok?.(s)

  defp allowed_file?(_s, _not_allowed, _ok?), do: false

  defp any(nodes, roots, ok?), do: Enum.find_value(nodes, &scan(&1, false, roots, ok?))

  defp charlist({:list, [_ | _] = items, {:list, [], nil}}) do
    if Enum.all?(items, &codepoint?/1) do
      items |> Enum.map(fn {:int, c} -> c end) |> List.to_string()
    end
  end

  defp charlist(_node), do: nil

  defp runs(items, roots) do
    items
    |> Enum.chunk_by(&codepoint?/1)
    |> Enum.find_value(&run_root(&1, roots))
  end

  defp run_root([first | _] = run, roots) do
    if codepoint?(first), do: charlist_root(run, roots)
  end

  defp charlist_root(run, roots) do
    string = run |> Enum.map(fn {:int, c} -> c end) |> List.to_string()
    if contains_root?(string, roots), do: string
  end

  defp codepoint?({:int, c}), do: c in 0..0xD7FF or c in 0xE000..0x10FFFF
  defp codepoint?(_node), do: false

  defp contains_root?(_s, []), do: false
  defp contains_root?(s, roots), do: :binary.match(s, pattern(roots)) != :nomatch

  # Cached: a beam's literals are scanned against the same roots thousands of times.
  defp pattern(roots) do
    case Process.get(@pattern) do
      {^roots, compiled} ->
        compiled

      _ ->
        compiled = :binary.compile_pattern(roots)
        Process.put(@pattern, {roots, compiled})
        compiled
    end
  end

  # `<root>` so the reason names what was baked, not where this run built.
  defp snippet(s, roots),
    do: s |> snippet_text(roots) |> inspect(printable_limit: 120) |> String.slice(0, 160)

  defp snippet_text(s, roots), do: :binary.replace(s, roots, "<root>", [:global])

  # The .app has no allowed shape: any root in it refuses.
  defp check_app(path, roots) do
    name = Path.basename(path)

    case read(path, name) do
      {:ok, binary} -> search_bytes(binary, roots, name, "application file")
      {:error, _} -> {:error, "unreadable application file #{name}"}
    end
  end
end
