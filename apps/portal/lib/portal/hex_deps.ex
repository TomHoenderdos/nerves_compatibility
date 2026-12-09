defmodule Portal.HexDeps do
  @moduledoc """
  Reads one package's releases and their dependency lists from `repo.hex.pm`.

  This is the per-package resource of [registry v2][spec], the same signed,
  gzipped protobuf protocol `Portal.HexRegistry` reads for `/names` and
  `/versions`, and it is served from the CDN for the same reason: Hex's team
  asked the project to poll the repository, not the API.
  `Compatibility.HexRootKeys` verifies it with hex.pm's root keys and
  `:hex_core` decodes it; nothing here parses protobuf. Each cached answer
  carries the key list generation read before it was fetched
  (`Compatibility.HexRootKeys.generation/1`), and one of an older
  generation is a miss: a key revoked by hex.pm's key lists drops what was
  verified under it, whichever reader on the node found the revocation.

  [spec]: https://github.com/hexpm/specifications/blob/main/registry-v2.md

  ## Why a cache

  `Portal.NativeClosure` walks a dependency closure per package. Across a sweep
  of thousands of packages the same few hundred dependencies (`jason`,
  `telemetry`, `plug`, ...) recur in almost every closure. Decoded answers are
  kept for an hour -- the resource's own `cache-control` -- reducing repeated
  fetches. Sequential walks and staggered seed jobs make repeats rare; when
  concurrent callers miss the same cache key, each may fetch once, and that is
  accepted because the only cost is an extra CDN request, never a wrong answer.
  Errors are not cached by default: a CDN hiccup must not be remembered for
  an hour by a caller that needs the answer. A caller that only wants to
  bound its load, such as `Portal.Catalog.VersionBackfill`, passes
  `negative_cache: true` and has errors kept for the same hour, under a key
  of their own that no other caller reads.

  The table is node-local and owned by this process, like
  `PortalWeb.WebAuthnSession`'s.

  Reads ignore an expired entry, but only the sweep removes it: once per TTL
  the process deletes every row whose expiry has passed. Without it a
  full-registry seed would leave every package it touched -- on the order of
  150-250 MB -- resident for the life of the node.
  """

  use GenServer

  require Logger

  @repo_url "https://repo.hex.pm"
  @repository "hexpm"
  @table __MODULE__
  @ttl_seconds 3600
  # The largest package resource on the registry is a few hundred KiB.
  @max_bytes 8 * 1024 * 1024

  @type dep :: %{
          package: String.t(),
          requirement: String.t(),
          optional: boolean(),
          repository: String.t()
        }
  @type release :: %{
          version: String.t(),
          retired?: boolean(),
          retired_reason: String.t() | nil,
          deps: [dep()],
          outer_checksum: String.t() | nil
        }
  @type error :: :hex_registry_unavailable | :hex_registry_undecodable | :not_found

  @doc """
  Every release of `name`, oldest first, with its dependencies.

  Options: `:client` (module exposing `get/2`, default `Req`), `:root_keys`,
  `:root_threshold`, `:min_key_list_version` and `:now` (default hex.pm's
  root keys), `:cache` (default `true`). All but the last exist for tests, as
  in `Portal.HexRegistry.snapshot/1`. `:receive_timeout` (default 30 s) and
  `:retry` (default Req's) and `:connect_options` pass through to the
  request, for a caller with someone waiting on the answer.
  `:negative_cache` (default `false`) also keeps an error for the TTL and
  answers it again from the cache, for that caller only (see the moduledoc).
  """
  @spec releases(String.t(), keyword()) :: {:ok, [release()]} | {:error, error()}
  def releases(name, opts \\ []) when is_binary(name) do
    cache? = Keyword.get(opts, :cache, true)
    negative? = cache? and Keyword.get(opts, :negative_cache, false)

    generation = generation(opts)

    with :miss <- if(cache?, do: cached(name, generation), else: :miss),
         :miss <- if(negative?, do: cached({:negative, name}, generation), else: :miss) do
      case fetch_and_store(name, opts, cache?, generation) do
        {:error, _reason} = error when negative? ->
          :ets.insert(@table, {{:negative, name}, error, now() + @ttl_seconds, generation})
          error

        other ->
          other
      end
    else
      {:ok, {:error, _reason} = error} -> error
      {:ok, releases} -> {:ok, releases}
    end
  end

  @doc """
  The outer checksum (lowercase hex SHA-256 of the tarball) the signed
  registry lists for `name` at `version`: what Hex itself checks a cached
  or downloaded tarball against, read from the CDN rather than the API, so
  a cold Hex cache costs one cached request per package and no API quota
  (`Portal.HexCache`). A version the cached resource lacks is asked about
  once more, uncached, since it may have been published within the hour.

  `{:error, :unknown_release}` for a package or release the registry does
  not list, or one without an outer checksum (which Hex cannot use either);
  `{:error, :hex_registry_unavailable}` for anything that says "ask later":
  a 429, a 5xx, a transport error or a resource that does not verify.
  Neither is cached. Options as for `releases/2`.
  """
  @spec outer_checksum(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :unknown_release | :hex_registry_unavailable}
  def outer_checksum(name, version, opts \\ []) when is_binary(name) and is_binary(version) do
    with {:ok, releases} <- releases(name, opts),
         :miss <- find_checksum(releases, version),
         {:ok, releases} <-
           fetch_and_store(name, opts, Keyword.get(opts, :cache, true), generation(opts)),
         :miss <- find_checksum(releases, version) do
      {:error, :unknown_release}
    else
      {:ok, checksum} -> {:ok, checksum}
      :no_checksum -> {:error, :unknown_release}
      {:error, :not_found} -> {:error, :unknown_release}
      {:error, _reason} -> {:error, :hex_registry_unavailable}
    end
  end

  @doc """
  The bytes of the Hex tarball of `name` at `version`, for a caller that
  checks them against `outer_checksum/3` itself (`Portal.Catalog.ToolchainPriv`).

  The shared Hex cache is read first (`Portal.HexCache.cached_tarball/2`),
  and its copy is used only when it hashes to the registry's outer checksum.
  Otherwise the tarball comes from `repo.hex.pm/tarballs`, the CDN Hex itself
  downloads from, without a redirect and capped at
  `Compatibility.StaticPriv.max_tarball_bytes/0` while it streams in. What the
  CDN serves is returned unchecked: the caller's own comparison is what tells
  a tampered tarball from an outage.

  `{:error, :unknown_release}` for a release the CDN does not serve,
  `{:error, :tarball_too_large}` for one over the cap and
  `{:error, :hex_registry_unavailable}` for anything that says "ask later".
  Options as for `releases/2`, `:hex_cache` (the cache root, default the
  configured one) and `:max_bytes` (the cap, default
  `Compatibility.StaticPriv.max_tarball_bytes/0`). Never raises.
  """
  @spec tarball(String.t(), String.t(), keyword()) ::
          {:ok, binary()}
          | {:error, :unknown_release | :tarball_too_large | :hex_registry_unavailable}
  def tarball(name, version, opts \\ []) when is_binary(name) and is_binary(version) do
    case Compatibility.HexCache.pair(%{"name" => name, "version" => version}) do
      {:ok, _pair} -> cached_or_fetched(name, version, opts)
      :error -> {:error, :unknown_release}
    end
  end

  defp cached_or_fetched(name, version, opts) do
    with {:ok, bytes} <- Portal.HexCache.cached_tarball(name, version, opts),
         {:ok, checksum} <- outer_checksum(name, version, opts),
         true <- sha256(bytes) == checksum do
      {:ok, bytes}
    else
      _ -> fetch_tarball(name, version, opts)
    end
  end

  defp fetch_tarball(name, version, opts) do
    client = Keyword.get(opts, :client, Req)
    max_bytes = Keyword.get_lazy(opts, :max_bytes, &Compatibility.StaticPriv.max_tarball_bytes/0)
    file = Compatibility.HexCache.tarball_name(name, version)

    request_opts =
      Keyword.merge(
        [
          compressed: false,
          decode_body: false,
          receive_timeout: 30_000,
          redirect: false,
          into: capped(max_bytes)
        ],
        Keyword.take(opts, [:receive_timeout, :retry, :connect_options])
      )

    case client.get("#{@repo_url}/tarballs/#{file}", request_opts) do
      {:ok, %{status: 200, body: body}} when is_binary(body) and byte_size(body) <= max_bytes ->
        {:ok, body}

      {:ok, %{status: 200}} ->
        {:error, :tarball_too_large}

      {:ok, %{status: status}} when status in [403, 404] ->
        {:error, :unknown_release}

      {:ok, %{status: status}} ->
        Logger.warning("Hex tarball #{file} failed: HTTP #{status}")
        {:error, :hex_registry_unavailable}

      {:error, reason} ->
        Logger.warning("Hex tarball #{file} failed: #{inspect(reason, limit: 5)}")
        {:error, :hex_registry_unavailable}
    end
  rescue
    error ->
      Logger.warning("Hex tarball #{name} #{version} failed: #{Exception.message(error)}")
      {:error, :hex_registry_unavailable}
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp find_checksum(releases, version) do
    case Enum.find(releases, &(&1.version == version)) do
      nil -> :miss
      %{outer_checksum: checksum} when is_binary(checksum) -> {:ok, checksum}
      _release -> :no_checksum
    end
  end

  # `generation` is read before the fetch, so a revocation found while this
  # fetch verifies leaves its answer already stale, never newer than it is.
  defp fetch_and_store(name, opts, cache?, generation) do
    with {:ok, releases} <- fetch(name, opts) do
      if cache?, do: :ets.insert(@table, {name, releases, now() + @ttl_seconds, generation})
      {:ok, releases}
    end
  end

  @doc "Drop every cached entry. Exposed for tests and `bin/portal rpc`."
  @spec flush() :: :ok
  def flush do
    :ets.delete_all_objects(@table)
    :ok
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    schedule_sweep()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  # Rows are `{name, releases, expires_at, generation}`, or
  # `{{:negative, name}, error, expires_at, generation}`; delete every one
  # that has expired.
  defp sweep do
    now = now()
    :ets.select_delete(@table, [{{:_, :_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}])
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, :timer.seconds(@ttl_seconds))

  defp cached(key, generation) do
    now = now()

    case :ets.lookup(@table, key) do
      [{^key, releases, expires_at, ^generation}] when expires_at > now -> {:ok, releases}
      _ -> :miss
    end
  end

  defp fetch(name, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    case request("/packages/#{name}", opts) do
      {:ok, %{status: 200, body: body} = response}
      when is_binary(body) and byte_size(body) <= max_bytes ->
        unpack(name, body, Map.get(response, :headers, %{}), opts)

      {:ok, %{status: 200}} ->
        Logger.warning("Hex registry /packages/#{name} is over #{max_bytes} bytes")
        {:error, :hex_registry_unavailable}

      # The CDN answers 403/404 for a package that does not exist. That is a
      # fact about the package, not an outage, so it must not trigger a retry.
      {:ok, %{status: status}} when status in [403, 404] ->
        {:error, :not_found}

      {:ok, %{status: status}} ->
        Logger.warning("Hex registry /packages/#{name} failed: HTTP #{status}")
        {:error, :hex_registry_unavailable}

      {:error, reason} ->
        Logger.warning("Hex registry /packages/#{name} failed: #{inspect(reason)}")
        {:error, :hex_registry_unavailable}
    end
  end

  # `compressed: false` and `decode_body: false` for the reason documented in
  # `Portal.HexRegistry`: `:hex_core` gunzips the body itself.
  # No redirect: the resource is served from repo.hex.pm and nowhere else.
  # The body is capped while it streams in (`capped/1`), and again by the
  # callers for a client that ignores `:into`.
  defp request(path, opts) do
    client = Keyword.get(opts, :client, Req)
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    request_opts =
      Keyword.merge(
        [
          compressed: false,
          decode_body: false,
          receive_timeout: 30_000,
          redirect: false,
          into: capped(max_bytes)
        ],
        Keyword.take(opts, [:receive_timeout, :retry, :connect_options])
      )

    client.get("#{@repo_url}#{path}", request_opts)
  end

  # hex.pm's key lists (`keys/intermediate`, `keys/signing`), for
  # `Compatibility.HexRootKeys`: the same request, cap and timeouts as the
  # package resource.
  defp key_list(path, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    case request(path, opts) do
      {:ok, %{status: 200, body: body}} when is_binary(body) and byte_size(body) <= max_bytes ->
        {:ok, body}

      other ->
        Logger.warning("Hex registry #{path} failed: #{inspect(other, limit: 5)}")
        {:error, :hex_registry_unavailable}
    end
  end

  @doc false
  # A Req `:into` that collects the body and stops the download once it is
  # over `max_bytes`, leaving `:too_large` as the body.
  @spec capped(pos_integer()) :: (term(), term() -> term())
  def capped(max_bytes) do
    fn {:data, data}, {req, resp} ->
      body = if is_binary(resp.body), do: resp.body <> data, else: data

      if byte_size(body) > max_bytes,
        do: {:halt, {req, %{resp | body: :too_large}}},
        else: {:cont, {req, %{resp | body: body}}}
    end
  end

  # A failed fetch of the key lists is an outage; any other refusal (a bad
  # signature, a body that is not gzip, a file for another package) is
  # undecodable.
  defp unpack(name, body, headers, opts) do
    get = &key_list(&1, opts)

    case Compatibility.HexRootKeys.unpack({:package, name}, body, headers, get, verify_opts(opts)) do
      {:ok, %{releases: releases}} ->
        {:ok, Enum.map(releases, &normalise/1)}

      {:error, :key_list_unavailable} ->
        {:error, :hex_registry_unavailable}

      {:error, reason} ->
        Logger.warning("Hex registry /packages/#{name} did not decode: #{inspect(reason)}")
        {:error, :hex_registry_undecodable}
    end
  end

  # Optional protobuf fields are simply absent from the decoded map. An absent
  # `repository` means the dependency lives in the same repository as the
  # package -- hexpm -- and an absent `optional` means required.
  defp normalise(release) do
    %{
      version: release.version,
      retired?: Map.has_key?(release, :retired),
      retired_reason: retired_reason(Map.get(release, :retired)),
      outer_checksum: checksum_hex(Map.get(release, :outer_checksum)),
      deps:
        release
        |> Map.get(:dependencies, [])
        |> Enum.map(fn dep ->
          %{
            package: dep.package,
            requirement: dep.requirement,
            optional: Map.get(dep, :optional, false) in [true, 1],
            repository: Map.get(dep, :repository, @repository)
          }
        end)
    }
  end

  # Why a release was retired, as Hex names it, or nil when it was not:
  # `Portal.Pins` refuses a release retired as "security" or "invalid".
  defp retired_reason(%{reason: reason}) do
    case reason do
      :RETIRED_SECURITY -> "security"
      :RETIRED_INVALID -> "invalid"
      :RETIRED_DEPRECATED -> "deprecated"
      :RETIRED_RENAMED -> "renamed"
      _ -> "other"
    end
  end

  defp retired_reason(nil), do: nil
  defp retired_reason(_retired), do: "other"

  # 32 bytes in the protobuf; anything else is no checksum Hex could match.
  defp checksum_hex(<<_::256>> = bytes), do: Base.encode16(bytes, case: :lower)
  defp checksum_hex(_other), do: nil

  defp verify_opts(opts),
    do: Keyword.take(opts, [:root_keys, :root_threshold, :min_key_list_version, :now])

  defp generation(opts), do: Compatibility.HexRootKeys.generation(verify_opts(opts))

  defp now, do: System.system_time(:second)
end
