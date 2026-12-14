defmodule NccWorker.Portability.MappedLibs do
  @moduledoc """
  The loaded-library check of the compile-time trace. `erlang:load_nif/2`
  is not call-traceable on OTP 28 and 29, so the tracer instead snapshots
  every shared object mapped into the VM (`/proc/self/maps`) at start and
  again at the end (or after every rebar3 compile).

  `check/3` refuses a library a later snapshot adds,
  `compile-time native library load: <path>`, unless `allowed?` holds for
  it (OTP, Elixir, a native closure dependency's own dirs). Libraries mapped
  at start are the VM's own, so the start snapshot replaces an allowlist.

  Without `/proc/self/maps` (non-Linux) the check is `:unavailable`, which
  the judge makes "portability could not be judged".
  `NCC_TRACE_ALLOW_NO_NIF_CHECK=1` (`waived?/1`) is set only by the test
  helper on macOS; the worker never sets it and the traced VM cannot reach
  it.

  A library loaded and unloaded between two snapshots is not seen; a NIF
  stays loaded while its module is.
  """

  @waiver "NCC_TRACE_ALLOW_NO_NIF_CHECK"
  @refusal "compile-time native library load: "

  @type snapshot :: map() | nil
  @type result :: {:ok, [String.t()]} | {:refuse, String.t()} | :unavailable

  @doc """
  The libraries `later` snapshots add to `start`: `{:ok, allowed}` (sorted)
  when every one is allowed, `{:refuse, reason}` for the first that is not,
  `:unavailable` when any snapshot is missing or has no list, or there is no
  later snapshot at all.
  """
  @spec check(snapshot(), [snapshot()], (String.t() -> boolean())) :: result()
  def check(start, later, allowed?) do
    with {:ok, before} <- libs(start),
         [_ | _] <- later,
         {:ok, lists} <- all_libs(later) do
      added = lists |> Enum.concat() |> Enum.uniq() |> Kernel.--(before) |> Enum.sort()

      case Enum.reject(added, allowed?) do
        [] -> {:ok, added}
        [first | _] -> {:refuse, @refusal <> first}
      end
    else
      _ -> :unavailable
    end
  end

  @doc "Whether `env` (default: this VM's) waives an unavailable check."
  @spec waived?(map()) :: boolean()
  def waived?(env \\ System.get_env()), do: Map.get(env, @waiver) == "1"

  defp all_libs(snapshots) do
    Enum.reduce_while(snapshots, {:ok, []}, fn snapshot, {:ok, acc} ->
      case libs(snapshot) do
        {:ok, list} -> {:cont, {:ok, [list | acc]}}
        :error -> {:halt, :error}
      end
    end)
  end

  @doc "A snapshot's mapped libraries, or `:error` when it has no usable list."
  @spec libs(snapshot()) :: {:ok, [String.t()]} | :error
  def libs(%{"nif_check" => "ok", "mapped_libs" => list}) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: :error
  end

  def libs(_snapshot), do: :error
end
