defmodule Portal.Workers.Sweep do
  @moduledoc """
  Oban worker that reclaims disk on the node it runs on, left behind by builds
  that died without running any Elixir (a node killed mid-build, e.g. by a
  deploy). `Portal.Workers.Build` cleans up on every path it can reach; this is
  the backstop. A full disk once kept the build host down for days.

  It removes:

    * orphaned scratch trees whose build is over (no live `Ingest`, no running
      container, older than the scratch max age);
    * `build_cache` slugs for worker images no queued build needs;
    * stale `Portal.BuildCache.Staging` names in live slugs, only this host's
      (or the host-less legacy form) and only past the scratch max age. A
      `cp -a` copy inherits its source's mtime, so `NCC_SCRATCH_MAX_AGE_HOURS`
      must stay above the two-hour build ceiling;
    * `hex_cache/packages` files over `NCC_HEX_CACHE_MAX_GB`, least recently
      used first by `max(atime, mtime)`, never one used in the last two hours,
      plus junk at the cache root;
    * `nerves_cache/artifacts` entries over `NCC_NERVES_CACHE_MAX_GB` (default
      40), oldest first, never one `template.json` lists (unreadable template
      = no eviction), plus warm-run leftovers older than three hours.

  Security: everything under `/hex-cache` is attacker-controlled. The hex and
  Nerves evictions run only while no `ncc-*` container runs (checked before the
  walk and again before the first delete; unknown = skip), because Erlang has
  no `openat`/`unlinkat` and every lstat-then-act can be raced. The hex sweep
  never follows a symlink and removes only regular files.

  It also logs, never kills, `ncc-*` containers past the build ceiling
  (`Portal.Builder.Stop.overdue/2`).

  It runs on the node's own queue (`Portal.NodeQueue`), queued hourly by
  `Portal.Oban.NodeSweep` on each build node: a shared queue let one builder's
  disk go unswept for days. Not `:maintenance` (the web host has none of these
  dirs) and not `:builds` (it would queue behind long builds when the disk is
  full).
  """

  use Oban.Worker,
    # Never two sweeps at once per node (unique fields include the queue): two
    # would delete the same dirs. A finite period equal to the cron interval races.
    # Lifeline discards a sweep stranded by a dead node.
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  import Ecto.Query

  require Logger

  alias Portal.BuildCache.Staging
  alias Portal.Builder
  alias Portal.Builder.Stop
  alias Portal.NervesCache
  alias Portal.Repo

  # 2h build wall clock plus an hour for the ingest handoff.
  @default_max_age_ms :timer.hours(3)

  # A slug just written by a build whose job row has not landed yet must survive.
  @cache_grace_ms :timer.hours(24 * 7)

  @live_states ["available", "scheduled", "executing", "retryable"]

  @impl Oban.Worker
  def new(args, opts) when is_map(args) and is_list(opts),
    do: super(args, Keyword.put_new_lazy(opts, :queue, &Portal.NodeQueue.name/0))

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: run()

  @doc """
  Reclaim orphaned scratch trees, dead build-cache slugs, and staging leftovers.

  Every input is an option so tests need neither docker, nor a clock, nor a real
  disk:

    * `:now_ms` — defaults to `System.system_time(:millisecond)`
    * `:scratch_root` / `:build_cache` / `:hex_cache` — default to the
      `Portal.Builder` config
    * `:max_age_ms` — scratch retention (and hex cache root junk), defaults to 3h
    * `:hex_cache_max_bytes` — hex cache retention, defaults to 20 GiB
    * `:live_run_ids` — `MapSet` of sanitized run ids with a live ingest job
    * `:overdue_containers` — `Portal.Builder.Stop.overdue/2`'s answer, which
      is reported (`Portal.Builder.Stop.report_overdue/1`)
    * `:running_containers` — `MapSet` of docker container names, `:error`
      for a failed docker lookup, or a zero-arity function returning either
      (called for each lookup)
    * `:current_digest` — digest the worker image resolves to right now
    * `:host` — this node's staging host name, defaults to `Portal.BuildCache.Staging.host/0`
    * `:dry_run` — report what would go, delete nothing
    * `:nerves_cache` — defaults to `Portal.Builder.nerves_cache/0`; `nil` skips it
    * `:nerves_cache_max_bytes` — Nerves cache bound, defaults to 40 GiB
    * `:nerves_template` — `{:ok, MapSet}` of entries never to evict, or
      `:error`; defaults to `Portal.NervesCache.template_entries/1`

  Always returns `:ok`. A sweep that cannot do its job logs and reclaims
  nothing; it never fails the Oban job, because there is no retry that would
  help and a red job row would bury the log line that says what went wrong.
  """
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    report_overdue(opts)
    scratch = sweep_scratch(opts)
    cache = sweep_build_cache(opts)
    hex = sweep_hex_cache(opts)
    nerves = sweep_nerves_cache(opts)

    total = [scratch, cache, hex, nerves] |> Enum.reduce(empty(), &add/2)

    Logger.info(
      "Sweep reclaimed #{total.count} entries / #{mb(total.bytes)} MB " <>
        "(scratch #{scratch.count}, build-cache #{cache.count}, hex #{hex.count}, " <>
        "nerves #{nerves.count})"
    )

    :ok
  end

  defp report_overdue(opts) do
    opts
    |> Keyword.get_lazy(:overdue_containers, fn ->
      Stop.overdue(DateTime.utc_now(), limit_ms: Stop.overdue_limit_ms())
    end)
    |> Stop.report_overdue()
  end

  # ── Scratch ────────────────────────────────────────────────────────────────

  defp sweep_scratch(opts) do
    root = Keyword.get_lazy(opts, :scratch_root, &Builder.scratch_root/0)
    now = Keyword.get_lazy(opts, :now_ms, &now_ms/0)
    max_age = Keyword.get(opts, :max_age_ms, configured_max_age_ms())

    with {:ok, names} <- list_dir(root),
         {:ok, live} <- live_run_ids(opts) do
      containers = scratch_containers(opts)

      names
      |> Enum.filter(&scratch_dead?(&1, now, max_age, live, containers))
      |> Enum.map(&Path.join(root, &1))
      |> delete_all(opts, "scratch")
    else
      _ -> empty()
    end
  end

  # A failed lookup reads as none running: the scratch age floor makes that safe.
  defp scratch_containers(opts) do
    case Keyword.get_lazy(opts, :running_containers, &Builder.running_containers/0) do
      fun when is_function(fun, 0) -> scratch_set(fun.())
      other -> scratch_set(other)
    end
  end

  defp scratch_set(%MapSet{} = names), do: names
  defp scratch_set({:ok, %MapSet{} = names}), do: names
  defp scratch_set(_), do: MapSet.new()

  defp scratch_dead?(name, now, max_age, live, containers) do
    cond do
      MapSet.member?(containers, "ncc-#{name}") ->
        false

      MapSet.member?(live, name) ->
        false

      true ->
        stale?(name, now, max_age)
    end
  end

  defp stale?(name, now, max_age) do
    case started_at_ms(name) do
      {:ok, ts} ->
        now - ts > max_age

      :unparseable ->
        # Not minted by `Build.run_id/2`: that wants a human, not an `rm_rf`.
        Logger.warning("Sweep skipping unrecognized scratch dir: #{name}")
        false
    end
  end

  # Not dir mtime: it moves only when a direct child changes, so a live build
  # writing deep inside `work/` would look stale.
  defp started_at_ms(name) do
    case Regex.run(~r/-(\d+)$/, name) do
      [_, ts] -> {:ok, String.to_integer(ts)}
      nil -> :unparseable
    end
  end

  defp live_run_ids(opts) do
    case Keyword.fetch(opts, :live_run_ids) do
      {:ok, set} -> {:ok, set}
      :error -> query_live_run_ids()
    end
  end

  defp query_live_run_ids do
    ids =
      from(j in "oban_jobs",
        where: j.worker == "Portal.Workers.Ingest",
        where: j.state in ^@live_states,
        select: fragment("?->>'run_id'", j.args)
      )
      |> Repo.all()
      |> Enum.reject(&is_nil/1)
      # On disk "1.0.0+build.1" is "1.0.0_build.1"; compare the sanitized form.
      |> MapSet.new(&Builder.safe_name/1)

    {:ok, ids}
  rescue
    exception ->
      # Without the live set every scratch dir looks orphaned: fail closed.
      Logger.error("Sweep could not load live ingest jobs: #{Exception.message(exception)}")
      :error
  end

  # ── Build cache ────────────────────────────────────────────────────────────

  defp sweep_build_cache(opts) do
    root = Keyword.get_lazy(opts, :build_cache, &Builder.build_cache/0)

    with root when is_binary(root) <- root,
         :ok <- refuse_overlap(root, opts),
         {:ok, names} <- list_dir(root),
         {:ok, keep} <- cache_keep_set(opts) do
      now = Keyword.get_lazy(opts, :now_ms, &now_ms/0)
      {kept, dead} = Enum.split_with(names, &MapSet.member?(keep, &1))

      dead
      |> Enum.reject(&within_grace?(Path.join(root, &1), now))
      |> Enum.map(&Path.join(root, &1))
      |> delete_all(opts, "build-cache")
      |> add(sweep_staging(root, kept, opts))
    else
      _ -> empty()
    end
  end

  # An in-flight L2 download holds a staging name for minutes, and a shared
  # cache root holds other hosts' staging: only our own, past the max age.
  defp sweep_staging(root, slugs, opts) do
    now = Keyword.get_lazy(opts, :now_ms, &now_ms/0)
    max_age = Keyword.get(opts, :max_age_ms, configured_max_age_ms())
    host = Keyword.get_lazy(opts, :host, &Staging.host/0)

    slugs
    |> Enum.flat_map(fn slug ->
      dir = Path.join(root, slug)

      case list_dir(dir) do
        {:ok, entries} ->
          entries
          |> Enum.filter(&Staging.ours?(&1, host))
          |> Enum.map(&Path.join(dir, &1))
          |> Enum.filter(&staging_stale?(&1, now, max_age))

        _ ->
          []
      end
    end)
    |> delete_all(opts, "build-cache staging")
  end

  # lstat: never follow a planted symlink. `path` is under the operator's cache root.
  # sobelow_skip ["Traversal.FileModule"]
  defp staging_stale?(path, now, max_age) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> now - mtime * 1000 > max_age
      {:error, _reason} -> false
    end
  end

  defp cache_keep_set(opts) do
    digest = Keyword.get_lazy(opts, :current_digest, &current_image_digest/0)

    if digest in [nil, "", zero_digest()] do
      # The zero digest also means a docker failure; a wrong guess costs a full rebuild.
      Logger.warning("Sweep skipping build-cache prune: current image digest unresolved")
      :error
    else
      {:ok, MapSet.new([Builder.cache_slug(digest) | pending_build_slugs()])}
    end
  end

  defp pending_build_slugs do
    from(j in "oban_jobs",
      where: j.worker == "Portal.Workers.Build",
      where: j.state in ^@live_states,
      select: fragment("?->>'image_digest'", j.args)
    )
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Builder.cache_slug/1)
  rescue
    # Worst case is one cache miss for a queued build, so do not abort.
    exception ->
      Logger.warning("Sweep could not load pending builds: #{Exception.message(exception)}")
      []
  end

  defp within_grace?(path, now) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> now - mtime * 1000 < @cache_grace_ms
      {:error, _reason} -> true
    end
  end

  defp current_image_digest, do: Builder.docker_image() |> Builder.image_digest()

  defp zero_digest, do: "sha256:" <> String.duplicate("0", 64)

  # A misconfigured `build_cache` must not delete a shared cache root.
  defp refuse_overlap(root, opts) do
    expanded = Path.expand(root)

    protected =
      [
        Keyword.get_lazy(opts, :nerves_cache, &Builder.nerves_cache/0),
        Keyword.get_lazy(opts, :hex_cache, &Builder.hex_cache/0),
        Keyword.get_lazy(opts, :scratch_root, &Builder.scratch_root/0)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Path.expand/1)

    if Enum.any?(protected, &(&1 == expanded or String.starts_with?(expanded, &1 <> "/"))) do
      Logger.error("Sweep refusing build-cache prune: #{root} overlaps a protected cache")
      :error
    else
      :ok
    end
  end

  # ── Hex cache ──────────────────────────────────────────────────────────────

  @default_hex_cache_max_bytes 20 * 1024 * 1024 * 1024

  # Even over the bound: a build that just got a 304 reads the tarball next.
  # Two hours is the build wall clock.
  @hex_in_use_ms :timer.hours(2)

  @future_tolerance_ms :timer.minutes(5)

  # The only root files Hex owns; anything else is a failed-write temp or a
  # build dodging the bound.
  @hex_root_keep ["cache.bin", "cache.ets", "hex.config"]

  # Every file under `packages/` counts, whatever its name, so a build cannot
  # dodge the bound.
  defp sweep_hex_cache(opts) do
    root = Keyword.get_lazy(opts, :hex_cache, &Builder.hex_cache/0)

    # This guard is what makes the sweep safe: without `openat`/`unlinkat` a
    # running build could race each lstat-then-act with a symlink. Only builds
    # write `/hex-cache`; the lstat checks are defence in depth.
    with root when is_binary(root) <- root,
         :ok <- no_builds_running(opts),
         :ok <- real_dir(root),
         {:ok, packages?} <- packages_dir(Path.join(root, "packages")) do
      root_files = hex_root_files(root)
      package_files = if packages?, do: walk(Path.join(root, "packages")), else: []

      # After the walk, so a file written during it counts as just used.
      now = Keyword.get_lazy(opts, :now_ms, &now_ms/0)
      junk = hex_root_junk(root_files, now, opts)
      evict = hex_evictions(package_files, now, opts)

      # A build can start after the first check; ask again before the first unlink.
      case no_builds_running(opts) do
        :ok ->
          junk
          |> delete_sized(root, opts, "hex cache junk")
          |> add(delete_sized(evict, root, opts, "hex cache file"))

        :error ->
          empty()
      end
    else
      _ -> empty()
    end
  end

  defp no_builds_running(opts, label \\ "hex cache") do
    case container_lookup(opts) do
      {:ok, names} ->
        case Enum.count(names, &String.starts_with?(&1, "ncc-")) do
          0 ->
            :ok

          n ->
            Logger.info("Sweep skipping #{label}: #{n} build container(s) running")
            :error
        end

      :error ->
        Logger.warning("Sweep skipping #{label}: could not list running containers")
        :error
    end
  end

  # Unlike `Builder.running_containers/0`, tells a failure from "none running".
  defp container_lookup(opts) do
    case Keyword.get_lazy(opts, :running_containers, &Builder.fetch_running_containers/0) do
      fun when is_function(fun, 0) -> normalize_lookup(fun.())
      other -> normalize_lookup(other)
    end
  end

  defp normalize_lookup(%MapSet{} = names), do: {:ok, names}
  defp normalize_lookup({:ok, %MapSet{}} = ok), do: ok
  defp normalize_lookup(_), do: :error

  # A non-directory `packages/` is tampering: then nothing is swept.
  defp packages_dir(packages) do
    case File.lstat(packages) do
      {:error, :enoent} ->
        {:ok, false}

      _ ->
        with :ok <- real_dir(packages), do: {:ok, true}
    end
  end

  defp hex_root_files(root) do
    case list_dir(root) do
      {:ok, names} ->
        names
        |> Enum.reject(&(&1 in @hex_root_keep))
        |> Enum.flat_map(&regular_file(Path.join(root, &1)))

      :error ->
        []
    end
  end

  defp hex_root_junk(files, now, opts) do
    max_age = Keyword.get(opts, :max_age_ms, configured_max_age_ms())
    Enum.filter(files, &(now - last_used_ms(&1, now) > max_age))
  end

  defp hex_evictions(files, now, opts) do
    max = Keyword.get_lazy(opts, :hex_cache_max_bytes, &configured_hex_cache_max_bytes/0)
    total = files |> Enum.map(& &1.size) |> Enum.sum()

    if total <= max do
      []
    else
      files
      |> Enum.map(&Map.put(&1, :used_ms, last_used_ms(&1, now)))
      |> Enum.reject(&(now - &1.used_ms < @hex_in_use_ms))
      |> Enum.sort_by(& &1.used_ms)
      |> evict_until(total - max)
    end
  end

  # `File.dir?/1` follows symlinks; a build could point `packages` at `/` and
  # make the walk evict host files. Only a real directory by lstat is swept.
  defp real_dir(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:error, :enoent} ->
        :error

      other ->
        Logger.warning(
          "Sweep skipping hex cache: #{path} is not a real directory (#{inspect(lstat_type(other))})"
        )

        :error
    end
  end

  defp lstat_type({:ok, %File.Stat{type: type}}), do: type
  defp lstat_type({:error, reason}), do: reason

  # Hand-walked with lstat, not `Path.wildcard/1` + `File.stat/2`, which follow
  # symlinks a build can plant: symlinks are never followed or deleted.
  defp walk(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.flat_map(names, &walk_entry(Path.join(dir, &1)))
      {:error, _reason} -> []
    end
  end

  defp walk_entry(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :directory}} -> walk(path)
      {:ok, %File.Stat{type: :regular} = stat} -> [cached_file(path, stat)]
      _ -> []
    end
  end

  defp regular_file(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular} = stat} -> [cached_file(path, stat)]
      _ -> []
    end
  end

  defp cached_file(path, stat),
    do: %{path: path, size: stat.size, atime: stat.atime, mtime: stat.mtime}

  # A cache hit (304) moves atime, not mtime. A time far in the future was set
  # by hand and counts as the epoch, so a hostile file cannot outrank real ones.
  defp last_used_ms(%{atime: atime, mtime: mtime}, now) do
    ms = max(atime, mtime) * 1000
    if ms > now + @future_tolerance_ms, do: 0, else: ms
  end

  defp evict_until(files, bytes_to_free) do
    files
    |> Enum.reduce_while({[], 0}, fn file, {acc, freed} ->
      if freed >= bytes_to_free,
        do: {:halt, {acc, freed}},
        else: {:cont, {[file | acc], freed + file.size}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # Uses the walk's sizes, not a `du` per file. Re-checks the path chain just
  # before each unlink, as a directory may have become a symlink since the walk.
  defp delete_sized(files, root, opts, label) do
    dry_run? = Keyword.get(opts, :dry_run, false)

    Enum.reduce(files, empty(), fn %{path: path, size: bytes}, acc ->
      case remove_cached_file(root, path, dry_run?) do
        :ok ->
          Logger.info("Sweep removed #{label} #{Path.basename(path)} (#{mb(bytes)} MB)")
          %{count: acc.count + 1, bytes: acc.bytes + bytes}

        {:error, reason} ->
          Logger.warning("Sweep could not remove #{path}: #{inspect(reason)}")
          acc
      end
    end)
  end

  defp remove_cached_file(root, path, dry_run?) do
    cond do
      not still_inside?(root, path) -> {:error, :path_changed_under_sweep}
      dry_run? -> :ok
      true -> rm_file(path)
    end
  end

  defp still_inside?(root, path) do
    rel = Path.relative_to(path, root)

    if rel == path or rel in [".", ""] or ".." in Path.split(rel) do
      false
    else
      parents =
        rel
        |> Path.split()
        |> Enum.drop(-1)
        |> Enum.scan(root, &Path.join(&2, &1))

      Enum.all?([root | parents], &(lstat_type(File.lstat(&1)) == :directory)) and
        lstat_type(File.lstat(path)) == :regular
    end
  end

  # Paths come from an lstat walk of the configured hex cache, re-checked by
  # `still_inside?/2` just before this call. `File.rm/1` unlinks one name.
  # sobelow_skip ["Traversal.FileModule"]
  defp rm_file(path), do: File.rm(path)

  defp configured_hex_cache_max_bytes do
    :portal
    |> Application.get_env(Portal.Builder, [])
    |> Keyword.get(:hex_cache_max_bytes, @default_hex_cache_max_bytes)
  end

  # ── Nerves cache ───────────────────────────────────────────────────────────

  @default_nerves_cache_max_bytes 40 * 1024 * 1024 * 1024

  # A warm has the same two-hour wall clock as a build.
  @nerves_leftover_ms :timer.hours(3)

  defp sweep_nerves_cache(opts) do
    root = Keyword.get_lazy(opts, :nerves_cache, &Builder.nerves_cache/0)

    with root when is_binary(root) <- root,
         {:ok, %File.Stat{type: :directory}} <- File.lstat(root) do
      now = Keyword.get_lazy(opts, :now_ms, &now_ms/0)

      root
      |> nerves_leftovers(now)
      |> delete_all(opts, "nerves cache leftover")
      |> add(sweep_nerves_entries(root, opts))
    else
      _ -> empty()
    end
  end

  defp nerves_leftovers(root, now) do
    staging = Path.join(root, "staging")
    artifacts = Path.join(root, "artifacts")

    staged = for name <- list_or_empty(staging), do: Path.join(staging, name)

    stale =
      for name <- list_or_empty(artifacts),
          String.contains?(name, ".stale."),
          do: Path.join(artifacts, name)

    Enum.filter(staged ++ stale, &older_than?(&1, now, @nerves_leftover_ms))
  end

  defp sweep_nerves_entries(root, opts) do
    max = Keyword.get_lazy(opts, :nerves_cache_max_bytes, &configured_nerves_cache_max_bytes/0)
    entries = nerves_entries(Path.join(root, "artifacts"))
    total = entries |> Enum.map(& &1.size) |> Enum.sum()

    if total <= max, do: empty(), else: evict_nerves(root, entries, total - max, opts)
  end

  defp evict_nerves(root, entries, excess, opts) do
    with {:ok, keep} <- nerves_template(root, opts),
         :ok <- no_builds_running(opts, "nerves cache") do
      entries
      |> Enum.reject(&MapSet.member?(keep, &1.name))
      |> Enum.sort_by(& &1.mtime)
      |> evict_until(excess)
      |> Enum.map(& &1.path)
      |> delete_all(opts, "nerves cache entry")
    else
      _ -> empty()
    end
  end

  # Whole real directories only; set-aside entries are leftovers, above.
  defp nerves_entries(artifacts) do
    for name <- list_or_empty(artifacts),
        not String.contains?(name, ".stale."),
        path = Path.join(artifacts, name),
        {:ok, %File.Stat{type: :directory, mtime: mtime}} <- [File.lstat(path, time: :posix)],
        do: %{path: path, name: name, size: du(path), mtime: mtime}
  end

  defp nerves_template(root, opts) do
    case Keyword.get_lazy(opts, :nerves_template, fn -> NervesCache.template_entries(root) end) do
      {:ok, %MapSet{} = keep} ->
        {:ok, keep}

      _ ->
        Logger.warning(
          "Sweep skipping nerves cache eviction: no readable #{NervesCache.template_file()} in #{root}"
        )

        :error
    end
  end

  defp older_than?(path, now, max_age) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> now - mtime * 1000 > max_age
      {:error, _reason} -> false
    end
  end

  defp list_or_empty(dir) do
    case list_dir(dir) do
      {:ok, names} -> names
      :error -> []
    end
  end

  defp configured_nerves_cache_max_bytes do
    :portal
    |> Application.get_env(Portal.Builder, [])
    |> Keyword.get(:nerves_cache_max_bytes, @default_nerves_cache_max_bytes)
  end

  # ── Deletion ───────────────────────────────────────────────────────────────

  defp delete_all(paths, opts, label) do
    dry_run? = Keyword.get(opts, :dry_run, false)

    Enum.reduce(paths, empty(), fn path, acc ->
      bytes = du(path)

      # One EACCES must not stop the rest of the sweep.
      case maybe_remove(path, dry_run?) do
        :ok ->
          Logger.info("Sweep removed #{label} #{Path.basename(path)} (#{mb(bytes)} MB)")
          %{count: acc.count + 1, bytes: acc.bytes + bytes}

        {:error, reason} ->
          Logger.warning("Sweep could not remove #{path}: #{inspect(reason)}")
          acc
      end
    end)
  end

  # Paths come from listing configured scratch/cache roots after liveness and retention checks.
  # File.rm_rf removes a symlink itself; it does not recurse into the symlink target.
  # sobelow_skip ["Traversal.FileModule"]
  defp rm(path) do
    case File.rm_rf(path) do
      {:ok, _removed} -> :ok
      {:error, reason, _file} -> {:error, reason}
    end
  end

  defp du(path) do
    case System.cmd("du", ["-sk", path], stderr_to_stdout: true) do
      {out, 0} ->
        case out |> String.trim() |> Integer.parse() do
          {kb, _rest} -> kb * 1024
          :error -> 0
        end

      {_out, _status} ->
        0
    end
  rescue
    _ -> 0
  end

  # A missing root is normal on a host that has not built yet.
  defp list_dir(path) do
    case File.ls(path) do
      {:ok, names} ->
        {:ok, names}

      {:error, :enoent} ->
        :error

      {:error, reason} ->
        Logger.warning("Sweep could not list #{path}: #{inspect(reason)}")
        :error
    end
  end

  defp configured_max_age_ms do
    :portal
    |> Application.get_env(Portal.Builder, [])
    |> Keyword.get(:scratch_max_age_ms, @default_max_age_ms)
  end

  defp now_ms, do: System.system_time(:millisecond)

  defp add(a, b), do: %{count: a.count + b.count, bytes: a.bytes + b.bytes}

  defp empty, do: %{count: 0, bytes: 0}

  defp mb(bytes), do: Float.round(bytes / 1024 / 1024, 1)
  defp maybe_remove(_path, true), do: :ok
  defp maybe_remove(path, false), do: rm(path)
end
