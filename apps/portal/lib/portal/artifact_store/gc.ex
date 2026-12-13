defmodule Portal.ArtifactStore.Gc do
  @moduledoc """
  Removes the blobs of this node's `Portal.ArtifactStore` that nothing
  serves or reads. Run nightly by `Portal.Workers.ArtifactGc` on every node
  that holds a store.

  Ingestion stages every blob a build hands over, its dependencies' too, but
  only the package's own files get a `catalog_artifact_memberships` row. The
  file endpoint and the manifests start from memberships
  (`Portal.Catalog.published_sha256?/1`), so a blob without one is never
  served.

  A blob goes when all of these hold:

    * its name is a sha256 and it is a regular file, not a symlink;
    * its mtime is older than `min_age_days` (mtime means "last relied on":
      `Portal.ArtifactStore.put/2` and every reuse path refresh it);
    * no membership, `precompiled_manifest_refs` row or
      `precompiled_system_tables` row names it.

  Each one is renamed to `.gc-<sha>-<rand>` in the same directory and
  `lstat`ed there: an mtime newer than the cutoff means a reuse refreshed it
  just before the rename, and it is renamed back; otherwise it is unlinked.
  A reuse that comes after the rename finds no blob and stores it again.
  After each batch the `catalog_artifacts` rows of the removed blobs that
  still have no membership and no file go too.

  It also removes `.gc-*` leftovers of a crashed run (restored instead when
  something names them or their mtime is fresh) and `ArtifactStore` staging
  leftovers (`.<sha>-<hex>`) older than `min_age_days`.

  The store can hold millions of files, so it is listed by `find` through a
  port, line by line, and checked against the database in batches. A run
  stops once its time budget is spent; the next night continues.
  """

  require Logger

  alias Portal.ArtifactStore
  alias Portal.Repo

  @default_min_age_days 2
  @default_budget_ms :timer.hours(2)
  @default_batch_size 1_000
  @default_pause_ms 100
  # A `.gc-*` file another run still holds is only microseconds old.
  @leftover_grace_s 3_600

  @sha ~r/\A[0-9a-f]{64}\z/
  @leftover ~r/\A\.gc-([0-9a-f]{64})-[0-9a-f]+\z/
  @staging ~r/\A\.[0-9a-f]{64}-[0-9a-f]{32}\z/

  @referenced """
  SELECT s FROM unnest($1::text[]) AS t(s)
  WHERE EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.sha256 = t.s)
     OR EXISTS (SELECT 1 FROM precompiled_manifest_refs r WHERE r.sha256 = t.s)
     OR EXISTS (SELECT 1 FROM precompiled_system_tables y WHERE y.sha256 = t.s)
  """

  @delete_rows """
  DELETE FROM catalog_artifacts a
  WHERE a.sha256 = ANY($1::text[])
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
  `:min_age_days` (1 or more), `:budget_ms`, `:batch_size`, `:pause_ms`,
  `:now` (posix seconds). `:before_rename` is a test hook called with each
  sha just before its rename.
  """
  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    case Keyword.get(opts, :min_age_days, @default_min_age_days) do
      days when is_integer(days) and days >= 1 -> collect(days, opts)
      _ -> raise ArgumentError, "min_age_days must be an integer of 1 or more"
    end
  end

  defp collect(days, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)

    state = %{
      root: Keyword.get_lazy(opts, :root, &ArtifactStore.path/0),
      mode: Keyword.get(opts, :mode, :on),
      min_age_minutes: days * 24 * 60,
      cutoff: now - days * 86_400,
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
      leftovers_removed: 0,
      stopped_by_budget: false
    }

    summary =
      case listing(state) do
        {:ok, stream} ->
          stream
          |> Stream.map(&classify/1)
          |> Stream.reject(&(&1 == :ignore))
          |> Stream.chunk_every(Keyword.get(opts, :batch_size, @default_batch_size))
          |> Enum.reduce_while(summary, &batch(&1, &2, state))

        {:error, reason} ->
          Logger.warning("artifact gc: cannot list #{state.root}: #{inspect(reason)}")
          summary
      end

    Logger.info("artifact gc: " <> summary_line(summary))
    summary
  end

  @doc "The one log line of a run's summary."
  @spec summary_line(summary()) :: String.t()
  def summary_line(s) do
    "mode=#{s.mode} scanned=#{s.scanned} eligible=#{s.eligible} removed=#{s.removed} " <>
      "restored=#{s.restored} bytes=#{s.bytes} rows_deleted=#{s.rows_deleted} " <>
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

    referenced = referenced(blobs ++ Enum.map(leftovers, &elem(&1, 0)))
    eligible = Enum.reject(blobs, &MapSet.member?(referenced, &1))

    summary = %{
      summary
      | scanned: summary.scanned + length(blobs),
        eligible: summary.eligible + length(eligible)
    }

    case state.mode do
      :dry_run ->
        %{summary | bytes: summary.bytes + Enum.sum_by(eligible, &blob_size(state.root, &1))}

      :on ->
        summary
        |> remove_all(eligible, state)
        |> clean_leftovers(leftovers, referenced, state)
        |> clean_staging(staging, state)
    end
  end

  defp remove_all(summary, shas, state) do
    {summary, removed} =
      Enum.reduce(shas, {summary, []}, fn sha, {acc, removed} ->
        case remove(sha, state) do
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

  # The store path is configured; the names are validated digests and a
  # random suffix.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(sha, state) do
    path = Path.join(state.root, sha)
    held = Path.join(state.root, ".gc-#{sha}-#{suffix()}")
    state.before_rename.(sha)

    with :ok <- File.rename(path, held),
         {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} when mtime < state.cutoff <-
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

  defp referenced([]), do: MapSet.new()

  # The statement is a module constant; the shas are a bound parameter.
  # sobelow_skip ["SQL.Query"]
  defp referenced(shas) do
    %{rows: rows} = Repo.query!(@referenced, [shas])
    MapSet.new(rows, fn [sha] -> sha end)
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

  defp suffix, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

  defp classify(name) do
    cond do
      Regex.match?(@sha, name) -> {:blob, name}
      match = Regex.run(@leftover, name) -> {:leftover, Enum.at(match, 1), name}
      Regex.match?(@staging, name) -> {:staging, name}
      true -> :ignore
    end
  end

  # Regular files only, never following a link: every dotfile (leftovers are
  # few) and the blobs older than the cutoff. One name per line, streamed.
  defp listing(state) do
    with true <- File.dir?(state.root) || {:error, :not_a_directory},
         find when is_binary(find) <- System.find_executable("find") || {:error, :no_find} do
      args = [
        state.root,
        "-mindepth",
        "1",
        "-maxdepth",
        "1",
        "-type",
        "f",
        "(",
        "-name",
        ".*",
        "-o",
        "-mmin",
        "+#{state.min_age_minutes}",
        ")"
      ]

      {:ok, Stream.resource(fn -> open(find, args) end, &next_line/1, &close/1)}
    end
  end

  defp open(find, args) do
    port =
      Port.open({:spawn_executable, find}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        {:line, 4096},
        args: args
      ])

    {port, ""}
  end

  defp next_line({port, acc}) when is_port(port) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        {[Path.basename(acc <> line)], {port, ""}}

      {^port, {:data, {:noeol, part}}} ->
        {[], {port, acc <> part}}

      {^port, {:exit_status, 0}} ->
        {:halt, {:done, acc}}

      {^port, {:exit_status, status}} ->
        Logger.warning("artifact gc: find exited with status #{status}")
        {:halt, {:done, acc}}
    end
  end

  defp next_line({:done, _acc} = state), do: {:halt, state}

  defp close({:done, _acc}), do: :ok

  defp close({port, _acc}) do
    if Port.info(port) != nil, do: Port.close(port)
    flush(port)
  end

  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      0 -> :ok
    end
  end
end
