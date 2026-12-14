defmodule PortalWeb.WebAuthnSession do
  @moduledoc """
  Holds a `Wax.Challenge` between the two halves of a WebAuthn ceremony.

  The challenge lives in a node-local ETS table keyed by a random 16-byte id;
  only that id goes into the signed session. `take/2` uses `:ets.take/2`, so a
  challenge is single-use whoever presents it and whatever cookie they carry.

  Not the session itself: under `store: :cookie` a `delete_session/2` is only
  advisory, so a copied pre-verify cookie could replay the challenge. Synced
  passkeys report a sign count of zero forever
  (`Portal.Accounts.WebAuthn.check_sign_count/2`), so single use of the
  challenge is their only replay defence. It also keeps the cookie small.

  Constraint: a ceremony must begin and end on the same node. With more than
  one portal instance, the fix is a shared store, not a longer TTL.
  """

  use GenServer

  import Plug.Conn

  @table __MODULE__

  # Matches `timeout: 300` in `Portal.Accounts.WebAuthn.opts/1`.
  @ttl_seconds 300

  # Abandoned ceremonies are common and never call `take/2`, so reap them.
  @sweep_interval_ms :timer.seconds(60)

  @doc """
  Stashes `challenge` and puts only its id in the session under `key`.

  A challenge already stashed under `key` is dropped, so clicking the sign-in
  button twice leaves one row rather than two.
  """
  @spec put(Plug.Conn.t(), atom(), Wax.Challenge.t()) :: Plug.Conn.t()
  def put(conn, key, %Wax.Challenge{} = challenge) do
    discard(get_session(conn, key))

    id = :crypto.strong_rand_bytes(16)
    :ets.insert(@table, {id, challenge, System.system_time(:second)})

    put_session(conn, key, id)
  end

  @doc """
  Consumes the challenge stashed under `key`.

  Always clears the session key and always deletes the stored row, whether or
  not the challenge was still valid. The returned conn is the one the caller
  must carry forward.
  """
  @spec take(Plug.Conn.t(), atom()) ::
          {:ok, Wax.Challenge.t(), Plug.Conn.t()} | {:error, Plug.Conn.t()}
  def take(conn, key) do
    id = get_session(conn, key)
    conn = delete_session(conn, key)

    case id && :ets.take(@table, id) do
      [{^id, %Wax.Challenge{} = challenge, at}] when is_integer(at) ->
        # A clock stepped back must not leave a future-dated row valid forever.
        elapsed = System.system_time(:second) - at

        if elapsed >= 0 and elapsed <= @ttl_seconds do
          {:ok, challenge, conn}
        else
          {:error, conn}
        end

      _ ->
        {:error, conn}
    end
  end

  @doc false
  @spec table() :: atom()
  def table, do: @table

  @doc false
  @spec ttl_seconds() :: pos_integer()
  def ttl_seconds, do: @ttl_seconds

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    # `:public`: this process owns and sweeps the table, never serialises access.
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = System.system_time(:second) - @ttl_seconds
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)

  defp discard(id) when is_binary(id), do: :ets.delete(@table, id)
  defp discard(_), do: :ok
end
