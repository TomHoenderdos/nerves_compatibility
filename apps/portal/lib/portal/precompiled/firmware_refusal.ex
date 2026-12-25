defmodule Portal.Precompiled.FirmwareRefusal do
  @moduledoc """
  Withdraws a firmware target's older builds that a newer refusal of that
  target supersedes. The precompiled selectors pick among every unrevoked run,
  so without this an older, unjudged build of the same version and target
  would go on being served. Ingest calls `withdraw_superseded/2` in its
  transaction; so does `Portal.Precompiled.FirmwareBuildPathWithdrawal.undo/1`.

  ## Baked build path (R2)

  A refusal is a system result whose `build_root` status, or one of its
  judged `variants`, is not `"pass"`, in an unrevoked run (for a carried copy,
  an unrevoked building run). It withdraws every passing result with files of
  the same package, version and `system_pkg` built strictly before it, by the
  building run's `finished_at` (the carried-from run for a carried copy). A
  build finished after the refusal serves again. A variant refusal withdraws
  the whole row, since the variant's files are on it. Reason:
  `SystemResult.superseded_by_refusal/0`, one timestamp per call.

  ## Firmware judge

  A refusal is a system result or pinned firmware build whose `firmware_judge`
  is "skipped" and that still stands (`RefusalScope.run_standing/1`,
  `RefusalScope.pinned_standing/1`). It withdraws every passing build with
  files of the same version that was built before it or is no judge pass
  itself: only a judge pass serves over a refusal. Scope:

    * classes `"probe"` or `"plugins_hooks"` (the package's own code): every
      firmware target;
    * a dependency's taint alone, with `taints` in its closure: only builds of
      its target whose closure holds a tainting release (version and outer
      `checksum`) or is not on record. A refusal without `taints` keeps its
      whole target;
    * classes exactly `["probe"]` with `causes` in its closure
      (`RefusalScope.cause_exempt/4`): every build that is no judge pass; a
      judge pass built before it only when it comes from another worker image,
      or one of its closures holds a cause release or is not on record. A refusal without `causes`
      keeps the whole scope.

  Reason: `SystemResult.judge_refusal/0`, timestamped with the newest
  refusing build's `inserted_at`, the same hold `Portal.Precompiled.Holds`
  gives a new build at ingest.

  ## Invariants

  A build already withdrawn for another reason gets the rule's hold in
  `other_holds` instead, once, so it stays out when that withdrawal is undone.
  Only `unpublished_at`, `unpublished_reason` and `other_holds` change; they
  are the audit trail. Nothing undoes a withdrawal automatically, not even a
  revocation of the refusing run: use `Portal.Precompiled.Holds.undo/2`.
  `withdraw_superseded/0` sweeps every version, for builds an older release
  ingested during a deploy or results put back by hand:

      bin/portal rpc 'Portal.Precompiled.FirmwareRefusal.withdraw_superseded() |> IO.inspect()'
  """

  alias Portal.Catalog.SystemResult
  alias Portal.Precompiled.RefusalScope
  alias Portal.Repo

  require Logger

  # `$1`/`$2`: package and version, NULL for every one. `o` is the candidate,
  # `f` the refusal, `ob`/`fb` their building runs when carried.
  @r2_candidates """
    SELECT o.id
    FROM catalog_system_results o
    JOIN catalog_runs orun ON orun.id = o.run_id
    LEFT JOIN catalog_runs ob ON ob.id = o.carried_from_run_id
    JOIN catalog_runs frun
      ON frun.package_id = orun.package_id AND frun.version_tested = orun.version_tested
    JOIN catalog_system_results f ON f.run_id = frun.id AND f.system_pkg = o.system_pkg
    LEFT JOIN catalog_runs fb ON fb.id = f.carried_from_run_id
    WHERE ($1::uuid IS NULL OR orun.package_id = $1::uuid)
      AND ($2::text IS NULL OR orun.version_tested = $2::text)
      AND $WITHDRAWN
      AND o.status = 'pass'
      AND o.system_pkg NOT IN ('host', 'pure_elixir')
      AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.system_result_id = o.id)
      AND frun.revoked_at IS NULL
      AND (f.carried_from_run_id IS NULL OR fb.revoked_at IS NULL)
      AND jsonb_typeof(f.build_root) = 'object'
      AND (coalesce(f.build_root->>'status', '') <> 'pass'
           OR (jsonb_typeof(f.build_root->'variants') = 'object'
               AND EXISTS (SELECT 1 FROM jsonb_each(f.build_root->'variants') v
                           WHERE jsonb_typeof(v.value) <> 'object'
                              OR coalesce(v.value->>'status', '') <> 'pass')))
      AND coalesce(fb.finished_at, frun.finished_at) >
          coalesce(ob.finished_at, orun.finished_at)
  """

  @withdraw_sql """
  UPDATE catalog_system_results s
  SET unpublished_at = $3, unpublished_reason = $4, updated_at = $3
  WHERE s.id IN (
  #{String.replace(@r2_candidates, "$WITHDRAWN", "o.unpublished_at IS NULL")}
  )
  """

  # An already withdrawn result gets the hold too, so it stays out when its
  # own withdrawal is undone.
  @hold_withdrawn_sql """
  UPDATE catalog_system_results s
  SET other_holds = coalesce(s.other_holds, '{}') ||
                      ARRAY[jsonb_build_object('reason', $4::text, 'at', $5::text)],
      updated_at = $3
  WHERE s.id IN (
  #{String.replace(@r2_candidates, "$WITHDRAWN", "o.unpublished_at IS NOT NULL AND o.unpublished_reason IS DISTINCT FROM $4 AND NOT EXISTS (SELECT 1 FROM unnest(coalesce(o.other_holds, '{}')) h WHERE h->>'reason' = $4)")}
  )
  """

  # A target that kept its optional dependencies has its own `deps_lock`.
  @result_lock "coalesce(o.deps_lock, CASE WHEN o.carried_from_run_id IS NULL " <>
                 "THEN orun.deps_lock ELSE ob.deps_lock END)"

  @result_image "CASE WHEN o.carried_from_run_id IS NULL " <>
                  "THEN orun.image_digest ELSE ob.image_digest END"

  @refusals_cte """
  refusals AS (
    SELECT r.package_id, r.version_tested AS version, f.system_pkg AS target,
           (f.firmware_judge->'classes' ?| ARRAY['probe', 'plugins_hooks']) AS wide,
           r.finished_at AS built, f.inserted_at AS at,
           #{RefusalScope.taint_lock("f.firmware_judge", "coalesce(f.deps_lock, r.deps_lock)")} AS taint_lock,
           #{RefusalScope.cause_lock("f.firmware_judge", "coalesce(f.deps_lock, r.deps_lock)")} AS cause_lock,
           r.image_digest AS image
    FROM catalog_system_results f JOIN catalog_runs r ON r.id = f.run_id
    WHERE ($1::uuid IS NULL OR r.package_id = $1::uuid)
      AND ($2::text IS NULL OR r.version_tested = $2::text)
      AND f.system_pkg NOT IN ('host', 'pure_elixir')
      AND f.carried_from_run_id IS NULL AND #{RefusalScope.run_standing("r")}
      AND jsonb_typeof(f.firmware_judge) = 'object' AND f.firmware_judge->>'status' = 'skipped'
    UNION ALL
    SELECT f.package_id, f.version, f.target,
           (f.firmware_judge->'classes' ?| ARRAY['probe', 'plugins_hooks']),
           f.finished_at, f.inserted_at,
           #{RefusalScope.taint_lock("f.firmware_judge", "f.deps_lock")},
           #{RefusalScope.cause_lock("f.firmware_judge", "f.deps_lock")},
           f.image_digest
    FROM catalog_pinned_builds f
    WHERE ($1::uuid IS NULL OR f.package_id = $1::uuid)
      AND ($2::text IS NULL OR f.version = $2::text)
      AND f.target LIKE 'nerves\\_system\\_%' AND #{RefusalScope.pinned_standing("f")}
      AND jsonb_typeof(f.firmware_judge) = 'object' AND f.firmware_judge->>'status' = 'skipped'
  )
  """

  @judged_results """
    SELECT DISTINCT ON (o.id) o.id, f.at, o.unpublished_at, o.unpublished_reason, o.other_holds
    FROM catalog_system_results o
    JOIN catalog_runs orun ON orun.id = o.run_id
    LEFT JOIN catalog_runs ob ON ob.id = o.carried_from_run_id
    JOIN refusals f ON f.package_id = orun.package_id AND f.version = orun.version_tested
                   AND (coalesce(f.wide, false)
                        OR (f.target = o.system_pkg
                            AND #{RefusalScope.in_scope("f.taint_lock", @result_lock, "o.published_variants")}))
    WHERE $WITHDRAWN
      AND o.status = 'pass'
      AND o.system_pkg NOT IN ('host', 'pure_elixir')
      AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.system_result_id = o.id)
      AND (coalesce(o.firmware_judge->>'status', '') <> 'pass'
           OR (coalesce(ob.finished_at, orun.finished_at) < f.built
               AND NOT #{RefusalScope.cause_exempt("f", @result_image, @result_lock, "o.published_variants")}))
    ORDER BY o.id, f.at DESC
  """

  @judged_pinned """
    SELECT DISTINCT ON (o.id) o.id, f.at, o.unpublished_at, o.unpublished_reason, o.other_holds
    FROM catalog_pinned_builds o
    JOIN refusals f ON f.package_id = o.package_id AND f.version = o.version
                   AND (coalesce(f.wide, false)
                        OR (f.target = o.target AND #{RefusalScope.in_scope("f.taint_lock", "o.deps_lock")}))
    WHERE $WITHDRAWN AND o.revoked_at IS NULL
      AND o.status = 'pass'
      AND o.target LIKE 'nerves\\_system\\_%'
      AND (coalesce(o.firmware_judge->>'status', '') <> 'pass'
           OR (o.finished_at < f.built
               AND NOT #{RefusalScope.cause_exempt("f", "o.image_digest", "o.deps_lock")}))
    ORDER BY o.id, f.at DESC
  """

  @judge_held "((w.unpublished_reason = $3 AND w.unpublished_at = w.at) OR " <>
                "EXISTS (SELECT 1 FROM unnest(coalesce(w.other_holds, '{}')) h " <>
                "WHERE h->>'reason' = $3 AND (h->>'at')::timestamp = w.at))"

  @judge_entry "ARRAY[jsonb_build_object('reason', $3::text, " <>
                 "'at', to_char(w.at, 'YYYY-MM-DD\"T\"HH24:MI:SS.US'))]"

  @withdraw_judged_sql """
  WITH #{@refusals_cte}
  UPDATE catalog_system_results s
  SET unpublished_at = w.at, unpublished_reason = $3, updated_at = now() AT TIME ZONE 'utc'
  FROM (#{String.replace(@judged_results, "$WITHDRAWN", "o.unpublished_at IS NULL")}) w
  WHERE s.id = w.id
  """

  @hold_judged_sql """
  WITH #{@refusals_cte}
  UPDATE catalog_system_results s
  SET other_holds = coalesce(s.other_holds, '{}') || #{@judge_entry},
      updated_at = now() AT TIME ZONE 'utc'
  FROM (#{String.replace(@judged_results, "$WITHDRAWN", "o.unpublished_at IS NOT NULL")}) w
  WHERE s.id = w.id AND NOT #{@judge_held}
  """

  @withdraw_judged_pinned_sql """
  WITH #{@refusals_cte}
  UPDATE catalog_pinned_builds pb
  SET unpublished_at = w.at, unpublished_reason = $3, updated_at = now() AT TIME ZONE 'utc'
  FROM (#{String.replace(@judged_pinned, "$WITHDRAWN", "o.unpublished_at IS NULL")}) w
  WHERE pb.id = w.id
  """

  @hold_judged_pinned_sql """
  WITH #{@refusals_cte}
  UPDATE catalog_pinned_builds pb
  SET other_holds = coalesce(pb.other_holds, '{}') || #{@judge_entry},
      updated_at = now() AT TIME ZONE 'utc'
  FROM (#{String.replace(@judged_pinned, "$WITHDRAWN", "o.unpublished_at IS NOT NULL")}) w
  WHERE pb.id = w.id AND NOT #{@judge_held}
  """

  @doc """
  Withdraws every result of every package version that a newer refusal of
  its target supersedes (see the moduledoc). Returns how many it withdrew;
  idempotent.
  """
  @spec withdraw_superseded() :: non_neg_integer()
  def withdraw_superseded, do: run(nil, nil)

  @doc "`withdraw_superseded/0` for one package (`package_id`) and `version`."
  @spec withdraw_superseded(Ecto.UUID.t(), String.t()) :: non_neg_integer()
  def withdraw_superseded(package_id, version) when is_binary(package_id) and is_binary(version),
    do: run(Ecto.UUID.dump!(package_id), version)

  # The statements are module attributes, fixed at compile time.
  # sobelow_skip ["SQL.Query"]
  defp run(package_id, version) do
    at = DateTime.utc_now()

    r2_reason = SystemResult.superseded_by_refusal()
    iso = at |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()

    # Holds before withdrawals, so a row this call withdraws is not held twice.
    %{num_rows: _} =
      Repo.query!(@hold_withdrawn_sql, [package_id, version, at, r2_reason, iso])

    %{num_rows: r2} = Repo.query!(@withdraw_sql, [package_id, version, at, r2_reason])

    judged =
      for sql <- [
            @hold_judged_sql,
            @withdraw_judged_sql,
            @hold_judged_pinned_sql,
            @withdraw_judged_pinned_sql
          ],
          into: [] do
        %{num_rows: n} = Repo.query!(sql, [package_id, version, SystemResult.judge_refusal()])
        {sql, n}
      end

    judged =
      for {sql, n} <- judged, sql in [@withdraw_judged_sql, @withdraw_judged_pinned_sql], do: n

    n = r2 + Enum.sum(judged)

    if n > 0 do
      Logger.info(
        "firmware refusal: withdrew #{r2} older firmware result(s) for a build path and " <>
          "#{Enum.sum(judged)} firmware build(s) for a judge refusal" <>
          if(version, do: " of version #{version}", else: "") <>
          " at #{DateTime.to_iso8601(at)}"
      )
    end

    n
  end
end
