defmodule Portal.Catalog.Cache do
  @moduledoc """
  Short-lived memo for the catalog's derived aggregates (dashboard, stats,
  failure clusters). Each is a query over every package, and a LiveView mounts
  twice per page view, so recomputing per mount buys nothing: the numbers only
  change when a build lands.

  A TTL rather than invalidation on ingest: ingest runs on build hosts with no
  distribution to the web host, so a broadcast would never arrive. Bounded
  staleness is fine for build results.

  * A fresh entry is read straight from ETS, with no GenServer call.
  * A stale entry is served at once and refreshed in the background.
  * Concurrent callers for one key share one computation: each holds a
    database connection, so a stampede turns a slow page into an outage.
  * `ttl_ms: 0` (the test environment) calls straight through.

  A computation that raises is not cached; it is re-raised in each waiting
  caller and this process stays alive.
  """

  use GenServer

  require Logger

  @table __MODULE__

  # Long enough for a burst of visitors to share one computation, short enough
  # that a new build shows up soon.
  @default_ttl_ms :timer.seconds(60)

  @doc """
  Return the cached value for `key`, computing it with `fun` when needed.

  `fun` must be a 0-arity function returning the value to cache. It may run in
  a different process than the caller, so it must not depend on caller process
  state (it must not, for example, rely on an Ecto sandbox connection owned by
  the calling test process -- which is the other reason the test environment
  sets `ttl_ms: 0`).
  """
  @spec fetch(term(), (-> value)) :: value when value: term()
  def fetch(key, fun) when is_function(fun, 0) do
    case ttl_ms() do
      0 ->
        fun.()

      ttl ->
        case lookup(key) do
          {:fresh, value} ->
            value

          {:stale, value} ->
            GenServer.cast(__MODULE__, {:refresh, key, fun, ttl})
            value

          :miss ->
            unwrap(call_refresh(key, fun, ttl))

          # A release `eval` starts the repo but not this process: compute, don't crash.
          :no_table ->
            fun.()
        end
    end
  end

  defp call_refresh(key, fun, ttl) do
    GenServer.call(__MODULE__, {:fetch, key, fun, ttl}, :infinity)
  catch
    # Racing a shutdown. Catch around the call only, or a `:noproc` raised by
    # the computation would run it twice.
    :exit, {:noproc, _} -> {:ok, fun.()}
    :exit, {:normal, _} -> {:ok, fun.()}
  end

  @doc "Drop every entry. Exposed for tests and for `bin/portal rpc`."
  def flush, do: GenServer.call(__MODULE__, :flush)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{inflight: %{}}}
  end

  @impl true
  def handle_call({:fetch, key, fun, ttl}, from, state) do
    # Another caller may have stored a value since this caller's miss.
    case lookup(key) do
      {:fresh, value} -> {:reply, {:ok, value}, state}
      _ -> {:noreply, start_or_join(state, key, fun, ttl, from)}
    end
  end

  @impl true
  def handle_call(:flush, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:refresh, key, fun, ttl}, state) do
    {:noreply, start_or_join(state, key, fun, ttl, nil)}
  end

  @impl true
  def handle_info({:result, pid, outcome}, state) do
    case pop_inflight(state, pid) do
      {nil, state} ->
        {:noreply, state}

      {{key, ttl, waiters, mon}, state} ->
        Process.demonitor(mon, [:flush])

        case outcome do
          {:ok, value} ->
            store(key, value, ttl)
            reply_all(waiters, {:ok, value})

          {:raised, kind, reason, stacktrace} ->
            Logger.warning("catalog cache refresh for #{inspect(key)} failed: #{inspect(reason)}")
            reply_all(waiters, {:raised, kind, reason, stacktrace})
        end

        {:noreply, state}
    end
  end

  # Killed without reporting: fail the waiters so they do not hang.
  @impl true
  def handle_info({:DOWN, _mon, :process, pid, reason}, state) do
    case pop_inflight(state, pid) do
      {nil, state} ->
        {:noreply, state}

      {{key, _ttl, waiters, _mon}, state} ->
        Logger.warning("catalog cache refresh for #{inspect(key)} died: #{inspect(reason)}")
        reply_all(waiters, {:raised, :exit, reason, []})
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  defp start_or_join(state, key, fun, ttl, from) do
    case Enum.find(state.inflight, fn {_pid, {k, _ttl, _waiters, _mon}} -> k == key end) do
      {pid, {^key, ttl0, waiters, mon}} ->
        put_in(state.inflight[pid], {key, ttl0, add_waiter(waiters, from), mon})

      nil ->
        parent = self()

        # Not `Task.async`: a linked task killed from outside would take the
        # table down with it.
        {pid, mon} =
          spawn_monitor(fn ->
            outcome =
              try do
                {:ok, fun.()}
              catch
                kind, reason -> {:raised, kind, reason, __STACKTRACE__}
              end

            send(parent, {:result, self(), outcome})
          end)

        put_in(state.inflight[pid], {key, ttl, add_waiter([], from), mon})
    end
  end

  defp add_waiter(waiters, nil), do: waiters
  defp add_waiter(waiters, from), do: [from | waiters]

  defp pop_inflight(state, pid) do
    {entry, inflight} = Map.pop(state.inflight, pid)
    {entry, %{state | inflight: inflight}}
  end

  defp reply_all(waiters, outcome), do: Enum.each(waiters, &GenServer.reply(&1, outcome))

  defp unwrap({:ok, value}), do: value
  defp unwrap({:raised, kind, reason, stacktrace}), do: :erlang.raise(kind, reason, stacktrace)

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, value, fresh_until}] ->
        if now() < fresh_until, do: {:fresh, value}, else: {:stale, value}

      [] ->
        :miss
    end
  rescue
    # Rescued here, not around the fetch, so a computation's ArgumentError is not re-run.
    ArgumentError -> :no_table
  end

  defp store(key, value, ttl), do: :ets.insert(@table, {key, value, now() + ttl})

  defp now, do: System.monotonic_time(:millisecond)

  defp ttl_ms do
    :portal
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:ttl_ms, @default_ttl_ms)
  end
end
