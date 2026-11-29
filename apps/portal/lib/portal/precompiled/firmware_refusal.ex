defmodule Portal.Precompiled.FirmwareRefusal do
  @moduledoc """
  Withdraws a firmware target's builds that a newer run's refusal of that
  target supersedes: a refusal for a baked build path (R2), or a firmware
  judge refusal (`firmware_judge` "skipped", `NccWorker.FirmwareInputs`: a
  compile-time probe, a rebar3 plugin or hook, or a dependency's taint by
  one).

  The worker judges every passing firmware target's files by the baked build
  path rule (`NccWorker.FirmwareBuildRoot`) and writes the verdict as the
  system's `build_root`; with the firmware judge on, it also writes
  `firmware_judge`. A refused or unjudgeable build publishes nothing, but
  the precompiled selectors pick per version and target among every
  unrevoked run, so without this an older run's build of the same version
  and target, judged by nobody, would go on being served.

  ## R2

  A refusal is a system result with a `build_root` (stored by ingest, kept
  by carried copies) whose own `status` is not `"pass"`, or one of whose
  judged `variants` is not `"pass"`, in an unrevoked run (and, for a carried
  copy, an unrevoked building run). It withdraws every passing result of the
  same package, version and `system_pkg` that has files, is not withdrawn
  yet, and was built strictly before it. Built means the `finished_at` of
  the run that built it: the carried-from run for a carried copy
  (`carried_from_run_id`), else its own. So:

    * an older run's build, and every carried copy of one, is withdrawn;
    * an older build ingested after the refusal (a late remote lease) is
      withdrawn by that ingest;
    * a build finished after the refusal (a later judge, a fixed package)
      is not, and serves the target again;
    * a variant refusal withdraws the older result whole, its own build too:
      the variant's files are on the same row.

  Its withdrawals carry `Portal.Catalog.SystemResult.superseded_by_refusal/0`
  and the same timestamp for every row one call withdraws.

  ## The firmware judge (stream S8)

  A refusal is a system result or pinned firmware build whose
  `firmware_judge` is "skipped": a system result in a run not revoked or
  revoked with its builder (`Portal.Precompiled.RefusalScope.run_standing/1`),
  not a carried copy; a pinned build not revoked, revoked with its builder,
  or built again after its revocation
  (`Portal.Precompiled.RefusalScope.pinned_standing/1`). It withdraws every passing
  build of the same package version that has files and is not withdrawn
  yet, a system result or a pinned build, of the same target or, when its
  classes include `"probe"` or `"plugins_hooks"` (the package's own code),
  of any firmware target (review S10), that was built before it or is no
  judge pass itself (review B1: a later build the judge did not run on, or
  could not judge, does not serve over the refusal; only a judge pass
  does).

  A refusal for a dependency's taint alone proves only that the tainting
  dependency's release compiled into its closure (stream S12, F442: one
  nerves_pack closure's refusal for nerves_motd 0.1.18 withdrew every closure
  and every system release of rpi4). So when its verdict names the
  dependencies (`taints`, `NccWorker.FirmwareJudge.taints/2`) and its own
  closure holds each (its `deps_lock`, a system result's own or else its
  run's), it takes only the builds of its target with a closure that holds
  one of them at the same release (`version` and outer `checksum`) or is not
  on record: a row's own build's, or one of its `published_variants`'
  (review P2). A taint refusal stored before (no
  `taints`) keeps its whole target. `Portal.Precompiled.Holds` holds new
  builds by the same scope.

  A refusal by a natively built dependency's source tree alone (stream S17,
  nerves_motd 0.1.18: nerves_time_zones' make writes into its own source
  dir) is wide only by the probes its trace kept for compile inputs, which
  the same judge records as items on a pass. Its verdict names the cause
  releases (`causes`, `NccWorker.FirmwareJudge.causes/2`), and with its
  classes exactly `["probe"]` and each cause in its own closure at that
  version, it is scoped by them (`RefusalScope.cause_exempt/4`): it still
  takes every build of the version that is no judge pass, on every firmware
  target, but a judge pass built before it only when that pass comes from
  another worker image, or one of the closures it serves holds a cause
  release (version and outer `checksum`) or is not on record. A judge pass
  of the refusal's own image whose closures hold none is no older build of
  the refused code: its own trace judged its own closure, and the refusal
  says nothing the judge did not record on it. The same image is the same
  judge code, not the same run settings (`NCC_INPUT`'s `firmware_inputs`):
  a pass from a run with the inputs pass off kept no probe as an input, so a
  probe would have refused it on its merits (review T8). A refusal with no
  `causes` keeps the whole scope, every one stored before S17 included. Its withdrawals carry `SystemResult.judge_refusal/0` and, as
  timestamp, the refusing build's `inserted_at` (the newest refusal's, when
  several apply), the same hold `Portal.Precompiled.Holds` gives a new
  build of the target at ingest.

  A build either rule covers that is already withdrawn otherwise gets the
  rule's hold in its `other_holds` instead (review R4), once: R2's with this
  call's timestamp, the judge's with its newest refusal's. So it stays out
  when its own withdrawal is undone (`Portal.Precompiled.Holds.undo/2`), and
  a bare undo of that withdrawal fails on the hold set's check constraint.

  Statuses, runs and logs never change: only `unpublished_at`,
  `unpublished_reason` and `other_holds`, which are the audit trail. Nothing undoes it
  automatically, also not a later revocation of the refusing run; putting a
  result back is `Portal.Precompiled.Holds.undo/2`, which runs this sweep
  again afterwards.

  Ingest calls `withdraw_superseded/2` for the version it stored, in its
  transaction, and so does `Portal.Precompiled.FirmwareBuildPathWithdrawal.undo/1`
  for the versions it puts back. A release without this module stores no
  `build_root`, so a refusal it ingested is lost for good: no sweep can see
  it, only a new run of that version records it again. What a sweep does
  find is an older build that such a release ingested after a refusal this
  one stored (both hosts are not on the same release during a deploy), or a
  result put back by hand; `withdraw_superseded/0` sweeps every version for
  those:

      bin/portal rpc 'Portal.Precompiled.FirmwareRefusal.withdraw_superseded() |> IO.inspect()'
  """

  alias Portal.Catalog.SystemResult
  alias Portal.Precompiled.RefusalScope
  alias Portal.Repo

  require Logger

  # `$1`/`$2` scope it to a package and version (NULL: every one). `o` is the
  # candidate, `f` the refusal; `ob`/`fb` their building runs when carried.
  # The R2 candidates of `$1`/`$2`: `$WITHDRAWN` picks the served ones, or
  # those already withdrawn otherwise that carry no R2 hold yet.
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

  # Review R4: an already withdrawn result gets the hold too (`other_holds`),
  # once, so it stays out when its own withdrawal is undone, and a bare undo
  # of that withdrawal fails (the hold set's check constraint).
  @hold_withdrawn_sql """
  UPDATE catalog_system_results s
  SET other_holds = coalesce(s.other_holds, '{}') ||
                      ARRAY[jsonb_build_object('reason', $4::text, 'at', $5::text)],
      updated_at = $3
  WHERE s.id IN (
  #{String.replace(@r2_candidates, "$WITHDRAWN", "o.unpublished_at IS NOT NULL AND o.unpublished_reason IS DISTINCT FROM $4 AND NOT EXISTS (SELECT 1 FROM unnest(coalesce(o.other_holds, '{}')) h WHERE h->>'reason' = $4)")}
  )
  """

  # A system result's closure: its own `deps_lock` (a target that kept its
  # optional dependencies), else that of the run that built it. Each of its
  # `published_variants` is served under its own (review P2).
  @result_lock "coalesce(o.deps_lock, CASE WHEN o.carried_from_run_id IS NULL " <>
                 "THEN orun.deps_lock ELSE ob.deps_lock END)"

  # The worker image that built a system result: its building run's.
  @result_image "CASE WHEN o.carried_from_run_id IS NULL " <>
                  "THEN orun.image_digest ELSE ob.image_digest END"

  # The firmware judge's refusals of a package version (`$1`/`$2`, NULL:
  # every one): each refusing build's target, whether it holds every target
  # (`wide`), when it was built, its hold timestamp (`at`), for a taint
  # alone the releases it is scoped to (`taint_lock`) and, for a source tree
  # alone, its cause releases (`cause_lock`) and worker image (`image`).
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

  # The judge candidates and the newest refusal that applies to each (`at`):
  # a system result, then a pinned build. `$WITHDRAWN` picks the served ones
  # or the withdrawn ones (`o` the candidate).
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

  # Whether the candidate `w` already carries the judge hold of its newest
  # refusal, as its withdrawal or in `other_holds`.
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

  # Both statements are module attributes, fixed at compile time.
  # sobelow_skip ["SQL.Query"]
  defp run(package_id, version) do
    at = DateTime.utc_now()

    r2_reason = SystemResult.superseded_by_refusal()
    iso = at |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()

    # The holds on rows already withdrawn first, then the withdrawals: a row
    # this call withdraws is not held twice (review R4).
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
