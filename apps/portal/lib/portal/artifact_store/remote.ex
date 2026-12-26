defmodule Portal.ArtifactStore.Remote do
  @moduledoc """
  Object operations of the artifact store's object store tier, and the
  ledger column that records them (`catalog_artifacts.remote_verified_at`).

  A blob lives at `files/<sha256>`. `upload/3` PUTs it with its SHA-256 as a
  checksum the store verifies and as `x-amz-meta-sha256`, then HEADs it and
  records it in the ledger only when the store reports the uploaded size and
  sha. Only the modules under this one write that column, by raw SQL.

  `delete/2` removes an object without touching the ledger: callers clear the
  row with `clear_verified/1`, and commit that, before deleting, so no manifest
  lists a sha whose only copy is going away.

  Every job that PUTs or DELETEs objects runs under `with_writer_lock/1`, one
  Postgres session advisory lock (`writer_lock/0`) shared by every node and
  colour, held on a connection of its own, and keeps
  its request rate at or under the configured `max_rps` with `pace/4`.

  `restore/1` brings a blob back from the object store into the local store,
  and `restore_missing/1` does so for every verified blob this host lacks: the
  way back from eviction. Neither PUTs nor DELETEs, so neither needs the lock.
  Once the web host has evicted, run `restore_missing/1` at level `serve` until
  it reports `failed: 0` and `stopped_by_budget: false` before anything makes
  `Config.serving?/0` false: until then the batches list an evicted file only
  while the node serves from the object store.
  """

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.BuildCache.L2.Client
  alias Portal.Precompiled.Content
  alias Portal.Repo

  require Logger

  @writer_lock 7_431_002_917
  @lock_held {__MODULE__, :writer_lock_held}
  @stream_over 8 * 1024 * 1024
  @head_attempts 5
  @head_retry_ms 250
  @slow_down_attempts 3
  @fetch_max_bytes 1024 * 1024 * 1024
  # The object client reports an empty body as an error.
  @empty_sha "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  @restore_batch 1_000
  @default_restore_budget_ms :timer.hours(1)

  @doc """
  Where the files route sends a client for a blob it does not send itself:
  `files/<sha256>` on the first content origin, when this node serves from the
  object store and the ledger has a verified copy. nil otherwise.
  """
  @spec redirect_url(String.t()) :: String.t() | nil
  def redirect_url(sha256) do
    with true <- Config.serving?() and ArtifactStore.verified?(sha256),
         {:ok, [origin | _]} <-
           Content.parse(Application.get_env(:portal, :precompiled_content_origins)) do
      origin <> "/" <> key(sha256)
    else
      _ -> nil
    end
  end

  @doc "The object key of a blob."
  @spec key(String.t()) :: String.t()
  def key(sha256), do: "files/" <> sha256

  @doc """
  Uploads the stored blob of `sha256` and, once a HEAD confirms its size and
  sha, records it in the ledger. A 503 comes back as `{:error, {:slow_down,
  ms}}`, not retried here. A HEAD that finds nothing is asked again, 250 ms
  apart, five times in all. Test hooks: `opts[:before_head]` runs between the PUT
  and the HEAD; `opts[:sleep]` replaces `Process.sleep/1`.
  """
  @spec upload(Config.t(), String.t(), keyword()) ::
          :ok | {:error, :verify_failed | {:slow_down, pos_integer()} | term()}
  def upload(%Config{} = cfg, sha256, opts \\ []) do
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
    path = ArtifactStore.blob_path(sha256)

    with {:ok, size} <- local_size(path),
         :ok <- Client.put(cfg, key(sha256), path, sha256, put_opts(size)),
         _ <- Keyword.get(opts, :before_head, fn -> :ok end).(),
         :ok <- verify(cfg, sha256, size, sleep, @head_attempts) do
      _ = mark_verified(sha256)
      :ok
    end
  end

  defp put_opts(size) do
    [
      checksum: true,
      content_type: "application/octet-stream",
      stream_over: @stream_over,
      slow_down: true,
      timeout_ms: 120_000 + div(size, 1_048_576) * 1_000
    ]
  end

  # `path` is the store joined with a validated digest.
  # sobelow_skip ["Traversal.FileModule"]
  defp local_size(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, _} -> {:error, :not_regular}
      {:error, reason} -> {:error, reason}
    end
  end

  # A store may answer a HEAD before a fresh PUT is visible.
  defp verify(cfg, sha256, size, sleep, attempts) do
    case Client.head(cfg, key(sha256), slow_down: true) do
      {:ok, %{size: ^size, sha256: ^sha256}} ->
        :ok

      {:ok, _other} ->
        {:error, :verify_failed}

      {:error, :not_found} when attempts > 1 ->
        sleep.(@head_retry_ms)
        verify(cfg, sha256, size, sleep, attempts - 1)

      {:error, :not_found} ->
        {:error, :verify_failed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Records a verified object store copy of `sha256`; false when it has no row."
  @spec mark_verified(String.t()) :: boolean()
  def mark_verified(sha256) do
    %{num_rows: n} =
      Repo.query!(
        "UPDATE catalog_artifacts SET remote_verified_at = (now() AT TIME ZONE 'utc') " <>
          "WHERE sha256 = $1",
        [sha256]
      )

    n > 0
  end

  # The count moves in the clear's own statement, so no reader sees one without the other.
  @clear_sql """
  WITH cleared AS (
    UPDATE catalog_artifacts SET remote_verified_at = NULL
    WHERE sha256 = ANY($1) AND remote_verified_at IS NOT NULL
    RETURNING sha256
  ), counted AS (
    INSERT INTO catalog_artifact_ledger_clears AS c (id, clears)
    SELECT 1, 1 WHERE EXISTS (SELECT 1 FROM cleared)
    ON CONFLICT (id) DO UPDATE SET clears = c.clears + 1
  )
  SELECT sha256 FROM cleared
  """

  @doc """
  Clears the ledger of `shas`; returns those that were verified. A call that
  cleared any adds one to `ledger_clears/0`, in the same statement.
  """
  @spec clear_verified([String.t()]) :: [String.t()]
  def clear_verified(shas) do
    %{rows: rows} = Repo.query!(@clear_sql, [shas])
    List.flatten(rows)
  end

  @doc """
  How many `clear_verified/1` calls have cleared a mark. The batch memo
  (`Portal.Precompiled.Batches`) has it in its fingerprint while serving: a
  cleared mark can make a listed file unservable, and the memo re-checks only
  the files it left out.
  """
  @spec ledger_clears() :: non_neg_integer()
  def ledger_clears do
    %{rows: [[n]]} =
      Repo.query!(
        "SELECT coalesce((SELECT clears FROM catalog_artifact_ledger_clears WHERE id = 1), 0)",
        []
      )

    n
  end

  @doc """
  Downloads the object of `sha256` into `dest` with the read connection,
  `{:ok, bytes}` only when the bytes hash to `sha256`; `dest` is gone on every
  error. `opts`: `:max_bytes`, `:timeout_ms`, and `slow_down: true`, which
  turns a 503 into `{:error, {:slow_down, ms}}`.
  """
  @spec fetch(String.t(), Path.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :not_found | :sha_mismatch | term()}
  def fetch(sha256, dest, opts) do
    with {:ok, cfg} <- connection(),
         {:ok, %{bytes: bytes, sha256_computed: computed}} <-
           Client.get(
             Config.read_conn(cfg),
             key(sha256),
             dest,
             Keyword.take(opts, [:max_bytes, :timeout_ms, :slow_down])
           ) do
      if computed == sha256, do: {:ok, bytes}, else: remove(dest, {:error, :sha_mismatch})
    end
  end

  defp connection do
    case Config.config() do
      {:ok, cfg} -> {:ok, cfg}
      _ -> {:error, :off}
    end
  end

  # `dest` is the staging name the caller gave `fetch/3`.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(dest, result) do
    case File.lstat(dest) do
      {:ok, %File.Stat{type: :regular}} -> _ = File.rm(dest)
      _ -> :ok
    end

    result
  end

  @doc """
  Fetches the object of `sha256` into a staging file and stores it with
  `ArtifactStore.put/3`, which checks the sha again and gives the blob a fresh
  mtime. Needs only a configured endpoint, not a level.

  A 503 is waited out (its Retry-After, through `opts[:sleep]`) and the GET
  sent again; the third in a row is `{:error, :slow_down}`, on which the
  caller's run stops.
  """
  @spec restore(String.t(), keyword()) :: :ok | {:error, :slow_down | term()}
  def restore(sha256, opts \\ []) do
    if ArtifactStore.valid_sha256?(sha256),
      do: restore_waiting(sha256, Keyword.get(opts, :sleep, &Process.sleep/1), 1),
      else: {:error, :invalid_sha256}
  end

  defp restore_waiting(sha256, sleep, attempt) do
    case restore_valid(sha256) do
      {:error, {:slow_down, _ms}} when attempt >= @slow_down_attempts ->
        {:error, :slow_down}

      {:error, {:slow_down, ms}} ->
        sleep.(ms)
        restore_waiting(sha256, sleep, attempt + 1)

      other ->
        other
    end
  end

  # The staging path is the store joined with a validated digest and a random suffix.
  # sobelow_skip ["Traversal.FileModule"]
  defp restore_valid(sha256) do
    staged = ArtifactStore.staging_path(sha256)
    File.mkdir_p!(ArtifactStore.path())

    try do
      with :ok <- fetch_staged(sha256, staged),
           {:ok, _stored} <- ArtifactStore.put(sha256, staged) do
        :ok
      end
    after
      remove(staged, :ok)
    end
  end

  # `staged` is the staging path `restore_valid/1` made.
  # sobelow_skip ["Traversal.FileModule"]
  defp fetch_staged(sha256, staged) do
    max_bytes = row_size(sha256) || @fetch_max_bytes
    timeout_ms = 120_000 + div(max_bytes, 1_048_576) * 1_000

    case fetch(sha256, staged, max_bytes: max_bytes, timeout_ms: timeout_ms, slow_down: true) do
      {:ok, _bytes} -> :ok
      {:error, :empty} when sha256 == @empty_sha -> File.write(staged, "")
      {:error, reason} -> {:error, reason}
    end
  end

  defp row_size(sha256) do
    case Repo.query!("SELECT byte_size FROM catalog_artifacts WHERE sha256 = $1", [sha256]) do
      %{rows: [[size]]} when is_integer(size) -> size
      _ -> nil
    end
  end

  @doc """
  Restores every blob with a verified object store copy that is not
  `ArtifactStore.local?/1`: the rollback from eviction, run by hand. Walks the
  verified rows in sha order, one GET at a time paced to `max_rps`, and stops
  starting new ones once its budget is spent, or at the third slow-down in a
  row (`stopped_by_store`). Options: `:budget_ms` (1 h), `:max_rps` (the
  configured one), and for tests `:sleep`.
  """
  @spec restore_missing(keyword()) :: %{
          scanned: non_neg_integer(),
          restored: non_neg_integer(),
          failed: non_neg_integer(),
          stopped_by_budget: boolean(),
          stopped_by_store: boolean()
        }
  def restore_missing(opts \\ []) do
    summary = %{
      scanned: 0,
      restored: 0,
      failed: 0,
      stopped_by_budget: false,
      stopped_by_store: false
    }

    summary =
      case Config.config() do
        {:ok, cfg} ->
          st = %{
            deadline: now() + Keyword.get(opts, :budget_ms, @default_restore_budget_ms),
            max_rps: Keyword.get(opts, :max_rps, cfg.max_rps),
            sleep: Keyword.get(opts, :sleep, &Process.sleep/1)
          }

          restore_from("", summary, st)

        _ ->
          summary
      end

    Logger.info(
      "artifact remote restore: scanned=#{summary.scanned} restored=#{summary.restored} " <>
        "failed=#{summary.failed} stopped_by_budget=#{summary.stopped_by_budget} " <>
        "stopped_by_store=#{summary.stopped_by_store}"
    )

    summary
  end

  defp restore_from(cursor, summary, st) do
    %{rows: rows} =
      Repo.query!(
        "SELECT sha256 FROM catalog_artifacts WHERE remote_verified_at IS NOT NULL " <>
          "AND sha256 > $1 ORDER BY sha256 LIMIT $2",
        [cursor, @restore_batch]
      )

    shas = List.flatten(rows)

    case Enum.reduce_while(shas, summary, &restore_step(&1, &2, st)) do
      %{stopped_by_budget: true} = done -> done
      %{stopped_by_store: true} = done -> done
      next when length(shas) < @restore_batch -> next
      next -> restore_from(List.last(shas), next, st)
    end
  end

  defp restore_step(sha, summary, st) do
    cond do
      now() >= st.deadline ->
        {:halt, %{summary | stopped_by_budget: true}}

      ArtifactStore.local?(sha) ->
        {:cont, %{summary | scanned: summary.scanned + 1}}

      true ->
        started = now()
        result = restore(sha, sleep: st.sleep)
        pace(started, 1, st.max_rps, st.sleep)
        summary = %{summary | scanned: summary.scanned + 1}

        case result do
          :ok ->
            {:cont, %{summary | restored: summary.restored + 1}}

          {:error, :slow_down} ->
            {:halt, %{summary | failed: summary.failed + 1, stopped_by_store: true}}

          {:error, _reason} ->
            {:cont, %{summary | failed: summary.failed + 1}}
        end
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  Deletes the object of `sha256`; absent counts as deleted. Callers clear the
  ledger (`clear_verified/1`) and commit that first.
  """
  @spec delete(Config.t(), String.t()) :: :ok | {:error, term()}
  def delete(%Config{} = cfg, sha256), do: Client.delete(cfg, key(sha256), slow_down: true)

  @doc """
  `delete/2`, a slow-down waited out (its Retry-After, through `sleep`) and the
  DELETE sent again; the third slow-down in a row is `{:error, :slow_down}`,
  on which the caller's run stops.
  """
  @spec delete_waiting(Config.t(), String.t(), (non_neg_integer() -> any())) ::
          :ok | {:error, :slow_down | term()}
  def delete_waiting(%Config{} = cfg, sha256, sleep), do: delete_waiting(cfg, sha256, sleep, 1)

  defp delete_waiting(cfg, sha256, sleep, attempt) do
    case delete(cfg, sha256) do
      {:error, {:slow_down, _ms}} when attempt >= @slow_down_attempts ->
        {:error, :slow_down}

      {:error, {:slow_down, ms}} ->
        sleep.(ms)
        delete_waiting(cfg, sha256, sleep, attempt + 1)

      other ->
        other
    end
  end

  @doc "The writer lock's advisory lock key."
  @spec writer_lock() :: pos_integer()
  def writer_lock, do: @writer_lock

  @doc """
  Runs `fun` while holding the writer lock, `:busy` when another session
  holds it or the lock cannot be reached.

  The lock lives on its own connection linked to the caller, outside the
  pool: a pool checkout has a deadline that would drop the lock mid-run, and
  a run that dies (a crash, an Oban kill) takes the connection and the lock
  with it. The connection never reconnects: a session that dropped has lost
  the lock, so a disconnect kills the connection's pool and, through the
  link, the run. A connection that fails before the lock is taken is
  `:busy`, not a crash. `fun`'s own queries go through the pool as usual.

  `opts[:connection]` overrides the lock connection's options (tests).
  """
  @spec with_writer_lock((-> result), keyword()) :: {:ok, result} | :busy when result: term()
  def with_writer_lock(fun, opts \\ []) do
    case lock(Keyword.get(opts, :connection, [])) do
      {:ok, conn} ->
        Process.put(@lock_held, true)

        try do
          {:ok, fun.()}
        after
          Process.delete(@lock_held)
          unlock(conn)
        end

      :busy ->
        :busy
    end
  end

  @doc """
  Raises unless the calling process runs inside `with_writer_lock/1` and
  outside a database transaction: the guard of every run that DELETEs
  objects, whose ledger clears must commit before each DELETE.
  """
  @spec writer_lock_held!() :: :ok
  def writer_lock_held! do
    cond do
      not Process.get(@lock_held, false) ->
        raise ArgumentError, "run this inside Remote.with_writer_lock/1"

      # A ledger clear must commit before the DELETE it guards.
      Repo.in_transaction?() ->
        raise ArgumentError, "run this outside a database transaction"

      true ->
        :ok
    end
  end

  # `pg_locks` through the pool first, so a busy tick opens no connection;
  # `pg_try_advisory_lock` still decides.
  defp lock(overrides), do: if(held?(), do: :busy, else: take_lock(overrides))

  defp held? do
    %{rows: [[held]]} =
      Repo.query!(
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_locks
          WHERE locktype = 'advisory' AND granted
            AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
            AND classid = $1 AND objid = $2 AND objsubid = 1
        )
        """,
        [Bitwise.bsr(@writer_lock, 32), Bitwise.band(@writer_lock, 0xFFFF_FFFF)]
      )

    held
  end

  # Exits are trapped until the lock is taken: a connection that dies before
  # then is `:busy`; after it, the link kills the run.
  defp take_lock(overrides) do
    trapping = Process.flag(:trap_exit, true)
    {:ok, conn} = Postgrex.start_link(Keyword.merge(lock_connection_opts(), overrides))

    result =
      try do
        Postgrex.query(conn, "SELECT pg_try_advisory_lock($1)", [@writer_lock], timeout: 15_000)
      catch
        :exit, reason -> {:error, {:exit, reason}}
      end

    case result do
      {:ok, %{rows: [[true]]}} ->
        untrap(trapping)
        {:ok, conn}

      {:ok, _} ->
        stop_quietly(conn)
        untrap(trapping)
        :busy

      {:error, error} ->
        Logger.warning("artifact remote: writer lock unreachable: #{describe_error(error)}")
        stop_quietly(conn)
        untrap(trapping)
        :busy
    end
  end

  # Stops the connection and takes its trapped exit, whatever it died of.
  defp stop_quietly(conn) do
    try do
      GenServer.stop(conn)
    catch
      :exit, _ -> :ok
    end

    receive do
      {:EXIT, ^conn, _reason} -> :ok
    after
      5_000 -> :ok
    end
  end

  # Restores the flag, then acts on the exits trapped meanwhile as the
  # untrapped process would have: a non-normal one ends it.
  defp untrap(trapping) do
    Process.flag(:trap_exit, trapping)
    unless trapping, do: rethrow_exits()
  end

  defp rethrow_exits do
    receive do
      {:EXIT, _pid, :normal} -> rethrow_exits()
      {:EXIT, _pid, reason} -> exit(reason)
    after
      0 -> :ok
    end
  end

  defp describe_error(error) when is_exception(error), do: Exception.message(error)
  defp describe_error({:exit, _reason}), do: "the connection exited"

  # An unlock that is not true means the session dropped mid-run.
  defp unlock(conn) do
    case Postgrex.query(conn, "SELECT pg_advisory_unlock($1)", [@writer_lock], timeout: 15_000) do
      {:ok, %{rows: [[true]]}} -> :ok
      _ -> Logger.warning("artifact remote: writer lock lost during the run")
    end

    GenServer.stop(conn)
  end

  @connection_keys ~w(hostname port username password database socket socket_dir ssl ssl_opts
                      socket_options parameters connect_timeout handshake_timeout)a
  # Short keepalives: a vanished client would keep the lock for ~2 h on Linux.
  @keepalive [tcp_keepalives_idle: "60", tcp_keepalives_interval: "10", tcp_keepalives_count: "3"]

  defp lock_connection_opts do
    Repo.config()
    |> Keyword.take(@connection_keys)
    |> Keyword.update(:parameters, @keepalive, &Keyword.merge(&1, @keepalive))
    |> Keyword.put(:pool_size, 1)
    # A reconnected session would no longer hold the lock: a disconnect stops
    # the connection, its pool supervisor does not restart it, and the pool's
    # watcher then kills the pool process, which the link carries to the run.
    |> Keyword.put(:backoff_type, :stop)
    |> Keyword.put(:max_restarts, 0)
  end

  @doc """
  Sleeps out the rest of the time `requests` may take at `max_rps`, counted
  from `started_ms` (`System.monotonic_time(:millisecond)`).
  """
  @spec pace(integer(), pos_integer(), pos_integer(), (non_neg_integer() -> any())) :: :ok
  def pace(started_ms, requests, max_rps, sleep \\ &Process.sleep/1) do
    budget = div(requests * 1000 + max_rps - 1, max_rps)
    wait = budget - (System.monotonic_time(:millisecond) - started_ms)
    if wait > 0, do: sleep.(wait)
    :ok
  end
end
