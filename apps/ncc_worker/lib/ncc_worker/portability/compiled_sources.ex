defmodule NccWorker.Portability.CompiledSources do
  @moduledoc """
  Judge revision 37 (S23 review B1): the Elixir sources Mix compiled for a
  closure dependency, from the manifest its Elixir compiler wrote,
  `<build>/.mix/compile.elixir` (`Mix.Compilers.Elixir`): an 11-element
  tuple `{manifest_vsn, modules, sources, ...}` whose `sources` map is
  keyed by each compiled file's path relative to the dependency (`"lib/a.ex"`),
  each value a `source` record. Elixir 1.19.2 and later write manifest 29
  in that shape and 1.20 writes 35; 1.19.0 and 1.19.1 write manifest 28 as
  10 elements (no `cwd`), which reads as `:error`, so no read is marked
  there (fail closed). The builders run 1.19.3 and 1.20.3.

  `NccWorker.Portability.Events` also requires the file in the set the
  trace saw Mix's compiler handed (`Context`'s `elixir_compiled`, review
  round 2), so a manifest rewritten after the compile adds nothing.

  The traced compile compiles each dependency with
  `Mix.Tasks.Deps.Compile.compile_single(dep, true, _)`, which removes the
  dependency's build dir first, so the manifest names exactly the files that
  window compiled. A module-body frame naming any other file (a tarball
  member Mix never compiles, `priv/forged.ex`) can only come from code that
  compiled under another `Env.file`, whose own read is then not in the trace.

  Read with `NccWorker.Portability.Etf` (no atoms are made), from a regular
  file at its real path, at most 16 MiB. Anything else is `:error`. Never
  raises.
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

  # The manifest Mix wrote into the dependency's own build dir.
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
