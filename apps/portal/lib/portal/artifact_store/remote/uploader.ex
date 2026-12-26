defmodule Portal.ArtifactStore.Remote.Uploader do
  @moduledoc """
  One sweep over the artifacts with no verified object store copy, uploading
  the published member blobs this host stores (`Portal.ArtifactStore.Remote.upload/3`).

  Candidates are rows with `remote_verified_at` NULL and at least one
  membership, in sha order after a cursor, 200 at a time. A candidate whose
  blob is not on this host counts as `missing_local`; of the others, one query
  per batch asks which a published build names
  (`Portal.Catalog.published_sha256s/1`), and one not published counts as
  `unpublished`. Both stay pending for a later sweep. At the end of the table
  the sweep wraps once to the start, up to where it began, and the cursor it
  reached is kept in `:persistent_term` for the next run on this node.

  Once the backfill is done the pending rows are mostly ones this host cannot
  upload. So a run that walked every pending row and found none to upload
  (nothing uploaded, failed or slowed down) makes this node skip the runs of
  the next 50 minutes (`skipped_idle`, no query): a full pass about once an
  hour instead of every tick. A new upload then waits up to that long. A run
  given `skip_idle: false`, and a dry run, never skip.

  A batch's uploads run `concurrency` at a time, a new one starting as soon as
  one completes, and completions are paced to two requests each at `max_rps`.
  A slow-down pauses every upload for its Retry-After, and the same sha is
  retried; the third in a row stops
  the run (`stopped_by_store`), as do 20 failures in a row, in completion
  order. No upload starts once the budget is spent (`stopped_by_budget`);
  uploads already running finish. The cursor never passes a candidate the run
  left unfinished. It logs one `artifact upload: ` line.

  Options: `:budget_ms` (15 min, at most 150 min), `:batch_size`
  (200), `:concurrency` (4), `:max_rps` (the configured one), `:limit` (most
  uploads, none by default), `:after` (the cursor; the stored one, else `""`),
  `:dry_run` (classifies candidates, uploads nothing, keeps no cursor),
  `:skip_idle` (true), and for tests `:sleep` and `:upload_opts`.
  """

  require Logger

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.Catalog
  alias Portal.Repo

  @cursor_key {__MODULE__, :cursor}
  @idle_key {__MODULE__, :idle_since}
  @idle_rescan_ms :timer.minutes(50)
  @default_budget_ms :timer.minutes(15)
  @max_budget_ms :timer.minutes(150)
  @max_slow_downs 3
  @max_failures 20
  # Slots of the run's `flags`: why no further upload starts, the failures in a
  # row, the uploads started, the monotonic ms before which none may PUT.
  @halt 1
  @streak 2
  @attempts 3
  @resume 4
  @halts %{0 => nil, 1 => :budget, 2 => :store, 3 => :limit}
  @halt_codes %{budget: 1, store: 2, limit: 3}

  @candidates_sql """
  SELECT a.sha256 FROM catalog_artifacts a
  WHERE a.remote_verified_at IS NULL AND a.sha256 > $1
    AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.sha256 = a.sha256)
  ORDER BY a.sha256 LIMIT $2
  """

  @type summary :: %{
          scanned: non_neg_integer(),
          uploaded: non_neg_integer(),
          unpublished: non_neg_integer(),
          missing_local: non_neg_integer(),
          failed: non_neg_integer(),
          slowed_down: non_neg_integer(),
          stopped_by_budget: boolean(),
          stopped_by_store: boolean(),
          skipped_idle: boolean(),
          cursor: String.t()
        }

  @doc "The longest budget a run takes, whatever it is given."
  @spec max_budget_ms() :: pos_integer()
  def max_budget_ms, do: @max_budget_ms

  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, false)
    start = Keyword.get_lazy(opts, :after, fn -> :persistent_term.get(@cursor_key, "") end)

    if skip_idle?(opts, dry_run) do
      Logger.info("artifact upload: skipped: the last full pass found nothing to upload")
      %{empty(start) | skipped_idle: true}
    else
      {summary, idle?} =
        case connection(dry_run) do
          {:ok, cfg} -> opts |> state(cfg, start, dry_run) |> walk() |> finish()
          :off -> {empty(start), false}
        end

      unless dry_run do
        :persistent_term.put(@cursor_key, summary.cursor)
        remember_idle(idle?)
      end

      Logger.info("artifact upload: " <> describe(summary, dry_run))
      summary
    end
  end

  defp skip_idle?(opts, dry_run) do
    since = :persistent_term.get(@idle_key, nil)

    not dry_run and Keyword.get(opts, :skip_idle, true) and since != nil and
      now() - since < @idle_rescan_ms
  end

  defp remember_idle(true), do: :persistent_term.put(@idle_key, now())

  defp remember_idle(false) do
    if :persistent_term.get(@idle_key, nil) != nil, do: :persistent_term.erase(@idle_key)
  end

  defp connection(true), do: {:ok, nil}

  defp connection(false) do
    case Config.config() do
      {:ok, cfg} -> {:ok, cfg}
      _ -> :off
    end
  end

  defp empty(start) do
    %{
      scanned: 0,
      uploaded: 0,
      unpublished: 0,
      missing_local: 0,
      failed: 0,
      slowed_down: 0,
      stopped_by_budget: false,
      stopped_by_store: false,
      skipped_idle: false,
      cursor: start
    }
  end

  defp state(opts, cfg, start, dry_run) do
    budget = opts |> Keyword.get(:budget_ms, @default_budget_ms) |> max(0) |> min(@max_budget_ms)
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
    flags = :atomics.new(4, [])
    # Monotonic time may be negative, so 0 would be a pause.
    :atomics.put(flags, @resume, now())

    %{
      summary: empty(start),
      cfg: cfg,
      dry_run: dry_run,
      sleep: sleep,
      upload_opts: Keyword.put_new(Keyword.get(opts, :upload_opts, []), :sleep, sleep),
      batch_size: Keyword.get(opts, :batch_size, 200),
      concurrency: Keyword.get(opts, :concurrency, 4),
      max_rps: Keyword.get_lazy(opts, :max_rps, fn -> max_rps(cfg) end),
      limit: Keyword.get(opts, :limit),
      deadline: now() + budget,
      start: start,
      pos: start,
      bound: nil,
      full_pass: false,
      due: now(),
      flags: flags
    }
  end

  defp max_rps(%Config{max_rps: max_rps}), do: max_rps
  defp max_rps(nil), do: 100

  defp finish(st) do
    halt = halt(st)
    summary = %{st.summary | stopped_by_budget: halt == :budget, stopped_by_store: halt == :store}

    idle? =
      st.full_pass and halt == nil and summary.uploaded == 0 and summary.failed == 0 and
        summary.slowed_down == 0

    {summary, idle?}
  end

  defp walk(st) do
    %{rows: rows} = Repo.query!(@candidates_sql, [st.pos, st.batch_size])
    batch = List.flatten(rows)
    shas = if st.bound, do: Enum.take_while(batch, &(&1 <= st.bound)), else: batch
    at_end? = length(batch) < st.batch_size or length(shas) < length(batch)
    st = process(shas, st)

    cond do
      halt(st) -> st
      at_end? and st.bound == nil and st.start != "" -> walk(%{st | pos: "", bound: st.start})
      at_end? -> %{st | full_pass: true}
      true -> walk(%{st | pos: List.last(shas)})
    end
  end

  defp process([], st), do: st

  defp process(shas, st) do
    # Local first: a blob this host lacks costs no publication query.
    local = Enum.filter(shas, &ArtifactStore.local?/1)
    published = Catalog.published_sha256s(local)
    local = MapSet.new(local)
    # The tasks take only what they need, not the whole state.
    task = Map.take(st, ~w(cfg dry_run sleep upload_opts limit deadline flags)a)

    {st, results} =
      shas
      |> Stream.take_while(fn _sha -> halt(st) == nil end)
      |> Task.async_stream(
        &{&1, attempt(&1, MapSet.member?(local, &1), MapSet.member?(published, &1), task)},
        max_concurrency: st.concurrency,
        ordered: false,
        # Each request has its own timeout, and a slow-down wait is capped.
        timeout: :infinity
      )
      |> Enum.reduce({st, %{}}, fn {:ok, {sha, result}}, {st, results} ->
        {record(result, st), Map.put(results, sha, result)}
      end)

    settle(shas, results, st)
  end

  # One candidate, in its own task.
  defp attempt(_sha, false = _local?, _published?, task),
    do: if(stopped?(task), do: :not_run, else: :missing_local)

  defp attempt(sha, true = _local?, published?, task) do
    # Before the checks: the run may stop or run out of budget meanwhile.
    await_resume(task)

    cond do
      stopped?(task) -> :not_run
      not published? -> :unpublished
      not claim?(task) -> :not_run
      task.dry_run -> :dry_run
      true -> tally(upload(sha, task, 0), task)
    end
  end

  defp stopped?(task) do
    cond do
      halt(task) -> true
      now() >= task.deadline -> stop(task, :budget)
      task.limit && :atomics.get(task.flags, @attempts) >= task.limit -> stop(task, :limit)
      true -> false
    end
  end

  # Counts an upload about to start, refusing the one past `limit`.
  defp claim?(task) do
    n = :atomics.add_get(task.flags, @attempts, 1)
    if task.limit && n > task.limit, do: not stop(task, :limit), else: true
  end

  # In the task, so no upload starts after the one that stops the run.
  defp tally({:ok, _} = result, task) do
    :atomics.put(task.flags, @streak, 0)
    result
  end

  defp tally({:error, _} = result, task) do
    if :atomics.add_get(task.flags, @streak, 1) >= @max_failures, do: stop(task, :store)
    result
  end

  defp tally({:stop, _} = result, task) do
    stop(task, :store)
    result
  end

  # The first reason stands. Always true, for `stopped?/1`.
  defp stop(task, reason) do
    _ = :atomics.compare_exchange(task.flags, @halt, 0, Map.fetch!(@halt_codes, reason))
    true
  end

  defp halt(%{flags: flags}), do: Map.fetch!(@halts, :atomics.get(flags, @halt))

  # Waits out the run's pause. Again only if it was extended meanwhile, so an
  # injected sleep that returns early cannot spin.
  defp await_resume(task, waited \\ nil) do
    resume = :atomics.get(task.flags, @resume)
    wait = resume - now()

    if resume != waited and wait > 0 do
      task.sleep.(wait)
      await_resume(task, resume)
    end
  end

  # Moves the run's pause later, never earlier.
  defp pause(flags, resume) do
    current = :atomics.get(flags, @resume)

    if resume > current and :atomics.compare_exchange(flags, @resume, current, resume) != :ok,
      do: pause(flags, resume)
  end

  defp upload(sha, task, slow_downs) do
    await_resume(task)

    case Remote.upload(task.cfg, sha, task.upload_opts) do
      :ok ->
        {:ok, slow_downs}

      {:error, {:slow_down, ms}} when slow_downs + 1 >= @max_slow_downs ->
        pause(task.flags, now() + ms)
        {:stop, slow_downs + 1}

      {:error, {:slow_down, ms}} ->
        pause(task.flags, now() + ms)
        task.sleep.(ms)
        upload(sha, task, slow_downs + 1)

      {:error, _reason} ->
        {:error, slow_downs}
    end
  end

  # Counts one upload's outcome as it completes, then paces.
  defp record({:ok, n}, st), do: st |> bump(:uploaded) |> slowed(n) |> pace()
  defp record({:error, n}, st), do: st |> bump(:failed) |> slowed(n) |> pace()
  defp record({:stop, n}, st), do: slowed(st, n)
  defp record(_not_uploaded, st), do: st

  # Holds the next upload back to two requests per completed one. Time the run
  # fell behind is not made up in a burst.
  defp pace(st) do
    now = now()
    if st.due > now, do: st.sleep.(st.due - now)
    %{st | due: max(st.due, now) + div(2_000 + st.max_rps - 1, st.max_rps)}
  end

  # Counts the skipped candidates and moves the cursor, in sha order. From the
  # first unfinished sha on, the cursor stays and skipped ones are not counted.
  defp settle(shas, results, st) do
    shas
    |> Enum.reduce({st, false}, fn sha, {st, frozen} ->
      result = Map.get(results, sha, :not_run)
      frozen = frozen or result == :not_run or match?({:stop, _}, result)
      st = count(result, frozen, st)
      st = if frozen, do: st, else: put_in(st.summary.cursor, sha)
      {st, frozen}
    end)
    |> elem(0)
  end

  defp count(:not_run, _frozen, st), do: st

  defp count(skipped, frozen, st) when skipped in [:missing_local, :unpublished],
    do: if(frozen, do: st, else: st |> bump(:scanned) |> bump(skipped))

  defp count(_upload, _frozen, st), do: bump(st, :scanned)

  defp slowed(st, n), do: update_in(st.summary.slowed_down, &(&1 + n))
  defp bump(st, key), do: update_in(st.summary[key], &(&1 + 1))

  defp now, do: System.monotonic_time(:millisecond)

  defp describe(summary, dry_run) do
    flags = if dry_run, do: " dry_run=true", else: ""

    Enum.map_join(
      ~w(scanned uploaded unpublished missing_local failed slowed_down stopped_by_budget stopped_by_store cursor)a,
      " ",
      &"#{&1}=#{Map.fetch!(summary, &1)}"
    ) <> flags
  end
end
