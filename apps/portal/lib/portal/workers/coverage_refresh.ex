defmodule Portal.Workers.CoverageRefresh do
  @moduledoc """
  Hourly cron (queue `:intake`) and the admin Maintenance page's refresh
  button: computes `Portal.Catalog.Coverage.report/1` and the two coverage
  metrics (`Portal.Catalog.CoverageMetrics`) and stores both for the page
  to show.

  Both count each package at the version a fresh `mix deps.get` resolves,
  from one read of the whole registry (`Portal.HexRegistry`). The report
  also asks the Hex registry (`Portal.HexDeps`, cached for an hour) about
  every ranked package's optional dependencies, and the metrics read the
  whole catalog, so they are computed here, on the web host's HTTP queue,
  and never on a page load or click. Unique while one is waiting or running,
  so repeated clicks queue one refresh. One that fails leaves the other
  stored; a registry that cannot be read fails the metrics and leaves the
  report counting each package at its runs' version, logged and stored as
  its `version_source`, which the page shows.
  """

  use Oban.Worker,
    queue: :intake,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Portal.Catalog.{Coverage, CoverageMetrics}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    registry = safely(fn -> registry_source().snapshot(all_versions: true) end)
    report = safely(fn -> refresh_report(registry) end)
    metrics = safely(fn -> refresh_metrics(registry) end)

    case {report, metrics} do
      {{:ok, _stored}, {:ok, _metrics}} -> :ok
      {{:error, reason}, _metrics} -> {:error, reason}
      {_report, {:error, reason}} -> {:error, reason}
    end
  end

  defp refresh_report({:ok, registry}), do: Coverage.store(Coverage.report(registry: registry))

  defp refresh_report({:error, reason}) do
    Logger.warning(
      "Coverage report counted at the runs' versions: the Hex registry could not be read: " <>
        inspect(reason)
    )

    Coverage.store(Coverage.report())
  end

  defp refresh_metrics({:ok, registry}),
    do: registry |> CoverageMetrics.compute() |> CoverageMetrics.store()

  defp refresh_metrics(error), do: error

  # A step that raises is an error like any other, so the other step still
  # runs and stores; the job then fails and Oban retries both.
  defp safely(step) do
    step.()
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  defp registry_source,
    do: Application.get_env(:portal, :coverage_registry_source, Portal.HexRegistry)

  @doc "Queue a refresh now (the admin button)."
  @spec enqueue() :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue, do: %{} |> new() |> Oban.insert()
end
