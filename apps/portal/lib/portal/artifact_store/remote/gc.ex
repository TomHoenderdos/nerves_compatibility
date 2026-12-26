defmodule Portal.ArtifactStore.Remote.Gc do
  @moduledoc """
  Removes from the object store the blobs nothing serves any more, and their
  ledger rows. Run nightly on the web host by `Portal.Workers.ArtifactBucketGc`.

  An object goes when its row is verified, older than `min_age_days` (by
  `updated_at`), and no `catalog_artifact_memberships` or
  `precompiled_system_tables` row names it. The local GC
  (`Portal.ArtifactStore.Gc`) leaves the rows of verified blobs alone; they
  are this module's.

  Each chunk of verified shas is handled in three steps, in this order:

    1. one `UPDATE` clears the ledger of the eligible ones and commits, so
       from then on no manifest lists a sha whose only copy is going away;
    2. each cleared object is DELETEd, paced to `max_rps`, a slow-down waited
       out (`Portal.ArtifactStore.Remote.delete_waiting/3`); the third in a
       row stops the run (`stopped_by_store`);
    3. the rows of the deleted objects go, when they still have no membership
       and no local file.

  A failed DELETE leaves its row cleared and counts in `delete_failed`;
  `sweep_orphans/1` removes such an object later. A dry run selects the same
  set and changes nothing. A run stops between chunks once its budget is
  spent (`stopped_by_budget`), and logs one `artifact bucket gc: ` line.

  Both `run/1` (but a dry run) and `sweep_orphans/1` DELETE objects, so they
  raise unless called inside `Portal.ArtifactStore.Remote.with_writer_lock/1`:
  the lock keeps the uploader from marking a sha verified between the check
  and the DELETE.
  """

  require Logger

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Gc, as: LocalGc
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.BuildCache.L2.Client
  alias Portal.Repo

  @default_budget_ms :timer.hours(1)
  @default_chunk 10_000
  @orphan_age_s 86_400
  @query_timeout :timer.minutes(5)

  @verified_sql """
  SELECT sha256 FROM catalog_artifacts
  WHERE remote_verified_at IS NOT NULL AND sha256 > $1
  ORDER BY sha256 LIMIT $2
  """

  @eligible """
  a.sha256 = ANY($1) AND a.remote_verified_at IS NOT NULL AND a.updated_at < $2::timestamp
    AND NOT EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.sha256 = a.sha256)
    AND NOT EXISTS (SELECT 1 FROM precompiled_system_tables y WHERE y.sha256 = a.sha256)
  """

  @clear_sql "UPDATE catalog_artifacts a SET remote_verified_at = NULL WHERE " <>
               @eligible <> " RETURNING a.sha256"

  @dry_run_sql "SELECT a.sha256 FROM catalog_artifacts a WHERE " <> @eligible

  # Cleared only: a row the uploader verified again keeps its object.
  @delete_rows_sql """
  DELETE FROM catalog_artifacts a
  WHERE a.sha256 = ANY($1) AND a.remote_verified_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.sha256 = a.sha256)
  """

  @type summary :: %{
          mode: :on | :dry_run,
          scanned: non_neg_integer(),
          cleared: non_neg_integer(),
          deleted: non_neg_integer(),
          delete_failed: non_neg_integer(),
          rows_deleted: non_neg_integer(),
          stopped_by_budget: boolean(),
          stopped_by_store: boolean()
        }

  @doc """
  One pass over the verified rows. Options: `:mode` (`:on` or `:dry_run`),
  `:min_age_days` (1 or more, the local GC's default), `:budget_ms` (1 h),
  `:chunk` (#{@default_chunk}), `:max_rps` (the configured one), and for
  tests `:sleep`. A node with no endpoint changes nothing.
  """
  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    mode = Keyword.get(opts, :mode, :on)
    if mode == :on, do: Remote.writer_lock_held!()
    days = Keyword.get(opts, :min_age_days, LocalGc.default_min_age_days())

    unless is_integer(days) and days >= 1,
      do: raise(ArgumentError, "min_age_days must be an integer of 1 or more")

    summary = %{
      mode: mode,
      scanned: 0,
      cleared: 0,
      deleted: 0,
      delete_failed: 0,
      rows_deleted: 0,
      stopped_by_budget: false,
      stopped_by_store: false
    }

    summary =
      case Config.config() do
        {:ok, cfg} -> walk("", summary, state(cfg, mode, days, opts))
        _ -> summary
      end

    Logger.info("artifact bucket gc: " <> describe(summary))
    summary
  end

  defp state(cfg, mode, days, opts) do
    %{
      cfg: cfg,
      mode: mode,
      cutoff: NaiveDateTime.add(NaiveDateTime.utc_now(), -days * 86_400),
      chunk: Keyword.get(opts, :chunk, @default_chunk),
      deadline: now() + Keyword.get(opts, :budget_ms, @default_budget_ms),
      max_rps: Keyword.get(opts, :max_rps, cfg.max_rps),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1)
    }
  end

  defp walk(cursor, summary, st) do
    if now() >= st.deadline do
      %{summary | stopped_by_budget: true}
    else
      %{rows: rows} = Repo.query!(@verified_sql, [cursor, st.chunk], timeout: @query_timeout)
      shas = List.flatten(rows)
      summary = collect(shas, %{summary | scanned: summary.scanned + length(shas)}, st)

      if summary.stopped_by_store or length(shas) < st.chunk,
        do: summary,
        else: walk(List.last(shas), summary, st)
    end
  end

  defp collect([], summary, _st), do: summary

  # The statements are module constants; their values are bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp collect(shas, summary, %{mode: :dry_run} = st) do
    %{num_rows: n} = Repo.query!(@dry_run_sql, [shas, st.cutoff], timeout: @query_timeout)
    %{summary | cleared: summary.cleared + n}
  end

  # The clear commits on its own, before any DELETE.
  # sobelow_skip ["SQL.Query"]
  defp collect(shas, summary, st) do
    %{rows: rows} = Repo.query!(@clear_sql, [shas, st.cutoff], timeout: @query_timeout)
    cleared = List.flatten(rows)

    {summary, deleted} =
      delete_all(cleared, %{summary | cleared: summary.cleared + length(cleared)}, st)

    %{summary | rows_deleted: summary.rows_deleted + delete_rows(deleted)}
  end

  defp delete_all(shas, summary, st) do
    {summary, deleted, left} =
      Enum.reduce_while(shas, {summary, [], length(shas)}, fn sha, {acc, deleted, left} ->
        case delete(sha, st) do
          :ok ->
            {:cont, {%{acc | deleted: acc.deleted + 1}, [sha | deleted], left - 1}}

          {:error, :slow_down} ->
            {:halt, {%{acc | stopped_by_store: true}, deleted, left}}

          {:error, _reason} ->
            {:cont, {%{acc | delete_failed: acc.delete_failed + 1}, deleted, left - 1}}
        end
      end)

    # A run stopped by the store leaves the rest cleared for `sweep_orphans/1`.
    summary =
      if summary.stopped_by_store,
        do: %{summary | delete_failed: summary.delete_failed + left},
        else: summary

    {summary, deleted}
  end

  defp delete(sha, st) do
    started = now()
    result = Remote.delete_waiting(st.cfg, sha, st.sleep)
    Remote.pace(started, 1, st.max_rps, st.sleep)
    result
  end

  defp delete_rows([]), do: 0

  # sobelow_skip ["SQL.Query"]
  defp delete_rows(shas) do
    case Enum.reject(shas, &ArtifactStore.local?/1) do
      [] -> 0
      gone -> Repo.query!(@delete_rows_sql, [gone], timeout: @query_timeout).num_rows
    end
  end

  @doc """
  Lists `files/` page by page and DELETEs every object older than a day whose
  sha has no verified row: what a failed DELETE or an upload that never
  verified left behind. Run by hand, inside `Remote.with_writer_lock/1`.
  Keys that are not `files/<sha256>` are left alone. Options: `:budget_ms`
  (1 h), `:max_rps` (the configured one), `:max_keys` (1000 a page), and for
  tests `:sleep`.
  """
  @spec sweep_orphans(keyword()) :: %{
          listed: non_neg_integer(),
          deleted: non_neg_integer(),
          failed: non_neg_integer(),
          stopped_by_budget: boolean(),
          stopped_by_store: boolean()
        }
  def sweep_orphans(opts \\ []) do
    Remote.writer_lock_held!()

    summary = %{
      listed: 0,
      deleted: 0,
      failed: 0,
      stopped_by_budget: false,
      stopped_by_store: false
    }

    summary =
      case Config.config() do
        {:ok, cfg} ->
          st = %{
            cfg: cfg,
            deadline: now() + Keyword.get(opts, :budget_ms, @default_budget_ms),
            max_rps: Keyword.get(opts, :max_rps, cfg.max_rps),
            max_keys: Keyword.get(opts, :max_keys, 1000),
            sleep: Keyword.get(opts, :sleep, &Process.sleep/1)
          }

          sweep_page(nil, summary, st)

        _ ->
          summary
      end

    Logger.info(
      "artifact bucket orphans: " <>
        Enum.map_join(
          ~w(listed deleted failed stopped_by_budget stopped_by_store)a,
          " ",
          &"#{&1}=#{Map.fetch!(summary, &1)}"
        )
    )

    summary
  end

  defp sweep_page(token, summary, st) do
    if now() >= st.deadline do
      %{summary | stopped_by_budget: true}
    else
      started = now()
      listed = Client.list_page(st.cfg, "files/", token, max_keys: st.max_keys)
      Remote.pace(started, 1, st.max_rps, st.sleep)
      sweep_listed(listed, summary, st)
    end
  end

  defp sweep_listed({:ok, objects, next}, summary, st) do
    summary = sweep_objects(objects, %{summary | listed: summary.listed + length(objects)}, st)

    if next && not summary.stopped_by_store,
      do: sweep_page(next, summary, st),
      else: summary
  end

  defp sweep_listed({:error, _reason}, summary, _st) do
    Logger.warning("artifact bucket orphans: listing failed")
    %{summary | stopped_by_store: true}
  end

  defp sweep_objects(objects, summary, st) do
    old = DateTime.add(DateTime.utc_now(), -@orphan_age_s)

    shas =
      for %{key: "files/" <> sha, last_modified: at} <- objects,
          ArtifactStore.valid_sha256?(sha),
          DateTime.compare(at, old) == :lt,
          do: sha

    verified = ArtifactStore.verified_set(shas)

    shas
    |> Enum.reject(&MapSet.member?(verified, &1))
    |> Enum.reduce_while(summary, fn sha, acc ->
      case delete(sha, st) do
        :ok -> {:cont, %{acc | deleted: acc.deleted + 1}}
        {:error, :slow_down} -> {:halt, %{acc | stopped_by_store: true}}
        {:error, _reason} -> {:cont, %{acc | failed: acc.failed + 1}}
      end
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp describe(summary) do
    Enum.map_join(
      ~w(mode scanned cleared deleted delete_failed rows_deleted stopped_by_budget stopped_by_store)a,
      " ",
      &"#{&1}=#{Map.fetch!(summary, &1)}"
    )
  end
end
