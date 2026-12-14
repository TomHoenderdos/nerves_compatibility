defmodule Portal.HexCache do
  @moduledoc """
  The host side of the shared Hex cache (`Portal.Builder.hex_cache/0`).

  Builds mount the cache read-only and report their own downloads and the
  cached tarballs they used as `hex_cache` in `result.json`. After the
  container exits and before ingest, `Portal.Workers.Build` calls `promote/3`:

    * a download enters the cache only once its bytes hash to the outer
      checksum in the signed registry on `repo.hex.pm`
      (`Compatibility.HexCache.promote/5` lists every check);
    * the worker's reported checksum and path are never used: the source path
      is rebuilt from the run id and the validated name and version;
    * used tarballs get their times refreshed so `Portal.Workers.Sweep` evicts
      by last use.

  The registry lookup is CDN-only, cached an hour, spends no hex.pm API quota,
  and fails fast; a rate limit or outage skips the rest of the promotion.
  """

  alias Portal.Builder

  @type counts :: %{
          promoted: non_neg_integer(),
          refused: non_neg_integer(),
          skipped: non_neg_integer(),
          ignored: non_neg_integer(),
          touched: non_neg_integer()
        }

  @doc """
  Promotes the downloads `result` reports for `run_id` into the Hex cache and
  refreshes the tarballs it used. Options: `:release_checksum` (the lookup),
  `:hex_cache` (the cache root) and `:scratch_root`, each defaulting to the
  configured one.
  """
  @spec promote(map() | nil, String.t(), keyword()) :: counts()
  def promote(result, run_id, opts \\ [])

  def promote(%{"hex_cache" => %{} = report} = result, run_id, opts) when is_binary(run_id) do
    root = Keyword.get_lazy(opts, :hex_cache, &Builder.hex_cache/0)
    lookup = Keyword.get_lazy(opts, :release_checksum, &default_lookup/0)
    scratch = Keyword.get_lazy(opts, :scratch_root, &Builder.scratch_root/0)

    work = Path.join([scratch, Builder.safe_name(run_id), "work"])
    source = work |> Path.join("hex-home") |> Compatibility.HexCache.packages_dir()
    locked = Compatibility.HexCache.locked_pairs(result)

    report["misses"]
    |> Compatibility.HexCache.promote(source, root, lookup, trusted: work)
    |> Map.put(:touched, Compatibility.HexCache.touch(report["hits"], root, locked))
  end

  def promote(_result, _run_id, _opts),
    do: %{promoted: 0, refused: 0, skipped: 0, ignored: 0, touched: 0}

  @doc """
  The bytes of the cached tarball of `name` at `version`, read once and only
  from a regular file in real directories no larger than
  `Compatibility.StaticPriv.max_tarball_bytes/0`; `:miss` otherwise. Nothing
  here says the bytes are the release's: `Portal.HexDeps.tarball/3`, the one
  caller, uses them only when they hash to the registry's outer checksum.
  Options: `:hex_cache`, the cache root.
  """
  @spec cached_tarball(String.t(), String.t(), keyword()) :: {:ok, binary()} | :miss
  def cached_tarball(name, version, opts \\ []) do
    root = Keyword.get_lazy(opts, :hex_cache, &Builder.hex_cache/0)
    max = Compatibility.StaticPriv.max_tarball_bytes()

    with {:ok, {name, version}} <-
           Compatibility.HexCache.pair(%{"name" => name, "version" => version}),
         path =
           Path.join(
             Compatibility.HexCache.packages_dir(root),
             Compatibility.HexCache.tarball_name(name, version)
           ),
         true <- real_file?(root, path),
         {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= max <- read(path, max) do
      {:ok, bytes}
    else
      _ -> :miss
    end
  end

  # By `lstat`: the cache's one writer creates no symlinks.
  # sobelow_skip ["Traversal.FileModule"]
  defp real_file?(root, path) do
    dirs = [Path.join(root, "packages"), Compatibility.HexCache.packages_dir(root)]

    Enum.all?(dirs, &match?({:ok, %File.Stat{type: :directory}}, File.lstat(&1))) and
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  # The path is built from a validated name and version under the cache root.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path, max), do: File.open(path, [:read, :raw, :binary], &IO.binread(&1, max + 1))

  defp default_lookup do
    :portal
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:release_checksum, &registry_checksum/2)
  end

  # Connect plus receive stay within `Compatibility.HexCache.lookup_timeout_ms/0`.
  defp registry_checksum(name, version) do
    half = div(Compatibility.HexCache.lookup_timeout_ms(), 2)

    Portal.HexDeps.outer_checksum(name, version,
      retry: false,
      receive_timeout: half,
      connect_options: [timeout: half]
    )
  end
end
