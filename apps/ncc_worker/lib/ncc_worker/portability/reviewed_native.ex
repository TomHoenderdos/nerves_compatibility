defmodule NccWorker.Portability.ReviewedNative do
  @moduledoc """
  Design S24 A2 as ruled after fix round 1: the natively built package
  releases whose static native heuristics (native source dirs, native build
  files, native tool names in `mix.exs`, rebar `port_specs`/`port_env`) a
  clean trace may clear. Only these, each pinned by its outer checksum (the
  sha256 of the Hex tarball, as the lock pins it), with the dependencies its
  build has (`deps`, none for both). General A2, where any package's clean
  trace overruled them, is parked: four review rounds showed channels a
  crafted package can use that the trace does not see (Mix internals named
  at run time, a `:persistent_term` stash from a helper, Mix's project
  cache). A reviewed release's code is pinned, so it is never that attacker.

  `NccWorker.Portability` requires, besides its `native_clean` conditions,
  that the package under test is such a release, that the trace's closure is
  exactly the release and its reviewed dependencies, that its `mix.exs`
  module is the one Mix compiled (`ReviewedHostReads.compiled_once?/3`) and
  that no package code changed Mix or the compiler, compiled, loaded or left
  code to run before its window closed (and the trace's end line lists no
  `foreign_loads` and names Mix's state table as the one the tracer
  patterned; round 4: no compiler hook written or in force and no package
  process alive at a window open or close up to it). `NccWorker.BuildSelection.static_rules/4` checks the tarball it
  judges against the same list before it clears anything.

  The reviews:

    * file_system 0.1.5, 0.2.10, 1.0.0, 1.0.1, 1.1.0 and 1.1.1 (the
      releases `ReviewedHostReads` pins): `c_src/mac/*` is built only by its
      `compile.file_system` alias, and only on darwin (`case :os.type() do
      {:unix, :darwin} -> compile_mac()`), with `clang` into its own
      `priv/mac_listener`; elsewhere the alias returns `:ok`. Its `lib/` reads
      the OS only inside function bodies. Its build keeps its own `os_type`
      input with the name (the read is the package's own), so a darwin
      client misses and compiles it, building `mac_listener` itself; a
      darwin builder runs `clang`, which the trace refuses. The review
      clears only the static `c_src` heuristic; it drops no read.
    * zoneinfo 0.1.9: `elixir_make` is a dependency only for `:dev` and
      `:test` and a compiler only for those envs (`compilers(Mix.env())`);
      the Makefile is not in the package. Mix compiles a dependency in
      `:prod` (the `dep_env` input a client compares), so its build runs
      `Mix.compilers()` alone and no native step.
  """

  alias NccWorker.Portability.ReviewedHostReads

  @zoneinfo %{
    version: "0.1.9",
    checksum: "8bc3266afe79ab668de4fb2a7f182152c90f610bdd8519528e8ea1af70e0dea8",
    module: "Elixir.Zoneinfo.MixProject"
  }

  @doc "The reviewed releases, `%{app => %{deps: [app], releases: [%{version, checksum, module}]}}`."
  @spec reviewed() :: %{String.t() => map()}
  def reviewed do
    %{
      "file_system" => %{
        deps: [],
        releases:
          for(
            release <- ReviewedHostReads.releases("file_system"),
            do: Map.take(release, [:version, :checksum, :module])
          )
      },
      "zoneinfo" => %{deps: [], releases: [@zoneinfo]}
    }
  end

  @doc """
  The reviewed release of `app` its locked release (`%{name, version,
  checksum}`) is, with the reviewed `deps`; nil for none. `table` replaces
  the reviews (tests).
  """
  @spec release(String.t(), map() | nil, map() | nil) :: map() | nil
  def release(app, locked, table \\ nil)

  def release(app, %{name: app, version: version, checksum: sum}, table) do
    with %{releases: releases} = entry <- Map.get(table || reviewed(), app),
         %{} = release <-
           Enum.find(releases, &match?(%{version: ^version, checksum: ^sum}, &1)) do
      Map.put(release, :deps, Map.get(entry, :deps, []))
    else
      _ -> nil
    end
  end

  def release(_app, _locked, _table), do: nil

  @doc """
  Whether `bytes`, a Hex tarball the static rule judges `package` by, is a
  reviewed release of it: its sha256 is one of the reviewed outer checksums.
  """
  @spec tarball?(String.t(), binary() | nil, map() | nil) :: boolean()
  def tarball?(package, bytes, table \\ nil)

  def tarball?(package, bytes, table) when is_binary(package) and is_binary(bytes) do
    sum = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    case Map.get(table || reviewed(), package) do
      %{releases: releases} -> Enum.any?(releases, &(&1.checksum == sum))
      _ -> false
    end
  end

  def tarball?(_package, _bytes, _table), do: false
end
