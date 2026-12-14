defmodule Portal.Workers.CatalogSeedSweep do
  @moduledoc """
  Oban worker (queue `:intake`, daily cron) that runs `Portal.CatalogSeed.run/1`,
  so every package hex.pm published since the last run enters the catalogue
  without a human remembering to seed.

  It passes the same `stagger_ms` the manual bootstrap used rather than
  `CatalogSeed`'s 1 s default: a normal day's new packages are few, but a
  spike after a registry outage then arrives paced, not as a burst of
  hex.pm lookups.

  `CatalogSeed.run/1` is safe to re-run (`Portal.Workers.Backfill` is unique
  per package per day). The `unique` below also stops two sweep jobs from
  running at once, as `Portal.Workers.ToolchainSweep` does. Every job it
  queues carries `source: catalog_seed`, Oban's lowest priority (9).
  """

  use Oban.Worker,
    queue: :intake,
    max_attempts: 3,
    unique: [period: 86_400, states: :incomplete]

  require Logger

  @stagger_ms 45_000

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case Portal.CatalogSeed.run(stagger_ms: @stagger_ms) do
      {:ok, report} ->
        Logger.info("Catalog seed sweep: #{inspect(report)}")
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end
end
