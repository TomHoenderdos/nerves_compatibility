defmodule Portal.HexRegistry do
  @moduledoc """
  Reads the hex.pm package registry from `repo.hex.pm`.

  The repository, not `/api/packages`: Hex's team asked us not to poll their
  API, while `repo.hex.pm` sits behind a CDN and exists to be polled.

  The protocol is [registry v2][spec]: gzipped, signed protobuf, verified by
  `Compatibility.HexRootKeys` and decoded by `:hex_core`.

  [spec]: https://github.com/hexpm/specifications/blob/main/registry-v2.md

  Both resources are needed: `/names` has each package's last-change timestamp
  but no versions, `/versions` every release but no timestamps. Together they
  describe the whole registry, so a caller diffs it against its own records
  and sees every drift, however old; that keeps `Portal.Workers.UpdateCheck`
  stateless without skipping releases.
  """

  require Logger

  @repo_url "https://repo.hex.pm"
  @max_bytes 16 * 1024 * 1024

  @typedoc "One registry package: the newest version published, and when it last changed."
  @type entry :: %{
          name: String.t(),
          latest_version: String.t(),
          updated_at: DateTime.t() | nil
        }

  @doc """
  Fetch and decode the whole registry.

  These options exist so the decode and join can be exercised against a
  locally built registry. None is passed by anything in the application, and
  the defaults are the real client and hex.pm's own root keys:

    * `:client` - HTTP client module exposing `get/2` (default `Req`).
    * `:max_bytes` - the cap on one response body (default 16 MiB).
    * `:root_keys`, `:root_threshold`, `:min_key_list_version`, `:now` - for
      `Compatibility.HexRootKeys.unpack/5` (default hex.pm's).

  `all_versions: true` adds `versions` (every release, ascending, as
  `/versions` lists them) and `retired` (the retired ones) to each entry, for
  `Portal.Workers.ClosureDrift`, which needs to know what a fresh resolve
  could pick. Without it each entry is just `entry()`.
  """
  @spec snapshot(keyword()) :: {:ok, [entry()]} | {:error, term()}
  def snapshot(opts \\ []) do
    all? = Keyword.get(opts, :all_versions, false)

    with {:ok, names_response} <- fetch("/names", opts),
         {:ok, versions_response} <- fetch("/versions", opts),
         {:ok, names} <- unpack(:names, names_response, opts),
         {:ok, versions} <- unpack(:versions, versions_response, opts) do
      {:ok, join(names, versions, all?)}
    end
  end

  # `compressed: false` and `decode_body: false`: `:hex_core` gunzips the body itself.
  # No redirect (only repo.hex.pm serves it), no retry (the next tick retries).
  defp fetch(path, opts) do
    client = Keyword.get(opts, :client, Req)
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    case client.get("#{@repo_url}#{path}",
           compressed: false,
           decode_body: false,
           receive_timeout: 30_000,
           redirect: false,
           retry: false,
           into: Portal.HexDeps.capped(max_bytes)
         ) do
      {:ok, %{status: 200, body: body} = response}
      when is_binary(body) and byte_size(body) <= max_bytes ->
        {:ok, {body, Map.get(response, :headers, %{})}}

      {:ok, %{status: 200}} ->
        Logger.warning("Hex registry #{path} is over #{max_bytes} bytes")
        {:error, :hex_registry_unavailable}

      {:ok, %{status: status}} ->
        Logger.warning("Hex registry #{path} failed: HTTP #{status}")
        {:error, :hex_registry_unavailable}

      {:error, reason} ->
        Logger.warning("Hex registry #{path} failed: #{inspect(reason)}")
        {:error, :hex_registry_unavailable}
    end
  end

  # A truncated CDN response defers the check to the next tick, never crashes the worker.
  defp unpack(resource, {body, headers}, opts) do
    get = fn path ->
      with {:ok, {key_list, _headers}} <- fetch(path, opts), do: {:ok, key_list}
    end

    case Compatibility.HexRootKeys.unpack(resource, body, headers, get, verify_options(opts)) do
      {:ok, %{packages: packages}} -> {:ok, packages}
      {:error, :key_list_unavailable} -> {:error, :hex_registry_unavailable}
      {:error, reason} -> registry_error(resource, reason)
    end
  end

  defp verify_options(opts),
    do: Keyword.take(opts, [:root_keys, :root_threshold, :min_key_list_version, :now])

  defp registry_error(resource, reason) do
    Logger.warning("Hex registry /#{resource} did not decode: #{inspect(reason)}")
    {:error, :hex_registry_undecodable}
  end

  defp join(names, versions, all?) do
    updated = Map.new(names, &{&1.name, timestamp(&1)})

    Enum.flat_map(versions, fn package ->
      case latest(package) do
        nil ->
          []

        version ->
          entry = %{
            name: package.name,
            latest_version: version,
            updated_at: Map.get(updated, package.name)
          }

          [if(all?, do: put_all_versions(entry, package), else: entry)]
      end
    end)
  end

  defp put_all_versions(entry, %{versions: versions} = package) do
    retired = package |> Map.get(:retired, []) |> MapSet.new()

    retired_versions =
      for {version, index} <- Enum.with_index(versions),
          MapSet.member?(retired, index),
          do: version

    Map.merge(entry, %{versions: versions, retired: retired_versions})
  end

  # `/versions` is ascending, so the last is newest. Retired versions stay in: hex's
  # own `latest_version` counts them.
  defp latest(%{versions: versions}) when is_list(versions), do: List.last(versions)
  defp latest(_package), do: nil

  # Never invent a missing timestamp: callers order by it, and an epoch would jump
  # the package to the front of the queue.
  defp timestamp(%{updated_at: %{seconds: seconds}}) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, datetime} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp timestamp(_package), do: nil
end
