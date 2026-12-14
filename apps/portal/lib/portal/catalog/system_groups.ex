defmodule Portal.Catalog.SystemGroups do
  @moduledoc """
  Firmware targets split by the `nerves_system_br` their systems' newest
  releases want.

  A run resolves one `mix.lock`, which holds one `nerves_system_br`. When the
  systems' newest releases want different ones, Hex keeps one system's newest
  release and holds the others back. A run per group gets every target its
  newest release.

  A system's newest release is its newest stable, unretired one whose `nerves`
  requirement accepts the worker's Nerves (`Compatibility.Nerves.buildable?/1`);
  its group is that release's `nerves_system_br` requirement. A system with no
  such answer goes with the others it cannot place.
  """

  @doc """
  `systems` (system package names) in groups, each sorted, the largest
  first (then by its first name). `releases` answers like
  `Portal.HexDeps.releases/1`.
  """
  @spec split([String.t()], (String.t() -> {:ok, [map()]} | {:error, term()})) ::
          [[String.t()]]
  def split(systems, releases) do
    systems
    |> Enum.uniq()
    |> Enum.group_by(&br(&1, releases))
    |> Enum.map(fn {_br, group} -> Enum.sort(group) end)
    |> Enum.sort_by(&{-length(&1), hd(&1)})
  end

  defp br(system, releases) do
    with {:ok, list} when is_list(list) <- releases.(system),
         %{deps: deps} <- newest(list) do
      Enum.find_value(deps, &(&1.package == "nerves_system_br" && &1.requirement))
    else
      _ -> nil
    end
  end

  defp newest(releases) do
    releases
    |> Enum.filter(&buildable?/1)
    |> Enum.max_by(&Version.parse!(&1.version), Version, fn -> nil end)
  end

  defp buildable?(%{version: version, deps: deps} = release) when is_list(deps) do
    stable?(version) and not Map.get(release, :retired?, false) and
      Enum.any?(
        deps,
        &(&1.package == "nerves" and Compatibility.Nerves.buildable?(&1.requirement))
      )
  end

  defp buildable?(_release), do: false

  defp stable?(version) do
    match?({:ok, %Version{pre: []}}, Version.parse(to_string(version)))
  end
end
