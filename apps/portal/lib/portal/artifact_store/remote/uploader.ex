defmodule Portal.ArtifactStore.Remote.Uploader do
  @moduledoc """
  One sweep over the artifacts with no verified object store copy, uploading
  the published member blobs this host stores (`Portal.ArtifactStore.Remote.upload/3`).

  Candidates are rows with `remote_verified_at` NULL and at least one
  membership, in sha order after a cursor, 200 at a time. A candidate whose
  blob is not on this host counts as `missing_local`; one no published build
  names (`Portal.Catalog.published_sha256?/1`) as `unpublished`; both stay
  pending for a later sweep. At the end of the table the sweep wraps once to
  the start, up to where it began, and the cursor it reached is kept in
  `:persistent_term` for the next run on this node.

  Uploads run `concurrency` at a time, each chunk paced to two requests per
  upload at `max_rps`. A slow-down is waited out and the same sha retried; the
  third in a row stops the run (`stopped_by_store`), as do 20 failures in a
  row. The run stops between chunks once its budget is spent
  (`stopped_by_budget`). It logs one `artifact upload: ` line.

  Options: `:budget_ms` (15 min, at most 150 min), `:batch_size`
  (200), `:concurrency` (4), `:max_rps` (the configured one), `:limit` (most
  uploads, none by default), `:after` (the cursor; the stored one, else `""`),
  `:dry_run` (classifies candidates, uploads nothing, keeps no cursor), and
  for tests `:sleep` and `:upload_opts`.
  """

  require Logger

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.Catalog
  alias Portal.Repo

  @cursor_key {__MODULE__, :cursor}
  @default_budget_ms :timer.minutes(15)
  @max_budget_ms :timer.minutes(150)
  @max_slow_downs 3
  @max_failures 20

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
          cursor: String.t()
        }

  @doc "The longest budget a run takes, whatever it is given."
  @spec max_budget_ms() :: pos_integer()
  def max_budget_ms, do: @max_budget_ms

  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, false)
    start = Keyword.get_lazy(opts, :after, fn -> :persistent_term.get(@cursor_key, "") end)

    summary =
      case connection(dry_run) do
        {:ok, cfg} -> opts |> state(cfg, start, dry_run) |> walk() |> finish()
        :off -> empty(start)
      end

    unless dry_run, do: :persistent_term.put(@cursor_key, summary.cursor)
    Logger.info("artifact upload: " <> describe(summary, dry_run))
    summary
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
      cursor: start
    }
  end

  defp state(opts, cfg, start, dry_run) do
    budget = opts |> Keyword.get(:budget_ms, @default_budget_ms) |> max(0) |> min(@max_budget_ms)
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)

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
      attempts: 0,
      streak: 0,
      halt: nil
    }
  end

  defp max_rps(%Config{max_rps: max_rps}), do: max_rps
  defp max_rps(nil), do: 100

  defp finish(st),
    do: %{st.summary | stopped_by_budget: st.halt == :budget, stopped_by_store: st.halt == :store}

  defp walk(st) do
    %{rows: rows} = Repo.query!(@candidates_sql, [st.pos, st.batch_size])
    batch = List.flatten(rows)
    shas = if st.bound, do: Enum.take_while(batch, &(&1 <= st.bound)), else: batch
    at_end? = length(batch) < st.batch_size or length(shas) < length(batch)
    st = process(shas, st)

    cond do
      st.halt -> st
      at_end? and st.bound == nil and st.start != "" -> walk(%{st | pos: "", bound: st.start})
      at_end? -> st
      true -> walk(%{st | pos: List.last(shas)})
    end
  end

  # Walks the batch in order, collecting `{sha, kind}` entries into a chunk
  # (newest first) that runs once it holds as many uploads as one chunk may.
  defp process(shas, st) do
    {st, chunk} = Enum.reduce_while(shas, {st, []}, &step/2)
    if chunk == [], do: st, else: run_chunk(chunk, st)
  end

  # Budget and limit are checked only before a chunk starts.
  defp step(sha, {st, []}) do
    case halt_reason(st) do
      nil -> add(sha, st, [])
      reason -> {:halt, {%{st | halt: reason}, []}}
    end
  end

  defp step(sha, {st, chunk}), do: add(sha, st, chunk)

  defp add(sha, st, chunk) do
    st = bump(st, :scanned)
    chunk = [{sha, classify(sha)} | chunk]

    if uploads(chunk) >= chunk_cap(st),
      do: chunk |> run_chunk(st) |> next(),
      else: {:cont, {st, chunk}}
  end

  defp next(%{halt: nil} = st), do: {:cont, {st, []}}
  defp next(st), do: {:halt, {st, []}}

  defp halt_reason(st) do
    cond do
      now() >= st.deadline -> :budget
      st.limit && st.attempts >= st.limit -> :limit
      true -> nil
    end
  end

  defp chunk_cap(%{limit: nil} = st), do: st.concurrency
  defp chunk_cap(st), do: max(min(st.concurrency, st.limit - st.attempts), 1)

  defp uploads(chunk), do: Enum.count(chunk, &match?({_, :upload}, &1))

  defp classify(sha) do
    cond do
      not ArtifactStore.local?(sha) -> :missing_local
      not Catalog.published_sha256?(sha) -> :unpublished
      true -> :upload
    end
  end

  defp run_chunk(chunk, st) do
    entries = Enum.reverse(chunk)
    shas = for {sha, :upload} <- entries, do: sha
    started = now()
    results = Map.new(upload_all(shas, st))
    st = %{st | attempts: st.attempts + length(shas)}

    st = Enum.reduce(entries, {st, false}, &settle(&1, &2, results)) |> elem(0)

    if shas != [] and not st.dry_run,
      do: Remote.pace(started, 2 * length(shas), st.max_rps, st.sleep)

    st
  end

  defp upload_all(shas, %{dry_run: true}), do: Enum.map(shas, &{&1, :dry_run})

  defp upload_all(shas, st) do
    shas
    |> Task.async_stream(&{&1, upload(&1, st, 0)},
      max_concurrency: st.concurrency,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp upload(sha, st, slow_downs) do
    case Remote.upload(st.cfg, sha, st.upload_opts) do
      :ok ->
        {:ok, slow_downs}

      {:error, {:slow_down, _ms}} when slow_downs + 1 >= @max_slow_downs ->
        {:stop, slow_downs + 1}

      {:error, {:slow_down, ms}} ->
        st.sleep.(ms)
        upload(sha, st, slow_downs + 1)

      {:error, _reason} ->
        {:error, slow_downs}
    end
  end

  # Folds one chunk entry into the run; `frozen` once a sha stopped unfinished,
  # so the cursor never passes it.
  defp settle({sha, kind}, {st, frozen}, results) do
    {st, final?} =
      case {kind, results[sha]} do
        {:upload, :dry_run} -> {st, true}
        {:upload, {:ok, n}} -> {st |> bump(:uploaded) |> slowed(n) |> Map.put(:streak, 0), true}
        {:upload, {:error, n}} -> {st |> bump(:failed) |> slowed(n) |> failure(), true}
        {:upload, {:stop, n}} -> {%{slowed(st, n) | halt: :store}, false}
        {skipped, _} -> {bump(st, skipped), true}
      end

    frozen = frozen or not final?
    st = if frozen, do: st, else: put_in(st.summary.cursor, sha)
    {st, frozen}
  end

  defp failure(st) do
    st = %{st | streak: st.streak + 1}
    if st.streak >= @max_failures, do: %{st | halt: :store}, else: st
  end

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
