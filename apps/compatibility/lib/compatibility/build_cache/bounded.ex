defmodule Compatibility.BuildCache.Bounded do
  @moduledoc """
  Runs a function over untrusted input in its own process, bounded in time
  and heap, so the input cannot take the caller or the node down.

  The process is unlinked and monitored: a crash or kill reaches the caller
  only as `:DOWN`. The `:max_heap_size` cap (`kill: true`) stops
  `:erl_tar.table/2` from building a huge member list out of a header flood.
  It does not count off-heap binaries, so a single huge member is bounded by
  `Compatibility.BuildCache.Tarball` (gzip pre-scan and table-sum check), not here.

  On a timeout the process is dead and the caller's mailbox clean when
  `run/2` returns. A raise, throw or exit becomes `{:error, {:exception, message}}`.
  """

  @default_max_heap_bytes 512 * 1024 * 1024

  @spec default_max_heap_bytes() :: pos_integer()
  def default_max_heap_bytes, do: @default_max_heap_bytes

  @doc """
  Runs `fun` in a fresh unlinked process. Options: `:timeout_ms` (required)
  and `:max_heap_bytes` (default 512 MiB).
  """
  @spec run((-> term()), keyword()) ::
          {:ok, term()}
          | {:error, :timeout | :killed | {:exit, term()} | {:exception, String.t()}}
  def run(fun, opts) when is_function(fun, 0) do
    timeout = max(Keyword.fetch!(opts, :timeout_ms), 0)

    heap_words =
      div(
        Keyword.get(opts, :max_heap_bytes, @default_max_heap_bytes),
        :erlang.system_info(:wordsize)
      )

    parent = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{size: heap_words, kill: true, error_logger: true})
        send(parent, {ref, guarded(fun)})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, :killed} ->
        {:error, :killed}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:exit, reason}}
    after
      timeout ->
        Process.exit(pid, :kill)

        # After `:DOWN` nothing more can arrive; flush a result sent just
        # before the kill.
        receive do
          {:DOWN, ^monitor, :process, ^pid, _} -> :ok
        after
          5_000 -> Process.demonitor(monitor, [:flush])
        end

        receive do
          {^ref, _late} -> :ok
        after
          0 -> :ok
        end

        {:error, :timeout}
    end
  end

  defp guarded(fun) do
    {:ok, fun.()}
  catch
    kind, reason ->
      {:error, {:exception, Exception.format_banner(kind, reason) |> String.slice(0, 500)}}
  end
end
