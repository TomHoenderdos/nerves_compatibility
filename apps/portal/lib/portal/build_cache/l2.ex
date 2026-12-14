defmodule Portal.BuildCache.L2 do
  @moduledoc """
  The shared second layer of the dependency build cache: an S3 bucket on the
  private network. Home build hosts upload after a promotion and download
  before a build, so an entry one host compiled is restored on the others.

  Objects are `<slug>/<key>.tar.gz` (`object_key/2`): the worker image digest
  slug, the 64-hex cache key, a `Compatibility.BuildCache.Tarball`. Only
  `sha256_<64 hex>` slugs (not all zeros) are shared (`shareable_slug?/1`);
  any other slug names no one image. L2 is on only with a complete
  `Portal.BuildCache.L2.Config` and a local cache (`enabled?/0`).

  ## Writing

  Only `upload/5`, called by `Portal.BuildCache.Promotion` after it renamed an
  entry into place, writes the bucket, with the SHA-256 in `x-amz-meta-sha256`.
  All uploads of one promotion share one deadline, because they delay Ingest.
  With `max_bytes` set, `maybe_evict/1` starts `Portal.BuildCache.L2.Evict` in
  the background at most once an hour per node. Remote builders never write:
  they get presigned GETs per lease (`Portal.BuildCache.L2.Remote`).

  ## Reading

  The host cannot compute a build's keys without loading the package's
  `mix.exs`, the untrusted code the container isolates, and the container
  cannot reach the bucket. So `prefetch/3` lists `<slug>/` before every build
  and downloads, newest first, every object the local slug dir lacks. Budget
  per build: 2 GiB downloaded, 4 GiB extracted, 5 minutes, and no object over
  `Tarball.max_object_bytes/0`. An object over the remaining budget is
  skipped; a timeout, a transport error or low free space ends the loop.

  ## Why a downloaded entry is trusted

  The downloader cannot repeat Promotion's checks. It trusts the bucket as far
  as its writers: only hosts holding the read-write key can PUT, and each runs
  Promotion first. The integrity of L2 is the integrity of that key.

  The downloader still checks what a faulty transport could change: the
  SHA-256 must equal the metadata, and the size the listing. That detects
  corruption, not tampering, so plain `http` is acceptable only on the private
  network (`Config.insecure_endpoint?/1`, warned about by `log_state/0`).
  `Tarball.unpack/3` bounds inflation, allows only regular files and
  directories with safe names, recreates Mix's `priv`/`include` links only
  from a validated manifest, and walks the result with Promotion's rules. A
  refused object is not fetched again for 24 hours. Extraction goes to a
  staging name and is renamed only if the entry is still absent.

  ## Nothing here fails a build

  `upload/5` and `prefetch/3` never raise; failures are logged, counted in
  `Portal.BuildCache.L2.Stats`, and the build uses the local cache.
  """
  require Logger
  alias Compatibility.BuildCache.Tarball
  alias Portal.BuildCache.L2.{Client, Config, Evict, Prefetch, Stats}
  alias Portal.BuildCache.Staging

  @doc "Whether `slug` names one image by content: `sha256_<64 hex>`, not all zeros."
  @spec shareable_slug?(term()) :: boolean()
  defdelegate shareable_slug?(slug), to: Compatibility.BuildCache

  @spec object_key(String.t(), String.t()) :: String.t()
  defdelegate object_key(slug, key), to: Compatibility.BuildCache

  @doc "On only with a complete config and a local cache to restore into."
  @spec enabled?() :: boolean()
  def enabled?, do: match?({:ok, _}, Config.config()) and Portal.Builder.build_cache() != nil

  @spec status() :: map()
  def status do
    base = %{
      node: Staging.host(),
      endpoint: nil,
      bucket: nil,
      read_only?: false,
      max_bytes: nil
    }

    {state, base} =
      case Config.config() do
        {:ok, cfg} ->
          {:on,
           %{
             base
             | endpoint: cfg.endpoint,
               bucket: cfg.bucket,
               read_only?: cfg.read_only?,
               max_bytes: cfg.max_bytes
           }}

        :off ->
          {:off, base}

        {:error, _} ->
          {:incomplete, base}
      end

    snap = Stats.snapshot()

    base
    |> Map.put(:state, state)
    |> Map.put(:last_upload, snap.last_upload)
    |> Map.put(:last_download, snap.last_download)
    |> Map.put(:counters, Map.drop(snap, [:last_upload, :last_download]))
  end

  @doc """
  Uploads one promoted entry, best effort: `{:ok, bytes}` with the tarball
  size, `:skipped` when L2 is off or read-only or the slug is not shareable,
  `{:error, reason}` on any failure, never an exception or exit. Logs its own
  outcome and records it in `Stats`. Options: `:config` (default the active
  one) and `:timeout_ms`, the PUT's total time (default 120 s).
  """
  @spec upload(Path.t(), String.t(), String.t(), String.t() | :any, keyword()) ::
          {:ok, non_neg_integer()} | :skipped | {:error, term()}
  def upload(entry_dir, slug, key, package, opts \\ []) do
    case Keyword.get_lazy(opts, :config, &active_config/0) do
      %Config{read_only?: false} = cfg ->
        if shareable_slug?(slug) do
          do_upload(cfg, entry_dir, slug, key, package, opts)
        else
          Logger.info(
            "Build cache L2 upload of #{key} skipped: slug #{show(slug)} is not shareable"
          )

          :skipped
        end

      _ ->
        :skipped
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp show(term), do: inspect(term, printable_limit: 100)

  defp active_config do
    case Config.config() do
      {:ok, cfg} -> cfg
      _ -> nil
    end
  end

  # `entry_dir` is a promoted entry under the operator's cache root.
  # sobelow_skip ["Traversal.FileModule"]
  defp do_upload(cfg, entry_dir, slug, key, package, opts) do
    object = object_key(slug, key)
    tar = Staging.name(entry_dir) <> ".tar.gz"

    result =
      try do
        with {:ok, %{sha256: sha, bytes: bytes}} <- Tarball.pack(entry_dir, tar, package),
             :ok <- Client.put(cfg, object, tar, sha, Keyword.take(opts, [:timeout_ms])) do
          {:ok, bytes}
        end
      after
        _ = File.rm(tar)
      end

    case result do
      {:ok, bytes} ->
        Stats.record(:upload_ok, bytes)
        Logger.info("Build cache L2 upload of #{object}: #{bytes} bytes")
        {:ok, bytes}

      {:error, reason} ->
        Stats.record(:upload_failed)

        Logger.warning(
          "Build cache L2 upload of #{object} failed: #{inspect(reason, printable_limit: 200)}"
        )

        {:error, reason}
    end
  end

  @evict_interval_ms :timer.hours(1)

  @spec evict_interval_ms() :: pos_integer()
  def evict_interval_ms, do: @evict_interval_ms

  @doc """
  Starts `Portal.BuildCache.L2.Evict.run/2` in the background, at most once
  per `evict_interval_ms/0` on this node, and returns without waiting for it:
  `{:started, pid}`, or `:skipped` when the config is off, read-only or has
  no `max_bytes`, when an eviction already started within the interval, or
  when the task cannot be started. Never raises.

  Options: `:config` (default the active one), `:now_ms` (monotonic ms,
  default now), `:task_supervisor` (default `Portal.TaskSupervisor`); the
  rest go to `Evict.run/2`. A run that cannot be started gives its hour back.
  """
  @spec maybe_evict(keyword()) :: {:started, pid()} | :skipped
  def maybe_evict(opts \\ []) do
    {now, opts} = Keyword.pop_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)

    with {%Config{read_only?: false, max_bytes: max} = cfg, opts} when is_integer(max) <-
           Keyword.pop_lazy(opts, :config, &active_config/0),
         true <- Stats.claim_evict(now, @evict_interval_ms),
         {:ok, pid} <- start_evict(cfg, opts, now) do
      {:started, pid}
    else
      _ -> :skipped
    end
  rescue
    e ->
      Logger.warning("Build cache L2 eviction not started: #{Exception.message(e)}")
      :skipped
  catch
    kind, reason ->
      Logger.warning("Build cache L2 eviction not started: #{show({kind, reason})}")
      :skipped
  end

  # A run that cannot start gives the hour back, so the next promotion asks again.
  defp start_evict(cfg, opts, now) do
    {sup, opts} = Keyword.pop(opts, :task_supervisor, Portal.TaskSupervisor)

    case Task.Supervisor.start_child(sup, fn -> Evict.run(cfg, opts) end) do
      {:ok, pid} ->
        {:ok, pid}

      other ->
        Stats.release_evict(now)
        Logger.warning("Build cache L2 eviction not started: #{show(other)}")
        other
    end
  catch
    kind, reason ->
      Stats.release_evict(now)
      Logger.warning("Build cache L2 eviction not started: #{show({kind, reason})}")
      :error
  end

  @doc """
  Syncs the slug's objects missing from `slug_dir` into it, newest first,
  under a byte and time budget (see the moduledoc). Never raises; returns the
  counts for the caller to log.

  Options: `:config` (default the active one; nil does nothing),
  `:budget_bytes` (2 GiB downloaded), `:extracted_budget_bytes` (4 GiB
  extracted), `:budget_ms` (5 minutes), `:max_object_bytes`
  (`Tarball.max_object_bytes/0`), `:free_bytes` (a `fn dir -> bytes | nil`,
  default `Portal.Builder.free_bytes/1`) and `:min_free_bytes` (default
  `Portal.Builder.prefetch_min_free_bytes/0`).
  """
  @spec prefetch(Path.t(), String.t(), keyword()) :: %{
          listed: non_neg_integer(),
          candidates: non_neg_integer(),
          downloaded: non_neg_integer(),
          discarded: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer(),
          bytes: non_neg_integer(),
          extracted_bytes: non_neg_integer(),
          list_failed: boolean()
        }
  def prefetch(slug_dir, slug, opts \\ []) do
    case Keyword.get_lazy(opts, :config, &active_config/0) do
      %Config{} = cfg ->
        if shareable_slug?(slug) do
          Prefetch.run(cfg, slug_dir, slug, opts)
        else
          Logger.info("Build cache L2 prefetch skipped: slug #{show(slug)} is not shareable")
          Prefetch.empty_counts()
        end

      _ ->
        Prefetch.empty_counts()
    end
  rescue
    e ->
      Logger.warning("Build cache L2 prefetch of #{show(slug)} raised: #{Exception.message(e)}")
      %{Prefetch.empty_counts() | failed: 1}
  catch
    kind, reason ->
      Logger.warning(
        "Build cache L2 prefetch of #{show(slug)} failed: #{inspect({kind, reason}, printable_limit: 200)}"
      )

      %{Prefetch.empty_counts() | failed: 1}
  end

  @spec log_state() :: :ok
  def log_state do
    case Config.config() do
      {:ok, cfg} ->
        Logger.info(
          "Build cache L2 on: #{cfg.endpoint}/#{cfg.bucket}#{if cfg.read_only?, do: " (read-only)", else: ""}"
        )

        if msg = Config.max_gb_warning(), do: Logger.warning(msg)

        if Config.insecure_endpoint?(cfg) do
          Logger.warning(
            "Build cache L2 endpoint #{cfg.endpoint} is plain http outside the private network; " <>
              "entries can be tampered with in transit"
          )
        end

      :off ->
        Logger.info("Build cache L2 off")

      {:error, msg} ->
        Logger.warning("Build cache L2 off: #{msg}")
    end

    :ok
  end
end
