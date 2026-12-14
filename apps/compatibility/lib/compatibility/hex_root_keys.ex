# hex_core is an optional dependency of this app: the portal and the agent
# have it, the worker image (which compiles this app on its own) does not,
# and nothing there reads the registry.
if Code.ensure_loaded?(:hex_registry) do
  defmodule Compatibility.HexRootKeys do
    @moduledoc """
    Verifies hex.pm's registry files with hex.pm's root keys, for
    `Portal.HexRegistry`, `Portal.HexDeps` and `NccAgent.HexRegistry`.

    Root keys sign `keys/intermediate`, which signs `keys/signing`, which
    signs each registry file with its resource prefix, so one resource's file
    never verifies as another's ([spec]). A signing key also signs the
    `x-hex-freshness` header. The old single-key RSA `signature` field is
    never read: falling back to it would accept files signed with that key
    alone. The checks are hex_core's own (`:hex_registry`); defaults come
    from `:hex_core.default_config/0` and options override them for tests.

      * Key lists are kept per node and per root keys plus threshold, in
        signed form, and fetched again when missing, older than 24 hours,
        expired or below the lowest version.
      * An update stores fetched lists only if both pass every check
        (threshold signatures, no rollback, no conflict, not expired). On
        failure, still usable kept lists are used with a warning.
      * A file or freshness header that does not verify gets one key list
        update per call (for a key added since) and one more check.
      * An update that revokes a usable key bumps `generation/1`. Readers that
        cache decoded answers treat an older generation as a miss, so a
        revocation drops everything verified before it on the node.

    Key lists are fetched through the caller's `get`, with its request
    options (no redirect, no retry, capped body): at most two extra requests.

    [spec]: https://github.com/hexpm/specifications/blob/main/registry-signing-keys.md
    """

    require Logger

    @repository "hexpm"
    @update_after_seconds 24 * 60 * 60
    @freshness_header "x-hex-freshness"

    @type resource :: :names | :versions | {:package, String.t()}
    @typedoc "Fetches a path of the repository, such as `/keys/signing`."
    @type get :: (String.t() -> {:ok, binary()} | term())
    @type error ::
            :untrusted_signature
            | :untrusted_freshness
            | {:freshness_expired, integer()}
            | :key_list_unavailable
            | :untrusted_key_list
            | :key_list_rollback
            | :key_list_conflict
            | {:key_list_expired, integer()}
            | {:key_list_expiry_too_far, integer()}
            | :bad_repo_name
            | {:too_big_uncompressed, pos_integer()}

    @doc """
    Verifies the registry file `body` of `resource`, as served with the
    response `headers`, and decodes it.

    `get` fetches `/keys/intermediate` and `/keys/signing` when the key
    lists are due. Options: `:root_keys` (PEM-encoded), `:root_threshold`,
    `:min_key_list_version` and `:now` (Unix seconds). Never raises.
    """
    @spec unpack(resource(), binary(), map() | list() | nil, get(), keyword()) ::
            {:ok, map()} | {:error, error()}
    def unpack(resource, body, headers, get, opts \\ []) do
      config = config(opts)

      with {:ok, signed} <- gunzip(body),
           {:ok, payload} <- verify(kind(resource), signed, freshness(headers), get, config) do
        decode(resource, payload)
      end
    rescue
      error ->
        Logger.warning(
          "Hex registry file refused on an exception: " <>
            Exception.format(:error, error, __STACKTRACE__)
        )

        {:error, :untrusted_signature}
    end

    @doc """
    How many updates of the node's kept key lists for these root keys
    (options as for `unpack/5`) have revoked a key the lists before them had
    usable; 0 while none has, or none are kept. A reader that caches what it
    verified reads this before it fetches, stores it with the answer, and
    uses an answer only while it is still current.
    """
    @spec generation(keyword()) :: non_neg_integer()
    def generation(opts \\ []) do
      case :persistent_term.get({__MODULE__, store_key(opts)}, nil) do
        %{generation: generation} -> generation
        nil -> 0
      end
    end

    defp verify(kind, signed, header, get, config) do
      with {:ok, state, updated?} <- current(get, config),
           {:ok, payload, state, updated?} <-
             signed_payload(kind, signed, state, updated?, get, config),
           :ok <- fresh(:crypto.hash(:sha256, payload), header, state, updated?, get, config) do
        {:ok, payload}
      end
    end

    defp current(get, config) do
      state = load(config)

      if due?(state, config) do
        with {:ok, state} <- update(state, get, config), do: {:ok, state, true}
      else
        {:ok, state, false}
      end
    end

    defp signed_payload(kind, signed, state, updated?, get, config) do
      with {:ok, signing} <- signing_keys(state, config),
           {:ok, payload} <- :hex_registry.decode_and_verify_signatures(signed, kind, signing) do
        {:ok, payload, state, updated?}
      else
        _ when updated? ->
          {:error, :untrusted_signature}

        _ ->
          with {:ok, state} <- update(state, get, config),
               do: signed_payload(kind, signed, state, true, get, config)
      end
    end

    defp fresh(hash, header, state, updated?, get, config) do
      result =
        case signing_keys(state, config) do
          {:ok, signing} ->
            :hex_registry.check_freshness(header, hash, signing, %{now: config.now})

          :error ->
            {:error, :untrusted_freshness}
        end

      case result do
        {:ok, _expires_at} ->
          :ok

        {:error, :untrusted_freshness} when not updated? ->
          with {:ok, state} <- update(state, get, config),
               do: fresh(hash, header, state, true, get, config)

        {:error, _reason} = error ->
          error
      end
    end

    # Compare-and-store runs under a node-local lock, so a slower fetch of an
    # older list cannot replace a newer one stored in between.
    defp update(seen, get, config) do
      case fetch_and_store(get, config) do
        {:ok, state} -> {:ok, state}
        {:error, reason} -> fallback(seen, reason, config)
      end
    end

    defp fetch_and_store(get, config) do
      with {:ok, intermediate} <- key_list(get, "intermediate"),
           {:ok, signing} <- key_list(get, "signing") do
        fetched = %{intermediate: intermediate, signing: signing}
        lock = {{__MODULE__, config.store}, self()}
        :global.trans(lock, fn -> store(fetched, config) end, [node()])
      end
    end

    defp store(fetched, config) do
      kept = load(config)
      stored = if kept, do: kept.lists, else: :none

      case :hex_registry.update_key_lists(fetched, stored, key_options(config)) do
        {:ok, lists, info} ->
          generation = if(kept, do: kept.generation, else: 0)
          generation = if(info.revoked, do: generation + 1, else: generation)
          state = %{lists: lists, updated_at: config.now, generation: generation}
          :persistent_term.put({__MODULE__, config.store}, state)
          report(info)
          {:ok, state}

        {:error, _reason} = error ->
          error
      end
    end

    defp report(info) do
      if info.revoked do
        Logger.warning("hex.pm's key lists revoke a key; dropping what was cached")
      end

      if info.root_keys_retiring do
        Logger.warning(
          "hex.pm marks no configured root key active (retires at #{inspect(info.retires_at)}): " <>
            "update hex_core"
        )
      end
    end

    # Reload: another process may have stored newer lists since this call read them.
    defp fallback(seen, reason, config) do
      state = load(config) || seen

      if usable?(state, config) do
        Logger.warning("hex.pm key list update failed, using the kept lists: #{inspect(reason)}")
        {:ok, state}
      else
        Logger.warning("hex.pm key list update failed: #{inspect(reason)}")
        {:error, reason}
      end
    end

    defp key_list(get, name) do
      case get.("/keys/#{name}") do
        {:ok, body} when is_binary(body) -> {:ok, body}
        _ -> {:error, :key_list_unavailable}
      end
    end

    defp due?(nil, _config), do: true

    defp due?(state, config),
      do: config.now - state.updated_at > @update_after_seconds or not usable?(state, config)

    defp usable?(state, config), do: match?({:ok, _}, signing_keys(state, config))

    defp signing_keys(nil, _config), do: :error

    defp signing_keys(%{lists: lists}, config) do
      case :hex_registry.unpack_key_lists(lists, key_options(config)) do
        {:ok, %{signing_keys: signing}} -> {:ok, signing}
        {:error, _reason} -> :error
      end
    end

    defp load(config), do: :persistent_term.get({__MODULE__, config.store}, nil)

    defp config(opts) do
      defaults = :hex_core.default_config()
      {pems, threshold} = root_trust(opts)

      %{
        root_keys: Enum.map(pems, &root_key/1),
        threshold: threshold,
        min_version: Keyword.get(opts, :min_key_list_version, defaults.repo_min_key_list_version),
        now: Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end),
        store: store_key(opts)
      }
    end

    # The spec keeps key lists per set of root keys and root threshold.
    defp store_key(opts) do
      {pems, threshold} = root_trust(opts)
      :crypto.hash(:sha256, :erlang.term_to_binary({Enum.sort(pems), threshold}))
    end

    defp root_trust(opts) do
      defaults = :hex_core.default_config()

      {Keyword.get(opts, :root_keys, defaults.repo_root_keys),
       Keyword.get(opts, :root_threshold, defaults.repo_root_threshold)}
    end

    defp key_options(config) do
      %{
        root_keys: config.root_keys,
        root_threshold: config.threshold,
        min_version: config.min_version,
        now: config.now
      }
    end

    defp root_key(pem) do
      [{:SubjectPublicKeyInfo, der, :not_encrypted}] = :public_key.pem_decode(pem)
      {:ok, algorithm} = :hex_registry.public_key_algorithm(der)
      %{algorithm: algorithm, public_key: der, status: :KEY_ACTIVE}
    end

    defp gunzip(body) do
      max = :hex_core.default_config().registry_max_uncompressed_size
      :hex_registry.gunzip(body, max)
    catch
      :error, _reason -> {:error, :untrusted_signature}
    end

    defp kind({:package, _name}), do: :package
    defp kind(resource) when resource in [:names, :versions], do: resource

    defp decode(:names, payload), do: :hex_registry.decode_names(payload, @repository)
    defp decode(:versions, payload), do: :hex_registry.decode_versions(payload, @repository)

    defp decode({:package, name}, payload),
      do: :hex_registry.decode_package(payload, @repository, name)

    # Several fields of one name join with commas, as HTTP combines them.
    defp freshness(headers) when is_map(headers) do
      case Map.get(headers, @freshness_header) do
        nil -> nil
        values when is_list(values) -> Enum.join(values, ", ")
        value when is_binary(value) -> value
      end
    end

    defp freshness(nil), do: nil

    defp freshness(headers) when is_list(headers) do
      case for({name, value} <- headers, String.downcase(name) == @freshness_header, do: value) do
        [] -> nil
        values -> Enum.join(values, ", ")
      end
    end
  end
end
