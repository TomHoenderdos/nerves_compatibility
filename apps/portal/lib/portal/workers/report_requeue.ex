defmodule Portal.Workers.ReportRequeue do
  @moduledoc """
  Oban worker (queue `:reports`) that decides one new report's not-built misses
  (`Portal.Reports.Requeue.run_report/2`). Enqueued by `Portal.Reports.record/3`
  in the report's transaction; a duplicate report enqueues nothing.

  Only releases with this worker configure `:reports`, so the old release in a
  blue/green switch never claims these jobs. If Hex cannot be asked, the job
  snoozes ten minutes.
  """

  use Oban.Worker,
    queue: :reports,
    max_attempts: 5,
    unique: [keys: [:report_id], period: :infinity, states: :incomplete]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"report_id" => report_id}}) do
    case Portal.Reports.Requeue.run_report(report_id) do
      :ok -> :ok
      {:error, :hex_unavailable} -> {:snooze, 600}
    end
  end
end
