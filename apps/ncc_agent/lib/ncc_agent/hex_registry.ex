defmodule NccAgent.HexRegistry do
  @moduledoc """
  The outer checksums the signed Hex registry lists, for
  `NccAgent.HexCache.promote/3`: the same source and rules as the portal's
  `Portal.HexDeps.outer_checksum/3`.

  The per-package resource `repo.hex.pm/packages/<name>` is a gzipped,
  signed protobuf; `Compatibility.HexRootKeys` verifies it with hex.pm's
  root keys and signed key lists (fetched the same way, and kept per node),
  and `:hex_core` decodes it. It is what Hex itself checks a tarball against, it comes
  from the CDN rather than the rate-limited API, and one fetch answers every
  version of a package. Answers are kept for an hour per package in a
  node-wide table (`create_table/0`, from `NccAgent.Application`); errors
  never are. Each answer carries the key list generation read before it was
  fetched (`Compatibility.HexRootKeys.generation/1`), and one of an older
  generation is a miss, so a key that hex.pm's key lists revoke drops what
  was verified under it. A version the kept answer lacks is asked about once more, since it may be
  newer than the hour.
  """

  require Logger

  @repo_url "https://repo.hex.pm"
  @table __MODULE__
  @ttl_seconds 3600
  # The largest package resource on the registry is a few hundred KiB.
  @max_bytes 8 * 1024 * 1024

  @type error :: :unknown_release | :hex_registry_unavailable

  @doc "Creates the cache table. The calling process owns it."
  @spec create_table() :: :ok
  def create_table do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

  @doc "Empties the cache. For tests."
  @spec flush() :: :ok
  def flush do
    create_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc """
  `{:ok, checksum}` (lowercase hex) for `name` at `version`;
  `{:error, :unknown_release}` for a package or release the registry does not
  list or lists without an outer checksum; `{:error, :hex_registry_unavailable}`
  for a rate limit, an outage, a transport error or a resource that does not
  verify. `name` must already be a valid Hex name
  (`Compatibility.HexCache.pair/1`). Options `:client` (default `Req`),
  `:root_keys`, `:root_threshold`, `:min_key_list_version` and `:now`
  (default hex.pm's root keys) are for tests.
  """
  @spec outer_checksum(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, error()}
  def outer_checksum(name, version, opts \\ []) do
    generation = Compatibility.HexRootKeys.generation(verify_opts(opts))

    with :miss <- cached(name, version, generation),
         {:ok, versions} <- fetch(name, opts) do
      store(name, versions, generation)

      case Map.fetch(versions, version) do
        {:ok, checksum} when is_binary(checksum) -> {:ok, checksum}
        _ -> {:error, :unknown_release}
      end
    else
      {:hit, checksum} when is_binary(checksum) -> {:ok, checksum}
      {:hit, nil} -> {:error, :unknown_release}
      {:error, _} = error -> error
    end
  end

  defp cached(name, version, generation) do
    now = System.system_time(:second)

    case :ets.lookup(@table, name) do
      [{^name, versions, expires_at, ^generation}]
      when expires_at > now and is_map_key(versions, version) ->
        {:hit, Map.fetch!(versions, version)}

      _ ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  # Expired rows go on every store, so the table holds at most an hour of
  # packages however long the agent runs.
  defp store(name, versions, generation) do
    now = System.system_time(:second)
    :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}])
    :ets.insert(@table, {name, versions, now + @ttl_seconds, generation})
  rescue
    ArgumentError -> false
  end

  # Fails fast: each request stays inside
  # `Compatibility.HexCache.lookup_timeout_ms/0`, and the key lists add at
  # most two (`Compatibility.HexCache.max_overrun_ms/0` counts them). The
  # slot stays busy while promotion runs.
  defp fetch(name, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    case request("/packages/#{name}", opts) do
      {:ok, %{status: 200, body: body} = response}
      when is_binary(body) and byte_size(body) <= max_bytes ->
        unpack(name, body, Map.get(response, :headers, %{}), opts)

      {:ok, %{status: 200}} ->
        unavailable(name, "over #{max_bytes} bytes")

      {:ok, %{status: status}} when status in [403, 404] ->
        {:error, :unknown_release}

      {:ok, %{status: status}} ->
        unavailable(name, "HTTP #{status}")

      {:error, reason} ->
        unavailable(name, inspect(reason))
    end
  end

  # `compressed: false`, `decode_body: false`: `:hex_core` gunzips itself.
  # No redirect: the resource is served from repo.hex.pm and nowhere else.
  # The body is capped while it streams in, and again by the callers for a
  # client that ignores `:into`.
  defp request(path, opts) do
    client = Keyword.get(opts, :client, Req)
    half = div(Compatibility.HexCache.lookup_timeout_ms(), 2)
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    client.get("#{@repo_url}#{path}",
      compressed: false,
      decode_body: false,
      retry: false,
      redirect: false,
      receive_timeout: half,
      connect_options: [timeout: half],
      into: capped(max_bytes)
    )
  end

  # hex.pm's key lists, for `Compatibility.HexRootKeys`: the same request
  # and cap as the package resource.
  defp key_list(path, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    case request(path, opts) do
      {:ok, %{status: 200, body: body}} when is_binary(body) and byte_size(body) <= max_bytes ->
        {:ok, body}

      other ->
        Logger.warning("Hex registry #{path}: #{inspect(other, limit: 5)}")
        {:error, :hex_registry_unavailable}
    end
  end

  defp capped(max_bytes) do
    fn {:data, data}, {req, resp} ->
      body = if is_binary(resp.body), do: resp.body <> data, else: data

      if byte_size(body) > max_bytes,
        do: {:halt, {req, %{resp | body: :too_large}}},
        else: {:cont, {req, %{resp | body: body}}}
    end
  end

  # Every refusal, a failed fetch of the key lists included, is "ask later".
  defp unpack(name, body, headers, opts) do
    get = &key_list(&1, opts)

    case Compatibility.HexRootKeys.unpack({:package, name}, body, headers, get, verify_opts(opts)) do
      {:ok, %{releases: releases}} ->
        {:ok, Map.new(releases, &{&1.version, hex(Map.get(&1, :outer_checksum))})}

      {:error, reason} ->
        unavailable(name, inspect(reason))
    end
  end

  defp verify_opts(opts),
    do: Keyword.take(opts, [:root_keys, :root_threshold, :min_key_list_version, :now])

  defp hex(<<_::256>> = bytes), do: Base.encode16(bytes, case: :lower)
  defp hex(_other), do: nil

  defp unavailable(name, why) do
    Logger.warning("Hex registry /packages/#{name}: #{why}")
    {:error, :hex_registry_unavailable}
  end
end
