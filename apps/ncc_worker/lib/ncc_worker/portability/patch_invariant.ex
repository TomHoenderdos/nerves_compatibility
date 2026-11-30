defmodule NccWorker.Portability.PatchInvariant do
  @moduledoc """
  Judge revision 37: whether a module-body `System.version/0` read on one
  line of a closure dependency's source keeps only the major and minor of
  the version, so its result is the same on every patch of the built minor
  (`NccWorker.Portability.ElixirVersion`). Syntactic and strict; anything
  not exactly one of the shapes below is `:error`, and the read keeps
  refusing as before.

  The source is parsed under `MixExsSlice.quoted/1`'s bounds, and every
  pipe is rewritten first with `Macro.unpipe/1` and `Macro.pipe/3`, the
  functions `Kernel.|>/2` expands with, so `a |> f(b)` is `f(a, b)` and
  `a |> (&(...)).()` is `(&(...)).(a)`. `R` below is the call
  `System.version()` with the alias exactly `System`. The forms, each the
  whole expression that takes `R`:

    * `float`: `elem(Float.parse(R), 0)`. `Float.parse/1` reads digits, an
      optional `.digits` and an exponent only after `e` or `E`; after
      `major.minor` a version has a `.`, so the float is `major.minor` on
      every patch, pre-release and build, and `elem(_, 0)` drops the rest,
      which holds the patch (mimic 2.5.0's `@elixir_version`);
    * `field`: `Version.parse!(R).major` or `.minor` (the shape of wallaby
      0.31.0's `@binread_arg`, whose line follows `use Supervisor` and so
      stays on its reviewed entry);
    * `capture`: `(&(B)).(Version.parse!(R))` with `B` a safe expression of
      `&1` (dialyxir 1.4.8's and 1.4.9's `&(&1.major >= 1 and &1.minor >=
      15)`);
    * `case`: `case Version.parse(R) do ... end` whose clauses are each
      `{:ok, v}`, `{:ok, _}`, `:error` or `_`, with no guard and a safe
      expression of `v` (or of nothing) as body, one of them taking
      `{:ok, _}`;
    * `compare`: `R op L` or `L op R`, `op` one of `< > <= >= == != ===
      !==` and `L` a plain string matching `\\A\\d+\\.\\d+\\z` (path_glob
      0.2.0's `System.version() >= "1.11"`). Every version `v` of the minor
      starts with `P = "major.minor."` and is longer: if `L` and `P` differ
      at an index both have, that byte decides `v` against `L` for every
      `v`; else `L` (one dot, a last digit) is a proper prefix of `P`, so
      of every `v`. Never equal, and one order: every operator gives one
      answer.

  A safe expression of a placeholder `p` (`&1`, or a clause's `v`): `p.major`,
  `p.minor`, integers, `true`, `false`, `nil`, the comparisons, `and`,
  `or`, `&&`, `||`, `not`, `!`, tuples and lists of safe expressions. No
  call, variable or macro, so nothing reads `p` but its two fields
  (no `binding/0`, no `var!/1`) and nothing raises with it. `System.version()`
  always parses, so `Version.parse!/1` never raises with the string.

  `site/2` passes a line, `{:ok, %{"reads" => k, "forms" => forms}}`, only
  when all of these hold:

    * every call shaped `<...System>.version()` on the line, anywhere in the
      file (a function body, a quote, `&System.version/0`), is the `R` of a
      form, and there is at least one; `k` is how many;
    * each such form is module-level code reached unconditionally: a
      statement of a `defmodule` body (a top-level module, or a statement of
      such a body), then only an `if` or `unless` condition, an attribute's
      value, either operand of a comparison, the left operand of `&&`, `||`,
      `and` or `or`, and the operand of `not` or `!`. A read in a branch, a
      right operand, a `def`'s unquote fragment, a comprehension or a `fn`
      may run another number of times than once, so the line fails. With
      every read run exactly once, `ElixirVersion` refuses any other read
      the trace puts on the line (a callee's tail call to `System.version/0`,
      code a macro later in the file emits with the line's metadata): the
      trace's count at the site must be exactly `k`;
    * the names a form uses are Elixir's: in the whole file, no `import
      Kernel` (in any form), no `alias` naming `System`, `Version`, `Float`,
      `Code`, `Mix` or `Kernel`, as target or as `as:` (so no `alias Kernel,
      as: K` to import over it as `K`), no `require ..., as:` naming one, no
      `defmodule` whose name has one;
    * every module-level node on a line up to and including the read's is
      one of: `defmodule` with a literal name (an alias or an atom); a
      `def`, `defp`, `defmacro`, `defmacrop`, `defguard` or `defguardp` (its
      head and body are not module-level code, but its unquote fragments
      outside a nested quote are, and are walked as such); `defdelegate`
      with a literal `to:` and an atom `as:` (its head walked as a def's);
      `alias`, `import` and `require` with a literal target (an alias,
      `__MODULE__`, an atom, `Foo.{A, B}`) and data options (`as:` an
      alias, `warn:` a boolean, `only:`/`except:` a name-arity list or
      `:functions`, `:macros`, `:sigils`); an attribute read, or put with a
      value of these nodes (a typespec's value is not evaluated: only its
      fragments are walked); `if` and `unless` with `do`/`else`; `defstruct`
      and `defexception`; the operators above; a form; data (numbers, atoms,
      plain strings, lists, tuples, maps, aliases, `__MODULE__`, `~S`, `~s`,
      `~W`, `~w` without interpolation); `Code.ensure_loaded?/1` of an alias
      and `Mix.env/0` (the dependency's own Mix env, which a build records as
      `dep_env` and the client compares). A macro expanded before the read
      (`use`, an imported or required macro, a macro call as a target, an
      option or a module's name, any other call) could alias `Version` or
      import over Kernel's operators and `elem/2`; expansion is lexical and
      in source order, so what follows the read's line cannot.

  What the line does not show, `NccWorker.Portability.Events` and
  `NccWorker.Portability.ElixirVersion` check from the trace: the file is
  one Mix's compiler was handed in the window and its manifest names
  (`Context.elixir_compiled`, `CompiledSources`; a module body's frame takes
  its file from the Env it is compiled under, which a dependency can set,
  never from quote metadata), no module was compiled there under an Env no
  module body of its file made and package code loaded none itself
  (`Context.module_compiles`), no other code was loaded under any module
  the Elixir install or OTP ships, nothing was written in a build dir but
  an ebin and no module-body beam sits in one (`Context.forms_kept`), and
  the count.

  Never raises.
  """

  alias NccWorker.Portability.MixExsSlice

  @names [:System, :Version, :Float, :Code, :Mix, :Kernel]
  @name_modules [System, Version, Float, Code, Mix, Kernel]
  @comparisons [:<, :>, :<=, :>=, :==, :!=, :===, :!==]
  @short_circuit [:&&, :||, :and, :or]
  @unary [:not, :!]
  @defs [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp]
  @typespecs [:spec, :type, :typep, :opaque, :callback, :macrocallback]
  @sigils [:sigil_S, :sigil_s, :sigil_W, :sigil_w]
  @fields %{"major" => :major, "minor" => :minor}
  @ops Map.new(@comparisons, &{Atom.to_string(&1), &1})

  @enforce_keys [:ast, :names_kept?]
  defstruct [:ast, :names_kept?]

  @typedoc "A parsed, pipe-free source, judged once per read."
  @type t :: %__MODULE__{ast: Macro.t(), names_kept?: boolean()}
  @type form :: %{String.t() => String.t()}

  @doc "Parses `source` once for every read in it (`site/2`). Never raises."
  @spec analyse(String.t()) :: {:ok, t()} | :error
  def analyse(source) when is_binary(source) do
    guarded(fn ->
      with {:ok, ast} <- MixExsSlice.quoted(source) do
        {:ok, %__MODULE__{ast: unpiped(ast), names_kept?: names_kept?(ast)}}
      end
    end)
  end

  def analyse(_source), do: :error

  @doc """
  The forms of the reads on `line`, from a source string or an `analyse/1`
  result, when the line passes (see the moduledoc), else `:error`.
  """
  @spec site(String.t() | t(), term()) :: {:ok, %{String.t() => term()}} | :error
  def site(source, line) when is_binary(source) do
    with {:ok, analysis} <- analyse(source), do: site(analysis, line)
  end

  def site(%__MODULE__{ast: ast, names_kept?: true}, line) when is_integer(line) and line > 0 do
    guarded(fn ->
      st = top(ast, %{line: line, good: [], unsafe: false})
      reads = count_reads(ast, line)
      good = Enum.reverse(st.good)

      if not st.unsafe and good != [] and length(good) == reads,
        do: {:ok, %{"reads" => reads, "forms" => good}},
        else: :error
    end)
  end

  def site(_analysis, _line), do: :error

  @doc """
  What `form` (a `site/2` form) computes from the version string `version`,
  for the judge to evaluate again over the built minor; `:error` for any
  other form or a version that does not parse.
  """
  @spec evaluate(form(), String.t()) :: {:ok, term()} | :error
  def evaluate(form, version) when is_map(form) and is_binary(version) do
    guarded(fn -> {:ok, value(form, version)} end)
  end

  def evaluate(_form, _version), do: :error

  defp value(%{"form" => "float"}, v), do: v |> Float.parse() |> elem(0)

  defp value(%{"form" => "field", "field" => field}, v),
    do: Map.fetch!(Version.parse!(v), Map.fetch!(@fields, field))

  # A capture's body or a clause's sees the struct's major and minor only.
  defp value(%{"form" => form}, v) when form in ["capture", "case"],
    do: Map.take(Version.parse!(v), [:major, :minor])

  defp value(%{"form" => "compare", "op" => op, "literal" => lit, "side" => side}, v) do
    {left, right} = if side == "right", do: {v, lit}, else: {lit, v}
    apply(Kernel, Map.fetch!(@ops, op), [left, right])
  end

  ## The file's top level and its module-level code

  # A top-level `defmodule` body runs once; any other top-level statement is
  # module-level code whose reads never pass.
  defp top({:__block__, _meta, stmts}, st) when is_list(stmts),
    do: Enum.reduce(stmts, st, &top_stmt/2)

  defp top(stmt, st), do: top_stmt(stmt, st)

  defp top_stmt({:defmodule, _meta, [name, [do: body]]} = stmt, st) do
    if is_atom(name) or alias?(name), do: mlc(body, true, st), else: mlc(stmt, false, st)
  end

  defp top_stmt(stmt, st), do: mlc(stmt, false, st)

  # `path?`: the node runs exactly once whenever its module body does. A
  # form is kept only when its read is on the line and on the path; one on
  # another line is safe code like any other.
  defp mlc(node, path?, st) do
    case form(node) do
      {:ok, form, read} ->
        if path? and meta(read)[:line] == st.line,
          do: %{st | good: [form | st.good]},
          else: st

      nil ->
        construct(node, path?, st)
    end
  end

  # A module's name is expanded in the enclosing scope before its body: only
  # a literal one cannot be a macro that imports or aliases into it.
  defp construct({:defmodule, meta, [name, [do: body]]} = node, path?, st) do
    if is_atom(name) or alias?(name), do: mlc(body, path?, st), else: unsafe_walk(node, st, meta)
  end

  # `defdelegate/2`'s options are expanded at module level: only data.
  defp construct({:defdelegate, meta, [head, opts]} = node, _path?, st) do
    if delegate_opts?(opts), do: fragments(head, st), else: unsafe_walk(node, st, meta)
  end

  defp construct({kind, _meta, args}, _path?, st) when kind in @defs and is_list(args),
    do: fragments(args, st)

  defp construct({:@, _meta, [{name, _, value}]}, path?, st) when is_atom(name) do
    case value do
      empty when empty in [nil, []] -> st
      [spec] when name in @typespecs -> fragments(spec, st)
      [value] -> mlc(value, path?, st)
      _other -> unsafe_walk(value, st, [])
    end
  end

  # `Kernel.if/2` and `unless/2` take `do` and `else` only.
  defp construct({kw, _meta, [condition, clauses]}, path?, st)
       when kw in [:if, :unless] and is_list(clauses) do
    Enum.reduce(clauses, mlc(condition, path?, st), fn {_key, branch}, st ->
      mlc(branch, false, st)
    end)
  end

  defp construct({:__block__, _meta, stmts}, path?, st) when is_list(stmts),
    do: Enum.reduce(stmts, st, &mlc(&1, path?, &2))

  defp construct({op, _meta, [left, right]}, path?, st) when op in @short_circuit,
    do: mlc(right, false, mlc(left, path?, st))

  defp construct({op, _meta, [left, right]}, path?, st) when op in @comparisons,
    do: mlc(right, path?, mlc(left, path?, st))

  defp construct({op, _meta, [operand]}, path?, st) when op in @unary, do: mlc(operand, path?, st)

  # Only a literal target and data options: a macro call there runs in the
  # module's scope and can alias `Version` or import over Kernel.
  defp construct({env, meta, args} = node, _path?, st)
       when env in [:alias, :import, :require] and is_list(args) do
    if env_args?(args), do: st, else: unsafe_walk(node, st, meta)
  end

  defp construct({struct, _meta, args}, _path?, st)
       when struct in [:defstruct, :defexception] and is_list(args),
       do: mlc(args, false, st)

  defp construct(
         {{:., _, [{:__aliases__, _, [:Code]}, :ensure_loaded?]}, _, [arg]} = node,
         _p,
         st
       ) do
    if alias?(arg), do: st, else: unsafe_walk(node, st, elem(node, 1))
  end

  defp construct({{:., _, [{:__aliases__, _, [:Mix]}, :env]}, _meta, []}, _path?, st), do: st

  defp construct(node, _path?, st) do
    cond do
      read_shaped?(node) -> st
      data?(node) -> data(node, st)
      true -> unsafe_walk(node, st, meta(node))
    end
  end

  # Lists, tuples and maps: every element is module-level code, never on the
  # path (no form is taken as an element).
  defp data(list, st) when is_list(list), do: Enum.reduce(list, st, &mlc(&1, false, &2))
  defp data({a, b}, st), do: mlc(b, false, mlc(a, false, st))
  defp data({container, _meta, items}, st) when container in [:{}, :%{}], do: data(items, st)
  defp data(_leaf, st), do: st

  defp data?(leaf) when is_atom(leaf) or is_number(leaf) or is_binary(leaf), do: true
  defp data?(list) when is_list(list), do: true
  defp data?({_a, _b}), do: true
  defp data?({container, _meta, items}) when container in [:{}, :%{}], do: is_list(items)

  defp data?({:__aliases__, _meta, parts}) when is_list(parts),
    do: alias?({:__aliases__, [], parts})

  defp data?({:__MODULE__, _meta, ctx}) when is_atom(ctx), do: true
  defp data?({:<<>>, _meta, parts}), do: plain?(parts)

  defp data?({sigil, _meta, [{:<<>>, _, parts}, mods]}) when sigil in @sigils,
    do: plain?(parts) and is_list(mods)

  defp data?(_node), do: false

  defp plain?(parts), do: is_list(parts) and Enum.all?(parts, &is_binary/1)

  defp alias?({:__aliases__, _meta, parts}) when is_list(parts),
    do: Enum.all?(parts, &(is_atom(&1) or match?({:__MODULE__, _, ctx} when is_atom(ctx), &1)))

  defp alias?(_node), do: false

  defp env_args?([target]), do: target?(target)
  defp env_args?([target, opts]), do: target?(target) and env_opts?(opts)
  defp env_args?(_args), do: false

  # `Foo.Bar`, `__MODULE__.Bar`, `__MODULE__`, `:lists`, `Foo.{A, B}`.
  defp target?({{:., _, [base, :{}]}, _, parts}) when is_list(parts),
    do: alias?(base) and Enum.all?(parts, &alias?/1)

  defp target?({:__MODULE__, _, ctx}) when is_atom(ctx), do: true
  defp target?(target), do: is_atom(target) or alias?(target)

  defp env_opts?(opts) do
    Keyword.keyword?(opts) and
      Enum.all?(opts, fn
        {:as, value} -> alias?(value)
        {:warn, value} -> is_boolean(value)
        {key, value} when key in [:only, :except] -> imports?(value)
        _other -> false
      end)
  end

  defp imports?(kind) when kind in [:functions, :macros, :sigils], do: true

  defp imports?(list),
    do: Keyword.keyword?(list) and Enum.all?(list, fn {_name, arity} -> is_integer(arity) end)

  defp delegate_opts?(opts) do
    Keyword.keyword?(opts) and
      Enum.all?(opts, fn
        {:to, value} -> target?(value)
        {:as, value} -> is_atom(value)
        _other -> false
      end)
  end

  # A node outside the safe set: refuses the line when it is on or before
  # the read's line (or has no line); its children are walked as
  # module-level code that never runs on the path, so a read in them is bad.
  defp unsafe_walk(node, st, meta) do
    st =
      case Keyword.get(List.wrap(meta), :line) do
        line when is_integer(line) and line > st.line -> st
        _ -> %{st | unsafe: true}
      end

    children(node, st)
  end

  defp children({head, _meta, args}, st) do
    st = if is_atom(head), do: st, else: mlc(head, false, st)
    if is_list(args), do: data(args, st), else: st
  end

  defp children(other, st), do: data(other, st)

  defp meta({_head, meta, _args}) when is_list(meta), do: meta
  defp meta(_node), do: []

  # A def's (or a typespec's) unquote fragments outside a nested quote run
  # at module level, as code that never runs on the path.
  defp fragments({:quote, _meta, _args}, st), do: st

  defp fragments({fragment, _meta, [arg]}, st) when fragment in [:unquote, :unquote_splicing],
    do: mlc(arg, false, st)

  defp fragments({head, _meta, args}, st) do
    st = if is_atom(head), do: st, else: fragments(head, st)
    if is_list(args), do: fragments(args, st), else: st
  end

  defp fragments({a, b}, st), do: fragments(b, fragments(a, st))
  defp fragments(list, st) when is_list(list), do: Enum.reduce(list, st, &fragments/2)
  defp fragments(_leaf, st), do: st

  ## Forms

  defp form({:elem, _, [{{:., _, [{:__aliases__, _, [:Float]}, :parse]}, _, [r]}, 0]}),
    do: if(read?(r), do: {:ok, %{"form" => "float"}, r})

  defp form(
         {{:., _, [{{:., _, [{:__aliases__, _, [:Version]}, :parse!]}, _, [r]}, field]}, meta, []}
       )
       when field in [:major, :minor] do
    if read?(r) and meta[:no_parens] == true,
      do: {:ok, %{"form" => "field", "field" => Atom.to_string(field)}, r}
  end

  defp form(
         {{:., _, [{:&, _, [body]}]}, _,
          [{{:., _, [{:__aliases__, _, [:Version]}, :parse!]}, _, [r]}]}
       ) do
    if read?(r) and safe_expr?(body, :capture),
      do: {:ok, %{"form" => "capture"}, r}
  end

  defp form(
         {:case, _, [{{:., _, [{:__aliases__, _, [:Version]}, :parse]}, _, [r]}, [do: clauses]]}
       ) do
    if read?(r) and clauses?(clauses), do: {:ok, %{"form" => "case"}, r}
  end

  defp form({op, _, [left, right]}) when op in @comparisons do
    cond do
      read?(left) and literal?(right) -> {:ok, compare(op, right, "right"), left}
      literal?(left) and read?(right) -> {:ok, compare(op, left, "left"), right}
      true -> nil
    end
  end

  defp form(_node), do: nil

  defp compare(op, lit, side),
    do: %{"form" => "compare", "op" => Atom.to_string(op), "literal" => lit, "side" => side}

  defp literal?(lit), do: is_binary(lit) and Regex.match?(~r/\A[0-9]+\.[0-9]+\z/, lit)

  defp read?({{:., _, [{:__aliases__, _, [:System]}, :version]}, _meta, []}), do: true
  defp read?(_node), do: false

  # Any `<...System>.version()` call, as `count_reads/2` counts them.
  defp read_shaped?({{:., _, [{:__aliases__, _, parts}, :version]}, _meta, []})
       when is_list(parts),
       do: List.last(parts) == :System

  defp read_shaped?({{:., _, [:"Elixir.System", :version]}, _meta, []}), do: true
  defp read_shaped?(_node), do: false

  defp count_reads(ast, line) do
    {_ast, n} =
      Macro.prewalk(ast, 0, fn node, n ->
        if read_shaped?(node) and meta(node)[:line] == line, do: {node, n + 1}, else: {node, n}
      end)

    n
  end

  # Every clause one of `{:ok, v}`, `{:ok, _}`, `:error`, `_`, unguarded,
  # with a safe body; at least one takes `{:ok, _}`.
  defp clauses?(clauses) when is_list(clauses) and clauses != [] do
    Enum.all?(clauses, &clause?/1) and Enum.any?(clauses, &takes_ok?/1)
  end

  defp clauses?(_clauses), do: false

  defp clause?({:->, _, [[pattern], body]}) do
    case pattern do
      {:ok, {name, _, ctx}} when is_atom(name) and is_atom(ctx) ->
        safe_expr?(body, if(name == :_, do: :none, else: {:var, name, ctx}))

      :error ->
        safe_expr?(body, :none)

      {:_, _, ctx} when is_atom(ctx) ->
        safe_expr?(body, :none)

      _other ->
        false
    end
  end

  defp clause?(_clause), do: false

  defp takes_ok?({:->, _, [[{:ok, _}], _]}), do: true
  defp takes_ok?({:->, _, [[{:_, _, ctx}], _]}) when is_atom(ctx), do: true
  defp takes_ok?(_clause), do: false

  defp safe_expr?({{:., _, [p, field]}, meta, []}, ph) when field in [:major, :minor],
    do: placeholder?(p, ph) and meta[:no_parens] == true

  defp safe_expr?(n, _ph) when is_integer(n) or is_boolean(n) or is_nil(n), do: true

  defp safe_expr?({op, _, [l, r]}, ph) when op in @comparisons or op in @short_circuit,
    do: safe_expr?(l, ph) and safe_expr?(r, ph)

  defp safe_expr?({op, _, [x]}, ph) when op in @unary, do: safe_expr?(x, ph)
  defp safe_expr?({:{}, _, xs}, ph) when is_list(xs), do: Enum.all?(xs, &safe_expr?(&1, ph))
  defp safe_expr?({a, b}, ph), do: safe_expr?(a, ph) and safe_expr?(b, ph)
  defp safe_expr?(xs, ph) when is_list(xs), do: Enum.all?(xs, &safe_expr?(&1, ph))
  defp safe_expr?(_node, _ph), do: false

  defp placeholder?({:&, _, [1]}, :capture), do: true
  defp placeholder?({name, _, ctx}, {:var, name, ctx}), do: true
  defp placeholder?(_node, _ph), do: false

  ## The file's names

  # No `import Kernel`, and no alias, `require ..., as:` or module that
  # could make `System`, `Version`, `Float`, `Code` or `Mix` another module.
  defp names_kept?(ast) do
    {_ast, renamed?} =
      Macro.prewalk(ast, false, fn node, found ->
        {node, found or renames?(node)}
      end)

    not renamed?
  end

  defp renames?({:import, _, [first | _]}), do: kernel?(first)
  defp renames?({:alias, _, args}) when is_list(args), do: names_any?(args)

  defp renames?({:require, _, [mod, opts]}) when is_list(opts),
    do: Keyword.keyword?(opts) and Keyword.has_key?(opts, :as) and names_any?([mod, opts])

  defp renames?({:defmodule, _, [name | _]}), do: names_any?(name)
  defp renames?(_node), do: false

  defp kernel?({:__aliases__, _, parts}) when is_list(parts), do: List.last(parts) == :Kernel
  defp kernel?(:"Elixir.Kernel"), do: true
  defp kernel?(_first), do: false

  defp names_any?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn node, found -> {node, found or names?(node)} end)

    found?
  end

  defp names?({:__aliases__, _, parts}) when is_list(parts), do: Enum.any?(parts, &(&1 in @names))
  defp names?(atom) when is_atom(atom), do: atom in @name_modules
  defp names?(_node), do: false

  ## Pipes

  # Every `left |> right` as `Kernel.|>/2` expands it.
  defp unpiped(ast) do
    Macro.prewalk(ast, fn
      {:|>, _meta, [_left, _right]} = pipe ->
        [{head, _} | rest] = Macro.unpipe(pipe)
        Enum.reduce(rest, head, fn {call, pos}, acc -> Macro.pipe(acc, call, pos) end)

      node ->
        node
    end)
  end

  defp guarded(fun) do
    case fun.() do
      {:ok, _} = ok -> ok
      _other -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
