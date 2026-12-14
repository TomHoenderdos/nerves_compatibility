defmodule NccWorker.Portability.ConfigReads do
  @moduledoc """
  Spec R5: which of the trace's `config_reads` observations become
  `compile_env` items of the build, and the value each carries.

  Every read in the package's closure counts, in any window or none: a
  dependency can inline config it read into what the package compiles, so its
  reads are the package's match conditions too. Per read:

    * from package or dependency code, glue it went through, or no frame:
      recorded;
    * from toolchain code (`first_kind` "toolchain"): recorded, dropped or
      refused by the reviewed lists in `@reviewed`; anything else cannot be
      judged (the build does not publish) and is listed in `unreviewed`. A
      toolchain with no reviewed lists judges no build with such a read;
    * the type checker's drop holds only in a window where package code did not
      start a compile or capture diagnostics (`Context.nested`), except
      `Module.create/3`: there the warnings could come back to the package;
    * `application:get_all_env/1` from package code is one `config_all` input
      when its application is loaded alike in both VMs (below), else refuses;
      `get_all_env/0` refuses; either from toolchain code cannot be judged;
    * `application:get_env/1` is ignored; a non-atom app or key refuses;
    * any `:hex` read cannot be judged: Hex's config is the builder's (URLs,
      repos, proxies, keys), and its value must never reach a public manifest.

  ## Values

  A client compares each item with `Application.fetch_env/2` in its Mix VM
  before any dependency compiles. So an item's value is the same lookup in the
  traced VM: the tracer's pre-compile snapshot (`config_env`). A key the
  snapshot holds is recorded with that value; config wins over `.app` defaults.

  An unset key can read differently: Mix loads a dependency's `.app` defaults
  only once it compiled it. A reader sees the same in both VMs when it reads
  its own application, one in its dependency tree (`trees/1`), or one Mix
  preloads (`elixir`, `mix`, `ex_unit`, `iex`, `logger`); those readers get an
  unset item (`unset/0`). Every other reader gets a `config_order` input: the
  locked `.app` default (`app_defaults/1`) and what the read returned, and the
  client predicts its own compile order. A key whose readers are all ordered
  has no item, since `compile_env` would compare the wrong value.

  These record `config_unrecorded` and never stop publishing: a reader outside
  every window, a truncated snapshot missing the key, more than 500 keys, more
  than 96 `config_order` inputs, or an invalid name. A value over the cap or not
  plain ETF is `"unrecordable"`, which matches nothing. A `config_all` input
  holds every snapshot key of its application, sorted; no snapshot at all
  cannot be judged.

  Items never enter the published `.app`: `merge/2` adds them to the build's
  `compile_env` list only.
  """

  alias Compatibility.{CompileInputs, RecordedValue}
  alias NccWorker.Portability.Context

  @prefix "compile-time config read: "

  # `@host_reads` are an R1 host read, so they carry that prefix and withdraw an
  # earlier `pure_elixir` publication like any other host read.
  @host_read_prefix "compile-time host read: "

  @logger_compile_keys [
    {"logger", "always_evaluate_messages"},
    {"logger", "compile_time_application"},
    {"logger", "compile_time_purge_level"},
    {"logger", "compile_time_purge_matching"}
  ]

  # Both change what a compile produces: DateTime calls without a database
  # argument read `time_zone_database` and can bake the answer into a beam, and
  # `dbg_callback` selects the code `dbg/2` generates. So both are match conditions.
  @elixir_compile_keys [
    {"elixir", "time_zone_database"},
    {"elixir", "dbg_callback"}
  ]

  # Only selects escape codes in Mix's terminal output; never reaches the beam.
  @mix_shell_ansi {"Elixir.Mix.Shell.IO", "elixir", "ansi_enabled"}

  # Only colours console output. Keyed on the handler frame, not the formatter:
  # package code calling `Logger.Formatter.format/2` gets the text back.
  @logger_handler_ansi {"logger_h_common", "elixir", "ansi_enabled"}

  # Only colours diagnostics written to stderr. Text returned to a caller
  # (`SyntaxError.message/1`) is the caller's read.
  @compiler_diagnostic_ansi {"elixir_errors", "elixir", "ansi_enabled"}

  # Colours a warning that goes to Mix's `.mix` manifest, which a build does not
  # publish. A compile the package starts returns warnings to it (`@diagnostic_drops`).
  @type_checker_ansi {"Elixir.Module.Types.Apply", "elixir", "ansi_enabled"}

  # rebar3's logger and console colours; neither reaches a beam. Only these two
  # frames: other rebar3 keys and frames stay unreviewed.
  @rebar3_log {"rebar_log", "rebar", "log"}
  @rebar3_colour {"cf", "cf", "colour_term"}

  @diagnostic_drops [@type_checker_ansi]

  # Marks that keep a diagnostic drop. `Module.create/3`, like `defmodule`, hands
  # warnings to the enclosing compiler and never to its caller (postgrex 0.14/0.15
  # call it at top level). A new diagnostic drop gets none until reviewed.
  @silent_marks %{@type_checker_ansi => ["Module.create/3"]}

  # OTP reads on the way to the host's CA store, crypto library or network: the
  # result comes back to the caller, so these refuse, from these frames only.
  # oban's `node_name/1` read is dropped first by `ReviewedHostReads`.
  @host_reads [
    {"pubkey_os_cacerts", "public_key", "cacerts_path"},
    {"tls_record", "ssl", "protocol_version"},
    {"dtls_record", "ssl", "dtls_protocol_version"},
    {"inet", "kernel", "inet_default_connect_options"},
    {"inet", "kernel", "inet_default_udp_options"}
  ]

  # Per Elixir minor, reviewed against real compiles: `record` ({app, key})
  # changes generated code; `drop` ({first frame, app, key}) does not; `refuse`
  # means the compile reached the host.
  @reviewed %{
    "1.19" => %{
      record: @logger_compile_keys ++ @elixir_compile_keys,
      drop: [
        @mix_shell_ansi,
        @logger_handler_ansi,
        @compiler_diagnostic_ansi,
        @type_checker_ansi,
        @rebar3_log,
        @rebar3_colour
      ],
      refuse: @host_reads
    },
    "1.20" => %{
      record: @logger_compile_keys ++ @elixir_compile_keys,
      drop: [
        @mix_shell_ansi,
        @logger_handler_ansi,
        @compiler_diagnostic_ansi,
        @type_checker_ansi,
        @rebar3_log,
        @rebar3_colour
      ],
      refuse: @host_reads
    }
  }

  @preloaded ~w(elixir mix ex_unit iex logger)

  @max_items 500
  @unrecorded %{"kind" => "config_unrecorded"}
  @max_app_bytes 1_048_576

  @type item :: %{app: String.t(), path: [String.t()], value: String.t()}
  @type trees :: %{String.t() => [String.t()]}
  @type defaults :: (String.t(), String.t() -> String.t()) | nil
  @type result :: %{
          items: [item()],
          refusals: [{term(), {:refuse, String.t()}}],
          problems: [String.t()],
          unreviewed: [map()],
          dropped: non_neg_integer(),
          inputs: [map()]
        }

  @doc "The reviewed toolchain reads for Elixir version `elixir`, or nil."
  @spec reviewed(term()) ::
          %{
            record: [{String.t(), String.t()}],
            drop: [{String.t(), String.t(), String.t()}],
            refuse: [{String.t(), String.t(), String.t()}]
          }
          | nil
  def reviewed(elixir) when is_binary(elixir) do
    case Version.parse(elixir) do
      {:ok, %Version{major: major, minor: minor}} -> Map.get(@reviewed, "#{major}.#{minor}")
      :error -> nil
    end
  end

  def reviewed(_elixir), do: nil

  @doc "The value of a key the project leaves unset, as a client decodes it: `:error`."
  @spec unset() :: String.t()
  def unset, do: encode(:error)

  @doc """
  Every closure dependency of `ctx` with its dependency tree: itself and
  every closure dependency it reaches (`Context.closure_of/2`).
  """
  @spec trees(Context.t()) :: trees()
  def trees(%Context{deps: deps} = ctx),
    do: Map.new(Map.keys(deps), &{&1, Context.closure_of(ctx, &1)})

  @doc """
  The items, refusals and problems of the `config_reads` observations in
  `decided` (`{owner, decision}`, already limited to the package's closure),
  for a trace made on Elixir `elixir` whose snapshot is `snapshot`; `trees`
  is every owner's dependency tree (`trees/1`), `nested` the windows
  package code started a compile or a capture of diagnostics in
  (`Context.nested`), and `defaults` the `.app` env defaults of the traced
  build (`app_defaults/1`), or nil when there are none to read: every
  `config_order` input's `default` is then `"unrecordable"`.
  """
  @spec judge([{term(), term()}], String.t() | nil, term(), trees(), map(), defaults()) ::
          result()
  def judge(decided, elixir, snapshot, trees, nested, defaults \\ nil)
      when is_map(trees) and is_map(nested) do
    toolchain = {elixir, reviewed(elixir)}

    acc = %{
      keys: %{},
      returns: %{},
      alls: %{},
      refusals: [],
      problems: [],
      unreviewed: [],
      dropped: 0
    }

    decided
    |> Enum.reduce(acc, fn
      {owner, {:observe, "config_reads", item}}, acc ->
        add(acc, owner, item, nested_drop(classify(item, toolchain), owner, nested))

      _other, acc ->
        acc
    end)
    |> finish(snapshot, trees, defaults)
  end

  @doc """
  The `.app` env default of `{app, key}` in the traced build, as a recorded
  value: `{:ok, value}` when `app`'s `_build/<env>/lib/<app>/ebin/<app>.app`
  declares `key`, `:error` when it does not. `"unrecordable"` when `app` is
  not a closure dependency, its `.app` is missing, over 1 MiB or not a
  single application term, or the value cannot be encoded. Keys compare by
  name, so no atom is made from the trace.
  """
  @spec app_defaults(Context.t()) :: (String.t(), String.t() -> String.t())
  def app_defaults(%Context{} = ctx) do
    fn app, key -> app_default(Context.ebin(ctx, app), app, key) end
  end

  # Bounded to 1 MiB and read in the disposable container: its atoms can only fail
  # the package's own run.
  # sobelow_skip ["Traversal.FileModule", "DOS.Consult"]
  defp app_default(ebin, app, key) when is_binary(ebin) do
    path = Path.join(ebin, app <> ".app")

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_app_bytes <-
           File.stat(path),
         {:ok, [{:application, _name, props}]} when is_list(props) <- :file.consult(path),
         env when is_list(env) <- Keyword.get(props, :env, []) do
      case Enum.find(env, &named?(&1, key)) do
        {_key, value} -> recordable(encode({:ok, value}))
        nil -> unset()
      end
    else
      _ -> CompileInputs.unrecordable()
    end
  end

  defp app_default(_ebin, _app, _key), do: CompileInputs.unrecordable()

  defp named?({k, _v}, key) when is_atom(k), do: Atom.to_string(k) == key
  defp named?(_entry, _key), do: false

  @doc """
  The build's `compile_env`: the `.app`'s own items (`NccWorker.AppFile`),
  then every R5 item whose `{app, path}` the `.app` does not list. A `.app`
  that could not be read (`nil`) stays `nil`, which no client matches.
  """
  @spec merge([map()] | nil, [item()]) :: [map()] | nil
  def merge(nil, _items), do: nil

  def merge(app_items, items) when is_list(app_items) do
    taken = MapSet.new(app_items, &{&1.app, &1.path})
    app_items ++ Enum.reject(items, &MapSet.member?(taken, {&1.app, &1.path}))
  end

  defp nested_drop({:drop, entry}, owner, nested) when entry in @diagnostic_drops,
    do: window_drop(entry, Map.get(nested, owner, []))

  defp nested_drop({:drop, _entry}, _owner, _nested), do: :drop
  defp nested_drop(decision, _owner, _nested), do: decision

  @doc false
  @spec window_drop({String.t(), String.t(), String.t()}, [String.t()]) ::
          :drop | {:unjudged, String.t()}
  def window_drop({first, app, key} = entry, marks) do
    case Enum.reject(marks, &(&1 in Map.get(@silent_marks, entry, []))) do
      [mfa | _] ->
        {:unjudged,
         "toolchain config read in a window with a nested compile (#{mfa}): " <>
           "#{app} #{key} from #{first}"}

      [] ->
        :drop
    end
  end

  defp add(acc, owner, item, {:record, key}) do
    capture = {owner, item["returned"]}

    acc
    |> put_key(owner, key)
    |> Map.update!(:returns, &Map.update(&1, key, [capture], fn r -> [capture | r] end))
  end

  defp add(acc, owner, item, {:unreviewed, what}) do
    why = "unreviewed toolchain config read: #{what} from #{first(item)}"
    %{flag(acc, owner, item) | problems: [why | acc.problems]}
  end

  defp add(acc, owner, item, {:record_all, app}),
    do: %{acc | alls: Map.update(acc.alls, app, [{owner, item}], &[{owner, item} | &1])}

  defp add(acc, _owner, _item, :drop), do: %{acc | dropped: acc.dropped + 1}
  defp add(acc, _owner, _item, :ignore), do: acc

  defp add(acc, owner, _item, {:refuse, reason}),
    do: %{acc | refusals: [{owner, {:refuse, reason}} | acc.refusals]}

  defp add(acc, _owner, _item, {:unjudged, why}), do: %{acc | problems: [why | acc.problems]}

  defp put_key(acc, owner, key),
    do: %{acc | keys: Map.update(acc.keys, key, MapSet.new([owner]), &MapSet.put(&1, owner))}

  # Published for review, so without the returned value.
  defp flag(acc, owner, item) do
    flagged = item |> Map.delete("returned") |> Map.put("owner", name(owner))
    %{acc | unreviewed: [flagged | acc.unreviewed]}
  end

  defp classify(%{"mfa" => "application:get_env/1"}, _toolchain), do: :ignore

  defp classify(%{"mfa" => "application:get_all_env/" <> arity} = item, _toolchain) do
    app = get_in(item, ["arg", "app_name"])

    cond do
      toolchain?(item) -> {:unreviewed, "#{item["mfa"]} (#{get_in(item, ["arg", "app"])})"}
      arity == "1" and is_binary(app) -> {:record_all, app}
      true -> {:refuse, reason(item, "has no key to match on")}
    end
  end

  defp classify(
         %{"arg" => %{"atoms" => true, "app_name" => "hex", "key_name" => key}},
         _toolchain
       )
       when is_binary(key),
       do: {:unjudged, "builder config read: hex #{key}"}

  defp classify(
         %{"arg" => %{"atoms" => true, "app_name" => app, "key_name" => key}} = item,
         toolchain
       )
       when is_binary(app) and is_binary(key) do
    if toolchain?(item),
      do: toolchain_read(item, {app, key}, item["first"], toolchain),
      else: {:record, {app, key}}
  end

  defp classify(item, _toolchain),
    do: {:refuse, reason(item, "names a non-atom application or key")}

  defp toolchain_read(_item, _key, _first, {elixir, nil}),
    do: {:unjudged, "no reviewed config reads for Elixir #{minor(elixir)}"}

  defp toolchain_read(item, {app, key}, first, {_elixir, reviewed}) do
    %{record: record, drop: drop, refuse: refuse} = reviewed

    cond do
      {app, key} in record ->
        {:record, {app, key}}

      {first, app, key} in drop ->
        {:drop, {first, app, key}}

      {first, app, key} in refuse ->
        {:refuse,
         reason(
           item,
           "#{key} is read by OTP's certificate, TLS or socket code (#{first}): " <>
             "the compile reached the host's CA store, crypto or network",
           @host_read_prefix
         )}

      true ->
        {:unreviewed, "#{app} #{key}"}
    end
  end

  defp first(%{"first" => first}) when is_binary(first), do: first
  defp first(_item), do: "(no frame)"

  defp toolchain?(%{"first_kind" => "toolchain"}), do: true
  defp toolchain?(_item), do: false

  defp finish(acc, snapshot, trees, defaults) do
    {items, problems, inputs} =
      items(Enum.sort(acc.keys), snapshot, trees, acc.returns, defaults)

    {all_inputs, all_refusals, all_problems} = alls(Enum.sort(acc.alls), snapshot, trees)

    %{
      items: items,
      refusals: Enum.reverse(acc.refusals) ++ all_refusals,
      problems: Enum.uniq(Enum.reverse(acc.problems) ++ problems ++ all_problems),
      unreviewed: Enum.reverse(acc.unreviewed),
      dropped: acc.dropped,
      inputs: Enum.uniq(inputs ++ all_inputs)
    }
  end

  defp alls(alls, snapshot, trees) do
    Enum.reduce(alls, {[], [], []}, fn {app, readers}, {inputs, refusals, problems} ->
      {alike, other} =
        readers |> Enum.reverse() |> Enum.split_with(&loaded_alike?(app, elem(&1, 0), trees))

      refused =
        for {owner, item} <- other, do: {owner, {:refuse, reason(item, "has no key to match on")}}

      case {alike, config_all(app, snapshot)} do
        {[], _input} -> {inputs, refusals ++ refused, problems}
        {_alike, {:ok, input}} -> {inputs ++ [input], refusals ++ refused, problems}
        {_alike, {:problem, why}} -> {inputs, refusals ++ refused, problems ++ [why]}
      end
    end)
  end

  defp config_all(app, %{entries: entries, truncated: false}) when is_map(entries) do
    keys =
      for {{^app, key}, value} <- entries do
        value = if value == :oversize, do: CompileInputs.unrecordable(), else: recordable(value)
        %{"key" => key, "value" => value}
      end

    if length(keys) > CompileInputs.max_config_all_entries(),
      do: {:ok, @unrecorded},
      else:
        {:ok,
         %{"kind" => "config_all", "app" => app, "entries" => Enum.sort_by(keys, & &1["key"])}}
  end

  defp config_all(_app, %{entries: entries, truncated: true}) when is_map(entries),
    do: {:ok, @unrecorded}

  defp config_all(_app, _snapshot), do: {:problem, "no config snapshot"}

  defp items([], _snapshot, _trees, _returns, _defaults), do: {[], [], []}

  defp items(keys, _snapshot, _trees, _returns, _defaults) when length(keys) > @max_items,
    do: {[], [], [@unrecorded]}

  defp items(keys, %{entries: entries, truncated: truncated}, trees, returns, defaults)
       when is_map(entries) do
    {items, inputs} =
      Enum.reduce(keys, {[], []}, fn {{app, key}, readers}, {items, inputs} ->
        captures = Map.get(returns, {app, key}, [])
        {item, more} = value(entries, {app, key}, truncated, readers, trees, captures, defaults)
        {if(item, do: [item | items], else: items), Enum.reverse(more, inputs)}
      end)

    {Enum.reverse(items), [], inputs |> Enum.reverse() |> Enum.uniq() |> cap_orders()}
  end

  defp items(_keys, _snapshot, _trees, _returns, _defaults),
    do: {[], ["no config snapshot"], []}

  defp cap_orders(inputs) do
    {orders, others} = Enum.split_with(inputs, &(&1["kind"] == "config_order"))

    if length(orders) > CompileInputs.max_config_order_items(),
      do: Enum.uniq(others ++ [@unrecorded]),
      else: inputs
  end

  defp value(entries, {app, key}, truncated, readers, trees, captures, defaults) do
    case Map.fetch(entries, {app, key}) do
      {:ok, :oversize} -> {item(app, key, CompileInputs.unrecordable()), []}
      {:ok, value} -> {item(app, key, recordable(value)), []}
      :error when truncated -> {nil, [@unrecorded]}
      :error -> unset_value(app, key, readers, trees, captures, defaults)
    end
  end

  defp item(app, key, value), do: %{app: app, path: [key], value: value}

  defp recordable(value) do
    if RecordedValue.acceptable?(value), do: value, else: CompileInputs.unrecordable()
  end

  defp unset_value(app, key, readers, trees, captures, defaults) do
    {alike, ordered} = Enum.split_with(readers, &loaded_alike?(app, &1, trees))
    item = if alike != [] or ordered == [], do: item(app, key, unset())
    default = default_of(defaults, app, key)
    {item, ordered |> Enum.sort() |> Enum.map(&order_item(app, key, &1, default, captures))}
  end

  # One invalid name would make the portal reject the whole list.
  defp order_item(app, key, reader, default, captures) when is_binary(reader) do
    if Enum.all?([app, key, reader], &CompileInputs.name?/1),
      do: named_order_item(app, key, reader, default, captures),
      else: @unrecorded
  end

  # A read outside every window has no place in a compile order.
  defp order_item(_app, _key, _reader, _default, _captures), do: @unrecorded

  defp named_order_item(app, key, reader, default, captures) do
    %{
      "kind" => "config_order",
      "app" => app,
      "path" => [key],
      "reader" => reader,
      "default" => default,
      "seen" => seen(for({^reader, r} <- captures, do: r))
    }
  end

  # "default": the read got its own fallback, which is what an unset key gives.
  defp seen(captures) do
    unrecordable = CompileInputs.unrecordable()

    case Enum.uniq(captures) do
      ["default"] -> unset()
      [value] when is_binary(value) and value != unrecordable -> recordable(value)
      _ -> unrecordable
    end
  end

  defp default_of(nil, _app, _key), do: CompileInputs.unrecordable()
  defp default_of(defaults, app, key), do: defaults.(app, key)

  defp loaded_alike?(app, _reader, _trees) when app in @preloaded, do: true

  defp loaded_alike?(app, reader, trees) when is_binary(reader),
    do: app in Map.get(trees, reader, [])

  defp loaded_alike?(_app, _reader, _trees), do: false

  defp reason(item, what, prefix \\ @prefix) do
    "#{prefix}#{item["mfa"]} (#{get_in(item, ["arg", "app"])}) #{what}#{where(item)}"
  end

  defp where(%{"module" => module, "file" => file, "line" => line}) when is_binary(module),
    do: " in #{display(module)} (#{file}:#{line})"

  defp where(_item), do: ""

  defp display("Elixir." <> name), do: name
  defp display(name), do: name

  defp minor(elixir) when is_binary(elixir),
    do: elixir |> String.split(".") |> Enum.take(2) |> Enum.join(".")

  defp minor(_elixir), do: "(unknown)"

  defp name(owner) when is_binary(owner), do: owner
  defp name(owner) when is_atom(owner), do: Atom.to_string(owner)
  defp name(owner), do: inspect(owner)

  defp encode(term),
    do: term |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
end
