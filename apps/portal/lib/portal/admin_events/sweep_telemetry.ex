defmodule Portal.AdminEvents.SweepTelemetry do
  @moduledoc """
  Tells the Maintenance page when an Oban job of a bulk rebuild sweep finishes, so its
  live counts (`Portal.BulkRebuild.status/1`) refresh without polling.

  Attached to `[:oban, :job, :stop]` and `[:oban, :job, :exception]`, not called from
  the workers: those events fire only after Oban has acked the job's new state, so a
  reload never still sees it `executing`. It covers `Portal.Workers.Backfill`,
  `Portal.Workers.Build` and `Portal.Workers.Ingest` with no code in them.

  Two meta keys are watched, deliberately different:

    * `"sweep_id"` on the Backfill and Build jobs a sweep queues directly. It is also
      what `Portal.BulkRebuild.sweep_jobs/1` filters `status/1` and `cancel/1` on.
    * `"announce_sweep"` on the Ingest job a sweep's build hands off to. An Ingest
      tagged `sweep_id` would fall inside `cancel/1` (cancelling a pending ingest loses
      a finished build's result and leaks its scratch dir) and be counted twice.

  A job with neither key never broadcasts.
  """

  require Logger

  @events [[:oban, :job, :stop], [:oban, :job, :exception]]

  @doc "Attaches the handler. Safe to call more than once; re-attaching detaches first."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(__MODULE__)
    :telemetry.attach_many(__MODULE__, @events, &__MODULE__.handle_event/4, nil)
    :ok
  end

  @doc false
  def handle_event(_event, _measurements, metadata, _config) do
    case metadata do
      %{job: %Oban.Job{meta: meta}} ->
        if meta["sweep_id"] || meta["announce_sweep"] do
          Portal.AdminEvents.broadcast(:sweeps)
        end

      _other ->
        :ok
    end

    :ok
  rescue
    exception ->
      # :telemetry detaches a handler that raises, silencing sweep broadcasts
      # for the node's life, so errors are logged and swallowed.
      Logger.warning("sweep telemetry handler failed: #{Exception.message(exception)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("sweep telemetry handler failed: #{kind} #{inspect(reason)}")
      :ok
  end
end
