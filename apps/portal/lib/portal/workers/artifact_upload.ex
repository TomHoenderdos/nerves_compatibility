defmodule Portal.Workers.ArtifactUpload do
  @moduledoc """
  Oban worker that runs one `Portal.ArtifactStore.Remote.Uploader` sweep,
  every 20 minutes from the Cron plugin, on `:artifact_remote` (one slot,
  only where `:maintenance` runs: the web host).

  Does nothing (`{:ok, :off}`) unless this node uploads
  (`Portal.ArtifactStore.Remote.Config.uploading?/0`), and nothing
  (`{:ok, :busy}`) while another run holds the writer lock; both blue/green
  colours run the queue, so the lock is what keeps one run at a time.

  Optional args for a backfill run queued by hand, each an integer:
  `"budget_ms"` (at most `Uploader.max_budget_ms/0`), `"max_rps"` (1..400),
  `"limit"` (most uploads) and `"concurrency"` (1..32 uploads at a time). Any
  other value is ignored. A job with args runs even while the uploader skips
  idle ticks (`skip_idle: false`); a Cron tick has none.
  """

  # Unique over incomplete states: a run still going holds off the next tick.
  use Oban.Worker,
    queue: :artifact_remote,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.{Config, Uploader}

  @args [
    {"budget_ms", :budget_ms},
    {"max_rps", :max_rps},
    {"limit", :limit},
    {"concurrency", :concurrency}
  ]

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if Config.uploading?(), do: locked_run(run_opts(args)), else: {:ok, :off}
  end

  defp run_opts(args) when map_size(args) == 0, do: []
  defp run_opts(args), do: [{:skip_idle, false} | opts(args)]

  defp locked_run(opts) do
    case Remote.with_writer_lock(fn -> Uploader.run(opts) end) do
      {:ok, summary} -> {:ok, summary}
      :busy -> {:ok, :busy}
    end
  end

  @doc false
  def opts(args) do
    for {name, key} <- @args, value = args[name], valid?(key, value), do: {key, value}
  end

  # A zero budget or limit makes a run that uploads nothing; a zero rate cannot pace.
  defp valid?(:max_rps, value), do: is_integer(value) and value in 1..400
  defp valid?(:concurrency, value), do: is_integer(value) and value in 1..32
  defp valid?(_key, value), do: is_integer(value) and value >= 0
end
