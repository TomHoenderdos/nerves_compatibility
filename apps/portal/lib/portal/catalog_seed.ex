defmodule Portal.CatalogSeed do
  @moduledoc """
  Queues a build for every hex.pm package the catalogue has never tested.
  `Portal.Workers.UpdateCheck` only rechecks known packages and
  `Portal.UpstreamBackfill` seeds from the upstream list; neither covers the
  rest of the registry.

  Decisions:

    * The package list comes from `Portal.HexRegistry.snapshot/1` (two signed
      CDN requests), not thousands of hex.pm API calls.
    * The registry's `latest_version` is ignored: `Portal.ScanRequests.create_once/1`
      alone decides what "latest" means (retired releases).
    * One `Portal.Workers.Backfill` job per name, one per second, because each
      asks hex.pm to resolve a version and a burst would be an outage we cause.
    * Safe to re-run: `Backfill`, `create_once/1` and `Portal.Workers.Build` are
      all unique, and the diff is recomputed each time.
    * Jobs carry `source: catalog_seed`, the lowest priority band, so tens of
      thousands of rows never crowd out other work (`Portal.ScanRequests`).
  """

  require Logger

  alias Portal.Workers.Backfill

  @type report :: %{
          registry: non_neg_integer(),
          known: non_neg_integer(),
          missing: non_neg_integer(),
          enqueued: non_neg_integer()
        }

  @doc """
  Enqueue a `Backfill` job for every registry package not in the catalogue.

  Options:

    * `:limit` - only enqueue the first N missing packages. The count is still
      reported in full, so a dry run tells you the size of the job it did not do.
    * `:stagger_ms` - spacing between jobs (default `1000`).
    * `:dry_run` - compute and report the diff, enqueue nothing (default `false`).

  `:missing` is the size of the gap; `:enqueued` counts jobs this call actually
  created. On a re-run the two diverge, and that difference is the progress
  report: everything already queued is skipped.
  """
  @spec run(keyword()) :: {:ok, report()} | {:error, term()}
  def run(opts \\ []) do
    with {:ok, entries} <- registry().snapshot() do
      known = known_names()
      registry = MapSet.new(entries, & &1.name)

      missing =
        registry
        |> MapSet.difference(known)
        |> Enum.sort()

      report = %{
        registry: MapSet.size(registry),
        known: MapSet.size(known),
        missing: length(missing),
        enqueued: 0
      }

      if Keyword.get(opts, :dry_run, false) do
        Logger.info("Catalog seed dry run: #{inspect(report)}")
        {:ok, report}
      else
        enqueued = enqueue_all(maybe_limit(missing, Keyword.get(opts, :limit)), opts)
        report = %{report | enqueued: enqueued}
        Logger.info("Catalog seed: #{inspect(report)}")
        {:ok, report}
      end
    end
  end

  # Through Ash this would load every attribute, build output included.
  defp known_names do
    %{rows: rows} = Portal.Repo.query!("SELECT name FROM catalog_packages")
    MapSet.new(rows, fn [name] -> name end)
  end

  # Runtime lookup: tests swap it with `Application.put_env/3`.
  defp registry, do: Application.get_env(:portal, :hex_registry_source, Portal.HexRegistry)

  defp maybe_limit(names, nil), do: names
  defp maybe_limit(names, limit) when is_integer(limit) and limit > 0, do: Enum.take(names, limit)

  defp enqueue_all(names, opts) do
    stagger_ms = Keyword.get(opts, :stagger_ms, 1000)

    names
    |> Enum.with_index()
    |> Enum.reduce(0, fn {name, index}, acc ->
      job =
        Backfill.new(%{package: name, source: "catalog_seed"},
          schedule_in: div(index * stagger_ms, 1000)
        )

      case Oban.insert(job) do
        # A uniqueness collision is `{:ok, job}`; counting it would misreport a re-run.
        {:ok, %Oban.Job{conflict?: true}} ->
          acc

        {:ok, _job} ->
          acc + 1

        {:error, reason} ->
          Logger.warning("Catalog seed enqueue failed for #{name}: #{inspect(reason)}")
          acc
      end
    end)
  end
end
