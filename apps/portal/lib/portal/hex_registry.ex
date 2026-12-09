defmodule Portal.HexRegistry do
  @moduledoc """
  Reads the hex.pm package registry from `repo.hex.pm`.

  ## Why the repository and not the API

  The obvious way to notice new releases is `GET /api/packages?sort=updated_at`,
  and that is what this started as. Hex's own team asked us not to: the API is
  served from their application, while `repo.hex.pm` sits behind a CDN and
  exists precisely to be polled. Two requests here replace a paged walk of the
  API and cost hex.pm nothing.

  The protocol is [registry v2][spec]. Each resource is a gzipped, signed
  protobuf; `Compatibility.HexRootKeys` verifies it with hex.pm's root keys
  and its signed key lists, and `:hex_core` decodes it, so nothing here
  parses protobuf by hand.

  [spec]: https://github.com/hexpm/specifications/blob/main/registry-v2.md

  ## Why both resources

  Neither one answers the question on its own:

    * `/names` gives every package name and the timestamp it last changed --
      which is how we order work, but it carries no versions.
    * `/versions` gives every released version of every package -- which is how
      we learn the latest one, but it carries no timestamps.

  Joining them yields the whole registry in the shape the update check wants.
  About 360 KB each at the time of writing, for ~22,000 packages, with a
  one-hour `cache-control` that matches the hourly schedule.

  ## Whole registry, not a window

  Because one request describes every package, there is no cutoff to choose and
  no state to keep. A caller diffs the registry against its own records and sees
  everything that has drifted, however long ago it moved -- not just what
  changed since some watermark. That is what lets `Portal.Workers.UpdateCheck`
  be stateless without silently skipping releases.
  """

  require Logger

  @repo_url "https://repo.hex.pm"
  # `/names` and `/versions` are about 360 KB each, gzipped.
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

  # `compressed: false` and `decode_body: false` are both load-bearing. A
  # registry resource is gzip *content* that `:hex_core` expects to gunzip
  # itself; if Req advertises gzip and the CDN answers with a
  # `content-encoding` header, Req unwraps it first and the decode below fails
  # on a body that is already valid protobuf.
  #
  # Every request, the key lists' included, follows no redirect (only
  # repo.hex.pm serves the registry), is not retried (a failure waits for
  # the next tick) and is capped while it streams in (`Portal.HexDeps.capped/1`),
  # and again here for a client that ignores `:into`.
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

  # The key lists come through `fetch/2` too, with the same request. A
  # failed fetch of them is reported as unavailable; any other refusal, a
  # body that is not gzip included, as undecodable, so a truncated CDN
  # response defers the check to the next tick rather than crashing the
  # worker.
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

  # `retired` is a list of indexes into `versions` in the protobuf.
  defp put_all_versions(entry, %{versions: versions} = package) do
    retired = package |> Map.get(:retired, []) |> MapSet.new()

    retired_versions =
      for {version, index} <- Enum.with_index(versions),
          MapSet.member?(retired, index),
          do: version

    Map.merge(entry, %{versions: versions, retired: retired_versions})
  end

  # `/versions` lists a package's releases in ascending semver order -- verified
  # against the live registry, where none of ~22,000 packages was out of order --
  # so the last entry is the newest.
  #
  # Retired versions are left in. They are still published releases, and hex's
  # own `latest_version` counts them, so dropping them here would make our
  # comparison disagree with the value we store. A retired version we do pick up
  # still resolves through `Portal.HexPm` before anything is built.
  defp latest(%{versions: versions}) when is_list(versions), do: List.last(versions)
  defp latest(_package), do: nil

  # `updated_at` is `optional` in the protobuf. Every package carries one today,
  # but a missing one must not be invented: callers order by this field, and a
  # fabricated epoch timestamp would jump the package to the front of the queue.
  # `nil` says "unknown" and lets the caller decide.
  defp timestamp(%{updated_at: %{seconds: seconds}}) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, datetime} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp timestamp(_package), do: nil
end
