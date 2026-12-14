defmodule Portal.LogBackfill do
  @moduledoc """
  Rebuilds the packages whose visible failure has no build log.

  Failures ingested before `Portal.Workers.Ingest` stored logs have none, and
  the scratch dir is gone, so the only way to get one is to build again.

  Candidates are failures in the *latest* run only: an older run is on no page,
  and `Portal.Workers.LogRetention` would delete its log the same night.

  Each rebuild is a real multi-target firmware build of several minutes, so a
  few hundred candidates take hours. They run at priority 9, the lowest, so a
  person waiting on a scan request never sits behind them.

  Run by hand from a remote console, not on a schedule.
  """

  require Logger

  alias Portal.Builders.Routing
  alias Portal.Catalog.LatestRun

  # The same latest run the page shows and log retention keeps.
  @candidates_sql """
  WITH latest AS (
    #{LatestRun.sql("r.id, r.package_id, r.version_tested")}
  )
  SELECT DISTINCT p.name, latest.version_tested
  FROM catalog_system_results sr
  JOIN latest ON latest.id = sr.run_id
  JOIN catalog_packages p ON p.id = latest.package_id
  LEFT JOIN catalog_system_logs l ON l.system_result_id = sr.id
  WHERE sr.status = 'fail'
    AND l.id IS NULL
  ORDER BY p.name
  """

  @doc """
  Enqueue a forced `Portal.Workers.Build` per package whose latest run has an
  unlogged failure.

  Options:

    * `:limit` - only enqueue the first N packages, for a dry run
    * `:dry_run` - list the candidates without enqueueing anything

  The jobs carry `force: true`, because a `Run` already exists for every one of
  them and `Portal.Workers.Build` would otherwise dedup them away. They carry no
  `image_digest`: the worker resolves the current one on the build host, which
  is the only machine that has the image.
  """
  @spec run(keyword()) :: {:ok, %{candidates: non_neg_integer(), enqueued: non_neg_integer()}}
  def run(opts \\ []) do
    builds = candidates() |> maybe_limit(Keyword.get(opts, :limit))

    enqueued =
      if Keyword.get(opts, :dry_run, false) do
        0
      else
        Enum.reduce(builds, 0, &enqueue/2)
      end

    Logger.info(
      "Log backfill#{if Keyword.get(opts, :dry_run, false), do: " (dry run)", else: ""}: " <>
        "#{enqueued} of #{length(builds)} rebuilds enqueued"
    )

    {:ok, %{candidates: length(builds), enqueued: enqueued}}
  end

  @doc "The package/version pairs `run/1` would rebuild, newest-run failures with no log."
  @spec candidates() :: [{String.t(), String.t()}]
  def candidates do
    %{rows: rows} = Portal.Repo.query!(@candidates_sql, [])
    Enum.map(rows, fn [name, version] -> {name, version} end)
  end

  defp enqueue({name, version}, acc) do
    job = Routing.build_job(%{package: name, version: version, force: true}, priority: 9)

    case Oban.insert(job) do
      {:ok, _job} ->
        acc + 1

      {:error, reason} ->
        Logger.warning("Build enqueue failed for #{name} #{version}: #{inspect(reason)}")
        acc
    end
  end

  defp maybe_limit(builds, nil), do: builds

  defp maybe_limit(builds, limit) when is_integer(limit) and limit > 0,
    do: Enum.take(builds, limit)

  defp maybe_limit(builds, _limit), do: builds
end
