defmodule Portal.BuilderDrain do
  @moduledoc """
  Whether this node's builder queues have drained, for a builder deploy
  (`ops/builder-deploy.sh`), which pauses them and waits.

  The producer's running list alone is not the answer. A build's process
  once hung in a `docker kill` that never returned; Lifeline rescued its
  row and another node retried it, but the hung process kept its place in
  this node's running list, and the deploy waited for it until it timed
  out. A job counts as running only while its row is still `executing`
  under this very producer (`attempted_by` is `[node, producer uuid]`).
  Any other job the producer lists is an orphan: its row was rescued,
  retried, discarded or deleted, so restarting this node loses nothing of
  it. Orphans do not hold the drain, and `report/2` names each one so the
  deploy log says what was left; nothing here kills anything.

  ## A pool with no connection to spare

  The job read goes through the repo's pool, which a busy node can have
  used up: on 2026-11-30 a builder's read waited ten seconds and raised
  `DBConnection.ConnectionError`, and the deploy failed. Such an error is
  retried with a growing backoff (250 ms, doubling up to 4 s), inside one
  budget for the whole `status/2` call (30 s, `:retry_ms`); past it the
  error is raised, and the deploy counts the read as failed.

  The same pool carries Oban's pause and resume signals: they are a
  `pg_notify` sent through it, and `Oban.pause_queue/1` answers `:ok` even
  when no connection was there to send it (`Oban.Notifiers.Postgres`
  ignores the query's error). A queue the deploy paused that still runs is
  therefore named in `:unpaused`, and `report/2` prints it, so the deploy
  can send the pause again; the deploy checks every resume the same way,
  through `Oban.check_queue/1`, which asks the producer and no database.
  """

  import Ecto.Query

  require Logger

  alias Portal.Repo

  # The job read's retry budget for one `status/2` call, and its backoff.
  @retry_ms 30_000
  @first_backoff_ms 250
  @max_backoff_ms 4_000

  @type orphan :: %{
          queue: String.t(),
          id: integer(),
          worker: String.t() | nil,
          state: String.t(),
          attempted_by: [String.t()] | nil,
          args: map()
        }

  @doc """
  `%{drained:, waiting:, orphans:, unpaused:}` for `queues`: drained when
  every queue is paused and no job is still executing under its producer;
  `unpaused` names each queue whose producer runs it.

  Options, for tests: `:check` (a queue -> `Oban.check_queue/1` answer
  function), `:fetch` (`fetch_rows/1`), `:retry_ms` (the retry budget),
  `:sleep` and `:now` (a millisecond clock).
  """
  @spec status([atom() | String.t()], keyword()) :: %{
          drained: boolean(),
          waiting: [integer()],
          orphans: [orphan()],
          unpaused: [String.t()]
        }
  def status(queues, opts \\ []) do
    check = Keyword.get(opts, :check, &Oban.check_queue(queue: &1))
    now = Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)

    read = %{
      fetch: Keyword.get(opts, :fetch, &fetch_rows/1),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1),
      now: now,
      deadline: now.() + Keyword.get(opts, :retry_ms, @retry_ms)
    }

    Enum.reduce(queues, %{drained: true, waiting: [], orphans: [], unpaused: []}, fn queue, acc ->
      case check.(queue) do
        %{paused: true, running: running} = meta ->
          {waiting, orphans} = classify(to_string(queue), running, meta, read)

          %{
            acc
            | drained: acc.drained and waiting == [],
              waiting: acc.waiting ++ waiting,
              orphans: acc.orphans ++ orphans
          }

        %{paused: false} ->
          %{acc | drained: false, unpaused: acc.unpaused ++ [to_string(queue)]}

        _missing ->
          %{acc | drained: false}
      end
    end)
  end

  @doc """
  Prints `status/2` for the deploy script: `true` or `false` on the first
  line, then one `unpaused <queue>` line per queue that still runs and one
  `orphan ...` line per orphan. Raises when the job read keeps failing.
  """
  @spec report([atom() | String.t()], keyword()) :: :ok
  def report(queues, opts \\ []) do
    %{drained: drained, orphans: orphans, unpaused: unpaused} = status(queues, opts)
    IO.puts(to_string(drained))
    Enum.each(unpaused, &IO.puts("unpaused #{&1}"))
    Enum.each(orphans, &IO.puts(orphan_line(&1)))
  end

  @doc false
  # The rows of `ids` in `oban_jobs`, by id: the one database read of the drain.
  def fetch_rows(ids) do
    from(j in Oban.Job,
      where: j.id in ^ids,
      select:
        {j.id, %{worker: j.worker, state: j.state, attempted_by: j.attempted_by, args: j.args}}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp classify(_queue, [], _meta, _read), do: {[], []}

  defp classify(queue, running, meta, read) do
    rows = read_rows(running, read, @first_backoff_ms)

    Enum.reduce(running, {[], []}, fn id, {waiting, orphans} ->
      row = Map.get(rows, id)

      if live?(row, meta) do
        {waiting ++ [id], orphans}
      else
        {waiting, orphans ++ [orphan(queue, id, row)]}
      end
    end)
  end

  defp read_rows(running, read, backoff) do
    read.fetch.(running)
  rescue
    error in DBConnection.ConnectionError ->
      if read.now.() + backoff > read.deadline do
        reraise error, __STACKTRACE__
      else
        Logger.warning(
          "Builder drain: the job read failed (#{Exception.message(error)}); " <>
            "retrying in #{backoff} ms"
        )

        read.sleep.(backoff)
        read_rows(running, read, min(backoff * 2, @max_backoff_ms))
      end
  end

  defp live?(%{state: "executing", attempted_by: [node, uuid | _]}, %{node: node, uuid: uuid}),
    do: true

  defp live?(_row, _meta), do: false

  defp orphan(queue, id, nil),
    do: %{queue: queue, id: id, worker: nil, state: "missing", attempted_by: nil, args: %{}}

  defp orphan(queue, id, row), do: Map.merge(row, %{queue: queue, id: id})

  defp orphan_line(orphan) do
    [
      "orphan queue=#{orphan.queue} job=#{orphan.id}",
      "worker=#{orphan.worker || "-"}",
      "state=#{orphan.state}",
      "attempted_by=#{Enum.join(orphan.attempted_by || [], ",")}"
    ]
    |> Kernel.++(container(orphan.args))
    |> Enum.join(" ")
  end

  # `Portal.Workers.Build` names its container `ncc-<package>-<version>-<ms>`.
  defp container(%{"package" => package, "version" => version})
       when is_binary(package) and is_binary(version),
       do: ["container=ncc-#{Portal.Builder.safe_name("#{package}-#{version}-")}*"]

  defp container(_args), do: []
end
