defmodule Portal.OrphanRescue do
  @moduledoc """
  At boot, before Oban starts, take back the short cron jobs this node was
  running when it last went down.

  A job stays `executing` when its node dies under it. `Oban.Plugins.Lifeline`
  rescues by age only, and its `rescue_after` must clear the slowest build, so
  a cron worker unique over `:incomplete` would be blocked for hours: an
  orphaned `Portal.Workers.PrecompiledBatch` stops signed batches, and clients
  refuse a batch older than a day.

  A row whose `attempted_by` names this node is certainly orphaned while this
  node's Oban has not started. It goes back to `available` while attempts
  remain, else `discarded` (an `available` row past `max_attempts` would block
  the cron forever). The `state = 'executing'` guard makes a concurrent
  Lifeline a no-op. Assumes unique node names (distribution on, `portal@<host>`):
  two non-distributed nodes on one host would rescue each other's jobs.
  A direct `Oban.Job` update, because Oban has no public API for it.

  Only `workers/0`, on a node that runs their queue: short cron jobs that are
  safe to run again from the start (PrecompiledBatch, LeaseReaper,
  LogRetention, BatchRetention, UpdateCheck). Builds, ingests and warms stay
  with Lifeline, since their work can outlive the BEAM; `ToolchainSweep` too,
  since a second pass would queue a second `max_per_run` of builds.
  """

  import Ecto.Query

  require Logger

  alias Portal.Repo

  @workers [
    Portal.Workers.PrecompiledBatch,
    Portal.Workers.PrecompiledBetaBatch,
    Portal.Workers.LeaseReaper,
    Portal.Workers.LogRetention,
    Portal.Workers.BatchRetention,
    Portal.Workers.UpdateCheck
  ]

  @doc "The workers whose orphans are rescued at boot."
  def workers, do: @workers

  # Boot waits on these; a stalled database must not hold it for the pool's default.
  @timeout 5_000

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  end

  @doc """
  Runs the rescue for this node, read from the Oban options (`:oban`, default
  the `:portal` app's), and returns `:ignore`. Skipped while Oban runs in a
  testing mode. A failure of any kind (raise, exit or throw) is logged and
  never stops the boot: Lifeline is still there behind it. `:run` replaces
  `rescue_orphans/2`, for tests.
  """
  def start_link(opts \\ []) do
    oban = Keyword.get_lazy(opts, :oban, fn -> Application.fetch_env!(:portal, Oban) end)
    run = Keyword.get(opts, :run, &rescue_orphans/2)

    if Keyword.get(oban, :testing, :disabled) == :disabled do
      try do
        _ = run.(node_name(oban), Keyword.keys(Keyword.get(oban, :queues) || []))
      catch
        kind, reason ->
          Logger.error("Orphaned job rescue failed: " <> Exception.format(kind, reason))
      end
    end

    :ignore
  end

  @doc """
  The node name this node's Oban stamps into `attempted_by`, from the same
  options it starts with.
  """
  def node_name(oban \\ Application.fetch_env!(:portal, Oban)), do: Oban.Config.new(oban).node

  @doc """
  Moves the `executing` jobs of `workers/0` on `queues` attempted by `node`
  to `available`, or `discarded` once out of attempts. Only call it before
  `node`'s Oban starts.
  """
  def rescue_orphans(node, queues) when is_binary(node) and is_list(queues) do
    queues = Enum.map(queues, &to_string/1)

    workers =
      for worker <- @workers,
          to_string(worker.__opts__()[:queue]) in queues,
          do: Oban.Worker.to_string(worker)

    base =
      from(j in Oban.Job,
        where: j.state == "executing",
        where: j.worker in ^workers,
        where: j.queue in ^queues,
        where: fragment("?[1] = ?", j.attempted_by, ^node),
        select: j.id
      )

    {_, rescued} =
      Repo.update_all(where(base, [j], j.attempt < j.max_attempts), [set: [state: "available"]],
        timeout: @timeout
      )

    now = DateTime.utc_now()
    error = "orphaned by node restart: #{node} restarted while the job was executing"

    # Same shape as `Oban.Job.format_attempt/1`.
    {_, discarded} =
      Repo.update_all(
        from(j in where(base, [j], j.attempt >= j.max_attempts),
          update: [
            set: [
              state: "discarded",
              discarded_at: ^now,
              errors:
                fragment(
                  "? || ARRAY[jsonb_build_object('attempt', ?, 'at', ?::text, 'error', ?::text)]",
                  j.errors,
                  j.attempt,
                  ^DateTime.to_iso8601(now),
                  ^error
                )
            ]
          ]
        ),
        [],
        timeout: @timeout
      )

    if rescued != [] or discarded != [] do
      Logger.warning(
        "Rescued jobs orphaned by this node's restart: available #{inspect(rescued)}, " <>
          "discarded #{inspect(discarded)}"
      )
    end

    %{rescued: rescued, discarded: discarded}
  end
end
