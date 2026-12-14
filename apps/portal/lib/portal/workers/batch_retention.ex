defmodule Portal.Workers.BatchRetention do
  @moduledoc """
  Oban worker (queue `:maintenance`, daily) that deletes the signed
  precompiled batches (`precompiled_batches`) inserted more than seven days
  ago, except the newest one.

  ## Why

  A batch is signed every 15 minutes and each row holds the whole payload
  (about 1.4 MB, some 130 MB a day). No conforming client can use an old one:
  the client fetches only `/batch.json` and refuses a batch older than 24
  hours or with a lower sequence than it has seen. Seven days leaves time to
  audit an incident from the exact batches. Nothing is archived: the owner
  decided older batches go.

  ## What it keeps

    * **The newest batch, always.** The signer takes the newest row's
      sequence plus one, and an empty table would restart at 1, which every
      client that saw a higher sequence refuses. So the rule is by age and
      "not the newest", never a count.
    * **Every batch inserted in the last seven days.**

  Nothing else reads an old row: `/api/precompiled/batches/<n>.json` answers
  a deleted sequence with `404`, and the by-sha manifest routes read
  `precompiled_manifest_refs` (shared by both streams) and the stored manifest
  bytes. Deleting oldest first keeps the client harness's "missing < old < new"
  order true.

  ## How

  One `DELETE` per chunk of at most 100 rows, oldest first, each its own
  transaction, with a pause between: a chunk is ~140 MB of dead tuples and
  WAL. A run stops after 10 chunks or 5 minutes and leaves the rest for the
  next night, so a backlog reaches the shared Postgres over several nights,
  and the 15-minute signer on the same single-slot queue is not held back.
  A statement that hits its 1-minute timeout rolls back its chunk only.

  The beta stream's table, `precompiled_beta_batches`, gets the same rule and
  chunking in the same job and time budget.

  Each statement reads the newest sequence in its own snapshot, so it never
  deletes the newest committed row. The signer is the only writer and
  inserts the next sequence after reading `latest/0`; until that commits,
  the row it read stays the newest. Reclaiming disk space (`VACUUM FULL`,
  `pg_repack`) stays an operator's decision, as in
  `Portal.Workers.LogRetention`.
  """

  use Oban.Worker,
    # A failed run waits for tomorrow's tick; its rows are still old then.
    queue: :maintenance,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Portal.Precompiled.BetaBatch
  alias Portal.Repo

  @keep_days 7
  @chunk_rows 100
  @pause_ms 500
  @max_chunks 10
  @budget_ms :timer.minutes(5)

  # One chunk is ~140 MB of TOAST to mark dead: more than the default 15 s.
  @statement_timeout_ms :timer.minutes(1)

  # The newest row is read in the statement's own snapshot.
  @delete """
  DELETE FROM precompiled_batches
  WHERE id IN (
    SELECT id FROM precompiled_batches
    WHERE inserted_at < $1
      AND sequence < (SELECT max(sequence) FROM precompiled_batches)
    ORDER BY sequence
    LIMIT $2
  )
  """

  @delete_beta String.replace(@delete, "precompiled_batches", "precompiled_beta_batches")

  @type report :: %{
          deleted: non_neg_integer(),
          statements: non_neg_integer(),
          more?: boolean()
        }

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    _report = run()
    :ok
  end

  @doc "How long one run may keep starting new chunks, in milliseconds."
  @spec budget_ms() :: non_neg_integer()
  def budget_ms, do: @budget_ms

  @doc """
  Deletes the batches inserted more than seven days ago, except the newest,
  and reports what went: `deleted` rows in `statements` statements, and
  `more?` when the run stopped at its bound with rows possibly left.

  Options, for tests: `:chunk_rows`, `:pause_ms`, `:max_chunks` and
  `:budget_ms`. The seven days are not an option.
  """
  @spec run(keyword()) :: report()
  def run(opts \\ []) do
    chunk_rows = Keyword.get(opts, :chunk_rows, @chunk_rows)
    pause_ms = Keyword.get(opts, :pause_ms, @pause_ms)
    max_chunks = Keyword.get(opts, :max_chunks, @max_chunks)
    budget_ms = Keyword.get(opts, :budget_ms, @budget_ms)

    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(), -@keep_days * 86_400, :second)
    deadline = System.monotonic_time(:millisecond) + budget_ms

    spec = %{cutoff: cutoff, chunk_rows: chunk_rows, pause_ms: pause_ms}
    empty = %{deleted: 0, statements: 0, more?: false}

    # Both tables share one budget; each gets its own chunk allowance.
    report =
      Enum.reduce([@delete, @delete_beta], empty, fn sql, acc ->
        # The beta table is empty while the stream is off: no statement then.
        r =
          if sql == @delete_beta and not Repo.exists?(BetaBatch),
            do: empty,
            else: delete_chunks(Map.put(spec, :sql, sql), empty, max_chunks, deadline)

        %{
          deleted: acc.deleted + r.deleted,
          statements: acc.statements + r.statements,
          more?: acc.more? or r.more?
        }
      end)

    Logger.info(
      "BatchRetention: deleted #{report.deleted} precompiled " <>
        "batch#{if report.deleted == 1, do: "", else: "es"} inserted before " <>
        "#{NaiveDateTime.to_iso8601(cutoff)}Z in #{report.statements} " <>
        "statement#{if report.statements == 1, do: "", else: "s"}" <>
        if(report.more?, do: "; the rest is left for the next run", else: "")
    )

    report
  end

  defp delete_chunks(spec, acc, chunks_left, deadline) do
    rows = delete_chunk(spec)
    acc = %{acc | deleted: acc.deleted + rows, statements: acc.statements + 1}

    cond do
      rows < spec.chunk_rows ->
        acc

      chunks_left <= 1 or System.monotonic_time(:millisecond) >= deadline ->
        %{acc | more?: true}

      true ->
        Process.sleep(spec.pause_ms)
        delete_chunks(spec, acc, chunks_left - 1, deadline)
    end
  end

  # The statement is a module constant; values are bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp delete_chunk(%{sql: sql, cutoff: cutoff, chunk_rows: chunk_rows}) do
    %Postgrex.Result{num_rows: rows} =
      Repo.query!(sql, [cutoff, chunk_rows], timeout: @statement_timeout_ms)

    rows
  end
end
