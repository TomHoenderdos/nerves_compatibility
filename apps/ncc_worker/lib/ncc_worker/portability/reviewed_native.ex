defmodule NccWorker.Portability.ReviewedNative do
  @moduledoc """
  The natively built package releases whose static native heuristics
  (native source dirs, build files, native tool names in `mix.exs`, rebar
  `port_specs`/`port_env`) a clean trace may clear. Each is pinned by its
  outer checksum (the Hex tarball sha256) with its reviewed `deps`.

  Letting any package's clean trace clear them is parked on purpose: a
  crafted package has channels the trace does not see (Mix internals named
  at run time, a `:persistent_term` stash, Mix's project cache). A pinned,
  reviewed release is never that attacker.

  `NccWorker.Portability` also requires that the trace's closure is exactly
  the release and its reviewed deps, that its `mix.exs` module is the one
  Mix compiled (`ReviewedHostReads.compiled_once?/3`), and that no package
  code changed Mix or the compiler or left code running before its window
  closed. `NccWorker.BuildSelection.static_rules/4` checks the tarball
  against the same list.

  The reviews:

    * file_system (the releases `ReviewedHostReads` pins): `c_src/mac/*` is
      built by its `compile.file_system` alias only on darwin, with `clang`;
      elsewhere the alias returns `:ok`. Its `os_type` input stays, so a
      darwin client misses, and a darwin builder runs `clang`, which the
      trace refuses. The review clears only the static `c_src` heuristic.
    * zoneinfo 0.1.9: `elixir_make` is a compiler only for `:dev`/`:test`;
      Mix compiles a dependency in `:prod`, so no native step runs.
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
