defmodule NccWorker.Portability.CompiledSources do
  @moduledoc """
  The Elixir sources Mix compiled for a closure dependency, read from
  `<build>/.mix/compile.elixir`: an 11-element tuple whose `sources` map is
  keyed by each file's path relative to the dependency (`"lib/a.ex"`).

  Elixir 1.19.2+ (manifest 29) and 1.20 (35) use that shape. 1.19.0 and 1.19.1
  write 10 elements, which reads as `:error`, so nothing is marked (fail closed).

  The traced compile removes each dependency's build dir first, so the
  manifest names exactly the files that window compiled. A module-body frame
  naming any other file can only come from code compiled under another
  `Env.file`. `NccWorker.Portability.Events` also requires the file in the set
  the trace saw handed to Mix's compiler, so a manifest rewritten later adds
  nothing.

  Read with `NccWorker.Portability.Etf` (no atoms made), from a regular file at
  its real path, at most 16 MiB. Anything else is `:error`. Never raises.
  """

  alias NccWorker.Portability.{Context, Etf}

  @max_bytes 16 * 1024 * 1024

  @doc """
  The compiled sources the manifest under `build` names, as a set of
  relative paths. `build` must be a real path (`Context.build_dir/2`): a
  path through a link reads as `:error`.
  """
  @spec read(String.t()) :: {:ok, MapSet.t(String.t())} | :error
  def read(build) when is_binary(build) do
    path = Path.join([build, ".mix", "compile.elixir"])

    with ^path <- Context.realpath(path),
         {:ok, bytes} <- bounded(path),
         {:ok, {:tuple, [{:int, _vsn}, {:map, _modules}, {:map, sources} | _] = items}} <-
           Etf.decode(bytes),
         11 <- length(items) do
      paths(sources, [])
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def read(_build), do: :error

  # Path is the manifest Mix wrote into the dependency's own build dir.
  # sobelow_skip ["Traversal.FileModule"]
  defp bounded(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes -> File.read(path)
      _ -> :error
    end
  end

  defp paths([], acc), do: {:ok, MapSet.new(acc)}

  defp paths([{{:string, path}, {:tuple, [{:atom, "source"} | _]}} | rest], acc)
       when path != "",
       do: paths(rest, [path | acc])

  defp paths(_other, _acc), do: :error
end
