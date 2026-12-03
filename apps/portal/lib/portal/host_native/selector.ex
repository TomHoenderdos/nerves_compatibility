defmodule Portal.HostNative.Selector do
  @moduledoc """
  The packages `Portal.Workers.HostNativeSweep` builds host-native (B1): each
  package whose newest run declares `rustler_precompiled` or
  `cc_precompiler` as a required dependency (`declared`, the package's own
  dependencies as its build's lock listed them), at the newest stable
  version the catalog has a run of or Hex reported
  (`hex_latest_version`), most downloaded first (`hex_downloads_recent`,
  unknown last, then by name).

  Over-selection costs only builder time: the worker refuses a package
  whose native files are not one checksum-pinned download
  (`NccWorker.HostNative`). A package that only has such a dependency in its
  closure (a dependent of a NIF package) is not selected.
  """

  @downloaders ["rustler_precompiled", "cc_precompiler"]

  @sql """
  WITH newest AS (
    SELECT DISTINCT ON (r.package_id) r.package_id, r.declared
    FROM catalog_runs r
    WHERE r.revoked_at IS NULL
    ORDER BY r.package_id, r.finished_at DESC NULLS LAST, r.inserted_at DESC
  )
  SELECT p.name, p.hex_latest_version, p.hex_downloads_recent,
         array(SELECT DISTINCT r2.version_tested FROM catalog_runs r2
               WHERE r2.package_id = p.id AND r2.revoked_at IS NULL
                 AND r2.version_tested IS NOT NULL)
  FROM newest n
  JOIN catalog_packages p ON p.id = n.package_id
  WHERE EXISTS (
    SELECT 1 FROM unnest(n.declared) d
    WHERE d->>'name' = ANY($1::text[])
      AND coalesce((d->>'optional')::boolean, false) = false
  )
  ORDER BY p.hex_downloads_recent DESC NULLS LAST, p.name
  """

  @type candidate :: %{package: String.t(), version: String.t(), downloads: integer() | nil}

  @doc "Every selected package with the version to build, in build order."
  @spec candidates() :: [candidate()]
  def candidates do
    %{rows: rows} = Portal.Repo.query!(@sql, [@downloaders])

    for [name, hex_latest, downloads, versions] <- rows,
        version = newest_stable([hex_latest | versions || []]),
        version != nil,
        do: %{package: name, version: version, downloads: downloads}
  end

  @doc "The package names a selected package must declare one of."
  @spec downloaders() :: [String.t()]
  def downloaders, do: @downloaders

  defp newest_stable(versions) do
    versions
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(fn v ->
      case Version.parse(v) do
        {:ok, %Version{pre: []} = parsed} -> [{parsed, v}]
        _ -> []
      end
    end)
    |> Enum.max_by(&elem(&1, 0), Version, fn -> nil end)
    |> case do
      {_parsed, v} -> v
      nil -> nil
    end
  end
end
