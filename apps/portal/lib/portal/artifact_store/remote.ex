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
  """

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.BuildCache.L2.Client
  alias Portal.Precompiled.Content
  alias Portal.Repo

  require Logger

  @writer_lock 7_431_002_917
  @stream_over 8 * 1024 * 1024
  @head_attempts 3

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
  ms}}`, not retried here. A HEAD that finds nothing is asked again, 1 s apart,
  three times in all. Test hooks: `opts[:before_head]` runs between the PUT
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
        sleep.(1_000)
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

  @doc "Clears the ledger of `shas`; returns those that were verified."
  @spec clear_verified([String.t()]) :: [String.t()]
  def clear_verified(shas) do
    %{rows: rows} =
      Repo.query!(
        "UPDATE catalog_artifacts SET remote_verified_at = NULL " <>
          "WHERE sha256 = ANY($1) AND remote_verified_at IS NOT NULL RETURNING sha256",
        [shas]
      )

    List.flatten(rows)
  end

  @doc """
  Downloads the object of `sha256` into `dest` with the read connection,
  `{:ok, bytes}` only when the bytes hash to `sha256`; `dest` is gone on every
  error. `opts`: `:max_bytes`, `:timeout_ms`.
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
             Keyword.take(opts, [:max_bytes, :timeout_ms])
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
  Deletes the object of `sha256`; absent counts as deleted. Callers clear the
  ledger (`clear_verified/1`) and commit that first.
  """
  @spec delete(Config.t(), String.t()) :: :ok | {:error, term()}
  def delete(%Config{} = cfg, sha256), do: Client.delete(cfg, key(sha256), slow_down: true)

  @doc "The writer lock's advisory lock key."
  @spec writer_lock() :: pos_integer()
  def writer_lock, do: @writer_lock

  @doc """
  Runs `fun` while holding the writer lock, `:busy` when another session
  holds it or the lock cannot be reached.

  The lock lives on its own connection linked to the caller, outside the
  pool: a pool checkout has a deadline that would drop the lock mid-run, and
  a run that dies (a crash, an Oban kill) takes the connection and the lock
  with it. `fun`'s own queries go through the pool as usual.
  """
  @spec with_writer_lock((-> result)) :: {:ok, result} | :busy when result: term()
  def with_writer_lock(fun) do
    case lock() do
      {:ok, conn} ->
        try do
          {:ok, fun.()}
        after
          unlock(conn)
        end

      :busy ->
        :busy
    end
  end

  # `pg_locks` through the pool first, so a busy tick opens no connection;
  # `pg_try_advisory_lock` still decides.
  defp lock, do: if(held?(), do: :busy, else: take_lock())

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

  defp take_lock do
    {:ok, conn} = Postgrex.start_link(lock_connection_opts())

    case Postgrex.query(conn, "SELECT pg_try_advisory_lock($1)", [@writer_lock], timeout: 15_000) do
      {:ok, %{rows: [[true]]}} ->
        {:ok, conn}

      {:ok, _} ->
        GenServer.stop(conn)
        :busy

      {:error, error} ->
        Logger.warning("artifact remote: writer lock unreachable: #{Exception.message(error)}")
        GenServer.stop(conn)
        :busy
    end
  end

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
