defmodule Portal.ManifestV3 do
  @moduledoc """
  The converter of the manifest format 3 design (section 3.3): a format-2
  manifest as the format-3 manifest the portal writes from the same rows.
  The client's equivalence suite carries a converter of the same mapping
  (more lenient: it does not refuse unknown keys).

  Each version's lists become one `builds` list, in this order: `builds`,
  `builds_with_inputs`, `builds_closure`, `builds_host_native`, then the
  three lists of `foreign_priv`, of `relocated`, of `deterministic` and of
  `deterministic.foreign_priv`. Every entry of a `builds_closure` list gains
  `"closure_only" => true`; nothing else changes. A key the converter does
  not know raises, so a list can never be lost on the way.

  Temporary: it goes with the format-2 golden (`Portal.ManifestGolden`).
  """

  @lists ~w(builds builds_with_inputs builds_closure)
  @version_keys @lists ++ ~w(builds_host_native foreign_priv relocated deterministic)
  @deterministic_keys @lists ++ ~w(foreign_priv)

  @doc "The format-3 manifest of the format-2 manifest `manifest` (nil for nil)."
  def from_v2(nil), do: nil

  def from_v2(%{"format" => 2, "versions" => versions, "updated_at" => updated_at} = manifest)
      when map_size(manifest) == 3 and is_map(versions) do
    %{
      "format" => 3,
      "versions" =>
        Map.new(versions, fn {v, version} -> {v, %{"builds" => entries(version)}} end),
      "updated_at" => updated_at
    }
  end

  def from_v2(other), do: raise(ArgumentError, "not a format-2 manifest: #{inspect(other)}")

  defp entries(version) do
    known!(version, @version_keys)
    deterministic = Map.get(version, "deterministic") || %{}
    known!(deterministic, @deterministic_keys)

    lists(version) ++
      List.wrap(version["builds_host_native"]) ++
      object_lists(version["foreign_priv"]) ++
      object_lists(version["relocated"]) ++
      lists(deterministic) ++
      object_lists(deterministic["foreign_priv"])
  end

  defp object_lists(nil), do: []

  defp object_lists(object) do
    known!(object, @lists)
    lists(object)
  end

  defp lists(object) do
    List.wrap(object["builds"]) ++
      List.wrap(object["builds_with_inputs"]) ++
      Enum.map(List.wrap(object["builds_closure"]), &closure_only/1)
  end

  defp closure_only(%{"closure_only" => _} = entry),
    do: raise(ArgumentError, "a format-2 entry carries closure_only: #{inspect(entry)}")

  defp closure_only(entry), do: Map.put(entry, "closure_only", true)

  defp known!(object, keys) when is_map(object) do
    case Map.keys(object) -- keys do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown format-2 keys #{inspect(unknown)}"
    end
  end
end
