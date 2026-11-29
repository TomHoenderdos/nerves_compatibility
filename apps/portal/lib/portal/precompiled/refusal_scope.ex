defmodule Portal.Precompiled.RefusalScope do
  @moduledoc """
  The scope of a firmware judge refusal for a dependency's taint alone
  (stream S12, F442), as SQL fragments that `Portal.Precompiled.FirmwareRefusal`
  and `Portal.Precompiled.Holds` share, so a sweep and an ingest hold agree.

  Such a refusal proves only that the tainting dependency's release compiled
  into the refusing build's closure. Its verdict names the dependencies
  (`firmware_judge.taints`, `NccWorker.FirmwareJudge.taints/2`); with each of
  them in its own closure (`deps_lock`), its `taint_lock` is those entries,
  `%{app => %{"version", "checksum"}}`. A build of the refusal's target is in
  its scope when one of the closures it serves holds one of those entries,
  or is not on record. A firmware row serves its own build and each of its
  `published_variants` (S12 fix round 1, review P2), each under its own
  closure. A refusal with no `taint_lock` (no `taints`, a closure without one
  of them, or stored before S12) keeps its whole target. A probe, plugin or
  hook class is the package's own code and is wide, whatever its
  `taint_lock`.

  A pinned build is a refusal only while it stands (`pinned_standing/1`):
  not revoked, revoked with the builder that made it, or built again after
  its revocation (S12 fix round 2, F1). A system result is one only while
  its run stands (`run_standing/1`): not revoked, or revoked with the
  builder that made it (S12 fix round 4).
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
