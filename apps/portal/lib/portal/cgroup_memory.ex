defmodule Portal.CgroupMemory do
  @moduledoc """
  This node's memory against its own cgroup v2 `memory.high`, the point at
  which the kernel throttles the service (systemd's `MemoryHigh=`).

  The cgroup is the `0::<path>` line of `/proc/self/cgroup`. Used memory is
  `anon` of its `memory.stat`, else `memory.current`: page cache counts
  towards `memory.current` too, but the kernel reclaims it before it
  throttles, and a node that serves files sits near the limit on it alone.
  """

  @proc "/proc/self/cgroup"
  @sys "/sys/fs/cgroup"

  @doc """
  `{used, high}` in bytes, `high` `:max` when the cgroup sets no limit, or
  `:unknown` when the files are missing or unreadable (no cgroup v2, not
  Linux). `opts` `:proc` and `:sys` replace the two paths, for tests.
  """
  @spec usage(keyword()) :: {non_neg_integer(), non_neg_integer() | :max} | :unknown
  def usage(opts \\ []) do
    proc = Keyword.get(opts, :proc, @proc)
    sys = Keyword.get(opts, :sys, @sys)

    with {:ok, path} <- cgroup_path(proc),
         dir = Path.join(sys, path),
         {:ok, high} <- read_high(dir),
         {:ok, used} <- read_used(dir) do
      {used, high}
    else
      _ -> :unknown
    end
  end

  @doc """
  Whether used memory is below `fraction` of `memory.high`; true when there is
  no limit or nothing can be read, so a node without cgroup v2 is never held.
  """
  @spec room?(number(), keyword()) :: boolean()
  def room?(fraction, opts \\ []) when is_number(fraction) do
    case usage(opts) do
      {used, high} when is_integer(high) -> used < fraction * high
      _ -> true
    end
  end

  defp cgroup_path(proc) do
    with {:ok, text} <- read(proc),
         "0::" <> path <-
           text |> String.split("\n") |> Enum.find("", &String.starts_with?(&1, "0::")),
         "/" <> _ = path <- String.trim(path) do
      {:ok, path}
    else
      _ -> :error
    end
  end

  defp read_high(dir) do
    case read(Path.join(dir, "memory.high")) do
      {:ok, text} ->
        case String.trim(text) do
          "max" -> {:ok, :max}
          value -> bytes(value)
        end

      error ->
        error
    end
  end

  defp read_used(dir) do
    with {:ok, text} <- read(Path.join(dir, "memory.stat")),
         "anon " <> value <-
           text |> String.split("\n") |> Enum.find("", &String.starts_with?(&1, "anon ")),
         {:ok, anon} <- bytes(value) do
      {:ok, anon}
    else
      _ ->
        with {:ok, text} <- read(Path.join(dir, "memory.current")),
             do: bytes(text)
    end
  end

  defp bytes(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  # Kernel pseudo-files under fixed roots; the cgroup path comes from the kernel too.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, _} -> :error
    end
  end
end
