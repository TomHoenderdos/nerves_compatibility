defmodule Portal.Workers.ArtifactBucketGc do
  @moduledoc """
  Oban worker that runs one `Portal.ArtifactStore.Remote.Gc` pass over the
  object store, nightly at 06:31 UTC from the Cron plugin, on
  `:artifact_remote` (one slot, only where `:maintenance` runs: the web host).

  Takes the local GC's settings (`config :portal, Portal.ArtifactStore.Gc`):
  `mode` (`:on`, `:dry_run` or `:off`) and `min_age_days`. Does nothing
  (`{:ok, :off}`) unless this node uploads
  (`Portal.ArtifactStore.Remote.Config.uploading?/0`) and the mode is not
  `:off`. Runs under the writer lock; while another run holds it the job
  snoozes for ten minutes.
  """

  # Unique over incomplete states: a run still going holds off the next tick.
  use Oban.Worker,
    queue: :artifact_remote,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Portal.ArtifactStore.Gc, as: LocalGc
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.{Config, Gc}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    config = Application.get_env(:portal, LocalGc, [])
    mode = Keyword.get(config, :mode, :on)

    if Config.uploading?() and mode != :off do
      locked_run(
        mode: mode,
        min_age_days: Keyword.get(config, :min_age_days, LocalGc.default_min_age_days())
      )
    else
      {:ok, :off}
    end
  end

  defp locked_run(opts) do
    case Remote.with_writer_lock(fn -> Gc.run(opts) end) do
      {:ok, summary} -> {:ok, summary}
      :busy -> {:snooze, 600}
    end
  end
end
