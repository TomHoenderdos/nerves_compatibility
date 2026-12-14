defmodule Portal.Workers.ReleaseIndexRefresh do
  @moduledoc """
  Runs the per-release module index (`Portal.Catalog.ReleaseIndex.refresh/1`,
  queue `:intake`).

    * `%{"incremental" => true}`: releases the index has not tried yet, queued
      hourly by `Portal.Workers.UpdateCheck` when there are any.
    * `%{}` (daily cron): the same, plus a retry of releases that failed.

  `unique` covers only available and scheduled jobs, so a run a deploy killed
  can be inserted again at once. Only one refresh reads at a time: while
  another has executed for less than the job timeout, an incremental run is
  cancelled and a daily one snoozes 15 minutes, since both would read the same
  releases. A stopped run keeps what it stored; the next one reads the rest.
  """

  use Oban.Worker,
    queue: :intake,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled]]

  import Ecto.Query, only: [from: 2]

  @timeout_minutes 150

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    cond do
      another_running?(job) and args["incremental"] == true ->
        {:cancel, :another_refresh_running}

      another_running?(job) ->
        {:snooze, 15 * 60}

      true ->
        opts = if is_integer(args["limit"]), do: [limit: args["limit"]], else: []
        opts = if args["incremental"] == true, do: opts, else: [{:retry_failed, true} | opts]
        _counts = Portal.Catalog.ReleaseIndex.refresh(opts)
        :ok
    end
  end

  defp another_running?(%Oban.Job{id: id}) do
    since = DateTime.add(DateTime.utc_now(), -@timeout_minutes, :minute)
    worker = Oban.Worker.to_string(__MODULE__)

    query =
      from(j in Oban.Job,
        where: j.worker == ^worker and j.state == "executing" and j.attempted_at > ^since
      )

    query = if is_integer(id), do: from(j in query, where: j.id != ^id), else: query
    Portal.Repo.exists?(query)
  end

  @impl Oban.Worker
  # Under `Oban.Plugins.Lifeline`'s 3 h `rescue_after`; a first run that
  # needs longer is resumed by inserting the job again.
  def timeout(_job), do: :timer.minutes(@timeout_minutes)
end
