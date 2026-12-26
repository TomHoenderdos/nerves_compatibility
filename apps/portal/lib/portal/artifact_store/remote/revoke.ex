defmodule Portal.ArtifactStore.Remote.Revoke do
  @moduledoc """
  Takes a revoked builder's files out of the object store. Queued by
  `Portal.Builders.revoke/1` through `Portal.Workers.ArtifactRemoteRevoke`.

  Candidates are the verified shas some build of the builder names in its
  file manifest: a system result of one of its runs (or of a run carried from
  one), the deterministic sibling of such a result or of one of its pinned
  builds, or one of its pinned builds. Each candidate, in sha order:

    1. stays when another build still publishes it
       (`Portal.Catalog.published_sha256?/1`), counted in `kept_published`;
    2. gets a local copy (`Portal.ArtifactStore.reuse?/1`, else
       `Portal.ArtifactStore.Remote.restore/1`); a failed restore counts in
       `failed` and leaves the sha alone, verified, for the next pass;
    3. loses its ledger entry (`Remote.clear_verified/1`), committed;
    4. is DELETEd, a slow-down waited out; the third in a row stops the run.

  A failed DELETE counts in `failed` and leaves the row cleared, so a later
  pass no longer sees it; `Portal.ArtifactStore.Remote.Gc.sweep_orphans/1`
  removes the object after a day. The CDN keeps cached copies until it is
  purged: the run's log line says when that is safe (`failed=0`).

  Raises unless called inside `Remote.with_writer_lock/1`.
  """

  require Logger

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.Catalog
  alias Portal.Repo

  @batch 5_000
  @query_timeout :timer.minutes(5)

  @candidates_sql """
  WITH runs AS (SELECT id FROM catalog_runs WHERE builder_id = $1),
  results AS (
    SELECT s.id FROM catalog_system_results s JOIN runs r ON r.id = s.run_id
    UNION
    SELECT s.id FROM catalog_system_results s JOIN runs r ON r.id = s.carried_from_run_id
  ),
  pinned AS (SELECT id FROM catalog_pinned_builds WHERE builder_id = $1),
  siblings AS (
    SELECT d.id FROM catalog_deterministic_builds d JOIN results s ON s.id = d.system_result_id
    UNION
    SELECT d.id FROM catalog_deterministic_builds d JOIN pinned p ON p.id = d.pinned_build_id
  ),
  member_shas AS (
    SELECT m.sha256 FROM catalog_artifact_memberships m JOIN results s ON s.id = m.system_result_id
    UNION
    SELECT m.sha256 FROM catalog_artifact_memberships m JOIN siblings d ON d.id = m.deterministic_build_id
    UNION
    SELECT m.sha256 FROM catalog_artifact_memberships m JOIN pinned p ON p.id = m.pinned_build_id
  )
  SELECT a.sha256 FROM catalog_artifacts a JOIN member_shas t ON t.sha256 = a.sha256
  WHERE a.remote_verified_at IS NOT NULL AND a.sha256 > $2
  ORDER BY a.sha256 LIMIT $3
  """

  @type summary :: %{
          candidates: non_neg_integer(),
          kept_published: non_neg_integer(),
          restored: non_neg_integer(),
          deleted: non_neg_integer(),
          failed: non_neg_integer(),
          stopped_by_store: boolean()
        }

  @doc """
  One pass over the builder's candidates. Options: `:max_rps` (the configured
  one), and for tests `:sleep`. A node with no endpoint changes nothing.
  """
  @spec run(Ecto.UUID.t(), keyword()) :: summary()
  def run(builder_id, opts \\ []) do
    Remote.writer_lock_held!()

    summary = %{
      candidates: 0,
      kept_published: 0,
      restored: 0,
      deleted: 0,
      failed: 0,
      stopped_by_store: false
    }

    summary =
      case Config.config() do
        {:ok, cfg} ->
          st = %{
            cfg: cfg,
            builder: Ecto.UUID.dump!(builder_id),
            max_rps: Keyword.get(opts, :max_rps, cfg.max_rps),
            sleep: Keyword.get(opts, :sleep, &Process.sleep/1)
          }

          walk("", summary, st)

        _ ->
          summary
      end

    Logger.info(
      "artifact remote revoke: builder=#{builder_id} " <>
        Enum.map_join(
          ~w(candidates kept_published restored deleted failed stopped_by_store)a,
          " ",
          &"#{&1}=#{Map.fetch!(summary, &1)}"
        ) <> "; purge the CDN when failed=0"
    )

    summary
  end

  # The statement is a module constant; its values are bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp walk(cursor, summary, st) do
    %{rows: rows} =
      Repo.query!(@candidates_sql, [st.builder, cursor, @batch], timeout: @query_timeout)

    shas = List.flatten(rows)
    summary = %{summary | candidates: summary.candidates + length(shas)}
    summary = Enum.reduce_while(shas, summary, &step(&1, &2, st))

    if summary.stopped_by_store or length(shas) < @batch,
      do: summary,
      else: walk(List.last(shas), summary, st)
  end

  defp step(sha, summary, st) do
    if Catalog.published_sha256?(sha) do
      {:cont, bump(summary, :kept_published)}
    else
      started = now()
      result = take_out(sha, st)
      Remote.pace(started, 2, st.max_rps, st.sleep)
      settle(result, summary)
    end
  end

  defp take_out(sha, st) do
    with {:ok, restored?} <- local_copy(sha) do
      _ = Remote.clear_verified([sha])

      case Remote.delete_waiting(st.cfg, sha, st.sleep) do
        :ok -> {:deleted, restored?}
        {:error, :slow_down} -> {:stop, restored?}
        {:error, _reason} -> {:delete_failed, restored?}
      end
    end
  end

  defp local_copy(sha) do
    cond do
      ArtifactStore.reuse?(sha) -> {:ok, false}
      Remote.restore(sha) == :ok -> {:ok, true}
      true -> :restore_failed
    end
  end

  defp settle(:restore_failed, summary), do: {:cont, bump(summary, :failed)}

  defp settle({outcome, restored?}, summary) do
    summary = if restored?, do: bump(summary, :restored), else: summary

    case outcome do
      :deleted -> {:cont, bump(summary, :deleted)}
      :delete_failed -> {:cont, bump(summary, :failed)}
      :stop -> {:halt, %{bump(summary, :failed) | stopped_by_store: true}}
    end
  end

  defp bump(summary, key), do: Map.update!(summary, key, &(&1 + 1))

  defp now, do: System.monotonic_time(:millisecond)
end
