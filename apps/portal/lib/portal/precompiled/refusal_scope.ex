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
  its scope when its closure holds one of those entries, or is not on record.
  A refusal with no `taint_lock` (no `taints`, a closure without one of them,
  or stored before S12) keeps its whole target. A probe, plugin or hook class
  is the package's own code and is wide, whatever its `taint_lock`.
  """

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
   OR EXISTS (SELECT 1 FROM jsonb_each($TL) t WHERE $LOCK->t.key = t.value))
  """

  @doc """
  The `taint_lock` of a refusal whose verdict is the SQL expression `judge`
  and whose closure is `lock`: a `jsonb` object, or NULL.
  """
  @spec taint_lock(String.t(), String.t()) :: String.t()
  def taint_lock(judge, lock),
    do: @taint_lock |> String.replace("$JUDGE", judge) |> String.replace("$LOCK", lock)

  @doc """
  Whether a build whose closure is the SQL expression `lock` is in the scope
  of a refusal of its target whose `taint_lock` is `taint_lock`.
  """
  @spec in_scope(String.t(), String.t()) :: String.t()
  def in_scope(taint_lock, lock),
    do: @in_scope |> String.replace("$TL", taint_lock) |> String.replace("$LOCK", lock)

  @doc """
  `in_scope/2` on a decoded `taint_lock` (nil for none) and a build's closure
  (a `deps_lock` map, anything else for none on record).
  """
  @spec in_scope?(map() | nil, term()) :: boolean()
  def in_scope?(nil, _lock), do: true

  def in_scope?(taint_lock, lock) when is_map(taint_lock) and is_map(lock),
    do: Enum.any?(taint_lock, fn {app, entry} -> Map.get(lock, app) == entry end)

  def in_scope?(_taint_lock, _lock), do: true
end
