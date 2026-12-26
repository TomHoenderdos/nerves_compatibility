defmodule Portal.ArtifactStore do
  @moduledoc """
  Content-addressed blob store on disk. Blobs are named by their SHA256 hash;
  the database (`Portal.Catalog.Artifact`) holds only metadata pointing here.

  A blob's mtime means "last relied on": `put/2` publishes a fresh file or
  refreshes the one it reuses, and every other path that reuses a stored blob
  goes through `reuse?/1`. `Portal.ArtifactStore.Gc` removes only blobs no
  membership, recent manifest ref, newest batch or system table names that
  nobody relied on for `min_age`, so a blob about to be referenced is never old.

  A blob may also have a verified copy in the object store, recorded in the
  ledger column `remote_verified_at` of `Portal.Catalog.Artifact`. `local?/1`
  is the file on this host; `present?/1` and `present_set/1` decide what a
  signed manifest may list, and count the remote copy only while
  `Portal.ArtifactStore.Remote.Config.serving?/0`, when the files route can
  send a client there. Readers of bytes go through `with_local/3`, which
  fetches a blob this host does not hold into a staging file.

  Once its object store copy is verified, a blob's local file is a hot cache:
  at level `evict`, `Gc` removes it after 14 days unused and keeps its row,
  and the file stays servable through the object store.
  """

  import Ecto.Query, only: [from: 2]

  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.ArtifactStore.Zstd

  @verified_chunk 10_000
  @fetch_max_bytes 1024 * 1024 * 1024
  # The object client reports an empty body as an error.
  @empty_sha "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

  @max_frame Zstd.cap() + div(Zstd.cap(), 64)

  require Record
  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  @doc "Configured root directory for the blob store."
  @spec path() :: Path.t()
  def path do
    :portal
    |> Application.get_env(:artifact_store, [])
    |> Keyword.get(:path, Path.expand("~/.ncc-artifacts"))
  end

  @doc "Absolute on-disk path for a given sha256 (does not check existence)."
  @spec blob_path(String.t()) :: Path.t()
  def blob_path(sha256) do
    if valid_sha256?(sha256),
      do: Path.join(path(), sha256),
      else: raise(ArgumentError, "invalid sha256")
  end

  @doc """
  Whether the blob is on this host: a regular file in the store, not a symlink.
  """
  @spec local?(String.t()) :: boolean()
  def local?(sha256) do
    valid_sha256?(sha256) and
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(blob_path(sha256)))
  end

  @doc """
  Whether this host can serve the blob: `local?/1`, or a verified object store
  copy while serving from it. The files route serves exactly these, and the
  precompiled manifest lists only these, so the two cannot disagree. Reads no
  row when not serving.
  """
  @spec present?(String.t()) :: boolean()
  def present?(sha256), do: local?(sha256) or (Config.serving?() and verified?(sha256))

  @doc """
  Calls `fun` with the path of the blob's bytes and returns its result: the
  store path of a `local?/1` blob, else, on a node that holds the object store
  keys (`Remote.Config.uploading?/0`), a staging file fetched and checked
  against the sha, removed when `fun` returns. The blob is never written under
  its own name.

  `{:error, :enoent}` when neither has it, `{:error, {:remote, reason}}` when
  the store cannot give it. `opts[:max_bytes]` bounds the download, by default
  the row's `byte_size`, else 1 GiB.
  """
  @spec with_local(String.t(), (Path.t() -> result), keyword()) ::
          result | {:error, :enoent} | {:error, {:remote, term()}}
        when result: term()
  def with_local(sha256, fun, opts \\ []) do
    cond do
      local?(sha256) -> fun.(blob_path(sha256))
      valid_sha256?(sha256) and Config.uploading?() -> with_fetched(sha256, fun, opts)
      true -> {:error, :enoent}
    end
  end

  # The staging path is the store joined with a validated digest and a random suffix.
  # sobelow_skip ["Traversal.FileModule"]
  defp with_fetched(sha256, fun, opts) do
    max_bytes = opts[:max_bytes] || row_size(sha256) || @fetch_max_bytes
    staged = staging_path(sha256)
    File.mkdir_p!(path())

    try do
      case fetch(sha256, staged, max_bytes) do
        :ok -> fun.(staged)
        error -> error
      end
    after
      File.rm(staged)
    end
  end

  # `staged` is the staging path `with_fetched/3` made.
  # sobelow_skip ["Traversal.FileModule"]
  defp fetch(sha256, staged, max_bytes) do
    timeout_ms = 120_000 + div(max_bytes, 1_048_576) * 1_000

    case Remote.fetch(sha256, staged, max_bytes: max_bytes, timeout_ms: timeout_ms) do
      {:ok, _bytes} -> :ok
      {:error, :empty} when sha256 == @empty_sha -> File.write!(staged, "")
      {:error, :not_found} -> {:error, :enoent}
      {:error, reason} -> {:error, {:remote, reason}}
    end
  end

  @doc """
  The size of the blob as stored: the local file's, else the row's
  `byte_size` when the object store copy is verified, else nil.
  """
  @spec size(String.t()) :: non_neg_integer() | nil
  # sobelow_skip ["Traversal.FileModule"]
  def size(sha256) do
    with true <- valid_sha256?(sha256),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(blob_path(sha256)) do
      size
    else
      false -> nil
      _ -> verified_size(sha256)
    end
  end

  defp row_size(sha256) do
    Portal.Repo.one(
      from(a in "catalog_artifacts", where: a.sha256 == ^sha256, select: a.byte_size)
    )
  end

  defp verified_size(sha256) do
    Portal.Repo.one(
      from(a in "catalog_artifacts",
        where: a.sha256 == ^sha256 and not is_nil(a.remote_verified_at),
        select: a.byte_size
      )
    )
  end

  @doc false
  # A fresh private name in the store; `Gc` removes one a crash left behind.
  @spec staging_path(String.t()) :: Path.t()
  def staging_path(sha256) do
    suffix = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    Path.join(path(), ".#{sha256}-#{suffix}")
  end

  @doc "Whether the ledger records a verified object store copy of the blob."
  @spec verified?(String.t()) :: boolean()
  def verified?(sha256), do: MapSet.member?(verified_set([sha256]), sha256)

  @doc "The shas among `shas` with a verified object store copy, one query per 10,000."
  @spec verified_set(Enumerable.t()) :: MapSet.t()
  def verified_set(shas) do
    shas
    |> Enum.filter(&valid_sha256?/1)
    |> Enum.uniq()
    |> Enum.chunk_every(@verified_chunk)
    |> Enum.flat_map(fn chunk ->
      Portal.Repo.all(
        from(a in "catalog_artifacts",
          where: a.sha256 in ^chunk and not is_nil(a.remote_verified_at),
          select: a.sha256
        )
      )
    end)
    |> MapSet.new()
  end

  @doc "The shas among `shas` that are `present?/1`, with one ledger read per 10,000."
  @spec present_set(Enumerable.t()) :: MapSet.t()
  def present_set(shas) do
    if Config.serving?() do
      verified = verified_set(shas)
      shas |> Enum.reject(&MapSet.member?(verified, &1)) |> local_set() |> MapSet.union(verified)
    else
      local_set(shas)
    end
  end

  defp local_set(shas), do: shas |> Enum.filter(&local?/1) |> MapSet.new()

  @doc "Whether a blob name is a lowercase SHA256 digest, with no path components."
  def valid_sha256?(sha256) when is_binary(sha256), do: Regex.match?(~r/\A[0-9a-f]{64}\z/, sha256)
  def valid_sha256?(_), do: false

  @doc """
  Marks a stored blob as relied on now by setting its mtime. Never creates
  the file: a blob that is gone is `{:error, :enoent}`.
  """
  @spec refresh(String.t()) :: :ok | {:error, term()}
  def refresh(sha256) do
    if valid_sha256?(sha256), do: refresh_path(blob_path(sha256)), else: {:error, :invalid_sha256}
  end

  @doc """
  Whether a stored blob can be reused (`local?/1`), refreshing it when it
  can. A refresh the filesystem refuses (a blob another user owns) still
  reuses it; a blob gone by then does not. A remote copy is never reused:
  ingest staging needs the bytes on this host.
  """
  @spec reuse?(String.t()) :: boolean()
  def reuse?(sha256), do: local?(sha256) and refresh(sha256) != {:error, :enoent}

  # The path is the store joined with a validated digest.
  # sobelow_skip ["Traversal.FileModule"]
  defp refresh_path(path) do
    now = System.os_time(:second)
    :file.write_file_info(path, file_info(atime: now, mtime: now), [{:time, :posix}])
  end

  @doc """
  Move a content-addressed file from `source_path` into the store under
  `sha256`. Bytes are copied to a private staging file, verified, then atomically
  published. Retries with an already moved source verify the stored blob and
  refresh its mtime; a blob that is gone by then is `{:error, :source_missing}`.
  A digest mismatch returns `{:error, :checksum_mismatch}`.

  `encoding: :zstd` stores a single zstd frame (`Portal.ArtifactStore.Zstd`)
  under the SHA256 of its decoded bytes, and both checks hash those. The
  default, `:identity`, hashes the bytes as stored and never decodes.

  Returns `{:ok, %{sha256:, disk_path:, byte_size:}}` or `{:error, reason}`.
  """
  @spec put(String.t(), Path.t(), keyword()) ::
          {:ok, %{sha256: String.t(), disk_path: Path.t(), byte_size: non_neg_integer()}}
          | {:error, term()}
  def put(sha256, source_path, opts \\ []) do
    encoding = Keyword.get(opts, :encoding, :identity)

    cond do
      not valid_sha256?(sha256) -> {:error, :invalid_sha256}
      encoding not in [:identity, :zstd] -> {:error, :invalid_encoding}
      true -> put_blob(sha256, source_path, encoding)
    end
  end

  # The digest is validated in put/3; source_path comes from the runner's files
  # directory. Refuse symlinks before moving any worker-produced file to the host.
  # sobelow_skip ["Traversal.FileModule"]
  defp put_blob(sha256, source_path, encoding) do
    File.mkdir_p!(path())
    dest = blob_path(sha256)

    cond do
      symlink?(dest) or symlink?(source_path) ->
        {:error, :invalid_source}

      File.regular?(source_path) ->
        publish(sha256, source_path, dest, encoding)

      File.regular?(dest) ->
        reuse(sha256, dest, encoding)

      true ->
        {:error, :source_missing}
    end
  end

  # Refresh before verifying: a GC that renamed the blob away after this
  # refresh sees the new mtime and renames it back, so one retry covers the
  # instant it is not under its name.
  defp reuse(sha256, dest, encoding) do
    with refreshed when refreshed != {:error, :enoent} <- refresh_path(dest),
         :ok <- verify_reused(dest, sha256, encoding) do
      {:ok, %{sha256: sha256, disk_path: dest, byte_size: file_size(dest)}}
    else
      {:error, :enoent} -> {:error, :source_missing}
      other -> other
    end
  end

  defp verify_reused(dest, sha256, encoding) do
    case verify_digest(dest, sha256, encoding) do
      {:error, :enoent} ->
        Process.sleep(50)
        verify_digest(dest, sha256, encoding)

      other ->
        other
    end
  end

  # Staging on the store filesystem makes publication one atomic rename, so
  # readers never see a partial copy. Paths come from the store and a validated
  # digest; put_blob/3 checked source_path.
  # sobelow_skip ["Traversal.FileModule"]
  defp publish(sha256, source_path, dest, encoding) do
    staged = staging_path(sha256)

    try do
      with :ok <- File.cp(source_path, staged),
           :ok <- verify_digest(staged, sha256, encoding),
           :ok <- File.chmod(staged, 0o644),
           :ok <- File.rename(staged, dest) do
        _ = File.rm(source_path)
        {:ok, %{sha256: sha256, disk_path: dest, byte_size: file_size(dest)}}
      end
    after
      File.rm(staged)
    end
  end

  # Hash in bounded chunks: native artifacts need not fit in the portal heap.
  # Only store paths constructed in put_blob/3 and publish/4 reach this helper.
  # sobelow_skip ["Traversal.FileModule"]
  defp verify_digest(file, expected, :identity) do
    actual =
      file
      |> File.stream!(64 * 1024)
      |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, hash ->
        :crypto.hash_update(hash, chunk)
      end)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if actual == expected, do: :ok, else: {:error, :checksum_mismatch}
  rescue
    error in File.Error -> {:error, error.reason}
  end

  # A frame is never larger than the cap it may decode to plus block overhead.
  # Same store paths as the clause above.
  # sobelow_skip ["Traversal.FileModule"]
  defp verify_digest(file, expected, :zstd) do
    with {:ok, %File.Stat{size: size}} when size <= @max_frame <- File.stat(file),
         {:ok, bytes} <- File.read(file),
         {:ok, ^expected} <- Zstd.sha256(bytes) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :checksum_mismatch}
    end
  end

  defp symlink?(path) do
    match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end
end
