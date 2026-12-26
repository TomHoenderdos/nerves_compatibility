defmodule Portal.ArtifactStore.Gc do
  @moduledoc """
  Removes the blobs of this node's `Portal.ArtifactStore` that nothing serves or reads,
  and at level `evict` the local copies of blobs the object store holds verified.
  Run nightly by `Portal.Workers.ArtifactGc` on every node that holds a store.

  Ingestion stages every blob a build hands over, but only the package's own files get
  a `catalog_artifact_memberships` row, and only blobs with one are ever served
  (`Portal.Catalog.published_sha256?/1`).

  A blob goes when all of these hold:

    * its name is a sha256 and it is a regular file, not a symlink;
    * its mtime is older than `min_age_days` (mtime means "last relied on");
    * no membership or `precompiled_system_tables` row names it;
    * it is no manifest to keep: no `precompiled_manifest_refs` row with a
      `last_named_at` in the last `manifest_keep_days` days (plus the six hours that
      column may lag), and the newest batch of neither stream names it.

  Each one is renamed to `.gc-<sha>-<rand>` and `lstat`ed there: an mtime newer than
  the cutoff means a reuse refreshed it just before the rename, so it is renamed back;
  otherwise it is unlinked. A reuse after the rename stores it again. The
  `catalog_artifacts` rows of removed blobs that still have no membership and no file
  go too, but not those of blobs with a verified object store copy: those rows are the
  bucket GC's (`Portal.ArtifactStore.Remote.Gc`), which deletes the object first.
  `.gc-*` leftovers of a crashed run and old staging files are cleaned up.

  With `evict: true` (level `evict`, `Portal.ArtifactStore.Remote.Config.evicting?/0`)
  the local copy of a named blob goes too when the ledger records a verified object
  store copy and its mtime is older than `evict_after_days` (14): the local store is
  then a hot cache, and the file stays servable through the object store. It goes by
  the same rename, `lstat` and unlink, against that cutoff, and its row stays.
  Manifests have no row, so they are never verified and never evicted. Only blobs the
  listing holds (older than `min_age_days`) are considered.

  A node that renders batches (it runs the `:maintenance` queue) evicts only while it
  serves from the object store (`Config.serving?/0`): its batch memo re-checks only
  absent shas, so a manifest it remembers may still list an evicted file, which only
  a redirect can then serve. Otherwise a run asked to evict logs one warning and
  evicts nothing.

  `find` writes the names to a file on the store's disk, read back line by line and
  checked in batches: the store can hold millions of files, more than a port's
  messages could be checked. A run stops when its time budget is spent; the next night
  continues.
  """

  require Logger

  import Ecto.Query, only: [from: 2]
  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.Precompiled.Stream, as: Streams
  alias Portal.Repo

  @default_min_age_days 2
  @default_manifest_keep_days 8
  @evict_after_days 14
  # `last_named_at` is bumped only when this old, so it can trail the newest batch by as much.
  @named_lag_s 6 * 3_600
  @default_budget_ms :timer.hours(2)
  @default_batch_size 1_000
  @default_pause_ms 100
  # A `.gc-*` file another run still holds is only microseconds old.
  @leftover_grace_s 3_600

  @sha ~r/\A[0-9a-f]{64}\z/
  @leftover ~r/\A\.gc-([0-9a-f]{64})-[0-9a-f]+\z/
  @staging ~r/\A\.[0-9a-f]{64}-[0-9a-f]{32}\z/
  @list ~r/\A\.gc-list-[0-9a-f]+\z/

  @referenced """
  SELECT s FROM unnest($1::text[]) AS t(s)
  WHERE EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.sha256 = t.s)
     OR EXISTS (SELECT 1 FROM precompiled_manifest_refs r
                WHERE r.sha256 = t.s AND r.last_named_at >= $2::timestamp)
     OR EXISTS (SELECT 1 FROM precompiled_system_tables y WHERE y.sha256 = t.s)
  """

  @delete_rows """
  DELETE FROM catalog_artifacts a
  WHERE a.sha256 = ANY($1::text[])
    AND a.remote_verified_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.sha256 = a.sha256)
  """

  @type summary :: %{
          mode: :on | :dry_run,
          scanned: non_neg_integer(),
          eligible: non_neg_integer(),
          removed: non_neg_integer(),
          restored: non_neg_integer(),
          bytes: non_neg_integer(),
          rows_deleted: non_neg_integer(),
          evicted: non_neg_integer(),
          evicted_bytes: non_neg_integer(),
          leftovers_removed: non_neg_integer(),
          stopped_by_budget: boolean()
        }

  @doc "The default minimum age, in days."
  def default_min_age_days, do: @default_min_age_days

  @doc "The default time budget of one run, in milliseconds."
  def budget_ms, do: @default_budget_ms

  @doc """
  One pass over the store. Options: `:root` (the store), `:mode` (`:on` or
  `:dry_run`, which counts what would go and changes nothing),
  `:min_age_days` (1 or more), `:manifest_keep_days` (1 or more), `:budget_ms`, `:batch_size`, `:pause_ms`,
  `:now` (posix seconds), `:evict` (default `false`) and `:evict_after_days`
  (1 or more, default 14). `:before_rename` is a test hook called with each
  sha just before its rename.
  """
  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    days = days!(opts, :min_age_days, @default_min_age_days)
    keep_days = days!(opts, :manifest_keep_days, @default_manifest_keep_days)
    evict_days = days!(opts, :evict_after_days, @evict_after_days)

    evict =
      case Keyword.get(opts, :evict, false) do
        evict when is_boolean(evict) -> evict and eviction_allowed?()
        _ -> raise ArgumentError, "evict must be a boolean"
      end

    collect(days, keep_days, Keyword.merge(opts, evict: evict, evict_after_days: evict_days))
  end

  defp eviction_allowed? do
    if renders_batches?() and not Config.serving?() do
      Logger.warning(
        "artifact gc: eviction skipped: this node renders batches but does not serve " <>
          "from the object store"
      )

      false
    else
      true
    end
  end

  # `Portal.Workers.PrecompiledBatch` runs on `:maintenance`; builders do not run it.
  defp renders_batches? do
    case :portal |> Application.get_env(Oban, []) |> Keyword.get(:queues) do
      queues when is_list(queues) ->
        case Keyword.get(queues, :maintenance, 0) do
          limit when is_integer(limit) -> limit > 0
          queue_opts when is_list(queue_opts) -> Keyword.get(queue_opts, :limit, 0) > 0
          _ -> false
        end

      _ ->
        false
    end
  end

  defp days!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      days when is_integer(days) and days >= 1 -> days
      _ -> raise ArgumentError, "#{key} must be an integer of 1 or more"
    end
  end

  defp collect(days, keep_days, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)

    state = %{
      root: Keyword.get_lazy(opts, :root, &ArtifactStore.path/0),
      mode: Keyword.get(opts, :mode, :on),
      min_age_minutes: days * 24 * 60,
      cutoff: now - days * 86_400,
      evict: Keyword.fetch!(opts, :evict),
      evict_cutoff: now - Keyword.fetch!(opts, :evict_after_days) * 86_400,
      named_since:
        DateTime.to_naive(DateTime.from_unix!(now - keep_days * 86_400 - @named_lag_s)),
      newest_named: newest_named(),
      now: now,
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, budget_ms()),
      pause_ms: Keyword.get(opts, :pause_ms, @default_pause_ms),
      before_rename: Keyword.get(opts, :before_rename, fn _sha -> :ok end)
    }

    summary = %{
      mode: state.mode,
      scanned: 0,
      eligible: 0,
      removed: 0,
      restored: 0,
      bytes: 0,
      rows_deleted: 0,
      evicted: 0,
      evicted_bytes: 0,
      leftovers_removed: 0,
      stopped_by_budget: false
    }

    summary =
      case listing(state) do
        {:ok, list} ->
          walk(list, summary, state, Keyword.get(opts, :batch_size, @default_batch_size))

        {:error, reason} ->
          Logger.warning("artifact gc: cannot list #{state.root}: #{inspect(reason)}")
          summary
      end

    Logger.info("artifact gc: " <> summary_line(summary))
    summary
  end

  # Kept whatever the ref's age: a signer outage must not retire the current manifests.
  # Matched here, not in SQL: the set is too large to send with every chunk.
  defp newest_named do
    for stream <- [:official, :beta],
        payload <- [newest_payload(Streams.resource(stream))],
        payload != nil,
        sha <- Map.values(JSON.decode!(payload)["manifests"] || %{}),
        into: MapSet.new(),
        do: sha
  end

  defp newest_payload(resource),
    do: Repo.one(from(b in resource, order_by: [desc: b.sequence], limit: 1, select: b.payload))

  # The list is the one `listing/1` wrote into the store.
  # sobelow_skip ["Traversal.FileModule"]
  defp walk(list, summary, state, batch_size) do
    list
    |> File.stream!()
    |> Stream.map(&(&1 |> String.trim_trailing("\n") |> Path.basename()))
    |> Stream.map(&classify/1)
    |> Stream.reject(&(&1 == :ignore))
    |> Stream.chunk_every(batch_size)
    |> Enum.reduce_while(summary, &batch(&1, &2, state))
  after
    File.rm(list)
  end

  @doc "The one log line of a run's summary."
  @spec summary_line(summary()) :: String.t()
  def summary_line(s) do
    "mode=#{s.mode} scanned=#{s.scanned} eligible=#{s.eligible} removed=#{s.removed} " <>
      "restored=#{s.restored} bytes=#{s.bytes} rows_deleted=#{s.rows_deleted} " <>
      "evicted=#{s.evicted} evicted_bytes=#{s.evicted_bytes} " <>
      "leftovers_removed=#{s.leftovers_removed} stopped_by_budget=#{s.stopped_by_budget}"
  end

  defp batch(entries, summary, state) do
    if System.monotonic_time(:millisecond) > state.deadline do
      {:halt, %{summary | stopped_by_budget: true}}
    else
      summary = process(entries, summary, state)
      if state.pause_ms > 0, do: Process.sleep(state.pause_ms)
      {:cont, summary}
    end
  end

  defp process(entries, summary, state) do
    blobs = for {:blob, sha} <- entries, do: sha
    leftovers = for {:leftover, sha, name} <- entries, do: {sha, name}
    staging = for {:staging, name} <- entries, do: name

    referenced = referenced(blobs ++ Enum.map(leftovers, &elem(&1, 0)), state)
    {kept, eligible} = Enum.split_with(blobs, &MapSet.member?(referenced, &1))
    evictable = evictable(kept, state)

    summary = %{
      summary
      | scanned: summary.scanned + length(blobs),
        eligible: summary.eligible + length(eligible)
    }

    case state.mode do
      :dry_run ->
        %{
          summary
          | bytes: summary.bytes + Enum.sum_by(eligible, &blob_size(state.root, &1)),
            evicted: summary.evicted + length(evictable),
            evicted_bytes: summary.evicted_bytes + Enum.sum_by(evictable, &elem(&1, 1))
        }

      :on ->
        summary
        |> remove_all(eligible, state)
        |> evict_all(evictable, state)
        |> clean_leftovers(leftovers, referenced, state)
        |> clean_staging(staging, state)
    end
  end

  defp remove_all(summary, shas, state) do
    {summary, removed} =
      Enum.reduce(shas, {summary, []}, fn sha, {acc, removed} ->
        case remove(sha, state.cutoff, state) do
          {:removed, size} ->
            {%{acc | removed: acc.removed + 1, bytes: acc.bytes + size}, [sha | removed]}

          :restored ->
            {%{acc | restored: acc.restored + 1}, removed}

          :skipped ->
            {acc, removed}
        end
      end)

    %{summary | rows_deleted: summary.rows_deleted + delete_rows(removed, state.root)}
  end

  # Named blobs with a verified object store copy, unused since the eviction
  # cutoff, with their sizes.
  defp evictable(_shas, %{evict: false}), do: []

  defp evictable(shas, state) do
    verified = ArtifactStore.verified_set(shas)

    for sha <- shas,
        MapSet.member?(verified, sha),
        size = old_size(state.root, sha, state.evict_cutoff),
        size != nil,
        do: {sha, size}
  end

  # Rows stay: the object store copy still serves the file.
  defp evict_all(summary, evictable, state) do
    Enum.reduce(evictable, summary, fn {sha, _size}, acc ->
      case remove(sha, state.evict_cutoff, state) do
        {:removed, size} ->
          %{acc | evicted: acc.evicted + 1, evicted_bytes: acc.evicted_bytes + size}

        :restored ->
          %{acc | restored: acc.restored + 1}

        :skipped ->
          acc
      end
    end)
  end

  # The store path is configured; the names are validated digests and a
  # random suffix.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(sha, cutoff, state) do
    path = Path.join(state.root, sha)
    held = Path.join(state.root, ".gc-#{sha}-#{suffix()}")
    state.before_rename.(sha)

    with :ok <- File.rename(path, held),
         {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} when mtime < cutoff <-
           File.lstat(held, time: :posix),
         :ok <- File.rm(held) do
      {:removed, size}
    else
      {:error, _gone} ->
        :skipped

      _fresh_or_not_regular ->
        restore(held, path)
    end
  end

  # Content-addressed: a copy stored under the name meanwhile holds the same
  # bytes, so overwriting it is harmless.
  # sobelow_skip ["Traversal.FileModule"]
  defp restore(held, path) do
    case File.rename(held, path) do
      :ok ->
        :restored

      {:error, reason} ->
        Logger.error("artifact gc: could not restore #{path}: #{inspect(reason)}")
        :skipped
    end
  end

  defp clean_leftovers(summary, leftovers, referenced, state) do
    Enum.reduce(leftovers, summary, fn {sha, name}, acc ->
      clean_leftover(
        acc,
        sha,
        Path.join(state.root, name),
        MapSet.member?(referenced, sha),
        state
      )
    end)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp clean_leftover(acc, sha, held, referenced?, state) do
    case File.lstat(held, time: :posix) do
      {:ok, %File.Stat{type: :regular, ctime: ctime, mtime: mtime}}
      when ctime < state.now - @leftover_grace_s and (referenced? or mtime >= state.cutoff) ->
        restored_leftover(acc, restore(held, Path.join(state.root, sha)))

      {:ok, %File.Stat{type: :regular, ctime: ctime}}
      when ctime < state.now - @leftover_grace_s ->
        removed_leftover(acc, File.rm(held))

      _ ->
        acc
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp clean_staging(summary, names, state) do
    Enum.reduce(names, summary, fn name, acc ->
      path = Path.join(state.root, name)

      case File.lstat(path, time: :posix) do
        {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime < state.cutoff ->
          removed_leftover(acc, File.rm(path))

        _ ->
          acc
      end
    end)
  end

  defp removed_leftover(acc, :ok), do: %{acc | leftovers_removed: acc.leftovers_removed + 1}
  defp removed_leftover(acc, _error), do: acc

  defp restored_leftover(acc, :restored), do: %{acc | restored: acc.restored + 1}
  defp restored_leftover(acc, :skipped), do: acc

  defp referenced([], _state), do: MapSet.new()

  # The statement is a module constant; its values are bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp referenced(shas, state) do
    %{rows: rows} = Repo.query!(@referenced, [shas, state.named_since])
    newest = Enum.filter(shas, &MapSet.member?(state.newest_named, &1))
    MapSet.new(Enum.map(rows, fn [sha] -> sha end) ++ newest)
  end

  defp delete_rows([], _root), do: 0

  # Only rows whose blob is still gone: a build may have stored it again
  # since the unlink. The statement is a module constant.
  # sobelow_skip ["SQL.Query"]
  defp delete_rows(shas, root) do
    case Enum.reject(shas, &File.exists?(Path.join(root, &1))) do
      [] -> 0
      gone -> Repo.query!(@delete_rows, [gone]).num_rows
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp blob_size(root, sha) do
    case File.lstat(Path.join(root, sha)) do
      {:ok, %File.Stat{type: :regular, size: size}} -> size
      _ -> 0
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp old_size(root, sha, cutoff) do
    case File.lstat(Path.join(root, sha), time: :posix) do
      {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} when mtime < cutoff -> size
      _ -> nil
    end
  end

  defp suffix, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

  defp classify(name) do
    cond do
      Regex.match?(@sha, name) -> {:blob, name}
      match = Regex.run(@leftover, name) -> {:leftover, Enum.at(match, 1), name}
      Regex.match?(@staging, name) -> {:staging, name}
      Regex.match?(@list, name) -> {:staging, name}
      true -> :ignore
    end
  end

  # Every dotfile and the blobs older than the cutoff, into a file this run
  # removes (a crashed run's goes as a staging leftover). The list path is the
  # store joined with a random suffix; `find` is a PATH lookup, run without a
  # shell, and its only variable argument is an integer.
  # sobelow_skip ["Traversal.FileModule", "CI.System"]
  defp listing(state) do
    with true <- File.dir?(state.root) || {:error, :not_a_directory},
         find when is_binary(find) <- System.find_executable("find") || {:error, :no_find} do
      list = Path.join(state.root, ".gc-list-#{suffix()}")

      args =
        ~w[. -mindepth 1 -maxdepth 1 -type f ( -name .* -o -mmin +#{state.min_age_minutes} )]

      case System.cmd(find, args, cd: state.root, into: File.stream!(list)) do
        {_, 0} ->
          {:ok, list}

        {_, status} ->
          Logger.warning("artifact gc: find exited with status #{status}")
          {:ok, list}
      end
    end
  end
end
