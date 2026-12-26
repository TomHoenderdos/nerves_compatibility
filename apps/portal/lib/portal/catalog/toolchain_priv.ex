defmodule Portal.Catalog.ToolchainPriv do
  @moduledoc """
  The host's own check of a passing toolchain build's priv files, at ingest
  (`Portal.Catalog.Ingestion.ingest_toolchain/2`).

  The worker judges `priv` inside the container, where a leftover process could
  still change the files and its report is the container's word. So before any
  priv file is published, the host applies the same rules (`Compatibility.StaticPriv`)
  to the handed-over files, against a tarball it fetched itself:

    1. The outer checksum comes from the signed registry
       (`Portal.HexDeps.outer_checksum/3`), and the lock's `package_checksum` must be it.
    2. The tarball (`Portal.HexDeps.tarball/3`) must hash to that checksum.
    3. Every priv file is read from the run's files dir, within
       `StaticPriv.max_files/0` and `StaticPriv.max_bytes/0`, and must hash to its
       manifest SHA-256; those bytes and the manifest mode are what the rules judge.

  A priv file is any manifest entry whose path is under `priv/`, whatever key lists it.

  Files the package's own compile wrote (kino's asset archives) are not in the
  tarball. The worker lists them in `built_priv` only after two traced builds wrote
  them the same. Only those are judged against that list: absent from the tarball,
  within the caps, not native code, not executable unless a script. Every other file
  must match its tarball entry byte for byte and mode for mode. A nil or missing
  `built_priv` lists none; anything but plain paths under `priv/` refuses the build.

  A failed rule, a checksum that is not the registry's, or an unlisted release is
  `{:refused, reason}`, logged as a security event. Hex unreachable or slow is
  `{:error, reason}`, so the ingest job retries.

  `opts[:hex_outer_checksum]` and `opts[:hex_tarball]` replace the two Hex reads.
  """

  require Logger

  alias Compatibility.StaticPriv
  alias Portal.ArtifactStore

  @lookup_timeout_ms Compatibility.HexCache.lookup_timeout_ms()
  @fetch_receive_timeout_ms 30_000
  @sha ~r/\A[0-9a-f]{64}\z/

  @doc """
  `:ok` when `build`'s priv files may be published, `{:refused, reason}` when
  they may not, `{:error, reason}` when Hex could not be asked. `result` is
  the run's `result.json`, `build` its `toolchain_build`; `opts` the ingest's,
  with `files_dir` and the job's `package` and `version`.
  """
  @spec verify(map(), map(), map()) :: :ok | {:refused, String.t()} | {:error, term()}
  def verify(_result, build, opts) do
    case priv_entries(build) do
      [] -> :ok
      entries -> verify_release(release(opts), entries, build, opts)
    end
  end

  @doc """
  Steps 1 and 2 alone, for a build whose priv another rule judges
  (`Portal.HostNative.Ingest`): the job's release's tarball as the host
  fetched it, `{:ok, bytes}` only when its checksum is the signed
  registry's and the build's own `package_checksum`. Refusals and Hex
  errors as `verify/3`'s.
  """
  @spec signed_tarball(map(), map()) ::
          {:ok, binary()} | {:refused, String.t()} | {:error, term()}
  def signed_tarball(build, opts) do
    case release(opts) do
      {:ok, {name, version}} -> signed_release(name, version, build["package_checksum"], opts)
      :error -> {:refused, "names no Hex release to check its files against"}
    end
  end

  @doc """
  Steps 1 and 2 for the release `name` `version` locked at `locked`: its
  tarball as the host fetched it, `{:ok, bytes}` only when its checksum is
  the signed registry's and `locked`. For a dependency's tarball
  (`Portal.Catalog.ToolchainForeignPriv` checks kino's). Refusals and Hex
  errors as `verify/3`'s.
  """
  @spec signed_release(String.t(), String.t(), term(), map()) ::
          {:ok, binary()} | {:refused, String.t()} | {:error, term()}
  def signed_release(name, version, locked, opts) do
    checked =
      with {:ok, checksum} <- registry_checksum(name, version, opts),
           :ok <- same_as_lock(locked, checksum),
           {:ok, tarball} <- tarball(name, version, opts),
           :ok <- served_is_signed(tarball, checksum) do
        {:ok, tarball}
      end

    case checked do
      {:ok, tarball} -> {:ok, tarball}
      other -> outcome(other, name, version)
    end
  end

  # A client writes a file at its path, so a `priv/` path under `ebin` lands in priv too.
  defp priv_entries(%{"status" => "pass", "file_manifest" => %{} = manifest}) do
    for {key, entries} <- manifest,
        is_list(entries),
        entry <- entries,
        key == "priv" or priv_path?(entry),
        do: entry
  end

  defp priv_entries(_build), do: []

  defp priv_path?(%{"path" => "priv/" <> _}), do: true
  defp priv_path?(_entry), do: false

  # The job's package and version, never the result's own identity.
  defp release(opts) do
    Compatibility.HexCache.pair(%{"name" => opts.package, "version" => opts.version})
  end

  defp verify_release({:ok, {name, version}}, entries, build, opts) do
    checked =
      with {:ok, built} <- built_priv(build),
           {:ok, files} <- read_files(entries, opts.files_dir),
           {:ok, checksum} <- registry_checksum(name, version, opts),
           :ok <- same_as_lock(build["package_checksum"], checksum),
           {:ok, tarball} <- tarball(name, version, opts),
           :ok <- served_is_signed(tarball, checksum) do
        StaticPriv.check(files, tarball, built)
      end

    outcome(checked, name, version)
  end

  defp verify_release(:error, _entries, _build, _opts) do
    Logger.warning("security: toolchain build priv refused at ingest: not a Hex release")
    {:refused, "names no Hex release to check its priv files against"}
  end

  defp outcome(:ok, _name, _version), do: :ok

  defp outcome({:error, reason, details}, name, version) do
    Logger.warning(
      "security: toolchain build #{name} #{version} priv refused at ingest: " <>
        reason <> Enum.map_join(details, &" #{elem(&1, 0)}=#{elem(&1, 1)}")
    )

    {:refused, reason}
  end

  defp outcome({:error, {:artifacts_unstaged, _shas}} = missing, _name, _version), do: missing

  defp outcome({:error, reason}, name, version) do
    Logger.info(
      "Toolchain build #{name} #{version} priv not checked at ingest: " <>
        "Hex answered #{inspect(reason, limit: 5, printable_limit: 80)}"
    )

    {:error, {:priv_unchecked, reason}}
  end

  # Step 3. Each entry's shape is checked before it names anything on the host.
  defp read_files(entries, files_dir) do
    if length(entries) > StaticPriv.max_files() do
      StaticPriv.too_many()
    else
      entries
      |> Enum.reduce_while({:ok, [], 0}, &read_entry(&1, &2, files_dir))
      |> then(fn
        {:ok, files, _bytes} -> {:ok, Enum.reverse(files)}
        refusal -> refusal
      end)
    end
  end

  defp read_entry(entry, {:ok, files, used}, files_dir) do
    with {:ok, path, sha, mode} <- entry_shape(entry),
         {:ok, bytes} <- read_blob(files_dir, sha, StaticPriv.max_bytes() - used),
         :ok <- manifest_hash(bytes, sha, path) do
      {:cont, {:ok, [%{path: path, mode: mode, bytes: bytes} | files], used + byte_size(bytes)}}
    else
      refusal -> {:halt, refusal}
    end
  end

  defp entry_shape(%{"path" => "priv/" <> path, "sha256" => sha, "mode" => mode})
       when is_binary(sha) and is_integer(mode) and mode >= 0 do
    if plain_path?(path) and Regex.match?(@sha, sha),
      do: {:ok, path, sha, mode},
      else: malformed()
  end

  defp entry_shape(_entry), do: malformed()

  defp malformed, do: {:error, "ships a priv manifest entry that names no plain file", []}

  # The list is the container's word, so it is checked before any file is read.
  defp built_priv(%{"built_priv" => nil}), do: {:ok, []}

  defp built_priv(%{"built_priv" => built}) when is_list(built) do
    Enum.reduce_while(built, {:ok, []}, fn
      "priv/" <> path, {:ok, acc} ->
        if plain_path?(path),
          do: {:cont, {:ok, [path | acc]}},
          else: {:halt, StaticPriv.malformed_built()}

      _other, _acc ->
        {:halt, StaticPriv.malformed_built()}
    end)
  end

  defp built_priv(%{"built_priv" => _malformed}), do: StaticPriv.malformed_built()
  defp built_priv(_build), do: {:ok, []}

  defp plain_path?(path) do
    String.valid?(path) and byte_size(path) <= 1024 and String.printable?(path) and
      not String.contains?(path, ["\\", <<0>>]) and
      Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."]))
  end

  # A retry after blobs moved into the artifact store reads them there; the bytes
  # are hashed again either way.
  defp read_blob(files_dir, sha, budget) do
    case read_capped(Path.join(files_dir, sha), budget) do
      :enoent -> read_stored(sha, budget) |> blob_or_refusal(sha)
      other -> blob_or_refusal(other, sha)
    end
  end

  # A store that cannot answer now is retried like a miss, never a refusal.
  defp read_stored(sha, budget) do
    case ArtifactStore.with_local(sha, &read_capped(&1, budget), max_bytes: max(budget, 1)) do
      {:error, {:remote, :too_large}} -> :over
      {:error, _} -> :enoent
      read -> read
    end
  end

  defp blob_or_refusal({:ok, bytes}, _sha), do: {:ok, bytes}
  defp blob_or_refusal(:enoent, sha), do: {:error, {:artifacts_unstaged, [sha]}}
  defp blob_or_refusal(other, _sha), do: blob_or_refusal(other)

  defp blob_or_refusal(:over), do: StaticPriv.too_large()
  defp blob_or_refusal(_other), do: {:error, "ships priv files that could not be read", []}

  # `path` is the files dir, or the store or staging path `with_local/3` gives,
  # named by a validated SHA-256.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_capped(path, budget) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- File.open(path, [:read, :raw, :binary], &IO.binread(&1, budget + 1)) do
      cond do
        bytes == :eof -> {:ok, ""}
        is_binary(bytes) and byte_size(bytes) <= budget -> {:ok, bytes}
        is_binary(bytes) -> :over
        true -> :unreadable
      end
    else
      {:error, :enoent} -> :enoent
      _ -> :unreadable
    end
  end

  defp manifest_hash(bytes, sha, path) do
    case StaticPriv.sha256(bytes) do
      ^sha ->
        :ok

      actual ->
        {:error, "ships a priv file that is not the one its manifest names (priv/#{path})",
         path: path, expected: sha, actual: actual}
    end
  end

  # Step 1.
  defp registry_checksum(name, version, opts) do
    lookup = Map.get_lazy(opts, :hex_outer_checksum, &default_outer_checksum/0)

    case call(lookup, name, version) do
      {:ok, checksum} when is_binary(checksum) ->
        checksum = String.downcase(checksum)

        if Regex.match?(@sha, checksum),
          do: {:ok, checksum},
          else: {:error, {:malformed_checksum, checksum}}

      {:error, :unknown_release} ->
        {:error, "names a release the Hex registry does not list", []}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected, other}}
    end
  end

  defp same_as_lock(locked, checksum) when is_binary(locked) do
    if String.downcase(locked) == checksum,
      do: :ok,
      else: lock_mismatch(locked, checksum)
  end

  defp same_as_lock(locked, checksum), do: lock_mismatch(locked, checksum)

  defp lock_mismatch(locked, checksum) do
    {:error, "locked a package checksum that is not the Hex registry's",
     expected: checksum, actual: show(locked)}
  end

  # Step 2.
  defp tarball(name, version, opts) do
    fetch = Map.get_lazy(opts, :hex_tarball, &default_tarball/0)

    case call(fetch, name, version) do
      {:ok, bytes} when is_binary(bytes) -> {:ok, bytes}
      {:error, :unknown_release} -> {:error, "names a release Hex does not serve", []}
      {:error, :tarball_too_large} -> too_large_tarball()
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  end

  # The size first, so nothing over the cap is hashed.
  defp served_is_signed(tarball, checksum) do
    cond do
      byte_size(tarball) > StaticPriv.max_tarball_bytes() ->
        too_large_tarball()

      StaticPriv.sha256(tarball) == checksum ->
        :ok

      true ->
        {:error, "has a Hex tarball that does not hash to the registry's checksum",
         expected: checksum, actual: StaticPriv.sha256(tarball)}
    end
  end

  defp too_large_tarball, do: {:error, "ships priv files whose Hex tarball is over 8 MiB", []}

  defp call(fun, name, version) do
    fun.(name, version)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp default_outer_checksum do
    half = div(@lookup_timeout_ms, 2)
    opts = [retry: false, receive_timeout: half, connect_options: [timeout: half]]
    fn name, version -> hex_deps().outer_checksum(name, version, opts) end
  end

  defp default_tarball do
    opts = [
      retry: false,
      receive_timeout: @fetch_receive_timeout_ms,
      connect_options: [timeout: @lookup_timeout_ms]
    ]

    fn name, version -> hex_deps().tarball(name, version, opts) end
  end

  defp hex_deps, do: Application.get_env(:portal, :hex_deps, Portal.HexDeps)

  defp show(term), do: term |> inspect(limit: 5, printable_limit: 80) |> String.slice(0, 120)
end
