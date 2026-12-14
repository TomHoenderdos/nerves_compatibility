defmodule Portal.Workers.ModuleIndexRefresh do
  @moduledoc """
  Daily cron (queue `:intake`) that refreshes the module index
  (`Portal.Catalog.ModuleIndex.refresh/1`): the modules the last and the
  latest stable release of each Hex package define. It fetches only the
  packages whose releases changed since the last run; `limit` (job args)
  caps one run.

  At most one run waits (`unique` over available and scheduled, not
  executing: a deploy that kills a run leaves it executing until Lifeline
  rescues it, and the run must be resumable at once). Two runs at once are
  safe: the newer generation supersedes the older, which never marks the
  index complete. The first run reads every package; start it by hand from
  the web host after a dry run:

      Portal.Catalog.ModuleIndex.refresh(dry_run: true)
      Oban.insert(Portal.Workers.ModuleIndexRefresh.new(%{}))

  `%{"incremental" => true}` reads only candidates whose releases the index
  does not hold (at most 2,000) and never makes the index incomplete.
  `Portal.Workers.UpdateCheck` queues it hourly when needed
  (`Portal.Catalog.ModuleIndex.queue_incremental/1`); the daily run stays
  the backstop.

  It fetches at most 4 packages at once and stores each as soon as it is
  read, so a restart loses at most the 4 in flight. Until a run completes,
  every recorded declared-absent probe refuses.
  """

  use Oban.Worker,
    queue: :intake,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled]]

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    opts = if is_integer(args["limit"]), do: [limit: args["limit"]], else: []
    opts = if args["incremental"] == true, do: [{:incremental, true} | opts], else: opts
    _counts = Portal.Catalog.ModuleIndex.refresh(opts)
    :ok
  end

  @impl Oban.Worker
  # Under `Oban.Plugins.Lifeline`'s 3 h `rescue_after`, so a run is never
  # rescued while it still runs.
  def timeout(_job), do: :timer.minutes(150)
end
