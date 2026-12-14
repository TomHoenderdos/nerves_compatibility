defmodule Portal.Catalog.VersionBackfill do
  @max_failures 3
  @concurrency 8
  @budget_ms 120_000
  # A request's own receive and connect timeouts (`default_hex_releases/0`).
  @request_ms 15_000

  @moduledoc """
  Older Hex releases of popular pure packages, for
  `Portal.Catalog.toolchain_backlog/3`: real projects lock older versions,
  and the catalog's own runs are almost always of the newest one.

  The top `top_packages` by recent downloads get their last `top_versions`
  releases, the top `packages` their last `versions`
  (`Portal.Toolchains.version_backfill/0`). Only packages already known to be
  pure qualify (a `host` or `registry_deps` pass, no native components).
  Retired releases and pre-releases do not count.

  This only nominates versions. `Portal.Workers.ToolchainBuild` builds each,
  and the build touches only the precompiled manifests, never a package's
  runs, badge or page.

  Release lists come from `repo.hex.pm` (the CDN, not the API),
  #{@concurrency} at a time, short timeouts, no retry; `Portal.HexDeps` caches
  every answer for an hour, errors included. After #{@max_failures} failed
  answers or #{div(@budget_ms, 1000)} s in all it stops asking and backfills
  what it has; the next daily `Portal.Workers.ToolchainSweep` asks again.
  """

  require Logger

  alias Portal.Catalog

  @doc """
  The `{package, version}` pairs to backfill, most downloaded package first,
  newest release first within a package.

  Options: `:hex_releases` (`(String.t() -> {:ok, [release]} | {:error, term()})`,
  default `releases/2` of `config :portal, :hex_deps` with a short timeout),
  `:tiers` (default `Portal.Toolchains.version_backfill/0`), `:budget_ms`
  (default #{@budget_ms}).
  """
  @spec wanted(keyword()) :: [{String.t(), String.t()}]
  def wanted(opts \\ []) do
    tiers = Keyword.get_lazy(opts, :tiers, &Portal.Toolchains.version_backfill/0)
    hex_releases = Keyword.get_lazy(opts, :hex_releases, &default_hex_releases/0)
    budget = Keyword.get(opts, :budget_ms, @budget_ms)
    deadline = System.monotonic_time(:millisecond) + budget

    tiers
    |> scope()
    |> Catalog.version_backfill_packages()
    |> Enum.map(fn {name, rank} -> {name, versions_for(rank, tiers)} end)
    |> Enum.reject(fn {_name, count} -> count == 0 end)
    |> Task.async_stream(
      fn {name, count} -> {name, count, ask(hex_releases, name, deadline)} end,
      max_concurrency: @concurrency,
      ordered: true,
      timeout: budget + @request_ms,
      on_timeout: :kill_task
    )
    |> Enum.reduce_while({[], 0}, &collect(&1, &2, deadline))
    |> elem(0)
    |> Enum.reverse()
    |> List.flatten()
  end

  defp ask(hex_releases, name, deadline) do
    if System.monotonic_time(:millisecond) < deadline, do: hex_releases.(name), else: :late
  end

  defp collect(result, state, deadline) do
    if late?(result) or System.monotonic_time(:millisecond) >= deadline do
      Logger.warning(
        "Version backfill ran out of its hex.pm time budget; using the releases it has"
      )

      {:halt, state}
    else
      answer(result, state)
    end
  end

  defp late?({:ok, {_name, _count, :late}}), do: true
  defp late?(_result), do: false

  defp answer({:ok, {name, count, {:ok, releases}}}, {acc, failures}),
    do: {:cont, {[Enum.map(last(releases, count), &{name, &1}) | acc], failures}}

  defp answer({:ok, {_name, _count, {:error, :not_found}}}, state), do: {:cont, state}

  defp answer(_unavailable, {acc, failures}) when failures + 1 >= @max_failures,
    do: {:halt, {acc, failures + 1}}

  defp answer(_unavailable, {acc, failures}), do: {:cont, {acc, failures + 1}}

  defp scope(tiers) do
    max(
      tier_scope(tiers.top_packages, tiers.top_versions),
      tier_scope(tiers.packages, tiers.versions)
    )
  end

  defp tier_scope(_packages, 0), do: 0
  defp tier_scope(packages, _versions), do: packages

  defp versions_for(rank, tiers) do
    [
      {tiers.top_packages, tiers.top_versions},
      {tiers.packages, tiers.versions}
    ]
    |> Enum.filter(fn {packages, _versions} -> rank <= packages end)
    |> Enum.map(fn {_packages, versions} -> versions end)
    |> Enum.max(fn -> 0 end)
  end

  defp last(releases, count) do
    releases
    |> Enum.reject(& &1.retired?)
    |> Enum.flat_map(fn release ->
      case Version.parse(release.version) do
        {:ok, %Version{pre: []} = version} -> [{version, release.version}]
        _ -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0), {:desc, Version})
    |> Enum.take(count)
    |> Enum.map(&elem(&1, 1))
  end

  defp default_hex_releases do
    hex_deps = Application.get_env(:portal, :hex_deps, Portal.HexDeps)

    opts = [
      retry: false,
      receive_timeout: 10_000,
      connect_options: [timeout: 5_000],
      negative_cache: true
    ]

    &hex_deps.releases(&1, opts)
  end
end
