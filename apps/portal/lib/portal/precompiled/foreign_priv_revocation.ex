defmodule Portal.Precompiled.ForeignPrivRevocation do
  @moduledoc """
  The operator lever for foreign priv builds: revokes every counted foreign
  build (toolchain, pinned or deterministic sibling) of a package and
  version, of a reviewed rule (`rule:`, or `js_sha256:` when a review was
  wrong: every rule that reviewed that kino `lib/kino/js.ex`), or all of
  them. A build counts only while its non-empty list is its own run's
  (`Portal.Precompiled.ForeignPriv.counted/1`). Nothing runs it on its own.

  `dry_run: true` is the default and writes nothing; its listing is cut at
  `limit:` (50). Acting needs a filter. A revoked build leaves the manifest
  at the next batch, and a toolchain or pinned build takes its sibling with
  it (`Portal.Deterministic`). `undo/1` puts back exactly one act's rows.

  A toolchain build revoked by `ToolchainBuild.probe_revocation/0` at or
  before its cutover would be un-revoked by a passing rebuild that records
  probe inputs, which proves only the probe cause gone. So an act restamps
  such a build: its reason becomes `reason/0` but its `revoked_at` stays,
  so `undo/1` (which matches the act's timestamp) never serves it. Listed
  rows carry `restamp: true` for these. An act lists exactly the rows it
  wrote.
  """

  import Ecto.Query

  require Logger

  alias Portal.Catalog.ToolchainBuild
  alias Portal.Repo

  @reason "foreign priv revoked"
  @tables ["catalog_toolchain_builds", "catalog_pinned_builds", "catalog_deterministic_builds"]
  @filters [:package, :version, :rule, :js_sha256]

  @type row :: %{
          table: String.t(),
          id: Ecto.UUID.t(),
          package: String.t(),
          version: String.t(),
          rule: String.t() | nil,
          config_variant: String.t() | nil,
          restamp: boolean()
        }

  @doc "The `revoked_reason` this lever writes."
  @spec reason() :: String.t()
  def reason, do: @reason

  @doc """
  `{:dry_run, rows}` (the default, at most `limit:` rows), `{:revoked,
  count, rows, at}` with `dry_run: false`, or `{:error, :filter_required}`
  for an act with no filter (nothing written).
  """
  @spec revoke(keyword()) ::
          {:dry_run, [row()]}
          | {:revoked, non_neg_integer(), [row()], DateTime.t()}
          | {:error, :filter_required}
  def revoke(opts \\ []) do
    cond do
      Keyword.get(opts, :dry_run, true) ->
        {:dry_run, opts |> rows() |> Enum.take(Keyword.get(opts, :limit, 50))}

      not filtered?(opts) ->
        {:error, :filter_required}

      true ->
        act(opts)
    end
  end

  @doc "Puts back the builds one `revoke/1` call revoked at `at`; returns how many."
  @spec undo(DateTime.t()) :: non_neg_integer()
  def undo(%DateTime{} = at) do
    {:ok, n} =
      Repo.transaction(fn ->
        Enum.reduce(@tables, 0, fn table, n ->
          {count, _} =
            from(t in table,
              where:
                t.revoked_at == type(^at, :utc_datetime_usec) and t.revoked_reason == ^@reason and
                  t.revoked_at != type(^cutover(), :utc_datetime_usec),
              update: [
                set: [
                  revoked_at: nil,
                  revoked_reason: nil,
                  updated_at: type(^DateTime.utc_now(), :utc_datetime_usec)
                ]
              ]
            )
            |> Repo.update_all([])

          n + count
        end)
      end)

    Logger.warning("restored #{n} foreign priv builds revoked at #{DateTime.to_iso8601(at)}")
    n
  end

  defp filtered?(opts),
    do: Keyword.get(opts, :everything) == true or Enum.any?(@filters, &(opts[&1] != nil))

  defp act(opts) do
    at = DateTime.utc_now()

    Repo.transaction(fn ->
      rows = opts |> rows() |> take(at)

      for row <- rows do
        Logger.warning(
          "foreign priv #{verb(row)}: " <>
            "#{row.package} #{row.version} #{row.table} #{row.id} " <>
            "(#{row.rule}) at #{DateTime.to_iso8601(at)}"
        )
      end

      {:revoked, length(rows), rows, at}
    end)
    |> elem(1)
  end

  @doc false
  # `rows/1` takes no lock, so each UPDATE checks its row again: a row another
  # writer revoked meanwhile is left alone, one a rebuild un-revoked is revoked.
  def take(rows, at) do
    {restamps, fresh} = Enum.split_with(rows, & &1.restamp)

    stamped =
      fresh
      |> Enum.group_by(& &1.table, & &1.id)
      |> Enum.flat_map(fn {table, ids} -> stamp(table, ids, at) end)

    written = MapSet.new(stamped ++ restamp(Enum.map(restamps, & &1.id), at))
    Enum.filter(rows, &MapSet.member?(written, &1.id))
  end

  defp verb(%{restamp: true}), do: "restamped"
  defp verb(_row), do: "revoked"

  defp stamp(table, ids, at) do
    {_n, written} =
      from(t in table,
        where: t.id in type(^ids, {:array, :binary_id}) and is_nil(t.revoked_at),
        update: [
          set: [
            revoked_at: type(^at, :utc_datetime_usec),
            revoked_reason: ^@reason,
            updated_at: type(^at, :utc_datetime_usec)
          ]
        ],
        select: type(t.id, Ecto.UUID)
      )
      |> Repo.update_all([])

    written
  end

  defp restamp([], _at), do: []

  defp restamp(ids, at) do
    probe = ToolchainBuild.probe_revocation()

    {_n, written} =
      from(t in "catalog_toolchain_builds",
        where: t.id in type(^ids, {:array, :binary_id}),
        where:
          is_nil(t.revoked_at) or
            (t.revoked_reason == ^probe and t.revoked_at <= type(^cutover(), :utc_datetime_usec)),
        update: [
          set: [
            revoked_at: fragment("coalesce(?, ?)", t.revoked_at, type(^at, :utc_datetime_usec)),
            revoked_reason: ^@reason,
            updated_at: type(^at, :utc_datetime_usec)
          ]
        ],
        select: type(t.id, Ecto.UUID)
      )
      |> Repo.update_all([])

    written
  end

  defp cutover, do: ToolchainBuild.probe_revocation_cutover()

  defp rows(opts) do
    rules = rule_ids(opts)
    Enum.flat_map(@tables, &(&1 |> candidates(opts, rules) |> Repo.all()))
  end

  defp candidates(table, opts, rules) do
    from(t in table,
      as: :build,
      join: p in "catalog_packages",
      as: :package,
      on: p.id == t.package_id,
      where: t.foreign_priv_run_id == t.run_id,
      where: fragment("coalesce(array_length(?, 1), 0) > 0", t.foreign_priv),
      order_by: [p.name, t.version, t.id],
      select: %{
        table: ^table,
        id: type(t.id, Ecto.UUID),
        package: p.name,
        version: t.version,
        rule: t.foreign_priv_rule,
        restamp: fragment("? IS NOT NULL", t.revoked_at)
      }
    )
    |> where_takeable(table)
    |> select_config_variant(table)
    |> where_package(opts[:package])
    |> where_version(opts[:version])
    |> where_rules(rules)
  end

  defp where_takeable(query, "catalog_toolchain_builds") do
    probe = ToolchainBuild.probe_revocation()

    where(
      query,
      [build: t],
      is_nil(t.revoked_at) or
        (t.revoked_reason == ^probe and t.revoked_at <= type(^cutover(), :utc_datetime_usec))
    )
  end

  defp where_takeable(query, _table), do: where(query, [build: t], is_nil(t.revoked_at))

  # Every config variant is its own build with its own archives, so each is
  # revoked and listed.
  defp select_config_variant(query, "catalog_deterministic_builds"),
    do: select_merge(query, %{config_variant: type(^nil, :string)})

  defp select_config_variant(query, _table),
    do: select_merge(query, [build: t], %{config_variant: t.config_variant})

  defp where_package(query, nil), do: query
  defp where_package(query, name), do: where(query, [package: p], p.name == ^name)

  defp where_version(query, nil), do: query
  defp where_version(query, version), do: where(query, [build: t], t.version == ^version)

  defp where_rules(query, nil), do: query
  defp where_rules(query, rules), do: where(query, [build: t], t.foreign_priv_rule in ^rules)

  defp rule_ids(opts) do
    case {opts[:rule], opts[:js_sha256]} do
      {nil, nil} ->
        nil

      {rule, nil} ->
        [rule]

      {_, sha} ->
        for rule <- Compatibility.ForeignPriv.rules(), rule.js_sha256 == sha, do: rule.id
    end
  end
end
