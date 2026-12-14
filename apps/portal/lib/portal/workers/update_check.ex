defmodule Portal.Workers.UpdateCheck do
  @moduledoc """
  Oban worker (queue `:intake`, hourly cron and the admin page) that notices
  when a package in the catalogue publishes a new release on hex.pm and queues
  a rebuild through `Portal.Workers.Backfill`. `Package.latest_version` is the
  highest version *we tested*, so without this check results silently rot.

  Each run compares the whole catalogue with the whole registry
  (`Portal.HexRegistry`, two CDN requests). It is stateless on purpose: no
  watermark to lose and no lookback window that drops old drift, so a missed
  tick costs nothing. Offering the same package again is safe because
  `Backfill`, `Portal.ScanRequests.create_once/1` and `Portal.Workers.Build` are
  all unique.

  What earns a rebuild (`rebuild?/3`, `significant?/2`): a registry version
  newer than ours (`Portal.Catalog.LatestRun.newer?/2`, never an older one) that
  is a major or minor bump or a prerelease going stable, or any change on a
  package whose last run did not pass, has native code, or never built. Patch
  releases of passing pure packages earn no full run; instead the run nominates
  the version in `hex_latest_version` for a toolchain build
  (`Portal.Catalog.toolchain_backlog/3`). Prereleases are never nominated. A
  nomination clears once a full run reaches it or every toolchain has a verdict.

  Each run also, best effort and skipped on a dry run:

    * marks builds that may have run an unreviewed rebar3 plugin
      (`Portal.Precompiled.PluginWatch`), also while the check is off;
    * refreshes the plugin watch first, so later failures cannot keep it stale
      (a watch stale for six hours withholds every build that ran a plugin);
    * hands dependency releases to `Portal.Workers.ReleaseFastPath`;
    * queues module and release index runs and `Portal.Pins.Refeed`.

  Only packages already in the catalogue are checked; seeding new ones belongs
  to `Portal.UpstreamBackfill`. `:intake` runs on the web host, off the build
  machines. `NCC_UPDATE_CHECK=0` turns off the scheduled run without a deploy;
  a manual run ignores that gate.
  """

  use Oban.Worker,
    queue: :intake,
    # The next tick sees the same drift; more retries would only hammer hex.pm.
    max_attempts: 2,
    unique: [period: :infinity, states: :incomplete]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Portal.Catalog.LatestRun
  alias Portal.Catalog.Package
  alias Portal.Workers.Backfill
  alias Portal.Pins.Refeed
  alias Portal.Precompiled.PluginWatch
  alias Portal.Workers.ReleaseFastPath

  @doc """
  Args:

    * `"manual"` - an admin asked for this run, so it ignores the `:enabled`
      gate. That gate exists to stop the *schedule* sending hex.pm traffic, not
      to stop a person who is looking at the page from checking on purpose.
    * `"dry_run"` - classify and report without queueing anything.

  The cron entry passes neither.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    manual? = args["manual"] == true
    dry_run? = args["dry_run"] == true

    # Database only, so it runs while the check is off too.
    unless dry_run?, do: mark_unrecorded()

    if manual? or enabled?() do
      case run(dry_run: dry_run?) do
        {:ok, summary} ->
          record_summary(job, summary, dry_run?)
          {:ok, summary}

        other ->
          other
      end
    else
      :ok
    end
  end

  # On the job row, not a table: Oban already timestamps and prunes it.
  # String keys: atom keys would duplicate every key after the jsonb round trip.
  defp record_summary(%Oban.Job{id: id, meta: meta}, summary, dry_run?) do
    merged =
      Map.merge(meta || %{}, %{
        "seen" => summary.seen,
        "moved" => summary.moved,
        "enqueued" => summary.enqueued,
        "nominated" => summary.nominated,
        "fast_path" => summary.fast_path,
        "module_index" => Map.get(summary, :module_index, 0),
        "release_index" => Map.get(summary, :release_index, 0),
        "dry_run" => dry_run?
      })

    Portal.Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [meta: merged])

    :ok
  end

  @doc """
  Diff the catalogue against the hex.pm registry and queue rebuilds.

  Runs regardless of the `:enabled` flag -- that gate belongs to the scheduled
  path, not to a human at a console deciding to run one on purpose.

  Returns `{:ok, %{seen: n, moved: n, enqueued: n, nominated: n, fast_path: n}}`,
  where `seen` counts registry packages, `moved` counts tracked packages
  worth rebuilding, `enqueued` counts newly inserted jobs, `nominated`
  counts packages whose `hex_latest_version` this run set, and `fast_path`
  the releases it handed to `Portal.Workers.ReleaseFastPath`. Existing jobs do not
  prevent other eligible updates from being queued.

  Metadata lookup jobs are scheduled one second apart, oldest updates first.
  Build concurrency and firmware selection are handled by the builder.

  Options:

    * `:dry_run` - classify without inserting anything.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    case registry_source().snapshot(all_versions: true) do
      {:ok, registry} ->
        dry_run? = Keyword.get(opts, :dry_run, false)

        # First, so nothing below can keep the plugin watch from refreshing.
        unless dry_run?, do: refresh_plugin_watch(registry)

        {moved, patch_only, hidden} = moved(registry)

        enqueued =
          if dry_run? do
            0
          else
            moved |> oldest_first() |> Enum.with_index() |> Enum.count(&enqueue/1)
          end

        nominated =
          if dry_run? do
            0
          else
            clear_stale()
            nominate(patch_only ++ hidden)
          end

        fast_path = if dry_run?, do: 0, else: ReleaseFastPath.offer(registry)

        {module_index, release_index} = index_runs(registry, dry_run?)

        unless dry_run?, do: refeed_pins(registry)

        Logger.info(
          "Update check: #{length(registry)} packages on hex, #{length(moved)} tracked and worth rebuilding, #{enqueued} queued, #{nominated} toolchain builds nominated, #{fast_path} releases on the fast path"
        )

        {:ok,
         %{
           seen: length(registry),
           moved: length(moved),
           enqueued: enqueued,
           nominated: nominated,
           fast_path: fast_path,
           module_index: module_index,
           release_index: release_index
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp index_runs(_registry, true), do: {0, 0}

  defp index_runs(registry, false),
    do:
      {Portal.Catalog.ModuleIndex.queue_incremental(registry),
       Portal.Catalog.ReleaseIndex.queue_incremental(registry)}

  # On failure the watch goes stale and withholds every plugin build.
  defp refresh_plugin_watch(registry) do
    PluginWatch.refresh(registry)
  rescue
    e -> Logger.error("rebar3 plugin watch not refreshed: " <> Exception.message(e))
  end

  defp refeed_pins(registry) do
    Refeed.offer(registry)
  rescue
    e -> Logger.error("pin re-feed not offered: " <> Exception.message(e))
  end

  defp mark_unrecorded do
    PluginWatch.mark_unrecorded()
  rescue
    e ->
      reason = Exception.message(e)

      :telemetry.execute(
        [:portal, :plugin_watch, :mark_unrecorded, :exception],
        %{count: 1},
        %{reason: reason}
      )

      Logger.error("rebar3 plugin watch: unrecorded builds not swept: " <> reason)
  end

  # DateTime structs do not sort chronologically under Erlang term ordering.
  # Missing timestamps sort last so known older updates are processed first.
  defp oldest_first(moved) do
    Enum.sort_by(moved, fn entry ->
      case entry.updated_at do
        nil -> {1, 0}
        at -> {0, DateTime.to_unix(at)}
      end
    end)
  end

  defp moved(registry) do
    by_name = Map.new(registry, &{&1.name, &1})

    # Read our own catalogue and intersect in memory, not a huge `IN` list.
    packages =
      Package
      |> Ash.Query.select([:id, :name, :latest_version, :hex_latest_version, :native_components])
      |> Ash.read!(domain: Portal.Catalog)

    drifted =
      Enum.flat_map(packages, fn package ->
        with {:ok, entry} <- Map.fetch(by_name, package.name),
             true <- LatestRun.newer?(entry.latest_version, package.latest_version) do
          [{package, entry}]
        else
          _ -> []
        end
      end)

    statuses = latest_run_statuses(Enum.map(drifted, fn {package, _entry} -> package.id end))

    {rebuild, patch_only} =
      Enum.split_with(drifted, &rebuild?(elem(&1, 0), elem(&1, 1), statuses))

    {Enum.map(rebuild, &elem(&1, 1)), patch_only, hidden_stable(packages, by_name)}
  end

  # When the registry's latest is a prerelease, the newest stable release is
  # what `mix deps.get` resolves, so nominate that. Retired releases count.
  defp hidden_stable(packages, by_name) do
    for package <- packages,
        not is_nil(package.latest_version),
        not native?(package),
        {:ok, entry} <- [Map.fetch(by_name, package.name)],
        stable = newest_stable(entry),
        stable not in [nil, entry.latest_version, package.latest_version],
        package.hex_latest_version != stable,
        do: {package, %{entry | latest_version: stable}}
  end

  defp newest_stable(entry) do
    stable =
      for version <- Map.get(entry, :versions) || [entry.latest_version],
          {:ok, %Version{pre: []} = parsed} <- [Version.parse(version || "")],
          do: parsed

    if stable != [], do: stable |> Enum.max(Version) |> to_string()
  end

  # Prereleases are never nominated: some are not meant to be published.
  # SQL built from literals only; every value is a bound parameter.
  # sobelow_skip ["SQL.Query"]
  defp nominate(patch_only) do
    toolchains = toolchains()
    builder_version = Portal.Toolchains.builder_version()

    patch_only
    |> Enum.filter(fn {_package, entry} -> stable?(entry.latest_version) end)
    |> Enum.count(fn {package, entry} ->
      %{num_rows: count} =
        Portal.Repo.query!(
          """
          UPDATE catalog_packages p SET hex_latest_version = $2
          WHERE p.id = $1::uuid AND p.hex_latest_version IS DISTINCT FROM $2
            AND NOT #{nomination_done("p.id", "$2", "$3", "$4")}
          """,
          [Ecto.UUID.dump!(package.id), entry.latest_version, toolchains, builder_version]
        )

      count == 1
    end)
  end

  defp stable?(version) do
    match?({:ok, %Version{pre: []}}, Version.parse(version || ""))
  end

  # Clearing before every toolchain has a verdict would leave the version no
  # way into the backlog. SQL from literals; values are bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp clear_stale do
    Portal.Repo.query!(
      """
      UPDATE catalog_packages p SET hex_latest_version = NULL
      WHERE p.hex_latest_version IS NOT NULL
        AND (p.hex_latest_version = p.latest_version
             OR #{nomination_done("p.id", "p.hex_latest_version", "$1", "$2")})
      """,
      [toolchains(), Portal.Toolchains.builder_version()]
    )

    :ok
  end

  defp toolchains, do: Enum.map(Portal.Toolchains.images(), & &1.toolchain)

  defp nomination_done(package, version, toolchains, builder_version) do
    row = fn alias, variant ->
      """
      #{alias}.package_id = #{package} AND #{alias}.version = #{version}
        AND #{alias}.toolchain = tc.toolchain AND #{alias}.builder_version = #{builder_version}
        AND #{alias}.variant = '#{variant}' AND #{alias}.config_variant = 'default'
      """
    end

    """
    NOT EXISTS (
      SELECT 1 FROM unnest(#{toolchains}::text[]) AS tc(toolchain)
      WHERE NOT EXISTS (
              SELECT 1 FROM catalog_toolchain_builds w
              WHERE #{row.("w", "with")}
                AND (w.status <> 'error' OR w.revoked_at IS NOT NULL))
         OR EXISTS (
              SELECT 1 FROM catalog_toolchain_builds w
              WHERE #{row.("w", "with")}
                AND (w.status = 'pass' OR (w.status = 'skipped' AND w.portability_rule = 2))
                AND w.revoked_at IS NULL
                AND jsonb_typeof(w.optional_deps -> 'added') = 'array'
                AND jsonb_array_length(w.optional_deps -> 'added') > 0
                AND NOT EXISTS (
                  SELECT 1 FROM catalog_toolchain_builds o
                  WHERE #{row.("o", "without")}
                    AND (o.status <> 'error' OR o.revoked_at IS NOT NULL))))
    """
  end

  defp rebuild?(%{latest_version: nil}, _entry, _statuses), do: true

  defp rebuild?(package, entry, statuses) do
    significant?(package.latest_version, entry.latest_version) or
      not passing?(package.id, statuses) or native?(package)
  end

  # Must match `toolchain_backlog/3`'s pure-BEAM clause. Toolchain builds only
  # compile on the host, so a native patch release takes the full rebuild path.
  defp native?(%{native_components: nil}), do: false

  defp native?(%{native_components: components}) do
    not is_nil(components["nif_language"]) or port_language?(components)
  end

  defp port_language?(components) do
    case components["port_languages"] do
      languages when is_list(languages) -> Enum.any?(languages, &(not is_nil(&1)))
      _ -> false
    end
  end

  # Patch releases are about half the drift and rarely change what we measure,
  # so they are skipped. A failing package rebuilds on any change (`rebuild?/3`):
  # the patch is usually the fix, and skipping it would leave the badge red.
  defp significant?(from, to) do
    case {Version.parse(from), Version.parse(to)} do
      {{:ok, from}, {:ok, to}} ->
        cond do
          from.major != to.major -> true
          from.minor != to.minor -> true
          from.pre != [] and to.pre == [] -> true
          true -> false
        end

      # Unparseable: one extra build beats never rebuilding the package.
      _ ->
        true
    end
  end

  defp passing?(package_id, statuses), do: Map.get(statuses, package_id) == "pass"

  defp latest_run_statuses([]), do: %{}

  # Named columns: `catalog_runs.log` holds the whole runner log.
  defp latest_run_statuses(package_ids) do
    from([r] in LatestRun.query(),
      where: r.package_id in type(^package_ids, {:array, Ecto.UUID}),
      select: {type(r.package_id, Ecto.UUID), r.overall_status}
    )
    |> Portal.Repo.all()
    |> Map.new()
  end

  # `source` gives a stale displayed package priority over a bulk seed
  # (`Portal.ScanRequests`). `version` makes a second release the same day a new job.
  defp enqueue({%{name: name, latest_version: version}, delay}) do
    case %{package: name, source: "update_check", version: version}
         |> Backfill.new(schedule_in: delay)
         |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        false

      {:ok, _job} ->
        true

      {:error, reason} ->
        Logger.warning("Update check could not queue #{name}: #{inspect(reason)}")
        false
    end
  end

  @doc """
  Whether the *scheduled* check is switched on.

  Public because the admin page reports it: a panel that showed a last-run
  summary without saying whether more runs are coming would read the same
  whether the check was healthy or switched off an hour ago.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, false) == true

  defp config, do: Application.get_env(:portal, __MODULE__, [])

  defp registry_source,
    do: Application.get_env(:portal, :hex_registry_source, Portal.HexRegistry)
end
