defmodule Portal.Catalog.UntracedConfig do
  @moduledoc """
  Extra `compile_env` items for a firmware build without `compile_inputs` (untraced
  or unjudged target, published variant, pinned firmware build): the compile-time
  config its files depend on that its `.app` does not list. Traced toolchain builds
  and judged firmware targets (`NccWorker.FirmwareInputs`) list these themselves.

  Each item carries the value the builder's Mix VM read via `Application.fetch_env/2`,
  which a user's VM reads too when its config leaves the key alone. The client
  compares exactly that (`Precompiled.CompileEnv.lookup/2`).

    * **Logger's keys.** Every `Logger` macro reads `compile_time_purge_matching`,
      `always_evaluate_messages` and `compile_time_purge_level` at compile time. On
      Elixir 1.17 to 1.20 the `.app` env gives `{:ok, []}`, `{:ok, false}` and
      `:error`, and the firmware project sets none of them.
    * **The package's own keys** (`own_keys/2`), from toolchain builds of the same
      version. A key of a preloaded app (`:elixir`, `:logger`, `:mix`, `:iex`,
      `:ex_unit`) keeps the single value default builds recorded on that minor, else
      it is left out. Any other app's key is unset (the firmware project sets none),
      unless a default build recorded it as set; then it is left out.

  A key the build already lists keeps its own item. `:nerves` keys are never listed:
  the firmware project configures that app. A key left out is not checked.
  """

  alias Portal.Catalog.ToolchainBuild
  alias Portal.Repo

  @preloaded ~w(elixir logger mix iex ex_unit)
  @builder_config ~w(nerves)
  @logger_minors ~w(1.17 1.18 1.19 1.20)
  @logger [
    {"compile_time_purge_matching", {:ok, []}},
    {"always_evaluate_messages", {:ok, false}},
    {"compile_time_purge_level", :error}
  ]

  @typedoc """
  A version's own keys: `{app, key} => %{minor => values}`, `values` the
  set of recorded values a default config variant build on that Elixir
  minor wrote (`:none` from a named variant only).
  """
  @type own :: %{{String.t(), String.t()} => %{String.t() => MapSet.t(String.t()) | :none}}

  @doc """
  `env` (a firmware build's `compile_env`, with its own items first) with
  the items above added, for a build on Elixir `elixir` with the version's
  `own` keys. `opts`: `:logger` and `:own` (both default true), the two
  switches.
  """
  @spec items([map()], String.t() | nil, own(), keyword()) :: [map()]
  def items(env, elixir, own, opts \\ []) when is_list(env) do
    logger? = Keyword.get(opts, :logger, true)
    own? = Keyword.get(opts, :own, true)
    minor = minor(elixir)

    logger =
      if logger? and minor in @logger_minors,
        do: for({key, value} <- @logger, do: {{"logger", key}, encode(value)}),
        else: []

    own_items =
      if own?,
        do:
          for(
            {{app, _key} = name, by_minor} <- Enum.sort(own),
            app != "logger" or logger?,
            value = own_value(app, Map.get(by_minor, minor)),
            value != nil,
            do: {name, value}
          ),
        else: []

    # A recorded Logger key wins over the `.app` table.
    recorded = Map.new(own_items)
    listed = MapSet.new(env, &{&1["app"], &1["path"]})

    added =
      (Enum.map(logger, fn {name, value} -> {name, Map.get(recorded, name, value)} end) ++
         Enum.reject(own_items, fn {name, _} -> List.keymember?(logger, name, 0) end))
      |> Enum.reject(fn {{app, key}, _value} ->
        app in @builder_config or MapSet.member?(listed, {app, [key]})
      end)
      |> Enum.map(fn {{app, key}, value} ->
        %{"app" => app, "path" => [key], "value" => value}
      end)

    env ++ added
  end

  defp own_value(app, values) when app in @preloaded do
    case values do
      %MapSet{} -> if MapSet.size(values) == 1, do: Enum.at(values, 0)
      _ -> nil
    end
  end

  defp own_value(_app, values) do
    unset = encode(:error)

    case values do
      %MapSet{} -> if Enum.all?(values, &(&1 == unset)), do: unset
      _ -> unset
    end
  end

  @own_keys_sql """
  WITH apps AS (
    SELECT $2::text AS app
    UNION
    SELECT DISTINCT substring(f->>'path' FROM '^ebin/([^/]+)\\.app$')
    FROM catalog_toolchain_builds t
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE WHEN jsonb_typeof(t.file_manifest->'ebin') = 'array' THEN t.file_manifest->'ebin'
           ELSE '[]'::jsonb END) AS f
    WHERE t.package_id = $1 AND f->>'path' ~ '^ebin/[^/]+\\.app$'
  )
  SELECT DISTINCT t.version, ce->>'app', ce->'path'->>0, t.elixir,
         coalesce(t.config_variant, 'default') = 'default', ce->>'value'
  FROM catalog_toolchain_builds t
  CROSS JOIN LATERAL unnest(t.compile_env) AS ce
  WHERE t.package_id = $1 AND t.variant IN #{ToolchainBuild.variants_sql()}
    AND t.compile_env_rule = 1
    AND jsonb_typeof(ce->'path') = 'array' AND jsonb_array_length(ce->'path') = 1
    AND jsonb_typeof(ce->'path'->0) = 'string' AND jsonb_typeof(ce->'app') = 'string'
    AND jsonb_typeof(ce->'value') = 'string'
    AND jsonb_typeof(t.compile_observations->'config_reads') = 'array'
    AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(t.compile_observations->'config_reads') AS e
      WHERE e->>'owner' IN (SELECT app FROM apps) AND e->'arg'->>'app' = ce->>'app'
        AND e->'arg'->>'key' = ce->'path'->>0)
  """

  @doc """
  The package's own keys by version (`%{version => own()}`): from each
  toolchain build of the package (a listed variant) whose `compile_env` R5
  wrote (`compile_env_rule` 1), the `[key]` items whose read its trace
  names the package as the owner of (`compile_observations.config_reads`),
  by the package's Hex name or by an app name its builds' ebin lists
  (`ebin/<app>.app`). The toolchain rows are in the package's fingerprint
  (`Portal.Catalog`, by `xmin`).
  """
  @spec own_keys(term(), String.t()) :: %{String.t() => own()}
  def own_keys(package_id, package_name) do
    group(Repo.query!(@own_keys_sql, [Ecto.UUID.dump!(package_id), package_name]).rows)
  end

  @doc false
  # Rows are `[version, app, key, elixir, default?, value]`.
  @spec group([list()]) :: %{String.t() => own()}
  def group(rows) do
    rows
    |> Enum.reduce(%{}, fn [version, app, key, elixir, default?, value], acc ->
      update_in(acc, [Access.key(version, %{}), Access.key({app, key}, %{})], fn by_minor ->
        Map.update(by_minor, minor(elixir), entry(default?, value), &merge(&1, default?, value))
      end)
    end)
  end

  defp entry(true, value), do: MapSet.new([value])
  defp entry(false, _value), do: :none

  defp merge(:none, default?, value), do: entry(default?, value)
  defp merge(set, true, value), do: MapSet.put(set, value)
  defp merge(set, false, _value), do: set

  defp minor(elixir) when is_binary(elixir) do
    case String.split(elixir, ".") do
      [major, minor | _] -> major <> "." <> minor
      _ -> nil
    end
  end

  defp minor(_elixir), do: nil

  defp encode(term),
    do: term |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
end
