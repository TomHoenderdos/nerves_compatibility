defmodule Portal.Precompiled.RefusalScope do
  @moduledoc """
  The scope of a firmware judge refusal, as SQL fragments that
  `Portal.Precompiled.FirmwareRefusal` and `Portal.Precompiled.Holds` share,
  so a sweep and an ingest hold agree.

  A refusal for a dependency's taint alone proves only that the tainting
  release compiled into the refusing build's closure. With each of its
  `firmware_judge.taints` in its own `deps_lock`, its `taint_lock` is those
  entries (`%{app => %{"version", "checksum"}}`). A build of the refusal's
  target is in scope when one of the closures it serves (its own build and
  each of its `published_variants`) holds one of them, or is not on record.
  A refusal with no `taint_lock` keeps its whole target. A probe, plugin or
  hook class is the package's own code and is wide, whatever its `taint_lock`.

  A refusal by a natively built dependency's source tree alone names its
  `firmware_judge.causes`. With classes exactly `["probe"]` and each cause in
  its own closure at that version, its `cause_lock` is those entries. It
  still holds every build of the version that is no judge pass, on every
  firmware target. A judge pass built before it is exempt (`cause_exempt/4`)
  only when it comes from the same worker image (the same judge code) and
  every closure it serves is on record and holds no cause release. A
  refusal with no `cause_lock` keeps its whole scope.

  A pinned build is a refusal only while it stands (`pinned_standing/1`):
  not revoked, revoked with its builder, or built again after its
  revocation. A system result is one only while its run stands
  (`run_standing/1`): not revoked, or revoked with its builder.
  """

  @builder_revoked "builder revoked"

  @taint_lock """
  CASE WHEN jsonb_typeof($JUDGE->'taints') = 'array'
            AND jsonb_array_length($JUDGE->'taints') > 0
            AND jsonb_typeof($LOCK) = 'object'
            AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text($JUDGE->'taints') t
                            WHERE coalesce(jsonb_typeof($LOCK->t), '') <> 'object')
       THEN (SELECT jsonb_object_agg(t, $LOCK->t)
             FROM jsonb_array_elements_text($JUDGE->'taints') t)
  END
  """

  @cause_lock """
  CASE WHEN jsonb_typeof($JUDGE->'causes') = 'array'
            AND jsonb_array_length($JUDGE->'causes') > 0
            AND $JUDGE->'classes' = '["probe"]'::jsonb
            AND jsonb_typeof($LOCK) = 'object'
            AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements($JUDGE->'causes') c
                            WHERE jsonb_typeof(c) <> 'object'
                               OR coalesce(jsonb_typeof(c->'app'), '') <> 'string'
                               OR coalesce(jsonb_typeof(c->'version'), '') <> 'string'
                               OR coalesce(jsonb_typeof($LOCK->(c->>'app')), '') <> 'object'
                               OR ($LOCK->(c->>'app'))->>'version' IS DISTINCT FROM c->>'version')
       THEN (SELECT jsonb_object_agg(c->>'app', $LOCK->(c->>'app'))
             FROM jsonb_array_elements($JUDGE->'causes') c)
  END
  """

  @in_scope """
  ($TL IS NULL OR coalesce(jsonb_typeof($LOCK), '') <> 'object'
   OR EXISTS (SELECT 1 FROM jsonb_each($TL) t WHERE $LOCK->t.key = t.value)
   OR EXISTS (SELECT 1 FROM unnest(coalesce($VARIANTS, '{}'::jsonb[])) v
              WHERE coalesce(jsonb_typeof(v->'deps_lock'), '') <> 'object'
                 OR EXISTS (SELECT 1 FROM jsonb_each($TL) t
                            WHERE v->'deps_lock'->t.key = t.value)))
  """

  @doc """
  The `taint_lock` of a refusal whose verdict is the SQL expression `judge`
  and whose closure is `lock`: a `jsonb` object, or NULL.
  """
  @spec taint_lock(String.t(), String.t()) :: String.t()
  def taint_lock(judge, lock),
    do: @taint_lock |> String.replace("$JUDGE", judge) |> String.replace("$LOCK", lock)

  @doc """
  Whether a build whose own closure is the SQL expression `lock` and whose
  published variants are the `jsonb[]` expression `variants` (each with its
  `deps_lock`; NULL for none) is in the scope of a refusal of its target
  whose `taint_lock` is `taint_lock`.
  """
  @spec in_scope(String.t(), String.t(), String.t()) :: String.t()
  def in_scope(taint_lock, lock, variants \\ "NULL::jsonb[]"),
    do:
      @in_scope
      |> String.replace("$TL", taint_lock)
      |> String.replace("$LOCK", lock)
      |> String.replace("$VARIANTS", variants)

  @doc """
  The `cause_lock` of a refusal whose verdict is the SQL expression `judge`
  and whose closure is `lock`: a `jsonb` object of the cause releases'
  entries, or NULL (stream S17).
  """
  @spec cause_lock(String.t(), String.t()) :: String.t()
  def cause_lock(judge, lock),
    do: @cause_lock |> String.replace("$JUDGE", judge) |> String.replace("$LOCK", lock)

  @doc """
  Whether a judge pass built before the refusal `refusal` (an alias with
  `cause_lock` and `image`) is outside that refusal's scope (stream S17):
  the refusal has a `cause_lock`, the build's worker image (the SQL
  expression `image`) is the refusal's, that image is a digest
  (`sha256:<64 hex>`) and not `Portal.Builder.zero_digest/0`, which a failed
  `docker inspect` gives any image (review T1), and none of the closures it
  serves (`lock`, `variants` as for `in_scope/3`) holds a cause release or
  is not on record. Never NULL: a NULL image is no match.
  """
  @spec cause_exempt(String.t(), String.t(), String.t(), String.t()) :: String.t()
  def cause_exempt(refusal, image, lock, variants \\ "NULL::jsonb[]"),
    do:
      "(#{refusal}.cause_lock IS NOT NULL " <>
        "AND coalesce(#{image} = #{refusal}.image " <>
        "AND #{refusal}.image ~ '^sha256:[0-9a-f]{64}$' " <>
        "AND #{refusal}.image <> '#{Portal.Builder.zero_digest()}', false) " <>
        "AND NOT #{in_scope("#{refusal}.cause_lock", lock, variants)})"

  @doc """
  The `revoked_reason` of a pinned build whose builder was revoked
  (`Portal.Builders.revoke/1`).
  """
  @spec builder_revoked() :: String.t()
  def builder_revoked, do: @builder_revoked

  @doc """
  Whether the pinned build `alias` (SQL) stands as a refusal by its
  revocation: not revoked, revoked as `builder_revoked/0`, or built after it
  was (`finished_at`), or at a time not on record. A builder's revocation
  releases no refusal it made (S12 fix round 3, K1): it holds the build's
  own target, and the refusal holds as it did before it, a wide one every
  firmware target of the version. A rebuild of a key never writes
  `revoked_at`, so a key revoked as
  `Portal.Catalog.SystemResult.refusal_released/0`, or for any other reason,
  that a forced requeue refuses again keeps the revocation of the refusal
  the operator released; the new refusal stands. Its firmware judge must
  still say "skipped".
  """
  @spec pinned_standing(String.t()) :: String.t()
  def pinned_standing(alias),
    do:
      "(#{alias}.revoked_at IS NULL OR #{alias}.revoked_reason = '#{@builder_revoked}' " <>
        "OR #{alias}.finished_at IS NULL OR #{alias}.finished_at > #{alias}.revoked_at)"

  @doc """
  Whether a system result refusal in the run `alias` (SQL, a `catalog_runs`
  row) stands by that run's revocation: the run is not revoked, or the
  builder that made it (`builder_id`) is revoked too. A run's revocation
  records no reason, so the builder's own `revoked_at` tells a builder's
  revocation (`Portal.Builders.revoke/1`) from the operator's release
  (`Portal.Catalog.revoke_run/1`). A builder's revocation releases no
  refusal it made (S12 fix round 4): the rows such a refusal withdrew carry
  no hold of their own, so without it the catalog would hold less. A run
  with no builder, or whose builder is not revoked, holds nothing once
  revoked.
  """
  @spec run_standing(String.t()) :: String.t()
  def run_standing(alias),
    do:
      "(#{alias}.revoked_at IS NULL OR EXISTS (SELECT 1 FROM builders revoked_builder " <>
        "WHERE revoked_builder.id = #{alias}.builder_id " <>
        "AND revoked_builder.revoked_at IS NOT NULL))"

  @doc "`pinned_standing/1` on a pinned build row."
  @spec pinned_standing?(%{
          revoked_at: DateTime.t() | nil,
          revoked_reason: String.t() | nil,
          finished_at: DateTime.t() | nil
        }) :: boolean()
  def pinned_standing?(%{revoked_at: nil}), do: true
  def pinned_standing?(%{revoked_reason: @builder_revoked}), do: true
  def pinned_standing?(%{finished_at: nil}), do: true

  def pinned_standing?(%{revoked_at: revoked, finished_at: built}),
    do: DateTime.compare(built, revoked) == :gt

  @doc """
  `in_scope/3` on a decoded `taint_lock` (nil for none) and the closures a
  build serves: its own build's and each published variant's (`deps_lock`
  maps; anything else is one not on record). No list, or an empty one, is
  none on record.
  """
  @spec in_scope?(map() | nil, term()) :: boolean()
  def in_scope?(taint_lock, [_ | _] = closures)
      when is_map(taint_lock) and map_size(taint_lock) > 0,
      do: Enum.any?(closures, &holds_one?(taint_lock, &1))

  def in_scope?(_taint_lock, _closures), do: true

  defp holds_one?(taint_lock, lock) when is_map(lock),
    do: Enum.any?(taint_lock, fn {app, entry} -> Map.get(lock, app) == entry end)

  defp holds_one?(_taint_lock, _lock), do: true
end
