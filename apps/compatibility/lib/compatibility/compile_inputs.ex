defmodule Compatibility.CompileInputs do
  @moduledoc """
  A build's `compile_inputs`: the environment and config a compile read that
  a client must check on its own side. The worker writes them; the portal
  validates, stores and publishes them. `PRECOMPILED_API.md` documents each
  kind and how a client compares it.

  Each item is exactly one of these shapes (`validate/1` refuses extra keys):

    * `env`, `set_by: "host"`: `name`, `value` from the builder's env.
    * `env`, `set_by: "build"`, `inputs: "recorded" | "unknown"`: set by an
      earlier write in the same build; only `"unknown"` needs a check.
    * `env`, `set_by: "nerves"`: `value` is `split/2` segments, cut at the
      `NERVES_TOOLCHAIN`/`NERVES_SYSTEM` paths so builder paths compare equal.
    * `env_all`, `config_unrecorded`: no other keys.
    * `config_order`: `app`, `path: [key]`, `reader`, `default`, `seen`.
    * `config_all`: `app`, `entries` (`%{"key", "value"}`, sorted, unique,
      at most 128).
    * `platform_define`: `regex` (as rebar3 hands `re:run/3`), `matched`.
    * `endian`: `value` `little | big`.
    * `os_type`: `family` `unix | win32`, optional `name`; without `name` a
      client compares the family only.
    * `mix_target`: `value`.
    * `probe` of `module`: `name`, `answer: "absent"`, `definers` (sorted,
      unique, at most 64), optional `declared` (1 to 8, each a definer).
    * `probe` of `app` / `otp_app`: `name`, `answer: "absent"`.
    * `system_info`: `key` in `system_info_keys/0`, `value` 1 to 128
      printable ASCII bytes.

  An env or config `value` is a `Compatibility.RecordedValue` or
  `"unrecordable"`, which matches nothing.
  """

  alias Compatibility.RecordedValue

  @unrecordable "unrecordable"
  # The sum of the worker's per-kind caps.
  @max_items 320
  @max_name_bytes 256
  @max_regex_bytes 1024
  @os_families ["unix", "win32"]
  @os_name ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @nerves_roots ["NERVES_TOOLCHAIN", "NERVES_SYSTEM"]
  @max_segment_bytes 4096
  @max_segments 64
  @max_config_order_items 96
  @max_config_all_entries 128
  @max_probe_items 64
  @max_declared 8
  @probe_kinds ["module", "app", "otp_app"]
  @module_name ~r/\A[A-Za-z_][A-Za-z0-9_.@]{0,254}\z/
  @app_name ~r/\A[a-z][a-z0-9_]{0,254}\z/
  @system_info_keys ["system_architecture", "nif_version", "wordsize"]
  @system_info_value ~r/\A[\x21-\x7E]{1,128}\z/

  @doc "The value of an item whose value was not recorded: it matches nothing."
  @spec unrecordable() :: String.t()
  def unrecordable, do: @unrecordable

  @doc """
  How many `config_order` items a build records at most: more record
  `config_unrecorded` instead, so the list stays within the shared cap.
  """
  @spec max_config_order_items() :: pos_integer()
  def max_config_order_items, do: @max_config_order_items

  @doc "The list when every item has exactly one of the shapes above, `:error` otherwise."
  @spec validate(term()) :: {:ok, [map()] | nil} | :error
  def validate(nil), do: {:ok, nil}

  def validate(items) when is_list(items) and length(items) <= @max_items do
    if Enum.all?(items, &item?/1), do: {:ok, items}, else: :error
  end

  def validate(_items), do: :error

  @doc "Whether `value` may stand as an item's or a config item's recorded value."
  @spec value?(term()) :: boolean()
  def value?(@unrecordable), do: true
  def value?(value), do: RecordedValue.acceptable?(value)

  @doc """
  Whether a client must check any item: everything but an env variable the
  build set itself from recorded inputs.
  """
  @spec needs_check?([map()] | nil) :: boolean()
  def needs_check?(nil), do: false
  def needs_check?(items) when is_list(items), do: Enum.any?(items, &check?/1)

  defp check?(%{"kind" => "env", "set_by" => "build", "inputs" => "recorded"}), do: false
  defp check?(_item), do: true

  defp item?(%{"kind" => kind} = item) when kind in ["env_all", "config_unrecorded"],
    do: map_size(item) == 1

  defp item?(%{"kind" => "env", "name" => name, "value" => value, "set_by" => "host"} = item),
    do: map_size(item) == 4 and name?(name) and value?(value)

  defp item?(
         %{
           "kind" => "env",
           "name" => name,
           "value" => value,
           "set_by" => "build",
           "inputs" => inputs
         } =
           item
       )
       when inputs in ["recorded", "unknown"],
       do: map_size(item) == 5 and name?(name) and value?(value)

  defp item?(
         %{
           "kind" => "config_order",
           "app" => app,
           "path" => [key],
           "reader" => reader,
           "default" => default,
           "seen" => seen
         } = item
       ),
       do:
         map_size(item) == 6 and name?(app) and name?(key) and name?(reader) and value?(default) and
           value?(seen)

  defp item?(%{"kind" => "endian", "value" => value} = item) when value in ["little", "big"],
    do: map_size(item) == 2

  defp item?(%{"kind" => "os_type", "family" => family, "name" => name} = item)
       when family in @os_families,
       do: map_size(item) == 3 and os_name?(name)

  defp item?(%{"kind" => "os_type", "family" => family} = item) when family in @os_families,
    do: map_size(item) == 2

  defp item?(%{"kind" => "env", "name" => name, "value" => value, "set_by" => "nerves"} = item),
    do: map_size(item) == 4 and name?(name) and segments?(value)

  defp item?(%{"kind" => "mix_target", "value" => value} = item),
    do: map_size(item) == 2 and name?(value)

  defp item?(%{"kind" => "platform_define", "regex" => regex, "matched" => matched} = item)
       when is_boolean(matched),
       do: map_size(item) == 3 and regex?(regex)

  defp item?(%{"kind" => "config_all", "app" => app, "entries" => entries} = item),
    do: map_size(item) == 3 and name?(app) and entries?(entries)

  defp item?(
         %{
           "kind" => "probe",
           "of" => "module",
           "name" => name,
           "answer" => "absent",
           "definers" => definers
         } = item
       ),
       do:
         module_name?(name) and definers?(definers) and
           (map_size(item) == 5 or
              (map_size(item) == 6 and declared?(Map.get(item, "declared"), definers)))

  defp item?(%{"kind" => "probe", "of" => of, "name" => name, "answer" => "absent"} = item)
       when of in ["app", "otp_app"],
       do: map_size(item) == 4 and app_name?(name)

  defp item?(%{"kind" => "system_info", "key" => key, "value" => value} = item)
       when key in @system_info_keys,
       do: map_size(item) == 3 and system_info_value?(value)

  defp item?(_item), do: false

  defp entries?(entries) when is_list(entries) and length(entries) <= @max_config_all_entries do
    keys = for %{"key" => key} <- entries, do: key

    Enum.all?(entries, &entry?/1) and length(keys) == length(entries) and
      keys == Enum.sort(Enum.uniq(keys))
  end

  defp entries?(_entries), do: false

  defp entry?(%{"key" => key, "value" => value} = entry),
    do: map_size(entry) == 2 and name?(key) and value?(value)

  defp entry?(_entry), do: false

  defp definers?(definers) when is_list(definers) and length(definers) <= @max_probe_items,
    do: Enum.all?(definers, &app_name?/1) and definers == Enum.sort(Enum.uniq(definers))

  defp definers?(_definers), do: false

  defp declared?(declared, definers) when is_list(declared) and declared != [] do
    length(declared) <= @max_declared and declared == Enum.sort(Enum.uniq(declared)) and
      Enum.all?(declared, &(app_name?(&1) and &1 in definers))
  end

  defp declared?(_declared, _definers), do: false

  @doc "The `:erlang.system_info/1` keys a `system_info` item may carry, in that order."
  @spec system_info_keys() :: [String.t()]
  def system_info_keys, do: @system_info_keys

  @doc "Whether `value` may stand as a `system_info` item's value."
  @spec system_info_value?(term()) :: boolean()
  def system_info_value?(value) when is_binary(value), do: Regex.match?(@system_info_value, value)
  def system_info_value?(_value), do: false

  @doc "The most `probe` items a build records; more record `config_unrecorded`."
  @spec max_probe_items() :: pos_integer()
  def max_probe_items, do: @max_probe_items

  @doc "What a `probe` item may ask about (`of`)."
  @spec probe_kinds() :: [String.t()]
  def probe_kinds, do: @probe_kinds

  @doc "Whether `name` may stand as a module `probe` item's name."
  @spec module_name?(term()) :: boolean()
  def module_name?(name) when is_binary(name), do: Regex.match?(@module_name, name)
  def module_name?(_name), do: false

  @doc "Whether `name` may stand as an application `probe` item's name, or a definer."
  @spec app_name?(term()) :: boolean()
  def app_name?(name) when is_binary(name), do: Regex.match?(@app_name, name)
  def app_name?(_name), do: false

  @doc "The most entries a `config_all` item may carry."
  @spec max_config_all_entries() :: pos_integer()
  def max_config_all_entries, do: @max_config_all_entries

  @doc "The `:os.type/0` families an `os_type` item may carry."
  @spec os_families() :: [String.t()]
  def os_families, do: @os_families

  @doc "Whether `name` may stand as an `os_type` item's name (`:os.type/0`'s second element)."
  @spec os_name?(term()) :: boolean()
  def os_name?(name) when is_binary(name), do: Regex.match?(@os_name, name)
  def os_name?(_name), do: false

  @doc "Whether `regex` may stand as a `platform_define` item's regex."
  @spec regex?(term()) :: boolean()
  def regex?(regex) when is_binary(regex) do
    byte_size(regex) in 1..@max_regex_bytes and String.valid?(regex) and
      not String.contains?(regex, <<0>>)
  end

  def regex?(_regex), do: false

  @doc "The names whose paths a `set_by: \"nerves\"` item's value is cut at."
  @spec nerves_roots() :: [String.t()]
  def nerves_roots, do: @nerves_roots

  @doc """
  `value` cut at every occurrence of a root's path, leftmost first and, of
  two that start at the same byte, the longer: each cut is
  `%{"root" => name}`, the text between cuts a literal string, and no
  literal is empty. `roots` is `[{name, path}]`; an empty path cuts
  nothing. The worker and every client cut the same way, so two values
  that differ only in the roots' paths cut to the same list.
  """
  @spec split(String.t(), [{String.t(), String.t()}]) :: [String.t() | map()]
  def split(value, roots) when is_binary(value) do
    roots =
      roots
      |> Enum.filter(fn {_name, path} -> is_binary(path) and path != "" end)
      |> Enum.sort_by(fn {_name, path} -> -byte_size(path) end)

    do_split(value, roots, "", [])
  end

  defp do_split(<<>>, _roots, literal, acc), do: Enum.reverse(push_literal(acc, literal))

  defp do_split(<<byte, rest::binary>> = value, roots, literal, acc) do
    case Enum.find(roots, fn {_name, path} -> String.starts_with?(value, path) end) do
      {name, path} ->
        rest = binary_part(value, byte_size(path), byte_size(value) - byte_size(path))
        do_split(rest, roots, "", [%{"root" => name} | push_literal(acc, literal)])

      nil ->
        do_split(rest, roots, literal <> <<byte>>, acc)
    end
  end

  defp push_literal(acc, ""), do: acc
  defp push_literal(acc, literal), do: [literal | acc]

  # Only the canonical `split/2` form, so two equal values compare equal.
  defp segments?(segments) when is_list(segments) and length(segments) in 1..@max_segments do
    Enum.all?(segments, &segment?/1) and Enum.any?(segments, &is_map/1) and
      not Enum.any?(Enum.chunk_every(segments, 2, 1, :discard), fn [a, b] ->
        is_binary(a) and is_binary(b)
      end)
  end

  defp segments?(_segments), do: false

  defp segment?(%{"root" => root} = segment), do: map_size(segment) == 1 and root in @nerves_roots

  defp segment?(literal) when is_binary(literal) do
    byte_size(literal) in 1..@max_segment_bytes and String.valid?(literal) and
      not String.contains?(literal, <<0>>)
  end

  defp segment?(_segment), do: false

  @doc "Whether `name` may stand as an `env` item's name."
  @spec name?(term()) :: boolean()
  def name?(name) when is_binary(name) do
    byte_size(name) in 1..@max_name_bytes and String.valid?(name) and
      not String.contains?(name, ["=", <<0>>])
  end

  def name?(_name), do: false
end
