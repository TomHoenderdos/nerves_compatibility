defmodule NccAgent.BuildCache do
  @moduledoc """
  A remote builder's read-only copy of the portal's shared L2 build cache.

  Before a lease's container starts, `prepare/4` asks the portal which L2
  objects of the lease's image it lacks (`NccAgent.Client.build_cache/4`),
  downloads them through short-lived presigned URLs, and extracts them into
  `<data>/build-cache/<slug>/<key>`, which `NccAgent.Job` mounts read-only at
  `/build-cache` as on a home host. The agent holds no S3 key and never
  writes the bucket; the portal never promotes a remote run's candidates.

  Every object goes through the portal's own install code
  (`Compatibility.BuildCache.Install`, `.Tarball`, `.Tree`): SHA-256 against
  the portal's listing, bounded extraction, validated links, and modes the
  build user can read but never write. Keys and slugs are validated before
  they name a path. A URL is never logged: its query is a credential.

  Budget: `Compatibility.BuildCache.prefetch_budget/0`. Low disk, a
  transport error or timeout, or five failures in a row stop it. Two slots
  never fill one slug at once; the second builds with what is there.
  Nothing here fails a lease.

  A slug stops growing at `NCC_BUILD_CACHE_MAX_GB` and is never evicted
  from, since another slot may be building from it. A slug unused for
  `@stale_after_days` days is removed whole.
  """

  require Logger

  alias Compatibility.BuildCache
  alias Compatibility.BuildCache.{Install, Tarball, Tree}
  alias Compatibility.Builder.Argv
  alias NccAgent.{Client, Config, Fs}

  @object_timeout_ms 120_000
  @offer_timeout_ms 90_000
  @connect_timeout_ms 10_000
  @min_get_ms 1_000
  @max_failures_in_a_row 5
  @min_free_bytes 10 * 1024 * 1024 * 1024
  @stale_after_days 7
  @max_have 20_000
  @pruning ".pruning-"

  @type counts :: %{
          offered: non_neg_integer(),
          downloaded: non_neg_integer(),
          discarded: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer(),
          bytes: non_neg_integer(),
          extracted_bytes: non_neg_integer()
        }

  @doc """
  Fetches what the portal offers for `claim`'s image and returns `{dir |
  nil, line}`: the slug dir to mount at `/build-cache` (nil when it holds no
  entry or the image is not shareable) and a one-line summary. Never raises.

  Options (tests): `:budget_bytes`, `:extracted_budget_bytes`, `:budget_ms`,
  `:min_free_bytes`, `:free_bytes` (a `fn dir -> bytes | nil`).
  """
  @spec prepare(Req.Request.t(), map(), Config.t(), keyword()) :: {Path.t() | nil, String.t()}
  def prepare(req, claim, config, opts \\ []) do
    case slug(claim) do
      {:ok, slug} ->
        root = Config.path(config, :build_cache)
        dir = Path.join(root, slug)
        # Even without the lock: a slot mounting another's fill must not see it pruned.
        mark_in_use(dir)
        prune(root, slug)
        line = with_lock(slug, fn -> fill(req, claim["lease_id"], dir, slug, config, opts) end)
        {if(entries(dir) != [], do: dir), line}

      :error ->
        {nil, "build cache: the image digest is not shareable; building without it"}
    end
  rescue
    e ->
      Logger.warning("build cache prepare raised: #{Exception.message(e)}")
      {nil, "build cache: skipped after an error; building without it"}
  catch
    kind, reason ->
      Logger.warning("build cache prepare failed: #{show({kind, reason})}")
      {nil, "build cache: skipped after an error; building without it"}
  end

  # Must match `Portal.Builder.cache_slug/1`.
  defp slug(%{"image" => %{"digest" => digest}}) when is_binary(digest) do
    slug = Argv.safe_name(digest)
    if BuildCache.shareable_slug?(slug), do: {:ok, slug}, else: :error
  end

  defp slug(_claim), do: :error

  defp with_lock(slug, fun) do
    case try_lock(slug, fun) do
      {:ok, result} -> result
      :busy -> "build cache: another slot is filling #{slug}; building with what it holds"
    end
  end

  # Never waited for. Both fill and prune of a slug run under it.
  defp try_lock(slug, fun) do
    lock = {{__MODULE__, slug}, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        {:ok, fun.()}
      after
        :global.del_lock(lock, [node()])
      end
    else
      :busy
    end
  end

  # Not `File.touch/1`, which would create a file where a prune just renamed the dir.
  # sobelow_skip ["Traversal.FileModule"]
  defp mark_in_use(dir) do
    _ = :file.change_time(String.to_charlist(dir), :calendar.local_time())
    :ok
  end

  # `dir` is `<data>/build-cache/<validated slug>`.
  # sobelow_skip ["Traversal.FileModule"]
  defp fill(req, lease_id, dir, slug, config, opts) do
    File.mkdir_p!(dir)
    # Whatever the umask: the build user must reach the mount's root.
    File.chmod!(Path.dirname(dir), 0o755)
    File.chmod!(dir, 0o755)
    mark_in_use(dir)
    remove_leftovers(dir)
    budget = budget(opts, config, dir)

    have = dir |> entries() |> Enum.take(@max_have)
    timeout = min(@offer_timeout_ms, remaining(budget))

    case Client.build_cache(req, lease_id, have, max(timeout, 1)) do
      {:ok, %{"slug" => ^slug, "entries" => entries}} ->
        candidates = candidates(entries, MapSet.new(have))
        counts = run(candidates, dir, budget)
        summary(slug, counts)

      {:ok, _other} ->
        "build cache: the portal's offer names another image; building without new entries"

      {:error, reason} ->
        Logger.warning("build cache offer for #{lease_id} failed: #{show(reason)}")
        "build cache: no offer from the portal; building with what is local"
    end
  end

  defp budget(opts, config, dir) do
    defaults = BuildCache.prefetch_budget()

    %{
      max_slug: config.build_cache_max_bytes,
      slug_used: disk_usage(dir),
      bytes: Keyword.get(opts, :budget_bytes, defaults.bytes),
      extracted: Keyword.get(opts, :extracted_budget_bytes, defaults.extracted_bytes),
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, defaults.ms),
      min_free: Keyword.get(opts, :min_free_bytes, @min_free_bytes),
      free_bytes: Keyword.get(opts, :free_bytes, &free_bytes/1)
    }
  end

  defp remaining(budget), do: max(budget.deadline - System.monotonic_time(:millisecond), 0)

  @doc """
  The published entries in `dir`: names that are cache keys. Staging names
  and anything else are not entries.
  """
  @spec entries(Path.t()) :: [String.t()]
  # sobelow_skip ["Traversal.FileModule"]
  def entries(dir) do
    case File.ls(dir) do
      {:ok, names} -> names |> Enum.filter(&BuildCache.key?/1) |> Enum.sort()
      {:error, _} -> []
    end
  end

  # Under the slug's lock, so no fetch is using them.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_leftovers(dir) do
    for name <- File.ls!(dir),
        String.contains?(name, ".tmp."),
        do: File.rm_rf(Path.join(dir, name))
  end

  @doc false
  @spec candidates(term(), MapSet.t()) :: [map()]
  def candidates(entries, have) when is_list(entries) do
    max_object = Tarball.max_object_bytes()

    entries
    |> Enum.flat_map(fn
      %{"key" => key, "sha256" => sha, "size" => size, "url" => url}
      when is_integer(size) and size > 0 ->
        if BuildCache.key?(key) and BuildCache.sha256?(sha) and size <= max_object and
             http_url?(url) and not MapSet.member?(have, key),
           do: [%{key: key, sha256: sha, size: size, url: url}],
           else: []

      _ ->
        []
    end)
    |> Enum.uniq_by(& &1.key)
  end

  def candidates(_entries, _have), do: []

  defp http_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        host != ""

      _ ->
        false
    end
  end

  defp http_url?(_url), do: false

  defp run(candidates, dir, budget) do
    counts = %{
      offered: length(candidates),
      downloaded: 0,
      discarded: 0,
      failed: 0,
      skipped: 0,
      bytes: 0,
      extracted_bytes: 0
    }

    candidates
    |> Enum.reduce({counts, {:go, 0}}, &fetch(&1, &2, dir, budget))
    |> elem(0)
  end

  defp fetch(entry, {counts, state}, dir, budget) do
    cond do
      state == :stop or remaining(budget) < @min_get_ms or
        counts.bytes + entry.size > budget.bytes or counts.extracted_bytes >= budget.extracted ->
        {bump(counts, :skipped), state}

      slug_full?(dir, counts, budget) ->
        {bump(counts, :skipped), :stop}

      low_disk?(dir, budget) ->
        {bump(counts, :skipped), :stop}

      true ->
        entry |> download_one(dir, budget) |> tally(entry, counts, state)
    end
  end

  # Stop rather than evict: deleting files under a running build would turn
  # a cache hit into a wrong result. An unmeasurable slug counts as full.
  defp slug_full?(dir, counts, budget) do
    full? =
      is_nil(budget.slug_used) or budget.slug_used + counts.extracted_bytes >= budget.max_slug

    if full? and counts.downloaded + counts.discarded + counts.failed + counts.skipped == 0 do
      Logger.info(
        "build cache #{Path.basename(dir)} is at its #{budget.max_slug}-byte cap: fetching nothing more"
      )
    end

    full?
  end

  @doc false
  @spec disk_usage(Path.t()) :: non_neg_integer() | nil
  # sobelow_skip ["CI.System"]
  def disk_usage(dir) do
    with {out, 0} <- System.cmd("du", ["-sk", dir], stderr_to_stdout: true),
         [kb | _] <- String.split(out, ~r/\s+/, trim: true),
         {kb, ""} <- Integer.parse(kb) do
      kb * 1024
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp low_disk?(dir, budget) do
    case budget.free_bytes.(dir) do
      free when is_integer(free) and free < budget.min_free ->
        Logger.warning(
          "build cache fetch into #{dir} stopped: #{free} bytes free, under #{budget.min_free}"
        )

        true

      _ ->
        false
    end
  end

  defp tally({:ok, bytes, extracted}, _entry, counts, _state),
    do: {add(bump(counts, :downloaded), bytes, extracted), {:go, 0}}

  defp tally({:discarded, bytes, extracted}, _entry, counts, _state),
    do: {add(bump(counts, :discarded), bytes, extracted), {:go, 0}}

  defp tally({:error, reason}, entry, counts, state) do
    Logger.warning("build cache object #{entry.key} not fetched: #{show(reason)}")

    next =
      case {stop?(reason), state} do
        {true, _} -> :stop
        {false, :stop} -> :stop
        {false, {:go, n}} when n + 1 >= @max_failures_in_a_row -> :stop
        {false, {:go, n}} -> {:go, n + 1}
      end

    {bump(counts, :failed), next}
  end

  defp add(counts, bytes, extracted),
    do: %{
      counts
      | bytes: counts.bytes + bytes,
        extracted_bytes: counts.extracted_bytes + extracted
    }

  defp bump(counts, field), do: Map.update!(counts, field, &(&1 + 1))

  # The store is unwell or the budget gone; other errors are that object's.
  defp stop?(reason) when reason in [:timeout, :budget_spent], do: true
  defp stop?({:status, status}) when status in [401, 403] or status >= 500, do: true
  defp stop?({tag, _}) when tag in [:exit, :exception], do: true
  defp stop?(%{__exception__: true}), do: true
  defp stop?(_reason), do: false

  # `dir` is the validated slug dir and `entry.key` a validated 64-hex key.
  # sobelow_skip ["Traversal.FileModule"]
  defp download_one(entry, dir, budget) do
    dest = Path.join(dir, entry.key)
    staging = dest <> ".tmp." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    tar = staging <> ".tar.gz"

    try do
      with {:ok, got} <- get(entry, tar, object_timeout(budget)),
           :ok <- Install.verify_sha(got.sha256, entry.sha256) do
        timeout = object_timeout(budget)

        case Install.install(tar, staging, dest,
               timeout_ms: timeout,
               before_publish: &readable_by_build_user/1
             ) do
          {:ok, extracted} ->
            {:ok, got.bytes, extracted}

          {:discarded, extracted} ->
            {:discarded, got.bytes, extracted}

          {:error, {:unpack, :timeout}} when timeout < @object_timeout_ms ->
            {:error, :budget_spent}

          {:error, reason} ->
            {:error, reason}
        end
      end
    after
      _ = File.rm(tar)
      _ = File.rm_rf(staging)
    end
  end

  # Owned by the agent, readable by the build user: the worker only copies
  # entries out, so root ownership keeps them unwritable even without the
  # read-only mount.
  defp readable_by_build_user(staging) do
    with :ok <- Tree.readable_modes(staging), do: Fs.own_tree(staging)
  end

  defp object_timeout(budget), do: budget |> remaining() |> min(@object_timeout_ms)

  # A task killed at `timeout`: Req's receive timeout measures inactivity,
  # not total time.
  defp get(entry, tar, timeout) do
    task =
      Task.async(fn ->
        try do
          stream_to(entry, tar)
        catch
          kind, reason -> {:error, {kind_tag(kind), show(reason)}}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:exit, show(reason)}}
      nil -> {:error, :timeout}
    end
  end

  defp kind_tag(:error), do: :exception
  defp kind_tag(kind), do: kind

  # sobelow_skip ["Traversal.FileModule"]
  defp stream_to(entry, tar) do
    File.open!(tar, [:write, :binary, :raw], fn io ->
      Req.get(entry.url,
        retry: false,
        redirect: false,
        decode_body: false,
        compressed: false,
        receive_timeout: 60_000,
        connect_options: [timeout: @connect_timeout_ms],
        into: collector(io, entry.size)
      )
    end)
    |> finish()
  end

  defp collector(io, max_bytes) do
    fn {:data, chunk}, {req, resp} ->
      acc = Req.Response.get_private(resp, :bc, %{bytes: 0, hash: :crypto.hash_init(:sha256)})
      bytes = acc.bytes + byte_size(chunk)

      cond do
        resp.status != 200 ->
          {:cont, {req, resp}}

        bytes > max_bytes ->
          {:halt, {req, Req.Response.put_private(resp, :bc, Map.put(acc, :too_large, true))}}

        true ->
          :ok = IO.binwrite(io, chunk)
          acc = %{acc | bytes: bytes, hash: :crypto.hash_update(acc.hash, chunk)}
          {:cont, {req, Req.Response.put_private(resp, :bc, acc)}}
      end
    end
  end

  defp finish({:ok, %Req.Response{status: 200} = resp}) do
    case Req.Response.get_private(resp, :bc) do
      %{too_large: true} ->
        {:error, :larger_than_listed}

      %{bytes: bytes, hash: hash} ->
        {:ok, %{bytes: bytes, sha256: Base.encode16(:crypto.hash_final(hash), case: :lower)}}

      nil ->
        {:error, :empty}
    end
  end

  defp finish({:ok, %Req.Response{status: status}}), do: {:error, {:status, status}}
  defp finish({:error, reason}), do: {:error, reason}

  defp summary(slug, counts) do
    "build cache #{slug}: #{counts.downloaded} downloaded, #{counts.discarded} discarded, " <>
      "#{counts.failed} failed, #{counts.skipped} skipped of #{counts.offered} offered " <>
      "(#{counts.bytes} bytes)"
  end

  # Every build touches its slug before it starts, so an old mtime means unused.
  # sobelow_skip ["Traversal.FileModule"]
  defp prune(root, keep) do
    cutoff = System.os_time(:second) - @stale_after_days * 86_400

    with {:ok, names} <- File.ls(root) do
      for name <- names,
          String.starts_with?(name, @pruning),
          do: File.rm_rf(Path.join(root, name))

      for name <- names,
          name != keep,
          BuildCache.shareable_slug?(name),
          stale?(Path.join(root, name), cutoff),
          do: prune_locked(root, name, cutoff)
    end

    :ok
  end

  defp prune_locked(root, name, cutoff),
    do: try_lock(name, fn -> prune_one(root, name, cutoff) end)

  # sobelow_skip ["Traversal.FileModule"]
  defp stale?(path, cutoff) do
    match?(
      {:ok, %File.Stat{type: :directory, mtime: mtime}} when mtime < cutoff,
      File.lstat(path, time: :posix)
    )
  end

  # Rechecked under the lock: slots mark a slug in use before locking. The
  # rename hides it from later prepares before the slow removal.
  # sobelow_skip ["Traversal.FileModule"]
  defp prune_one(root, name, cutoff) do
    path = Path.join(root, name)
    doomed = Path.join(root, @pruning <> name)

    if stale?(path, cutoff) and File.rename(path, doomed) == :ok do
      Logger.info("build cache: removing #{name}, unused for #{@stale_after_days} days")
      File.rm_rf(doomed)
    end

    :ok
  end

  @doc false
  @spec free_bytes(Path.t()) :: non_neg_integer() | nil
  # sobelow_skip ["CI.System"]
  def free_bytes(dir) do
    with {out, 0} <- System.cmd("df", ["-Pk", dir], stderr_to_stdout: true),
         [_header, line | _] <- String.split(out, "\n", trim: true),
         [_fs, _blocks, _used, avail | _] <- String.split(line, ~r/\s+/, trim: true),
         {kb, ""} <- Integer.parse(avail) do
      kb * 1024
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # A presigned query string is a credential until it expires.
  @doc false
  @spec show(term()) :: String.t()
  def show(term) do
    term
    |> inspect(printable_limit: 200)
    |> String.replace(~r/\?[^\s"']*/, "?<query removed>")
  end
end
