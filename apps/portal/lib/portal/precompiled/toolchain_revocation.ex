defmodule Portal.Precompiled.ToolchainRevocation do
  @moduledoc """
  Revokes what rule 2 alone published: publications judged by the static
  rules and the compile-time trace (`portability_rule` 2) that rule 1 would
  have refused (a recorded `rule1_reason`). Nothing runs it on its own.

  ## What is revoked

    * **Toolchain and pinned builds**: a passing build with `portability_rule`
      2 and a `rule1_reason`. It gets `revoked_at` and `revoked_reason`
      `"rule 2 revoked"`: it is not served, the next signed batch drops it,
      and the backlog never rebuilds its identity. A row is selected when it
      or any of its earlier builds matches; revoking it hides them all.
    * **Full runs' `pure_elixir` results** with `portability_rule` 2 that
      still have files. The portal does not store rule 1's verdict on a full
      run, so the toolchain build of the same version on `"1.20/29"`, `:with`
      variant, default config, stands in for it (the newest builder version
      that has one). Every `pure_elixir` row of the version, carried copies
      included, gets `unpublished_at` and `unpublished_reason`. Firmware
      results are never touched. Ingest stores a later rule-2 result of the
      same version withdrawn the same way.

  A row revoked by `ToolchainBuild.probe_revocation/0` at or before its
  cutover would be un-revoked by a passing rebuild that records probe
  inputs, which proves only the probe cause gone. So a call restamps such a
  row: its reason becomes `"rule 2 revoked"` but its `revoked_at` stays, so
  `undo/1` never serves it. Listed rows carry `restamp: true` for these.

  A revocation sticks per identity and version, never per package: the
  other toolchain, a later `:without` build, a config variant or a later
  version still publish under rule 2. Repeat the call once they exist, or
  roll the worker image back to one that judges by rule 1.

  ## Options

    * `everything: true` (emergency): every rule-2 publication, whatever rule
      1 said; uncapped unless given `limit:`. Rule 1's publications are never
      touched.
    * `judge_revision: n`: every rule-2 toolchain pass judged at revision `n`
      or later, the rollback of a judge refinement. It is coarse (it also
      takes packages earlier revisions passed) and a revoked row is never
      rebuilt; narrow it with `package:` or `rule1_prefix:`. System results
      record no revision and are left alone, even with `everything: true`.
    * `builder_version:` (default `:all`): a bump freezes older rows but they
      stay served, so an emergency call must reach them. Not a filter.

  ## Safety

    * `revoke/1` only lists unless given `dry_run: false`; acting needs
      `package:`, `rule1_prefix:`, `judge_revision:`, `all: true` or
      `everything: true`, else `{:error, :filter_required}`;
    * one call revokes at most `limit:` rows (default 50); a dry run lists
      the same rows the same call would revoke;
    * acting locks the rows and lists exactly the rows its updates changed;
      it is idempotent;
    * every row one call revokes carries one timestamp, which
      `revocations/0` lists and `undo/1` takes. Both match the reason too, so
      they never touch what another tool withdrew.

  ## Operator commands (web host, through ops/portal-rpc.sh)

      Portal.Precompiled.ToolchainRevocation.revoke(all: true)
      Portal.Precompiled.ToolchainRevocation.revoke(dry_run: false, package: "phoenix", version: "1.8.16")
      Portal.Precompiled.ToolchainRevocation.revoke(dry_run: false, rule1_prefix: "calls erlang:open_port/", limit: 50)
      Portal.Precompiled.ToolchainRevocation.revoke(everything: true)
      Portal.Precompiled.ToolchainRevocation.revoke(dry_run: false, everything: true)
      Portal.Precompiled.ToolchainRevocation.revoke(everything: true, builder_version: 2)
      Portal.Precompiled.ToolchainRevocation.revoke(dry_run: false, judge_revision: 1)
      Portal.Precompiled.ToolchainRevocation.revocations()
      Portal.Precompiled.ToolchainRevocation.undo(~U[2026-11-09 12:00:00.000000Z])

  Repeat an acting call until it returns `{:revoked, 0, [], _}`.
  """

  require Logger

  alias Portal.Catalog.ToolchainBuild
  alias Portal.Repo

  @reason "rule 2 revoked"
  # Ingest reads it too.
  @result_reason Portal.Catalog.SystemResult.rule2_revocation()
  @default_limit 50
  @full_run_toolchain "1.20/29"

  @type row :: %{
          kind: :toolchain_build | :system_result | :pinned_build,
          package: String.t(),
          version: String.t(),
          toolchain: String.t() | nil,
          variant: String.t() | nil,
          config_variant: String.t() | nil,
          rule1_reason: String.t() | nil,
          id: Ecto.UUID.t(),
          restamp: boolean(),
          builder_version: pos_integer() | nil
        }

  # $1 builder versions, $2 package, $3 version, $4 rule1_reason prefix, $5
  # limit, $6 full run toolchain, $7 everything, $8 lowest judge revision, $9/$10
  # probe revocation reason and cutover; NULL means any. Each kind takes its
  # first $5 rows, so the union's first $5 are the first $5 overall.
  @candidates """
  WITH tc AS (
    SELECT 'toolchain_build'::text AS kind, t.id, p.name, t.version, t.toolchain,
           t.variant::text AS variant, t.config_variant, v.rule1_reason,
           t.revoked_at IS NOT NULL AS restamp, t.builder_version
    FROM catalog_toolchain_builds t
    JOIN catalog_packages p ON p.id = t.package_id
    CROSS JOIN LATERAL (
      SELECT b.rule1_reason
      FROM (
        SELECT 0::bigint AS n, t.portability_rule, t.rule1_reason, t.judge_revision
        UNION ALL
        SELECT e.n,
               CASE WHEN e.entry->>'portability_rule' ~ '^[0-9]{1,9}$'
                    THEN (e.entry->>'portability_rule')::bigint END,
               CASE WHEN jsonb_typeof(e.entry->'rule1_reason') = 'string'
                    THEN e.entry->>'rule1_reason' END,
               CASE WHEN e.entry->>'judge_revision' ~ '^[0-9]{1,9}$'
                    THEN (e.entry->>'judge_revision')::bigint END
        FROM unnest(t.earlier_builds) WITH ORDINALITY AS e(entry, n)
      ) b
      WHERE b.portability_rule = 2
        AND ($7::boolean OR $8::integer IS NOT NULL OR b.rule1_reason IS NOT NULL)
        AND ($8::integer IS NULL OR b.judge_revision >= $8)
        AND ($4::text IS NULL OR starts_with(b.rule1_reason, $4))
      ORDER BY b.n
      LIMIT 1
    ) v
    WHERE ($1::int[] IS NULL OR t.builder_version = ANY($1::int[]))
      AND (t.revoked_at IS NULL
           OR (t.revoked_reason = $9::text AND t.revoked_at <= $10::timestamp))
      AND t.status = 'pass'
      AND ($2::text IS NULL OR p.name = $2)
      AND ($3::text IS NULL OR t.version = $3)
    ORDER BY p.name, t.version, t.toolchain, t.variant, t.config_variant, t.id
    LIMIT $5::bigint
    <lock_t>
  ), sr AS (
    SELECT 'system_result'::text AS kind, s.id, p.name, r.version_tested AS version,
           NULL::text AS toolchain, NULL::text AS variant, NULL::text AS config_variant,
           e.rule1_reason, false AS restamp, NULL::integer AS builder_version
    FROM catalog_system_results s
    JOIN catalog_runs r ON r.id = s.run_id
    JOIN catalog_packages p ON p.id = r.package_id
    LEFT JOIN LATERAL (
      SELECT t.rule1_reason
      FROM catalog_toolchain_builds t
      WHERE t.package_id = r.package_id
        AND t.version = r.version_tested
        AND t.toolchain = $6
        AND ($1::int[] IS NULL OR t.builder_version = ANY($1::int[]))
        AND t.variant = 'with'
        AND t.config_variant = 'default'
        AND t.portability_rule = 2
        AND t.rule1_reason IS NOT NULL
      ORDER BY t.builder_version DESC
      LIMIT 1
    ) e ON true
    WHERE s.system_pkg = 'pure_elixir'
      AND $8::integer IS NULL
      AND s.portability_rule = 2
      AND ($7::boolean OR e.rule1_reason IS NOT NULL)
      AND s.unpublished_at IS NULL
      AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.system_result_id = s.id)
      AND ($2::text IS NULL OR p.name = $2)
      AND ($3::text IS NULL OR r.version_tested = $3)
      AND ($4::text IS NULL OR starts_with(e.rule1_reason, $4))
    ORDER BY p.name, r.version_tested, s.id
    LIMIT $5::bigint
    <lock_s>
  ), pb AS (
    SELECT 'pinned_build'::text AS kind, b.id, p.name, b.version, b.toolchain,
           'pinned'::text AS variant, b.config_variant, b.rule1_reason, false AS restamp,
           b.builder_version
    FROM catalog_pinned_builds b
    JOIN catalog_packages p ON p.id = b.package_id
    WHERE ($1::int[] IS NULL OR b.builder_version = ANY($1::int[]))
      AND b.revoked_at IS NULL
      AND b.status = 'pass'
      AND b.portability_rule = 2
      AND ($7::boolean OR $8::integer IS NOT NULL OR b.rule1_reason IS NOT NULL)
      AND ($8::integer IS NULL OR b.judge_revision >= $8)
      AND ($4::text IS NULL OR starts_with(b.rule1_reason, $4))
      AND ($2::text IS NULL OR p.name = $2)
      AND ($3::text IS NULL OR b.version = $3)
    ORDER BY p.name, b.version, b.toolchain, b.config_variant, b.id
    LIMIT $5::bigint
    <lock_p>
  ), cand AS (
    SELECT * FROM tc UNION ALL SELECT * FROM sr UNION ALL SELECT * FROM pb
    ORDER BY name, version, kind, toolchain, variant, config_variant, id
    LIMIT $5::bigint
  )
  """

  @columns "c.kind, c.name, c.version, c.toolchain, c.variant, c.config_variant, c.rule1_reason, " <>
             "c.id, c.restamp, c.builder_version"
  @order "ORDER BY c.name, c.version, c.kind, c.toolchain, c.variant, c.config_variant, c.id"

  @dry_run_sql (@candidates
                |> String.replace("<lock_t>", "")
                |> String.replace("<lock_s>", "")
                |> String.replace("<lock_p>", "")) <>
                 "SELECT #{@columns} FROM cand c #{@order}"

  # The updates re-check each row, so one another writer revoked in between is
  # neither changed nor listed.
  @revoke_sql (@candidates
               |> String.replace("<lock_t>", "FOR UPDATE OF t")
               |> String.replace("<lock_s>", "FOR UPDATE OF s")
               |> String.replace("<lock_p>", "FOR UPDATE OF b")) <>
                """
                , tb_done AS (
                  UPDATE catalog_toolchain_builds
                  SET revoked_at = coalesce(revoked_at, $11), revoked_reason = '#{@reason}',
                      updated_at = $11
                  WHERE id IN (SELECT id FROM cand WHERE kind = 'toolchain_build')
                    AND (revoked_at IS NULL
                         OR (revoked_reason = $9::text AND revoked_at <= $10::timestamp))
                  RETURNING id
                ), sr_done AS (
                  UPDATE catalog_system_results
                  SET unpublished_at = $11, unpublished_reason = '#{@result_reason}',
                      updated_at = $11
                  WHERE id IN (SELECT id FROM cand WHERE kind = 'system_result')
                    AND unpublished_at IS NULL
                  RETURNING id
                ), pb_done AS (
                  UPDATE catalog_pinned_builds
                  SET revoked_at = $11, revoked_reason = '#{@reason}', updated_at = $11
                  WHERE id IN (SELECT id FROM cand WHERE kind = 'pinned_build')
                    AND revoked_at IS NULL
                  RETURNING id
                )
                SELECT #{@columns} FROM cand c
                WHERE c.id IN (SELECT id FROM tb_done UNION ALL SELECT id FROM sr_done
                               UNION ALL SELECT id FROM pb_done)
                #{@order}
                """

  @revocations_sql """
  SELECT at, sum(n)::bigint FROM (
    SELECT revoked_at AS at, count(*) AS n
    FROM catalog_toolchain_builds
    WHERE revoked_reason = $1 AND revoked_at IS NOT NULL
    GROUP BY revoked_at
    UNION ALL
    SELECT unpublished_at, count(*)
    FROM catalog_system_results
    WHERE unpublished_reason = $2 AND unpublished_at IS NOT NULL
    GROUP BY unpublished_at
    UNION ALL
    SELECT revoked_at, count(*)
    FROM catalog_pinned_builds
    WHERE revoked_reason = $1 AND revoked_at IS NOT NULL
    GROUP BY revoked_at
  ) x
  GROUP BY at
  ORDER BY at
  """

  # A restamp keeps the probe cutover's `revoked_at`, so an undo at it puts
  # back no toolchain build.
  @undo_sql """
  WITH tb AS (
    UPDATE catalog_toolchain_builds
    SET revoked_at = NULL, revoked_reason = NULL, updated_at = now() AT TIME ZONE 'utc'
    WHERE revoked_reason = $1 AND revoked_at = $2 AND revoked_at <> $4
    RETURNING 1
  ), sr AS (
    UPDATE catalog_system_results
    SET unpublished_at = NULL, unpublished_reason = NULL, updated_at = now() AT TIME ZONE 'utc'
    WHERE unpublished_reason = $3 AND unpublished_at = $2
    RETURNING 1
  ), pb AS (
    UPDATE catalog_pinned_builds
    SET revoked_at = NULL, revoked_reason = NULL, updated_at = now() AT TIME ZONE 'utc'
    WHERE revoked_reason = $1 AND revoked_at = $2
    RETURNING 1
  )
  SELECT (SELECT count(*) FROM tb) + (SELECT count(*) FROM sr) + (SELECT count(*) FROM pb)
  """

  @doc """
  Lists (the default) or revokes what rule 2 alone published.

  Options: `dry_run:` (`true`), `package:`, `version:` (only with
  `package:`), `rule1_prefix:` (what rule 1 said starts with it, e.g.
  `"calls System.cmd/"`), `all: true` (acting without `package:` or
  `rule1_prefix:`), `everything: true` (every rule-2 publication, see the
  moduledoc), `judge_revision:` (a positive integer, see the moduledoc),
  `builder_version:` (`:all`, a positive integer or a list of them: the
  builder versions it reaches, see the moduledoc), `limit:` (#{@default_limit}, none with `everything: true`:
  the most rows one call lists or revokes).

  Returns `{:dry_run, rows}`, `{:error, :filter_required}` for an act
  without a filter (nothing written), or `{:revoked, count, rows, at}`:
  the rows that call revoked and the timestamp `undo/1` takes.
  """
  @spec revoke(keyword()) ::
          {:dry_run, [row()]}
          | {:revoked, non_neg_integer(), [row()], DateTime.t()}
          | {:error, :filter_required}
  def revoke(opts \\ []) do
    params = params(opts)

    cond do
      Keyword.get(opts, :dry_run, true) ->
        {:dry_run, rows(Repo.query!(@dry_run_sql, params))}

      not filtered?(opts) ->
        {:error, :filter_required}

      true ->
        act(params)
    end
  end

  @doc """
  Every revocation on record, as `{timestamp, rows}`, oldest first: the
  toolchain builds and the `pure_elixir` results with the reason
  `"rule 2 revoked"`, grouped by their timestamp.
  """
  @spec revocations() :: [{DateTime.t(), non_neg_integer()}]
  def revocations do
    %{rows: rows} = Repo.query!(@revocations_sql, [@reason, @result_reason])
    Enum.map(rows, fn [at, n] -> {to_utc(at), n} end)
  end

  @doc """
  Puts back the rows one `revoke/1` call revoked at `at`: its toolchain
  builds get `revoked_at` and `revoked_reason` back to nil, its
  `pure_elixir` results (those ingest held back for it included)
  `unpublished_at` and `unpublished_reason`. Returns how many.
  """
  @spec undo(DateTime.t()) :: {:ok, non_neg_integer()}
  def undo(%DateTime{} = at) do
    %{rows: [[n]]} = Repo.query!(@undo_sql, [@reason, naive_utc(at), @result_reason, cutover()])
    Logger.warning("restored #{n} rule-2 publications revoked at #{DateTime.to_iso8601(at)}")
    {:ok, n}
  end

  defp act(params) do
    now = NaiveDateTime.utc_now()
    at = to_utc(now)
    rows = rows(Repo.query!(@revoke_sql, params ++ [now]))

    for row <- rows do
      Logger.warning(
        "#{if row.restamp, do: "restamped", else: "revoked"} #{row.kind} #{row.package} " <>
          "#{row.version} at #{DateTime.to_iso8601(at)}: " <>
          (row.rule1_reason || "no rule 1 verdict recorded")
      )
    end

    {:revoked, length(rows), rows, at}
  end

  defp rows(%{rows: rows}) do
    for [kind, name, version, toolchain, variant, config_variant, reason, id, restamp, bv] <-
          rows do
      %{
        kind: kind(kind),
        package: name,
        version: version,
        toolchain: toolchain,
        variant: variant,
        config_variant: config_variant,
        rule1_reason: reason,
        id: Ecto.UUID.load!(id),
        restamp: restamp,
        builder_version: bv
      }
    end
  end

  defp kind("toolchain_build"), do: :toolchain_build
  defp kind("system_result"), do: :system_result
  defp kind("pinned_build"), do: :pinned_build

  defp positive_or_nil!(value, _name) when is_nil(value) or (is_integer(value) and value > 0),
    do: value

  defp positive_or_nil!(value, name),
    do: raise(ArgumentError, "#{name} must be a positive integer, got: #{inspect(value)}")

  defp params(opts) do
    package = Keyword.get(opts, :package)
    version = Keyword.get(opts, :version)
    everything? = Keyword.get(opts, :everything) == true
    limit = Keyword.get(opts, :limit, if(everything?, do: nil, else: @default_limit))

    if version && is_nil(package),
      do: raise(ArgumentError, "version: needs package:, got: #{inspect(version)}")

    positive_or_nil!(limit, "limit")
    revision = positive_or_nil!(Keyword.get(opts, :judge_revision), "judge_revision")

    [
      opts |> Keyword.get(:builder_version, :all) |> Portal.Toolchains.builder_versions!(),
      package,
      version,
      Keyword.get(opts, :rule1_prefix),
      limit,
      @full_run_toolchain,
      everything?,
      revision,
      ToolchainBuild.probe_revocation(),
      cutover()
    ]
  end

  defp cutover, do: DateTime.to_naive(ToolchainBuild.probe_revocation_cutover())

  defp filtered?(opts),
    do:
      present?(Keyword.get(opts, :package)) or present?(Keyword.get(opts, :rule1_prefix)) or
        is_integer(Keyword.get(opts, :judge_revision)) or Keyword.get(opts, :all) == true or
        Keyword.get(opts, :everything) == true

  defp present?(value), do: is_binary(value) and value != ""

  defp naive_utc(%DateTime{} = at),
    do: at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()

  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
end
