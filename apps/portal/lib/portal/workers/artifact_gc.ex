defmodule Portal.Workers.ArtifactGc do
  @moduledoc """
  Oban worker that runs `Portal.ArtifactStore.Gc` over this node's artifact
  store, once a night.

  Every node that ingests holds a store of its own, and the web host mirrors
  the union of the builders' stores without deleting, so each node collects
  its own, the builders first:

    * a build node queues it on its own node queue (`Portal.NodeQueue`) from
      `Portal.Oban.NodeSweep`, at `gc_hour` (02 UTC);
    * the web host has no node queue; an `Oban.Plugins.Cron` entry queues it
      at 04 UTC on `:remote`, which only the web host runs (remote ingest
      reads its upload root). Both blue/green colours share one store and one
      queue, so the uniqueness below covers them.

  `config :portal, Portal.ArtifactStore.Gc, mode:` (`NCC_ARTIFACT_GC`) is
  `:on`, `:dry_run` (counts what would go, changes nothing) or `:off`;
  `min_age_days:` (`NCC_ARTIFACT_GC_MIN_AGE_DAYS`, default 2) is how long a
  blob must have gone unused. A run stops at `Gc.budget_ms/0` (2 h, under
  Lifeline's `rescue_after`) and the next night continues.

  At object store level `evict` (`NCC_ARTIFACT_S3=evict`,
  `Portal.ArtifactStore.Remote.Config.evicting?/0`) the run also evicts the
  local copies of blobs the object store holds a verified copy of, once
  unused for 14 days. A builder needs no endpoint or key for that; a node that
  renders batches evicts only while it serves from the object store (see
  `Portal.ArtifactStore.Gc`).
  """

  # Unique per queue over its incomplete states, like `Portal.Workers.Sweep`:
  # one run per store at a time, and one node's run never holds off another's.
  use Oban.Worker,
    queue: :remote,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Portal.ArtifactStore.Gc
  alias Portal.ArtifactStore.Remote.Config

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    config = Application.get_env(:portal, Gc, [])

    case Keyword.get(config, :mode, :on) do
      :off ->
        Logger.warning("artifact gc: off (NCC_ARTIFACT_GC=off)")
        {:ok, :off}

      mode ->
        {:ok,
         Gc.run(
           mode: mode,
           min_age_days: Keyword.get(config, :min_age_days, Gc.default_min_age_days()),
           evict: Config.evicting?()
         )}
    end
  end
end
