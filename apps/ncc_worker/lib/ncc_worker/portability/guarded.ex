defmodule NccWorker.Portability.Guarded do
  @moduledoc """
  Guarded modules: a closure dependency P whose compile-time probe of a
  module outside its closure only decides whether P defines a set of
  modules A. websock_adapter 0.5.0 to 0.7.2:

      if Code.ensure_loaded?(:cowboy_websocket) do
        defmodule WebSockAdapter.CowboyAdapter do ... end
      end

  P's own build is never waived: a user who has the probed module gets A,
  the builder does not. The probe is a `probe` compile input there
  (`NccWorker.Portability.Probes`). A dependent whose beams are the same
  with or without A needs neither the input nor the refusal.

  The conditions below are a cheap pre-filter only. A pass they waive is
  held until `NccWorker.Portability.GuardedProof` builds the package again
  with the guarded package present and finds the same app: the type checker
  reads A's signatures untraced, and P's Mix manifest lists A.

  Each reviewed site (`@entries`) names P, the releases read (a newer one
  refuses until it is read), the probe (file, probed module, top-level form)
  and A (exact names, or `{:prefix, name}`). The review holds that the
  probe's form wraps only A's definitions.

  For a dependency P of the package (never the package itself, never in a
  firmware or host-native verdict), its refusals of a reviewed site are
  waived when every occurrence of that refusal text in P's window is the
  site's probe, at a reviewed release, and:

    * no closure application's ebin holds a module of A;
    * no Elixir beam of the closure outside A refers to a module of A by a
      remote call, a capture, `apply` or `make_fun` with A as a literal, read
      from the Elixir debug info (what the type checker reads, before the
      Erlang compiler optimises it away). A beam without Elixir debug info
      fails; Erlang beams are not read, as `erlc` reads no other module;
    * no traced probe of a module of A, in any window (a compile-time call
      of A ensure-loads it through `Kernel.ErrorHandler`);
    * no traced application probe of P's application: its `.app` lists A;
    * no traced file event of P's ebin or a file in it: in the other world
      it holds A's beams. P's `include` and `priv` are the same either way.

  A rebar3 child VM traces only probes of modules its own tracer loaded, so
  a parse transform's probe of A there is no event; the proof build catches
  it when it changes what the package publishes.

  A new entry's review states why another release of the guarded package is
  no other world (`GuardedProof` builds one release): the prober must not
  declare the package, and the guarded code may use it only at run time or
  for a warning, never through `use`, `require`, a struct or `@derive`.

  Never raises: a beam or debug info that cannot be read fails the waiver.
  """

  alias NccWorker.Portability.{Context, Etf}

  @entries [
    # One top-level `if` around one `defmodule`; `tuple_for/4` names it only
    # as an atom. Not cowboy's other world: cowboy is undeclared and the
    # `@behaviour :cowboy_websocket` lookup only warns.
    %{
      id: "websock_adapter:cowboy_adapter",
      app: "websock_adapter",
      range: {"0.5.0", "0.7.2"},
      sites: [{"lib/websock_adapter/cowboy_adapter.ex", "cowboy_websocket"}],
      guards: ["Elixir.WebSockAdapter.CowboyAdapter"],
      present: %{deps: [~s({:cowboy, ">= 0.0.0"})], first: ["cowboy"]}
    },
    # Each file is one top-level `if` around `JOSE.Poison*` only; the Erlang
    # callers use it at run time. Not poison's other world: jose has no Hex
    # requirement on it and calls Poison only at run time.
    %{
      id: "jose:poison",
      app: "jose",
      range: {"1.11.0", "1.11.13"},
      sites: [
        {"lib/jose/poison.ex", "Elixir.Poison"},
        {"lib/jose/poison/lexical_encoder.ex", "Elixir.Poison"}
      ],
      guards: [{:prefix, "Elixir.JOSE.Poison"}],
      present: %{deps: [~s({:poison, ">= 0.0.0"})], first: ["poison"]}
    },
    # An `if` around one `defimpl Ymlr.Encoder, for: Decimal`; dependents
    # compile against the unconsolidated protocol. Not decimal's other world:
    # decimal is `:test` only and used for a warning and at run time.
    %{
      id: "ymlr:decimal",
      app: "ymlr",
      range: {"5.1.4", "5.1.6"},
      sites: [{"lib/ymlr/encoder.ex", "Elixir.Decimal"}],
      guards: ["Elixir.Ymlr.Encoder.Decimal"],
      present: %{deps: [~s({:decimal, ">= 0.0.0"})], first: ["decimal"]}
    }
  ]

  @max_beam_bytes 256 * 1024 * 1024
  @max_inflated_bytes 64 * 1024 * 1024

  @typedoc "Per closure dependency, the refusal texts waived and the entries that waived them."
  @type waivers :: %{String.t() => %{reasons: MapSet.t(String.t()), entries: [String.t()]}}

  @doc "The reviewed entries."
  @spec entries() :: [map()]
  def entries, do: @entries

  @doc """
  The id of the reviewed entry whose site `event` is, made in `owner`'s
  window (a closure dependency) at a reviewed release, or `nil`: a
  package-made `code:ensure_loaded/1` through `Code.ensure_loaded?/1` of
  the site's probed module, from a top-level form of the site's file.
  """
  @spec site(map(), Context.t(), term()) :: String.t() | nil
  def site(
        %{
          "channel" => "probe",
          "mfa" => "code:ensure_loaded/1",
          "caller" => %{"module" => "Elixir.Code", "function" => "ensure_loaded?", "arity" => 1},
          "user" => %{"function" => "__FILE__", "file" => file},
          "arg" => %{"module" => module, "by_package" => true}
        },
        %Context{} = ctx,
        owner
      )
      when is_binary(owner) and is_binary(file) and is_binary(module) do
    Enum.find_value(@entries, fn entry ->
      if entry.app == owner and {file, module} in entry.sites and Context.dep?(ctx, owner) and
           reviewed_release?(ctx, owner, entry.range),
         do: entry.id
    end)
  end

  def site(_event, _ctx, _owner), do: nil

  @doc """
  The waivers of a judge run: `tags` are `{owner, refusal_text, entry_id |
  nil}` for every refusal it decided, `report` its trace report. Only
  closure dependencies other than the package, and only refusal texts
  every occurrence of which is a reviewed site whose conditions hold (see
  the moduledoc).
  """
  @spec waivers(Context.t(), map(), [{term(), String.t(), String.t() | nil}]) :: waivers()
  def waivers(%Context{} = ctx, report, tags) do
    scope = Context.closure_of(ctx, ctx.package)

    candidates =
      for {owner, reason, _tag} <- tags,
          is_binary(owner) and owner != ctx.package and owner in scope,
          uniq: true,
          do: {owner, reason}

    waive_all(candidates, tags, {ctx, scope, report})
  rescue
    _ -> %{}
  end

  defp waive_all([], _tags, _run), do: %{}

  defp waive_all(candidates, tags, {ctx, scope, report}) do
    run = {ctx, scope, events(ctx, report)}

    {waivers, _checked} =
      Enum.reduce(candidates, {%{}, %{}}, fn {owner, reason}, {acc, checked} ->
        ids = for {^owner, ^reason, tag} <- tags, do: tag
        waive(owner, reason, ids, acc, checked, run)
      end)

    waivers
  end

  # A refusal text is waived only when every occurrence of it is a site
  # (`nil` is not) whose entries hold.
  defp waive(owner, reason, ids, acc, checked, {ctx, scope, events}) do
    if nil in ids do
      {acc, checked}
    else
      {ok?, checked} = entries_hold?(Enum.uniq(ids), ctx, scope, events, checked)
      {if(ok?, do: add(acc, owner, reason, ids), else: acc), checked}
    end
  end

  defp add(acc, owner, reason, ids) do
    Map.update(acc, owner, %{reasons: MapSet.new([reason]), entries: Enum.uniq(ids)}, fn w ->
      %{w | reasons: MapSet.put(w.reasons, reason), entries: Enum.uniq(w.entries ++ ids)}
    end)
  end

  # Each entry is checked once per run.
  defp entries_hold?(ids, ctx, scope, events, checked) do
    Enum.reduce(ids, {true, checked}, fn id, {ok?, checked} ->
      case Map.fetch(checked, id) do
        {:ok, holds} ->
          {ok? and holds, checked}

        :error ->
          holds = holds?(Enum.find(@entries, &(&1.id == id)), ctx, scope, events)
          {ok? and holds, Map.put(checked, id, holds)}
      end
    end)
  end

  defp holds?(nil, _ctx, _scope, _events), do: false

  defp holds?(entry, ctx, scope, events) do
    guards = entry.guards

    not built?(ctx, scope, guards) and not probed?(events, guards, entry.app) and
      not ebin_read?(ctx, events, entry.app) and not referred?(ctx, scope, guards)
  end

  # Attributed as the judge does: Mix VM by `Context.owner/2`, child VM by app.
  defp events(ctx, report),
    do:
      Enum.concat(
        Enum.map(Map.get(report, :events, []), &{Context.owner(ctx, &1), &1}),
        Enum.flat_map(Map.get(report, :children, %{}), fn {app, c} ->
          Enum.map(c.events, &{app, &1})
        end)
      )

  defp built?(ctx, scope, guards) do
    Enum.any?(ctx.modules, fn {module, app} -> app in scope and guarded?(module, guards) end)
  end

  defp probed?(events, guards, app) do
    events
    |> Enum.map(&elem(&1, 1))
    |> Enum.any?(fn
      %{"channel" => "probe", "arg" => %{"module" => m}} when is_binary(m) -> guarded?(m, guards)
      %{"channel" => "app_probe", "arg" => %{"app" => ^app}} -> true
      %{"channel" => "app_probe", "arg" => %{"app" => a}} when not is_binary(a) -> true
      _ -> false
    end)
  end

  # A path that cannot be placed counts, and so does a wildcard whose
  # literal prefix reaches the ebin (`_build/host/lib/*/ebin`).
  defp ebin_read?(ctx, events, app) do
    case Context.ebin(ctx, app) do
      ebin when is_binary(ebin) ->
        Enum.any?(events, fn
          {owner, %{"channel" => ch, "arg" => arg}}
          when ch in ["file_read", "file_write"] and is_map(arg) ->
            arg
            |> Map.take(["path", "from"])
            |> Map.values()
            |> Enum.any?(&reaches?(&1, ebin, ctx, owner))

          {_owner, %{"channel" => ch}} when ch in ["file_read", "file_write"] ->
            true

          _ ->
            false
        end)

      _ ->
        true
    end
  end

  # Mix compiles a dependency in its source dir (`Context.resolve/3`).
  defp reaches?(path, ebin, ctx, owner) when is_binary(path) do
    case :binary.match(path, ["*", "?", "{", "["]) do
      :nomatch ->
        in_ebin?(Context.resolve(ctx, path, owner), ebin)

      {at, _} ->
        dir = Path.dirname(binary_part(path, 0, at) <> "x")
        glob_reaches?(Context.resolve(ctx, dir, owner), ebin)
    end
  end

  defp reaches?(_path, _ebin, _ctx, _owner), do: true

  defp in_ebin?(real, ebin) when is_binary(real), do: under?(real, ebin)
  defp in_ebin?(nil, _ebin), do: true

  defp glob_reaches?(real, ebin) when is_binary(real),
    do: under?(ebin, real) or under?(real, ebin)

  defp glob_reaches?(nil, _ebin), do: true

  defp under?(path, dir),
    do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  defp referred?(ctx, scope, guards) do
    Enum.any?(ctx.modules, fn {module, app} ->
      app in scope and String.starts_with?(module, "Elixir.") and not guarded?(module, guards) and
        refers?(beam_path(ctx, app, module), guards)
    end)
  end

  defp beam_path(ctx, app, module) do
    case Context.ebin(ctx, app) do
      ebin when is_binary(ebin) -> Path.join(ebin, module <> ".beam")
      _ -> nil
    end
  end

  @doc false
  # Public for tests. `true` when unreadable or without Elixir debug info.
  # Debug info holds code the Erlang compiler drops, which the checker read.
  @spec refers?(String.t() | nil, list()) :: boolean()
  def refers?(nil, _guards), do: true

  def refers?(path, guards) do
    with {:ok, chunks} <- chunks(path),
         {:ok, term} <- debug_term(chunks["Dbgi"]),
         true <- :binary.match(term, "elixir_v1") != :nomatch do
      if Enum.any?(guards, &(:binary.match(term, guard_name(&1)) != :nomatch)),
        do: refers_in_debug_info?(term, guards),
        else: false
    else
      _ -> true
    end
  end

  defp debug_term(<<131, 80, size::32, compressed::binary>>) do
    case Etf.inflate(compressed, size) do
      {:ok, inner} -> {:ok, <<131, inner::binary>>}
      _ -> :error
    end
  end

  defp debug_term(<<131, _::binary>> = term), do: {:ok, term}
  defp debug_term(_other), do: :error

  defp refers_in_debug_info?(term, guards) do
    case Etf.decode(term) do
      {:ok,
       {:tuple,
        [
          {:atom, "debug_info_v1"},
          {:atom, "elixir_erl"},
          {:tuple, [{:atom, "elixir_v1"}, _map, _specs]} = info
        ]}} ->
        walk(info, guards)

      _ ->
        true
    end
  end

  # `:erlang.apply/2,3` and `make_fun/3` are what `apply/3` and
  # `Function.capture/3` expand to.
  defp walk({:tuple, [{:atom, "."}, _meta, {:list, [{:atom, m}, {:atom, _f}], _tail}]}, guards),
    do: guarded?(m, guards)

  defp walk(
         {:tuple,
          [
            {:tuple, [{:atom, "."}, _, {:list, [{:atom, "erlang"}, {:atom, f}], _}]} = dot,
            meta,
            {:list, [{:atom, m} | _] = args, tail}
          ]},
         guards
       )
       when f in ["apply", "make_fun"] do
    guarded?(m, guards) or walk(dot, guards) or walk(meta, guards) or
      Enum.any?(args, &walk(&1, guards)) or walk(tail, guards)
  end

  defp walk({:tuple, items}, guards), do: Enum.any?(items, &walk(&1, guards))

  defp walk({:list, items, tail}, guards),
    do: Enum.any?(items, &walk(&1, guards)) or walk(tail, guards)

  defp walk({:map, pairs}, guards),
    do: Enum.any?(pairs, fn {k, v} -> walk(k, guards) or walk(v, guards) end)

  defp walk({:export, {:atom, m}, _f, _a}, guards), do: guarded?(m, guards)
  defp walk(_leaf, _guards), do: false

  @doc false
  @spec guarded?(term(), list()) :: boolean()
  def guarded?(module, guards) when is_binary(module) do
    Enum.any?(guards, fn
      {:prefix, p} -> module == p or String.starts_with?(module, p <> ".")
      name -> module == name
    end)
  end

  def guarded?(_module, _guards), do: false

  defp guard_name({:prefix, p}), do: p
  defp guard_name(name), do: name

  defp reviewed_release?(%Context{hex: {_home, releases}}, app, {oldest, newest})
       when is_map(releases) do
    with %{version: v} when is_binary(v) <- Map.get(releases, app),
         {:ok, version} <- Version.parse(v) do
      Version.compare(version, oldest) != :lt and Version.compare(version, newest) != :gt
    else
      _ -> false
    end
  end

  defp reviewed_release?(_ctx, _app, _range), do: false

  # No `:beam_lib` on untrusted beams: it creates atoms and gunzips unbounded.
  # sobelow_skip ["Traversal.FileModule"]
  defp chunks(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_beam_bytes <-
           File.stat(path),
         {:ok, binary} <- File.read(path),
         {:ok, plain} <- container(binary),
         <<"FOR1", size::32, "BEAM", body::binary>> when size == byte_size(body) + 4 <- plain do
      chunk_list(body, %{})
    else
      _ -> :error
    end
  end

  defp container(<<31, 139, _::binary>> = gz) do
    case Etf.gunzip(gz, @max_inflated_bytes) do
      {:ok, <<"FOR1", _::binary>> = inflated} -> {:ok, inflated}
      _ -> :error
    end
  end

  defp container(binary), do: {:ok, binary}

  defp chunk_list(<<>>, acc), do: {:ok, acc}

  defp chunk_list(<<id::binary-size(4), len::32, data::binary-size(len), rest::binary>>, acc) do
    pad = rem(4 - rem(len, 4), 4)

    cond do
      id == "Dbgi" and Map.has_key?(acc, id) -> :error
      byte_size(rest) < pad and rest != <<>> -> :error
      true -> chunk_list(skip(rest, pad), keep(acc, id, data))
    end
  end

  defp chunk_list(_truncated, _acc), do: :error

  defp skip(rest, pad) when byte_size(rest) >= pad,
    do: binary_part(rest, pad, byte_size(rest) - pad)

  defp skip(_rest, _pad), do: <<>>

  defp keep(acc, "Dbgi", data), do: Map.put(acc, "Dbgi", data)
  defp keep(acc, _id, _data), do: acc
end
