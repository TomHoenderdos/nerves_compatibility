defmodule Portal.Workers.BatchRetention do
  @moduledoc """
  Oban worker (queue `:maintenance`, daily) that deletes the signed
  precompiled batches (`Portal.Precompiled.Batch`, `precompiled_batches`)
  inserted more than seven days ago, except the newest one.

  ## Why

  A batch is signed every 15 minutes and each row holds the whole payload,
  about 1.4 MB of TOAST and growing with the catalog: some 130 MB a day,
  kept forever until this. No conforming client can use an old one: the
  reference client fetches only `/batch.json`, refuses a batch issued more
  than 24 hours ago or with a lower sequence than it has seen, and never asks
  for `/batches/<n>.json`. Seven days is seven times that freshness bound, and
  leaves time to audit an incident from the exact batches. Nothing is
  archived: the owner decided (2026-11-30) that older batches go.

  ## What it keeps

    * **The newest batch, always.** `Portal.Precompiled.Batches` signs the
      next batch with the newest row's sequence plus one, and an empty table
      starts again at 1, which every client that saw a higher sequence
      refuses. So the rule is by age and "not the newest", never a count.
    * **Every batch inserted in the last seven days.**

  Nothing else in the portal reads an old row. `/api/precompiled/batches/<n>.json`
  answers a deleted sequence with the same `404` as one never signed. The
  by-sha manifest routes read `precompiled_manifest_refs`, whose
  `first_sequence` is a plain number with no foreign key (of either stream's
  sequence), and the stored
  manifest bytes, so every sha a deleted batch named stays servable. A
  client's `batch_sequence` provenance is an audit note only. The client's
  chain conformance harness fetches batches by sequence from the last day or
  two and takes a `404` as missing; deleting oldest first keeps its
  "missing < old < new" order true.

  ## How

  One `DELETE` per chunk of at most `@chunk_rows` (100) rows, oldest
  sequence first, each its own statement and so its own transaction, with a
  short pause between chunks: each row is ~1.4 MB of TOAST, so a chunk is
  ~140 MB of dead tuples and WAL, and no statement holds locks for long.

  The beta stream's table, `precompiled_beta_batches`, gets the same rule and
  chunking in the same job and time budget. Its manifest refs live in the
  shared `precompiled_manifest_refs` and also survive the delete.

  A run stops after `@max_chunks` (10) statements, 1,000 rows, or once
  `@budget_ms` (5 minutes) has passed, and leaves the rest for the next
  night. Steady state is about 96 rows a day, one statement, so 1,000 is ten
  times the need. The bound is about load: the backlog when this shipped,
  ~2,730 rows, is ~3.8 GB of TOAST reads and WAL, which the shared Postgres
  takes as three nights of at most ~1.4 GB rather than one burst. The time
  bound matters because this shares the single `:maintenance` slot with the
  15-minute batch signer, which a long run would hold back.

  Each statement runs under a client timeout of `@statement_timeout_ms`
  (1 minute). When it fires, Postgrex cancels the statement and Postgres
  rolls that whole chunk back; the job fails (one attempt), the chunks before
  it stay deleted, and the next night tries again from the same oldest rows.

  ## A batch signed while this runs

  Each statement reads the newest sequence itself, in the same snapshot as
  the rows it deletes (`sequence < (SELECT max(sequence) ...)`), so the
  newest committed row is never one it deletes, and a row committed after
  its snapshot is invisible to it. The signer (`Portal.Precompiled.Batches`)
  reads the newest row with `latest/0`, renders and signs, and then inserts
  the next sequence in a transaction of its own. No other writer inserts
  batches (one unique cron job), so until that insert commits, the row it
  read stays the newest committed row, which nothing here deletes; the next
  sequence is always that row's plus one, and never goes back. Two runs
  never overlap (`unique` over `:incomplete`), and both would keep the newest
  anyway.

  Postgres reuses the freed space for new batches; returning it to the
  operating system (`VACUUM FULL`, `pg_repack`) stays an operator's decision,
  as in `Portal.Workers.LogRetention`.
  """

  use Oban.Worker,
    # A failed run waits for tomorrow's tick instead of retrying at once; the
    # rows it left are still older than seven days then.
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

  # One chunk is ~140 MB of TOAST to mark dead; give it more than the
  # pool's default 15 s on a busy host. A client timeout: when it fires, the
  # statement is cancelled and its chunk rolled back (see the moduledoc).
  @statement_timeout_ms :timer.minutes(1)

  # The newest row is read in the statement itself: see the moduledoc.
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

    # One cutoff for the whole run, in the column's type (UTC without zone).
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

  # A chunk smaller than `chunk_rows` means nothing older is left. A full one
  # may have more behind it: pause and go on, unless the run is at its bound.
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

  # The statement is a module constant; the cutoff and the chunk size are
  # bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp delete_chunk(%{sql: sql, cutoff: cutoff, chunk_rows: chunk_rows}) do
    %Postgrex.Result{num_rows: rows} =
      Repo.query!(sql, [cutoff, chunk_rows], timeout: @statement_timeout_ms)

    rows
  end
end
