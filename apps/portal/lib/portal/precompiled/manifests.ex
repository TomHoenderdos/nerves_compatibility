defmodule Portal.Precompiled.Manifests do
  @moduledoc """
  Manifests as bytes. A batch names the SHA-256 of each package's manifest,
  so the manifest a client receives must be the bytes that were hashed, not
  a fresh render. Rendered by a batch when the package's inputs changed
  (`Portal.Precompiled.Batches`), stored in `Portal.ArtifactStore` by hash,
  served from there.

  Stored as one zstd frame (`compress/1`) under the SHA-256 of the
  uncompressed bytes; blobs stored plain before that still read.
  """
  require Logger
  import Ecto.Query, only: [from: 2]
  alias Portal.{ArtifactStore, Catalog}
  alias Portal.ArtifactStore.Zstd
  alias Portal.Precompiled.ManifestRef

  @formats [2, 3]

  @doc """
  The `"format"` value of every manifest document
  (`Portal.Catalog.precompiled_manifest/1`), and so its shape
  (`Portal.Precompiled.ManifestDocument`): a client reads a document only
  when it carries a value it knows. It is also the `format` a
  `Portal.Precompiled.ManifestRef` row records for the shas it names.

  Config, `config :portal, Portal.Precompiled.Manifests, format:`, 2 or 3;
  anything else raises (`Portal.Application` reads it at boot). The portal
  writes format 2 until client 1.0, the first that reads format 3 (and only
  that), is published: client 0.10.6, the newest on Hex, reads format 2
  only. Setting it to 3 is the whole switch; the next batch renders every
  package again (`Portal.Precompiled.Batches`). The test env writes 3.
  """
  @spec format() :: 2 | 3
  def format do
    case Application.get_env(:portal, __MODULE__, [])[:format] do
      format when format in @formats ->
        format

      other ->
        raise ArgumentError,
              "config :portal, Portal.Precompiled.Manifests, format: must be 2 or 3, " <>
                "got #{inspect(other)}"
    end
  end

  @doc "The manifest (`Portal.Catalog.precompiled_manifest/1`) as bytes."
  @spec render(String.t(), 2 | 3) :: {:ok, binary()} | :none
  def render(package_name, format \\ format()),
    do: package_name |> Catalog.precompiled_manifest(format) |> encode()

  @doc """
  The manifest from one load of the package's catalog data, the same bytes
  `render/1` gives, and the package's stored shas this host lacked
  (`Portal.Catalog.precompiled_manifest_with_absent/1`).
  """
  @spec render_with_absent(String.t(), 2 | 3) :: %{
          manifest: {:ok, binary()} | :none,
          absent: [String.t()]
        }
  def render_with_absent(package_name, format \\ format()) do
    %{manifest: manifest, absent: absent} =
      Catalog.precompiled_manifest_with_absent(package_name, format)

    %{manifest: encode(manifest), absent: absent}
  end

  defp encode(nil), do: :none
  defp encode(manifest), do: {:ok, JSON.encode!(manifest)}

  @doc """
  Stores `bytes` zstd-compressed under the SHA-256 of `bytes` and returns
  it. A blob that already holds exactly these bytes, compressed or plain, is
  left as it is; any other blob under that name is replaced.
  """
  @spec store(binary()) :: {:ok, String.t()} | {:error, term()}
  def store(bytes) do
    sha = sha256(bytes)

    # A reused blob is refreshed, so the GC keeps it until its batch names it.
    with {:ok, ^bytes} <- read(sha),
         true <- ArtifactStore.reuse?(sha) do
      {:ok, sha}
    else
      _ -> put(sha, bytes)
    end
  end

  @doc "The bytes stored under `sha`, only when they hash to it."
  @spec read_intact(String.t()) :: {:ok, binary()} | :error
  def read_intact(sha) do
    with {:ok, bytes} <- read(sha),
         true <- sha256(bytes) == sha do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  @doc "Whether the store holds bytes under `sha` that hash to it."
  @spec intact?(String.t()) :: boolean()
  def intact?(sha) do
    # Hashes a zstd blob as it streams out, never building the decoded binary.
    case read_stored(sha) do
      {:ok, bytes} ->
        if Zstd.zstd?(bytes), do: Zstd.sha256(bytes) == {:ok, sha}, else: sha256(bytes) == sha

      :error ->
        false
    end
  end

  @doc "`bytes` as one zstd frame that records its content size."
  @spec compress(binary()) :: binary()
  # :zstd.compress/1 raises on empty input; finishing a fresh context does not.
  def compress("") do
    {:ok, ctx} = :zstd.context(:compress)
    empty_frame(ctx)
  end

  def compress(bytes), do: bytes |> :zstd.compress() |> IO.iodata_to_binary()

  defp empty_frame(ctx) do
    {:done, out} = :zstd.finish(ctx, "")
    IO.iodata_to_binary(out)
  after
    :zstd.close(ctx)
  end

  @doc """
  The uncompressed size of the blob under `sha`: the frame header's content
  size for a zstd blob, the file size for a plain one. `nil` when the blob is
  absent or its frame unreadable.
  """
  @spec decoded_size(String.t()) :: non_neg_integer() | nil
  def decoded_size(sha) do
    with true <- ArtifactStore.present?(sha),
         {:ok, head, size} <- read_head(ArtifactStore.blob_path(sha)) do
      decoded_size(head, size)
    else
      _ -> nil
    end
  end

  defp decoded_size(head, size) do
    case Zstd.zstd?(head) && Zstd.content_size(head) do
      false -> size
      {:ok, n} -> n
      :error -> nil
    end
  end

  @doc """
  One-off, run by an operator over rpc: compresses in place the manifest blobs
  still stored plain, one at a time, and keeps each mtime. Only shas with a
  `Portal.Precompiled.ManifestRef` whose bytes hash to their name are touched.
  Options: `:dry_run` (default true) only counts, `:budget_ms` (30 min; run
  again when `stopped_by_budget`), `:batch_size`, `:pause_ms`. A full disk ends
  the run (`stopped_by_full_disk`). `:before_rename` is a test hook called
  with each sha.
  """
  @spec compress_stored(keyword()) :: %{
          scanned: non_neg_integer(),
          compressed: non_neg_integer(),
          skipped: non_neg_integer(),
          bytes_before: non_neg_integer(),
          bytes_after: non_neg_integer(),
          stopped_by_budget: boolean(),
          stopped_by_full_disk: boolean()
        }
  def compress_stored(opts \\ []) do
    state = %{
      dry_run?: Keyword.get(opts, :dry_run, true),
      deadline:
        System.monotonic_time(:millisecond) +
          Keyword.get(opts, :budget_ms, :timer.minutes(30)),
      batch_size: Keyword.get(opts, :batch_size, 500),
      pause_ms: Keyword.get(opts, :pause_ms, 50),
      before_rename: Keyword.get(opts, :before_rename, fn _sha -> :ok end)
    }

    summary =
      compress_page("", state, %{
        scanned: 0,
        compressed: 0,
        skipped: 0,
        bytes_before: 0,
        bytes_after: 0,
        stopped_by_budget: false,
        stopped_by_full_disk: false
      })

    Logger.info("manifest compression dry_run=#{state.dry_run?} #{inspect(summary)}")
    summary
  end

  defp compress_page(after_sha, state, summary) do
    query =
      from(r in ManifestRef,
        where: r.sha256 > ^after_sha,
        distinct: true,
        order_by: r.sha256,
        limit: ^state.batch_size,
        select: r.sha256
      )

    case Portal.Repo.all(query) do
      [] ->
        summary

      shas ->
        if System.monotonic_time(:millisecond) >= state.deadline do
          %{summary | stopped_by_budget: true}
        else
          compress_shas(shas, state, summary)
        end
    end
  end

  defp compress_shas(shas, state, summary) do
    summary =
      Enum.reduce_while(shas, summary, fn sha, acc ->
        acc = count_compressed(sha, state, acc)
        {if(acc.stopped_by_full_disk, do: :halt, else: :cont), acc}
      end)

    if summary.stopped_by_full_disk do
      summary
    else
      Process.sleep(state.pause_ms)
      compress_page(List.last(shas), state, summary)
    end
  end

  defp count_compressed(sha, state, summary) do
    summary = %{summary | scanned: summary.scanned + 1}

    case compress_blob(sha, state) do
      {:ok, before, now} ->
        %{
          summary
          | compressed: summary.compressed + 1,
            bytes_before: summary.bytes_before + before,
            bytes_after: summary.bytes_after + now
        }

      :skipped ->
        %{summary | skipped: summary.skipped + 1}

      :full_disk ->
        Logger.warning("manifest compression stopped on a full disk at #{sha}")
        %{summary | skipped: summary.skipped + 1, stopped_by_full_disk: true}
    end
  end

  # Over the cap a frame would no longer read, so such a blob stays plain.
  defp compress_blob(sha, state) do
    with {:ok, bytes} <- read_stored(sha),
         false <- Zstd.zstd?(bytes),
         true <- byte_size(bytes) <= Zstd.cap() and sha256(bytes) == sha do
      frame = compress(bytes)

      case state.dry_run? || replace(sha, bytes, frame, state) do
        ok when ok in [true, :ok] -> {:ok, byte_size(bytes), byte_size(frame)}
        stopped when stopped in [:skipped, :full_disk] -> stopped
      end
    else
      _ -> :skipped
    end
  end

  # The staging name is one the GC cleans up after a crashed run.
  # sobelow_skip ["Traversal.FileModule"]
  # Paths are the store joined with a validated sha and a random suffix.
  defp replace(sha, bytes, frame, state) do
    suffix = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    staged = Path.join(ArtifactStore.path(), ".#{sha}-#{suffix}")
    dest = ArtifactStore.blob_path(sha)

    try do
      with :ok <- File.write(staged, frame, [:sync]),
           {:ok, written} <- File.read(staged),
           {:ok, ^bytes} <- Zstd.decode(written),
           :ok <- File.chmod(staged, 0o644),
           :ok <- state.before_rename.(sha),
           # Read just before the rename: a blob the GC took stays gone, and a
           # refresh made meanwhile is kept.
           {:ok, %File.Stat{type: :regular, mtime: mtime}} <- File.lstat(dest, time: :posix),
           :ok <- File.touch(staged, mtime),
           :ok <- File.rename(staged, dest) do
        :ok
      else
        {:error, :enoent} ->
          :skipped

        {:error, :enospc} ->
          :full_disk

        other ->
          Logger.warning("manifest compression skipped #{sha}: #{inspect(other, limit: 5)}")
          :skipped
      end
    after
      File.rm(staged)
    end
  end

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  # sobelow_skip ["Traversal.FileModule"]
  # Temporary file path is generated by the module; sha is calculated from the payload.
  defp put(sha, bytes) do
    tmp = Path.join(System.tmp_dir!(), "manifest-#{sha}-#{System.unique_integer([:positive])}")

    # `after`, not `rescue`: the staging file goes whatever the put does,
    # including an exit or throw. A put that succeeded has moved it already.
    try do
      with :ok <- File.write(tmp, compress(bytes)),
           {:ok, _} <- ArtifactStore.put(sha, tmp, encoding: :zstd) do
        {:ok, sha}
      end
    after
      cleanup_tmp(tmp)
    end
  end

  @doc "The uncompressed bytes stored under `sha`; a corrupt zstd blob is `:error`."
  @spec read(String.t()) :: {:ok, binary()} | :error
  def read(sha) do
    case read_stored(sha) do
      {:ok, bytes} -> if Zstd.zstd?(bytes), do: Zstd.decode(bytes), else: {:ok, bytes}
      :error -> :error
    end
  end

  # The blob's bytes as stored, compressed or plain.
  # sobelow_skip ["Traversal.FileModule"]
  # Path comes from ArtifactStore.blob_path of a sha validated by ArtifactStore.present?.
  defp read_stored(sha) do
    with true <- ArtifactStore.present?(sha),
         {:ok, bytes} <- File.read(ArtifactStore.blob_path(sha)) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  # A zstd frame header is at most 18 bytes.
  # sobelow_skip ["Traversal.FileModule"]
  # Path comes from ArtifactStore.blob_path of a sha validated by ArtifactStore.present?.
  defp read_head(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(io, 18) do
          head when is_binary(head) -> {:ok, head, size}
          _ -> {:ok, "", size}
        end
      after
        File.close(io)
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  # Path is a temporary file created and named by this module.
  defp cleanup_tmp(path) do
    _ = File.rm(path)
    :ok
  end
end
