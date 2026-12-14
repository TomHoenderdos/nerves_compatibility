defmodule Portal.Catalog do
  @moduledoc """
  Ash domain for compatibility data.

  Holds the package catalog, scan runs, per-system results, content-addressed
  build artifacts, and admin-editable package overrides. Written by the build
  and ingest workers; read by the public LiveView and JSON surface.
  """

  use Ash.Domain

  require Ash.Query

  import Ecto.Query,
    only: [
      dynamic: 2,
      from: 2,
      group_by: 3,
      limit: 2,
      order_by: 2,
      select: 3,
      select_merge: 2,
      subquery: 1,
      where: 3,
      windows: 3
    ]

  alias Compatibility.CompileInputs
  alias Portal.ArtifactStore

  alias Portal.Catalog.{
    Artifact,
    ArtifactMembership,
    BulkSweep,
    CoverageReport,
    FindingTriage,
    Cache,
    Ingestion,
    LatestRun,
    Package,
    PackageOverride,
    PinnedBuild,
    ReleaseDownloads,
    Run,
    RunMemory,
    SystemAbi,
    SystemLog,
    SystemResult,
    ToolchainBuild,
    UnrecordedOptionalDeps,
    UntracedConfig,
    VersionBackfill
  }

  alias Portal.Catalog.ToolchainBuild.EarlierBuilds
  alias Portal.Deterministic
  alias Portal.HostNative
  alias Portal.Precompiled.{ForeignPriv, OtpFloors, PluginWatch, Relocated, Withheld}
  alias Portal.Repo

  @statuses ~w(pass fail error skipped unknown)

  # Each key is the top directory its entries' paths sit under.
  @manifest_keys ["ebin", "priv"]

  # Every read names the columns it needs: `catalog_system_results` is the largest table,
  # mostly jsonb TOAST, and decoding blobs a page never renders ran the node out of memory.
  @run_fields [
    :id,
    :run_id,
    :package_id,
    :version_tested,
    :overall_status,
    :finished_at,
    :inserted_at
  ]
  # Everything except the jsonb blobs: a status read must not decode them.
  @summary_fields [
    :id,
    :run_id,
    :system_pkg,
    :system_version,
    :status,
    :firmware_size_bytes,
    :duration_sec,
    :hex_version_tested,
    :log_path,
    :log_tail,
    :failure_category,
    :carried_from_run_id
  ]
  # Only the precompiled manifest needs `beam_scan` (the file manifest lives in it).
  @manifest_fields [
    :id,
    :run_id,
    :system_pkg,
    :system_version,
    :beam_scan,
    :carried_from_run_id,
    :compile_env,
    :compile_inputs,
    :deps_lock,
    :unpublished_at,
    :compile_env_rule,
    :native,
    :portable,
    :elf_needs,
    :otp_full,
    :toolchain_pkg,
    :toolchain_version,
    :published_variants
  ]
  @json_fields [
    :run_id,
    :system_pkg,
    :system_version,
    :status,
    :firmware_size_bytes,
    :hex_version_tested,
    :log_path
  ]

  resources do
    resource(Package)
    resource(Run)
    resource(SystemResult)
    resource(SystemLog)
    resource(Artifact)
    resource(ArtifactMembership)
    resource(PackageOverride)
    resource(FindingTriage)
    resource(BulkSweep)
    resource(ToolchainBuild)
    resource(Portal.Catalog.HostNativeBuild)
    resource(Portal.Catalog.PinnedBuild)
    resource(Portal.Catalog.DeterministicBuild)
    resource(ReleaseDownloads)
    resource(CoverageReport)
    resource(RunMemory)
    resource(SystemAbi)
  end

  @doc """
  Returns the schema-v2 `latest_by_pkg.json` shape from Catalog rows.
  """
  def latest_by_pkg_json(package_name \\ nil)

  # Only the whole-catalog form is cached: it is the expensive one. A per-package entry
  # would stay forever, as the cache has no per-key eviction.
  def latest_by_pkg_json(nil) do
    Cache.fetch(:latest_by_pkg_json, fn -> compute_latest_by_pkg_json(nil) end)
  end

  def latest_by_pkg_json(package_name), do: compute_latest_by_pkg_json(package_name)

  defp compute_latest_by_pkg_json(package_name) do
    packages = packages(package_name)
    runs = latest_runs(packages)

    systems_by_run_id =
      runs
      |> Map.values()
      |> Enum.map(& &1.id)
      |> json_results_for_runs()
      |> Enum.group_by(& &1.run_id)

    package_entries =
      packages
      |> Enum.reduce(%{}, fn package, acc ->
        run = Map.get(runs, package.id)
        system_results = if run, do: Map.get(systems_by_run_id, run.id, []), else: []
        Map.put(acc, package.name, package_json(package, run, system_results))
      end)

    %{
      schema: 2,
      generated_at: generated_at(),
      packages: package_entries
    }
  end

  @doc """
  Returns the schema-v2 `stats.json` shape from Catalog rows.

  Counted in Postgres. This used to read every system result through Ash --
  47,455 rows on production on 2026-10-06 -- and fold them in Elixir, and a
  cold `GET /api/stats` took 15.1s. Grouped, the same answer is a few dozen
  rows.

  Still cached. The grouping touches every row of `catalog_system_results`,
  the widest table in the database: a plain scan of it takes ~70ms on
  production, and every `StatsLive` mount and `/api/stats` hit asks.
  `catalog_system_results_stats_index` covers the three grouped columns
  so the count can be an index-only scan, and the cache keeps even that off
  the request path.

  Carried results are left out: a partial run copies the systems it did not
  rebuild from the previous run (`carried_from_run_id`), and counting those
  copies would add a result for every build nobody ran. The index is partial
  on the same condition, so the scan stays index-only.
  """
  def stats_json do
    Cache.fetch(:stats_json, &compute_stats_json/0)
  end

  defp compute_stats_json do
    groups =
      from(s in "catalog_system_results",
        where: is_nil(s.carried_from_run_id),
        group_by: [s.system_pkg, s.system_version, s.status],
        select: {s.system_pkg, s.system_version, s.status, count()}
      )
      |> Repo.all()

    %{
      schema: 2,
      generated_at: generated_at(),
      counts: counts(groups),
      # Assessments are verdicts, not systems; `counts` still includes them.
      by_system:
        groups
        |> Enum.reject(fn {system_pkg, _, _, _} -> assessment_system?(system_pkg) end)
        |> Enum.group_by(fn {system_pkg, version, _, _} -> "#{system_pkg}@#{version}" end)
        |> Map.new(fn {key, rows} -> {key, counts(rows, false)} end),
      last_run_finished_at: iso8601(last_finished_at())
    }
  end

  @doc """
  Everything the dashboard renders.

  Each part is an aggregate Postgres computes over the latest run of every
  package (`latest_results/0`) or over the runs table, and only the answer
  crosses into the node. They used to be folded in Elixir from every package,
  its latest run and that run's system results, and `/` took ~1s on
  production while each rebuild held one of the pool's five connections.
  With 22,000 packages, 23,295 runs and 46,590 system results seeded
  locally, a cold `dashboard(3, 10)` went from ~1,380ms to ~170ms; most of
  what is left is the cluster entries and sample logs.

  Still cached: the page is mounted twice per visit and the numbers only move
  when a build lands.
  """
  def dashboard(cluster_limit \\ 3, recent_limit \\ 10) do
    Cache.fetch({:dashboard, cluster_limit, recent_limit}, fn ->
      compute_dashboard(cluster_limit, recent_limit)
    end)
  end

  defp compute_dashboard(cluster_limit, recent_limit) do
    %{
      counts: compute_package_status_counts(),
      clusters: compute_failure_clusters(cluster_limit),
      rates: compute_pass_rate_per_system(),
      recent: recent_results(recent_limit),
      last_run: iso8601(last_finished_at())
    }
  end

  @doc """
  Returns the latest system results for a package, or `nil` if the package is unknown.
  """
  def latest_system_results(package_name) do
    case packages(package_name) do
      [package] ->
        case latest_runs([package]) |> Map.get(package.id) do
          nil -> []
          run -> summary_results_for_runs([run.id])
        end

      [] ->
        nil
    end
  end

  @doc """
  The `limit` packages whose latest results were built most recently.

  Built from the same latest-results source as `latest_system_results/1`
  (`latest_results/0`, each package's `LatestRun`-picked run): a partial
  run's systems carried forward from an earlier run are included, exactly as
  they are there. Each entry's `statuses` is keyed by `system_pkg` alone (no
  `@version`), ready for `Portal.Catalog.BoardOrder.cells/1`, and `basis` is
  the package's `native_components` `compatibility_basis` (`nil` when it has
  none), which `Portal.Catalog.Verdict` needs and which tells an assessment
  or Nerves tooling, with no boards to grid, from a firmware build.

  A package whose latest run has not finished has no sensible recency --
  `LatestRun` still picks the open run as "the latest" so status counts see
  it (`finished_at` is `nil`, Postgres's `DESC` sorts it first) -- so it is
  left out here, as it is from `recent_runs/2`.
  """
  @spec recent_results(pos_integer()) :: [
          %{
            package: String.t(),
            version: String.t(),
            finished_at: DateTime.t(),
            statuses: %{String.t() => String.t()},
            basis: String.t() | nil
          }
        ]
  def recent_results(limit) do
    runs =
      from([_s, r] in latest_results(),
        where: not is_nil(r.finished_at),
        group_by: [r.package_id, r.version_tested, r.finished_at],
        order_by: [desc: r.finished_at, asc: r.package_id],
        limit: ^limit,
        select: %{
          package_id: r.package_id,
          version: r.version_tested,
          finished_at: type(r.finished_at, :utc_datetime_usec)
        }
      )
      |> Repo.all()

    package_ids = Enum.map(runs, & &1.package_id)

    statuses_by_package =
      from([s, r] in latest_results(),
        where: r.package_id in ^package_ids,
        select: {r.package_id, s.system_pkg, s.status}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), fn {_, system_pkg, status} -> {system_pkg, status} end)
      |> Map.new(fn {package_id, pairs} -> {package_id, Map.new(pairs)} end)

    packages =
      from(p in "catalog_packages",
        where: p.id in ^package_ids,
        select:
          {p.id,
           %{name: p.name, basis: fragment("?->>'compatibility_basis'", p.native_components)}}
      )
      |> Repo.all()
      |> Map.new()

    Enum.map(runs, fn run ->
      package = Map.fetch!(packages, run.package_id)

      %{
        package: package.name,
        version: run.version,
        finished_at: run.finished_at,
        statuses: Map.get(statuses_by_package, run.package_id, %{}),
        basis: package.basis
      }
    end)
  end

  @doc """
  The architecture each of the given runs built on, as `%{run_id => arch}`
  keyed by the runs' `run_id` strings; a run from before architectures were
  recorded is left out. The package page shows it beside each result.
  """
  @spec runs_arch([String.t()]) :: %{String.t() => String.t()}
  def runs_arch([]), do: %{}

  def runs_arch(run_ids) when is_list(run_ids) do
    Run
    |> Ash.Query.filter(run_id in ^run_ids and not is_nil(arch))
    |> Ash.Query.select([:run_id, :arch])
    |> Ash.read!(domain: __MODULE__)
    |> Map.new(&{&1.run_id, &1.arch})
  end

  @doc """
  When each of the given runs finished, as `%{run_id => finished_at}`. The
  package page uses it to date results carried from an earlier run.
  """
  def runs_finished_at([]), do: %{}

  def runs_finished_at(run_ids) when is_list(run_ids) do
    Run
    |> Ash.Query.filter(id in ^run_ids)
    |> Ash.Query.select([:id, :finished_at])
    |> Ash.read!(domain: __MODULE__)
    |> Map.new(&{&1.id, &1.finished_at})
  end

  @doc """
  The argus result of the package's latest run, or nil. Its own query because
  `@run_fields` leaves `argus` out: every other reader of runs would otherwise
  load the findings for nothing.
  """
  def latest_argus(package_name) do
    Repo.one(from([r, p] in LatestRun.query(), where: p.name == ^package_name, select: r.argus))
  end

  @doc "Fingerprints of `package_name`'s findings an admin has triaged as ignored."
  def ignored_fingerprints(package_name) do
    from(t in "catalog_finding_triage",
      where: t.package_name == ^package_name and t.status == "ignored",
      select: t.fingerprint
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # error < warning < info, anything else last.
  defmacrop severity_rank(severity) do
    quote do
      fragment(
        "CASE ? WHEN 'error' THEN 0 WHEN 'warning' THEN 1 WHEN 'info' THEN 2 ELSE 3 END",
        unquote(severity)
      )
    end
  end

  # Byte order: a locale collation ignores underscores and case at first, so a check's
  # first-listed package would not be the one it sorted by.
  defmacrop c_order(name) do
    quote do
      fragment("? COLLATE \"C\"", unquote(name))
    end
  end

  # NULL unless a JSON number, so labels sort last. numeric, not float8: a jsonb number can
  # exceed a double's range, and that cast would fail the whole page.
  defmacrop confidence(finding) do
    quote do
      fragment(
        "CASE WHEN jsonb_typeof(?->'confidence') = 'number' THEN (?->'confidence')::numeric END",
        unquote(finding),
        unquote(finding)
      )
    end
  end

  @triage_defaults %{
    status: [:new, :confirmed],
    severity: ["error", "warning", "info"],
    analysis: nil,
    package: nil,
    include_stale: false,
    check: nil,
    package_name: nil,
    type: nil,
    sort: nil
  }
  # Grouped sorts: a window over the group (new or all findings) first, then the inner order.
  @grouped_list_sorts %{
    package_new: {:new, :package_name, :package},
    package_count: {:count, :package_name, :package},
    package_type: {:new, :package_name, :package_then_analysis},
    type_new: {:new, :analysis, :analysis},
    type_count: {:count, :analysis, :analysis}
  }

  @triage_statuses [:new, :confirmed, :false_positive, :reported, :ignored]
  @triage_status_order %{new: 0, confirmed: 1, reported: 2, false_positive: 3, ignored: 4}

  @doc """
  argus findings for the admin triage list, each with `stale?`: true when the
  package's latest run *in which argus ran* no longer reports it. A newer run
  where argus was skipped or failed says nothing about a finding. See
  `@triage_defaults` for the filters and their defaults.
  """
  def triage_list(filters \\ %{}) do
    {rows, _total} = triage_page(filters, nil)
    rows
  end

  @doc """
  `triage_list/1` capped at `limit` rows (nil for all), with the number of rows
  that matched before the cap. Filtering, the stale check and the order all run
  in Postgres; only the rows on the page are loaded, `finding` jsonb included.
  `filters.sort` is `:severity` (the default), `:package`, `:analysis`,
  `:confidence` or `:newest`; or, grouped by package, `:package_new`,
  `:package_count` or `:package_type`; or, grouped by type, `:type_new` or
  `:type_count`.
  """
  def triage_page(filters, limit) do
    f = Map.merge(@triage_defaults, filters)
    scope = triage_scope(f)

    page =
      scope
      |> order_by(^triage_list_order(f.sort))
      |> then(&if(limit, do: limit(&1, ^limit), else: &1))
      |> select([t, l: l], {t.id, fragment("? IS DISTINCT FROM ?", l.id, t.last_seen_run_id)})
      |> Repo.all()
      |> Enum.map(fn {id, stale?} -> {Ecto.UUID.load!(id), stale?} end)

    total = if limit, do: Repo.aggregate(scope, :count), else: length(page)
    {load_triage_rows(page), total}
  end

  @doc """
  `triage_page/2` for a list grouped by `group` (`:package_name` or
  `:analysis`), capped at `per_group` rows *per group* rather than overall, so
  one big group cannot fill the page and leave the others out: every group
  with a matching finding keeps at least its first row. Groups and the rows
  inside them come in the same order `triage_page/2` gives them for
  `filters.sort`, which must be one of the grouped sorts or `:package` /
  `:analysis` for the matching `group`. The total is every matching row.
  """
  def triage_grouped_page(filters, group, per_group)
      when group in [:package_name, :analysis] and is_integer(per_group) and per_group > 0 do
    f = Map.merge(@triage_defaults, filters)
    scope = triage_scope(f)

    # A window's ORDER BY cannot hold another window, so the group's weight is carried out
    # beside the rank for the outer order.
    {weight, inner} =
      case Map.fetch(@grouped_list_sorts, f.sort) do
        {:ok, {:new, ^group, inner}} -> {new_in(group), inner}
        {:ok, {:count, ^group, inner}} -> {count_in(group), inner}
        :error when f.sort in [:package, :analysis] -> {dynamic([t], fragment("0")), f.sort}
      end

    ranked =
      scope
      |> windows([t],
        in_group: [
          partition_by: ^[dynamic([t], field(t, ^group))],
          order_by:
            ^(list_order(inner) ++
                [asc: dynamic([t], c_order(t.title)), asc: dynamic([t], t.id)])
        ]
      )
      |> select([t, l: l], %{
        id: t.id,
        stale: fragment("? IS DISTINCT FROM ?", l.id, t.last_seen_run_id),
        group: field(t, ^group),
        rank: over(row_number(), :in_group)
      })
      |> select_merge(^%{weight: weight})

    # Weight ties fall to the group's name; the rank keeps each group's own order.
    page =
      from(r in subquery(ranked),
        where: r.rank <= ^per_group,
        order_by: [desc: r.weight, asc: c_order(r.group), asc: r.rank],
        select: {r.id, r.stale}
      )
      |> Repo.all()
      |> Enum.map(fn {id, stale?} -> {Ecto.UUID.load!(id), stale?} end)

    {load_triage_rows(page), Repo.aggregate(scope, :count)}
  end

  @doc """
  One row per argus check -- analysis, title and severity -- among the findings
  matching `filters`, counted in Postgres: findings, distinct packages and
  their names, a per-status breakdown, the highest numeric confidence and the
  latest change.
  `filters.sort` is `:count` (the default), `:severity`, `:package` (first
  package name), `:analysis`, `:confidence` or `:newest`.
  """
  def triage_checks(filters) do
    f = Map.merge(@triage_defaults, filters)

    f
    |> triage_scope()
    |> group_by([t], [t.analysis, t.title, t.severity])
    |> order_by(^triage_check_order(f.sort))
    |> select([t], %{
      analysis: t.analysis,
      title: t.title,
      severity: t.severity,
      count: count(t.id),
      packages: count(t.package_name, :distinct),
      package_names:
        fragment(
          "array_agg(DISTINCT ? COLLATE \"C\" ORDER BY ? COLLATE \"C\")",
          t.package_name,
          t.package_name
        ),
      confidence: max(confidence(t.finding)),
      new: filter(count(t.id), t.status == "new"),
      confirmed: filter(count(t.id), t.status == "confirmed"),
      false_positive: filter(count(t.id), t.status == "false_positive"),
      reported: filter(count(t.id), t.status == "reported"),
      ignored: filter(count(t.id), t.status == "ignored")
    })
    |> Repo.all()
    |> Enum.map(fn row ->
      {by_status, rest} = Map.split(row, @triage_statuses)
      Map.put(rest, :by_status, by_status)
    end)
  end

  @doc """
  Per package among the findings matching `filters`: how many there are, how
  many are new, and the version of the package's latest argus run -- or, for
  a package whose findings are all stale, the newest version they were seen
  in. One query, keyed by package name.
  """
  def triage_packages(filters) do
    f = Map.merge(@triage_defaults, filters)

    f
    |> triage_scope()
    |> group_by([t], t.package_name)
    |> select(
      [t, l: l],
      {t.package_name,
       %{
         count: count(t.id),
         new: filter(count(t.id), t.status == "new"),
         version: coalesce(max(l.version), max(t.last_seen_version))
       }}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Per analysis (argus's type) among the findings matching `filters`: how many
  there are, how many are new, and in how many packages. One query, keyed by
  analysis.
  """
  def triage_types(filters) do
    f = Map.merge(@triage_defaults, filters)

    f
    |> triage_scope()
    |> group_by([t], t.analysis)
    |> select(
      [t],
      {t.analysis,
       %{
         count: count(t.id),
         new: filter(count(t.id), t.status == "new"),
         packages: count(t.package_name, :distinct)
       }}
    )
    |> Repo.all()
    |> Map.new()
  end

  @filter_option_limit 50

  @doc """
  The values the triage page's type and package pickers offer: each analysis
  and each package with how many findings it has, most first, at most
  #{@filter_option_limit} each. Each list applies every filter except its
  own, so a count is what picking that value would show.
  """
  def triage_filter_options(filters) do
    f = Map.merge(@triage_defaults, filters)

    %{
      analyses: filter_option_counts(%{f | analysis: nil}, :analysis),
      packages: filter_option_counts(%{f | package: nil}, :package_name)
    }
  end

  defp filter_option_counts(f, column) do
    f
    |> triage_scope()
    |> group_by([t], field(t, ^column))
    |> order_by(^[desc: dynamic([t], count(t.id)), asc: dynamic([t], c_order(field(t, ^column)))])
    |> limit(@filter_option_limit)
    |> select([t], {field(t, ^column), count(t.id)})
    |> Repo.all()
  end

  @doc "Whether one triage row's package has a newer argus run that no longer reports it."
  def triage_stale?(%FindingTriage{package_name: name, last_seen_run_id: run_id}) do
    Map.get(latest_argus_run_ids([name]), name) != run_id
  end

  @doc "Non-stale triage rows per status, counted in Postgres."
  def triage_counts do
    counts =
      from(t in "catalog_finding_triage",
        join: p in "catalog_packages",
        on: p.name == t.package_name,
        join: l in subquery(latest_argus_runs()),
        on: l.package_id == p.id and l.id == t.last_seen_run_id,
        group_by: t.status,
        select: {t.status, count(t.id)}
      )
      |> Repo.all()
      |> Map.new()

    Map.new(@triage_status_order, fn {status, _} ->
      {status, Map.get(counts, Atom.to_string(status), 0)}
    end)
  end

  @doc """
  `triage_counts/0` through `Portal.Catalog.Cache`, so up to a minute old.

  For the admin pages that only show the counts. The triage LiveView, whose
  actions change them, reads `triage_counts/0` directly.
  """
  def cached_triage_counts, do: Cache.fetch(:triage_counts, &triage_counts/0)

  @doc """
  Sets an admin's verdict on one finding. A `:note` key absent from `attrs`
  leaves the note as it is, so a keyboard status change keeps what was written.
  """
  def triage!(id, attrs, admin) do
    FindingTriage
    |> Ash.get!(id, domain: __MODULE__)
    |> Ash.Changeset.for_update(
      :triage,
      attrs |> Map.take([:status, :note]) |> Map.put(:updated_by, admin.username)
    )
    |> Ash.update!(domain: __MODULE__)
  end

  @doc "One triage row with its `finding` and `stale?`, or nil."
  def triage_row(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        FindingTriage
        |> Ash.Query.filter(id == ^uuid)
        |> Ash.read_one!(domain: __MODULE__)
        |> then(&(&1 && %{triage: &1, stale?: triage_stale?(&1)}))

      :error ->
        nil
    end
  end

  @doc """
  Sets `attrs` on every finding of `check` (analysis, title and severity) that
  matches `filters` -- or, with `scope` `:new`, only those still `new`. Returns
  how many rows changed. A blank note leaves each row's note alone.
  """
  def triage_check!(filters, %{analysis: _, title: _, severity: _} = check, scope, attrs, admin)
      when scope in [:all, :new] do
    filters |> Map.put(:check, check) |> triage_matching!(scope, attrs, admin)
  end

  @doc """
  `triage_check!/5` for one package: every finding of `package_name` (an
  exact name, unlike the package search) that matches `filters`, or with
  `scope` `:new` only the new ones.
  """
  def triage_package!(filters, package_name, scope, attrs, admin)
      when is_binary(package_name) and scope in [:all, :new] do
    filters |> Map.put(:package_name, package_name) |> triage_matching!(scope, attrs, admin)
  end

  @doc """
  `triage_check!/5` for one type: every finding whose analysis is exactly
  `analysis` and that matches `filters`, or with `scope` `:new` only the new
  ones. The type is ANDed onto the filters, so a type filter still applies.
  """
  def triage_type!(filters, analysis, scope, attrs, admin)
      when is_binary(analysis) and scope in [:all, :new] do
    filters |> Map.put(:type, analysis) |> triage_matching!(scope, attrs, admin)
  end

  defp triage_matching!(filters, scope, attrs, admin) do
    query = @triage_defaults |> Map.merge(filters) |> triage_scope()
    query = if scope == :new, do: where(query, [t], t.status == "new"), else: query

    query
    |> select([t], t.id)
    |> Repo.all()
    |> Enum.map(&Ecto.UUID.load!/1)
    |> triage_many!(attrs, admin)
  end

  @doc """
  Sets `attrs` on the findings with these ids. The ids come from the browser,
  so anything that is not a UUID of an existing row is ignored. Returns how
  many rows changed; an unknown status changes none.
  """
  def triage_many!(ids, attrs, admin) do
    ids = ids |> List.wrap() |> Enum.flat_map(&uuid/1) |> Enum.uniq()
    status = Enum.find(@triage_statuses, &(Atom.to_string(&1) == to_string(attrs[:status])))
    triage_ids!(ids, status, attrs, admin)
  end

  defp triage_ids!([], _status, _attrs, _admin), do: 0
  defp triage_ids!(_ids, nil, _attrs, _admin), do: 0

  defp triage_ids!(ids, status, attrs, admin) do
    input =
      %{status: status, updated_by: admin.username}
      |> then(&if(attrs[:note] in [nil, ""], do: &1, else: Map.put(&1, :note, attrs[:note])))

    %Ash.BulkResult{status: :success, records: records} =
      FindingTriage
      |> Ash.Query.filter(id in ^ids)
      |> Ash.bulk_update!(:triage, input,
        domain: __MODULE__,
        strategy: [:atomic, :stream],
        return_records?: true,
        select: [:id]
      )

    length(records)
  end

  defp uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> [uuid]
      :error -> []
    end
  end

  defp uuid(_), do: []

  # Shared by every triage read: the filters, plus each package's latest argus run, which
  # tells current findings from stale ones.
  defp triage_scope(f) do
    from(t in "catalog_finding_triage",
      left_join: p in "catalog_packages",
      on: p.name == t.package_name,
      left_join: l in subquery(latest_argus_runs()),
      as: :l,
      on: l.package_id == p.id,
      where: t.status in ^Enum.map(f.status, &Atom.to_string/1) and t.severity in ^f.severity
    )
    |> triage_where(:analysis, f.analysis)
    |> triage_where(:package, f.package)
    |> triage_where(:check, f.check)
    |> triage_where(:package_name, f.package_name)
    |> triage_where(:type, f.type)
    |> triage_where(:include_stale, f.include_stale)
  end

  defp triage_where(query, _key, nil), do: query
  defp triage_where(query, :package, ""), do: query
  defp triage_where(query, :analysis, analysis), do: where(query, [t], t.analysis == ^analysis)

  # strpos rather than LIKE so `%` and `_` in the search are literal.
  defp triage_where(query, :package, package),
    do: where(query, [t], fragment("strpos(?, ?) > 0", t.package_name, ^package))

  defp triage_where(query, :check, %{analysis: analysis, title: title, severity: severity}) do
    where(
      query,
      [t],
      t.analysis == ^analysis and t.title == ^title and t.severity == ^severity
    )
  end

  defp triage_where(query, :package_name, name),
    do: where(query, [t], t.package_name == ^name)

  # Kept apart from the `analysis` filter so the two AND rather than one replacing the other.
  defp triage_where(query, :type, analysis), do: where(query, [t], t.analysis == ^analysis)

  defp triage_where(query, :include_stale, true), do: query

  defp triage_where(query, :include_stale, false),
    do: where(query, [t, l: l], l.id == t.last_seen_run_id)

  # Every order ends on the id so a page is stable between renders.
  defp triage_list_order(sort) do
    case Map.fetch(@grouped_list_sorts, sort) do
      {:ok, {:new, column, inner}} -> [desc: new_in(column)] ++ list_order(inner)
      {:ok, {:count, column, inner}} -> [desc: count_in(column)] ++ list_order(inner)
      :error -> list_order(sort)
    end
    |> Kernel.++(asc: dynamic([t], c_order(t.title)), asc: dynamic([t], t.id))
  end

  defp list_order(sort) do
    severity = dynamic([t], severity_rank(t.severity))
    package = dynamic([t], c_order(t.package_name))
    analysis = dynamic([t], c_order(t.analysis))

    case sort do
      :package -> [asc: package, asc: severity]
      :analysis -> [asc: analysis, asc: severity, asc: package]
      :package_then_analysis -> [asc: package, asc: analysis, asc: severity]
      :confidence -> [desc_nulls_last: dynamic([t], confidence(t.finding)), asc: severity]
      :newest -> [desc: dynamic([t], t.updated_at), desc: dynamic([t], t.inserted_at)]
      _severity -> [asc: severity, asc: package]
    end
  end

  # A window rather than a join, so the list stays one query.
  defp new_in(column) do
    dynamic(
      [t],
      fragment(
        "count(*) FILTER (WHERE ? = 'new') OVER (PARTITION BY ?)",
        t.status,
        field(t, ^column)
      )
    )
  end

  defp count_in(column) do
    dynamic([t], fragment("count(*) OVER (PARTITION BY ?)", field(t, ^column)))
  end

  defp triage_check_order(sort) do
    count = dynamic([t], count(t.id))
    severity = dynamic([t], severity_rank(t.severity))
    analysis = dynamic([t], c_order(t.analysis))

    case sort do
      :severity -> [asc: severity, desc: count]
      :package -> [asc: dynamic([t], min(c_order(t.package_name))), desc: count]
      :analysis -> [asc: analysis, asc: severity, desc: count]
      :confidence -> [desc_nulls_last: dynamic([t], max(confidence(t.finding))), desc: count]
      :newest -> [desc: dynamic([t], max(t.updated_at))]
      _count -> [desc: count, asc: severity]
    end
    |> Kernel.++(asc: analysis, asc: dynamic([t], c_order(t.title)), asc: severity)
  end

  defp load_triage_rows([]), do: []

  defp load_triage_rows(page) do
    ids = Enum.map(page, &elem(&1, 0))

    rows =
      FindingTriage
      |> Ash.Query.filter(id in ^ids)
      |> Ash.read!(domain: __MODULE__)
      |> Map.new(&{&1.id, &1})

    for {id, stale?} <- page, row = rows[id], do: %{triage: row, stale?: stale?}
  end

  # Per package, the newest `ok` argus run of its latest version (ingest records triage only
  # for that version); unfinished runs sort last. `catalog_runs_argus_ok_index` is partial on
  # this exact filter and covers every column read: change the filter only with that index.
  defp latest_argus_runs do
    from(r in "catalog_runs",
      join: p in "catalog_packages",
      on: p.id == r.package_id,
      where: fragment("?->>'status' = 'ok'", r.argus),
      distinct: r.package_id,
      order_by: [
        asc: r.package_id,
        desc: fragment("? IS NOT DISTINCT FROM ?", r.version_tested, p.latest_version),
        desc_nulls_last: r.finished_at,
        desc: r.inserted_at
      ],
      select: %{package_id: r.package_id, id: r.id, version: r.version_tested}
    )
  end

  defp latest_argus_run_ids(names) do
    from(l in subquery(latest_argus_runs()),
      join: p in "catalog_packages",
      on: p.id == l.package_id,
      where: p.name in ^names,
      select: {p.name, l.id}
    )
    |> Repo.all()
    |> Map.new(fn {name, id} -> {name, Ecto.UUID.load!(id)} end)
  end

  @export_batch 200

  @doc """
  argus results as a lazy stream of string-keyed maps, one per run, for the
  admin NDJSON export.

  Options:

    * `:scope` -- `:latest` (default) is each package's newest run whose argus
      result is `ok`; `:all` is every run that carries an argus result,
      including `error` and `skipped`, so failure rates are visible.
    * `:since` -- a `DateTime`; only runs finished at or after it.
    * `:batch_size` -- rows per query (default #{@export_batch}).

  Pages by `(finished_at, id)` keyset rather than `Repo.stream/2`, which would
  hold one transaction open for the whole download. Each finding carries its
  `fingerprint` and the admin's current `triage` verdict, so the export is
  enough to compute false-positive rates per analysis and per argus version.
  """
  def argus_export(opts \\ []) do
    scope = Keyword.get(opts, :scope, :latest)
    since = Keyword.get(opts, :since)
    batch = Keyword.get(opts, :batch_size, @export_batch)

    Stream.resource(
      fn -> nil end,
      &export_page(&1, scope, since, batch),
      fn _ -> :ok end
    )
  end

  defp export_page(:done, _scope, _since, _batch), do: {:halt, :done}

  defp export_page(cursor, scope, since, batch) do
    case export_batch(scope, since, cursor, batch) do
      [] ->
        {:halt, :done}

      rows ->
        last = List.last(rows)
        next = if length(rows) < batch, do: :done, else: {last.sort_at, last.id}
        {export_lines(rows), next}
    end
  end

  defp export_batch(scope, since, cursor, batch) do
    from(r in "catalog_runs",
      join: p in "catalog_packages",
      on: p.id == r.package_id,
      where: not is_nil(r.argus),
      order_by: [asc: coalesce(r.finished_at, r.inserted_at), asc: r.id],
      limit: ^batch,
      select: %{
        id: type(r.id, Ecto.UUID),
        sort_at: type(coalesce(r.finished_at, r.inserted_at), :utc_datetime_usec),
        run_id: r.run_id,
        version: r.version_tested,
        finished_at: type(r.finished_at, :utc_datetime_usec),
        image_digest: r.image_digest,
        argus: r.argus,
        package: p.name
      }
    )
    |> export_scope(scope)
    |> then(fn q ->
      if since, do: where(q, [r], r.finished_at >= ^since), else: q
    end)
    |> then(fn
      q when is_nil(cursor) ->
        q

      q ->
        {at, id} = cursor

        where(
          q,
          [r],
          fragment(
            "(coalesce(?, ?), ?) > (?, ?)",
            r.finished_at,
            r.inserted_at,
            r.id,
            ^at,
            type(^id, Ecto.UUID)
          )
        )
    end)
    |> Repo.all()
  end

  defp export_scope(query, :all), do: query

  defp export_scope(query, :latest) do
    from([r, _p] in query,
      join: l in subquery(latest_argus_runs()),
      on: l.id == r.id
    )
  end

  defp export_lines(rows) do
    findings =
      Enum.flat_map(rows, fn row ->
        row.argus |> Map.get("findings") |> List.wrap() |> Enum.map(&{row.package, &1})
      end)

    fingerprints =
      for {package, %{} = f} <- findings, do: FindingTriage.fingerprint(package, f)

    triage =
      from(t in "catalog_finding_triage",
        where: t.fingerprint in ^Enum.uniq(fingerprints),
        select:
          {t.fingerprint, %{"status" => t.status, "note" => t.note, "updated_by" => t.updated_by}}
      )
      |> Repo.all()
      |> Map.new()

    Enum.map(rows, fn row ->
      %{
        "package" => row.package,
        "package_version" => row.version,
        "run_id" => row.run_id,
        "finished_at" => row.finished_at && DateTime.to_iso8601(row.finished_at),
        "image_digest" => row.image_digest,
        "argus" => Map.drop(row.argus, ["findings"]),
        "findings" =>
          row.argus
          |> Map.get("findings")
          |> List.wrap()
          |> Enum.map(fn
            %{} = f ->
              fp = FindingTriage.fingerprint(row.package, f)
              Map.merge(f, %{"fingerprint" => fp, "triage" => Map.get(triage, fp)})

            other ->
              other
          end)
      }
    end)
  end

  @doc "Fetches the committed run and package name needed to resume ingest completion."
  def committed_run(run_id) do
    Run
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.select([:id, :run_id, :overall_status, :package_id])
    |> Ash.Query.load(package: [:name])
    |> Ash.read_one(domain: __MODULE__)
  end

  @doc """
  A package's hex.pm metadata: its author-declared links and its owners.

  Read straight from the row rather than folded into `latest_by_pkg_json/1`,
  for two reasons. That function's shape is the public JSON API, and this is
  presentation data the API has never promised. And it is cached on a TTL,
  which would mean a metadata refresh took up to the TTL to appear on the page
  it exists to fill in -- for one indexed single-row read, that is a bad trade.

  Returns `nil` for an unknown package, and `hex_meta_fetched_at: nil` for a
  known one nobody has fetched yet. The page needs to tell those apart from a
  package that genuinely declares no links.
  """
  @spec package_hex_meta(String.t()) :: map() | nil
  def package_hex_meta(package_name) when is_binary(package_name) do
    Package
    |> Ash.Query.filter(name == ^package_name)
    |> Ash.Query.select([:hex_links, :hex_owners, :hex_meta_fetched_at])
    |> Ash.read_one!(domain: __MODULE__)
    |> case do
      nil ->
        nil

      package ->
        %{
          links: package.hex_links || %{},
          owners: package.hex_owners || [],
          fetched_at: package.hex_meta_fetched_at
        }
    end
  end

  @doc """
  Returns the precompiled manifest of a package (`versions[v]["builds"]`, a
  build list; see `PRECOMPILED_API.md`), or `nil` when it has nothing to
  publish.

  Its builds are every publishable run result, and every passing, unrevoked
  `Portal.Catalog.ToolchainBuild` whose files this host holds. A build
  without `elixir`, `otp`, `deps`, `package_checksum` or `compile_env` is
  left out: a client cannot match it. One build is kept per target,
  toolchain (`"<elixir minor>/<otp>"`), system version, dependency lock and
  config variant, the newest. A named config variant of a toolchain build
  carries `build["config_variant"]` and is listed only beside its served
  default build (`Portal.Precompiled.Withheld.config_variant_served?/2`).
  """
  @spec precompiled_manifest(String.t(), 2 | 3) :: map() | nil
  def precompiled_manifest(package_name, format \\ Portal.Precompiled.Manifests.format()) do
    case precompiled_sources(package_name) do
      nil -> nil
      sources -> manifest(sources, format)
    end
  end

  @doc """
  The manifest of a package, as `precompiled_manifest/1` gives it, from one
  load of its runs, toolchain builds and memberships, for the batch.

  `absent` lists the stored shas of the package that this host did not hold
  when it rendered: the only filesystem input of the manifest, since a blob
  that is present stays present (the store only adds blobs).
  """
  @spec precompiled_manifest_with_absent(String.t(), 2 | 3) :: %{
          manifest: map() | nil,
          absent: [String.t()]
        }
  def precompiled_manifest_with_absent(
        package_name,
        format \\ Portal.Precompiled.Manifests.format()
      ) do
    case precompiled_sources(package_name) do
      nil -> %{manifest: nil, absent: []}
      sources -> %{manifest: manifest(sources, format), absent: sources.absent_shas}
    end
  end

  # Per package, a digest of every row and setting `precompiled_sources/1` reads, so a batch
  # renders a package again exactly when its inputs change. Rules a change must keep:
  # - `xmin` catches plain SQL updates that leave `updated_at` alone. Columns that can change
  #   without a new `xmin` or after the render (ABI facts, compile inputs, the columns that
  #   decide publication) go in as values too.
  # - A builder counts by `publication_changes` (a trigger bumps it on `publishing` and
  #   `status`), not `xmin`: every agent check-in writes the row, and on-then-off must count.
  # - Memberships (millions, only inserted and deleted) are an order-independent count and
  #   hash sum.
  # - `format/2` keeps a NULL column's place, so two rows' fields cannot shift into each other.
  # - Host-native, deterministic, foreign priv (with kino) and relocated rows go in suffixes
  #   gated by their setting, so every other package's fingerprint keeps its bytes. A package
  #   with such a row also carries the settings rows' `publication_changes` (not `xmin`: the
  #   enqueue path writes `remote_auto_on`).
  @precompiled_fingerprints_sql """
  WITH runs AS (
    SELECT r.package_id,
           md5(string_agg(format('%s|%s|%s|%s|%s|%s|%s|%s', r.id, r.xmin, r.updated_at,
                                 r.revoked_at, r.builder_id, b.publishing, b.status,
                                 b.publication_changes),
                          ',' ORDER BY r.id)) AS fp
    FROM catalog_runs r
    LEFT JOIN builders b ON b.id = r.builder_id
    GROUP BY r.package_id
  ), results AS (
    SELECT r.package_id,
           md5(string_agg(format('%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s', s.id, s.xmin,
                                 s.updated_at, s.carried_from_run_id,
                                 pg_column_size(s.beam_scan), s.native, s.portable,
                                 md5(s.elf_needs::text), s.otp_full, s.toolchain_pkg,
                                 s.toolchain_version, md5(s.compile_inputs::text)),
                          ',' ORDER BY s.id)) AS fp
    FROM catalog_system_results s
    JOIN catalog_runs r ON r.id = s.run_id
    GROUP BY r.package_id
  ), result_files AS (
    SELECT r.package_id, count(*) AS n,
           sum(hashtextextended(format('%s|%s|%s|%s', m.id, m.xmin, m.system_result_id, m.sha256), 0)) AS h
    FROM catalog_artifact_memberships m
    JOIN catalog_system_results s ON s.id = m.system_result_id
    JOIN catalog_runs r ON r.id = s.run_id
    GROUP BY r.package_id
  ), toolchain AS (
    SELECT t.package_id,
           md5(string_agg(format('%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s', t.id, t.xmin,
                                 t.updated_at, t.status, t.revoked_at,
                                 md5(t.compile_inputs::text),
                                 md5(to_jsonb(t.foreign_priv)::text), t.foreign_priv_rule,
                                 t.foreign_priv_run_id, md5(t.relocation::text),
                                 t.relocation_run_id),
                          ',' ORDER BY t.id)) AS fp
    FROM catalog_toolchain_builds t
    WHERE t.variant IN #{ToolchainBuild.variants_sql()}
    GROUP BY t.package_id
  ), toolchain_files AS (
    SELECT t.package_id, count(*) AS n,
           sum(hashtextextended(format('%s|%s|%s|%s', m.id, m.xmin, m.toolchain_build_id, m.sha256), 0)) AS h
    FROM catalog_artifact_memberships m
    JOIN catalog_toolchain_builds t ON t.id = m.toolchain_build_id
    WHERE t.variant IN #{ToolchainBuild.variants_sql()}
    GROUP BY t.package_id
  ), host_native AS (
    SELECT h.package_id,
           md5(string_agg(format('%s|%s|%s|%s|%s', h.id, h.xmin, h.updated_at, h.status,
                                 h.revoked_at),
                          ',' ORDER BY h.id)) AS fp
    FROM catalog_host_native_builds h
    WHERE EXISTS (SELECT 1 FROM settings st WHERE st.host_native_enabled)
    GROUP BY h.package_id
  ), host_native_files AS (
    SELECT h.package_id, count(*) AS n,
           sum(hashtextextended(format('%s|%s|%s|%s', m.id, m.xmin, m.host_native_build_id, m.sha256), 0)) AS h
    FROM catalog_artifact_memberships m
    JOIN catalog_host_native_builds h ON h.id = m.host_native_build_id
    WHERE EXISTS (SELECT 1 FROM settings st WHERE st.host_native_enabled)
    GROUP BY h.package_id
  ), deterministic AS (
    SELECT d.package_id,
           md5(string_agg(format('%s|%s|%s|%s|%s|%s|%s|%s|%s', d.id, d.xmin, d.updated_at,
                                 d.status, d.revoked_at, d.run_id,
                                 md5(to_jsonb(d.foreign_priv)::text), d.foreign_priv_rule,
                                 d.foreign_priv_run_id),
                          ',' ORDER BY d.id)) AS fp
    FROM catalog_deterministic_builds d
    WHERE EXISTS (SELECT 1 FROM settings st WHERE st.deterministic_builds_enabled)
    GROUP BY d.package_id
  ), deterministic_files AS (
    SELECT d.package_id, count(*) AS n,
           sum(hashtextextended(format('%s|%s|%s|%s', m.id, m.xmin, m.deterministic_build_id, m.sha256), 0)) AS h
    FROM catalog_artifact_memberships m
    JOIN catalog_deterministic_builds d ON d.id = m.deterministic_build_id
    WHERE EXISTS (SELECT 1 FROM settings st WHERE st.deterministic_builds_enabled)
    GROUP BY d.package_id
  ), pinned AS (
    SELECT pb.package_id,
           md5(string_agg(format('%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s', pb.id,
                                 pb.xmin, pb.updated_at, pb.status, pb.revoked_at,
                                 pb.unpublished_at, pb.reporters, pb.builder_id,
                                 md5(pb.compile_inputs::text), pbb.publishing, pbb.status,
                                 pbb.publication_changes, md5(to_jsonb(pb.foreign_priv)::text),
                                 pb.foreign_priv_rule, pb.foreign_priv_run_id),
                          ',' ORDER BY pb.id)) AS fp
    FROM catalog_pinned_builds pb
    LEFT JOIN builders pbb ON pbb.id = pb.builder_id
    GROUP BY pb.package_id
  ), pinned_files AS (
    SELECT pb.package_id, count(*) AS n,
           sum(hashtextextended(format('%s|%s|%s|%s', m.id, m.xmin, m.pinned_build_id, m.sha256), 0)) AS h
    FROM catalog_artifact_memberships m
    JOIN catalog_pinned_builds pb ON pb.id = m.pinned_build_id
    GROUP BY pb.package_id
  ), foreign_pkgs AS (
    SELECT t.package_id FROM catalog_toolchain_builds t WHERE t.foreign_priv_run_id = t.run_id
    UNION SELECT pb.package_id FROM catalog_pinned_builds pb WHERE pb.foreign_priv_run_id = pb.run_id
    UNION SELECT d.package_id FROM catalog_deterministic_builds d WHERE d.foreign_priv_run_id = d.run_id
    UNION SELECT p.id FROM catalog_packages p WHERE p.name = '#{Compatibility.ForeignPriv.target()}'
  ), relocated_pkgs AS (
    SELECT t.package_id FROM catalog_toolchain_builds t
    WHERE t.relocation_run_id = t.run_id
       OR CASE WHEN cardinality(t.earlier_builds) > 0
               THEN EXISTS (SELECT 1 FROM unnest(t.earlier_builds) AS e
                            WHERE e->>'relocation_run_id' = e->>'run_id')
               ELSE false END
  ), setting_bound AS (
    SELECT package_id FROM catalog_host_native_builds
    UNION
    SELECT package_id FROM catalog_deterministic_builds
    UNION
    SELECT package_id FROM foreign_pkgs
    UNION
    SELECT package_id FROM relocated_pkgs
  ), setting_changes AS (
    SELECT string_agg(format('%s/%s', st.id, st.publication_changes), ',' ORDER BY st.id) AS c
    FROM settings st
  )
  SELECT p.name,
         md5(format('%s/%s/%s/%s/%s/%s/%s/%s', p.id, runs.fp, results.fp, rf.n, rf.h,
                    tc.fp, tf.n, tf.h)) ||
           CASE WHEN hn.package_id IS NULL THEN ''
                ELSE '|host_native:' || md5(format('%s/%s/%s', hn.fp, hf.n, hf.h)) END ||
           CASE WHEN dt.package_id IS NULL THEN ''
                ELSE '|deterministic:' || md5(format('%s/%s/%s', dt.fp, df.n, df.h)) END ||
           CASE WHEN pn.package_id IS NULL THEN ''
                ELSE '|pinned:' || md5(format('%s/%s/%s', pn.fp, pf.n, pf.h)) END ||
           CASE WHEN sb.package_id IS NULL THEN ''
                ELSE '|settings:' || coalesce(sc.c, '') END ||
           CASE WHEN fpk.package_id IS NOT NULL
                 AND EXISTS (SELECT 1 FROM settings st WHERE st.foreign_priv_enabled)
                THEN '|foreign' ELSE '' END ||
           CASE WHEN rpk.package_id IS NOT NULL
                 AND EXISTS (SELECT 1 FROM settings st WHERE st.relocated_enabled)
                THEN '|relocated' ELSE '' END ||
           coalesce('|plugins:' || pw.watch, '')
  FROM catalog_packages p
  CROSS JOIN setting_changes sc
  LEFT JOIN runs ON runs.package_id = p.id
  LEFT JOIN results ON results.package_id = p.id
  LEFT JOIN result_files rf ON rf.package_id = p.id
  LEFT JOIN toolchain tc ON tc.package_id = p.id
  LEFT JOIN toolchain_files tf ON tf.package_id = p.id
  LEFT JOIN host_native hn ON hn.package_id = p.id
  LEFT JOIN host_native_files hf ON hf.package_id = p.id
  LEFT JOIN deterministic dt ON dt.package_id = p.id
  LEFT JOIN deterministic_files df ON df.package_id = p.id
  LEFT JOIN pinned pn ON pn.package_id = p.id
  LEFT JOIN pinned_files pf ON pf.package_id = p.id
  LEFT JOIN setting_bound sb ON sb.package_id = p.id
  LEFT JOIN foreign_pkgs fpk ON fpk.package_id = p.id
  LEFT JOIN (SELECT DISTINCT package_id FROM relocated_pkgs) rpk ON rpk.package_id = p.id
  LEFT JOIN (#{PluginWatch.fingerprint_sql()}) pw ON pw.package_id = p.id
  WHERE runs.package_id IS NOT NULL OR tc.package_id IS NOT NULL OR hn.package_id IS NOT NULL
     OR pn.package_id IS NOT NULL
  """

  @doc """
  A fingerprint per package name of every database input of
  `precompiled_manifest_with_absent/1`: equal fingerprints at two times mean
  the package's rows did not change in between, so its manifest is the same
  bytes unless one of its `absent` blobs arrived. One query over the catalog,
  which reads no `beam_scan` value, for `Portal.Precompiled.Batches`. Read it
  before the manifests it vouches for: a write in between then only makes
  the next fingerprint differ. The withheld package list
  (`Portal.Precompiled.Withheld`) is part of every fingerprint, so a change to
  it renders every package again.
  The rebar3 plugin watch is part of the fingerprint of each package whose
  runs ran a plugin, in the same query
  (`Portal.Precompiled.PluginWatch.fingerprint_sql/0`), so its change renders
  only those packages again.
  The settings a manifest depends on (`host_native_enabled`,
  `deterministic_builds_enabled`, `foreign_priv_enabled`,
  `relocated_enabled`) are in it through a count of their changes.
  """
  # Bounds the batch's two full-catalog reads (only `Portal.Precompiled.Batches` calls them):
  # under an ingest backfill the package list alone took about two minutes.
  @precompiled_read_timeout :timer.minutes(10)

  @spec precompiled_fingerprints() :: %{String.t() => String.t()}
  def precompiled_fingerprints do
    %{rows: rows} =
      Repo.query!(@precompiled_fingerprints_sql, [], timeout: @precompiled_read_timeout)

    withheld = Enum.join(Withheld.packages(), ",")

    Map.new(rows, fn [name, fingerprint] -> {name, fingerprint <> "|withheld:" <> withheld} end)
  end

  # `Withheld.records_config_reads?/1` for the build aliased `table`: rule 1 beside a
  # `compile_env` list written by the row's own run (a NULL `run_id` never matches).
  records_config_reads = fn table ->
    "coalesce(#{table}.compile_env_rule = 1 AND #{table}.compile_env IS NOT NULL " <>
      "AND #{table}.compile_env_run_id = #{table}.run_id, false)"
  end

  # `Portal.Precompiled.Withheld` in SQL, for queries that select published files without
  # rendering a manifest. `$W` is its package list; `p` the package, `s` a system result, `r`
  # its run, `b` the run it was carried from. A result's closure is its own lock, else its
  # building run's (as `build_inputs/2`). No lock is an unknown closure, withheld while `$W` is
  # not empty. `$E` (config reads recorded) lifts only the closure check; `coalesce` keeps a
  # NULL from deciding. A withdrawn result (`unpublished_at`) is withheld too.
  @withheld_lock_clause """
  NOT (cardinality($W::text[]) > 0
       AND CASE WHEN jsonb_typeof($L) = 'object'
                THEN NOT coalesce($E, false)
                     AND (p.name = ANY($W::text[]) OR $L ?| $W::text[])
                ELSE true END)
  """
  # A firmware result whose run ran a watched or unreviewed rebar3 plugin is withheld too
  # (`Portal.Precompiled.PluginWatch.record_firmware/3`).
  @withheld_result_clause "s.unpublished_at IS NULL AND " <>
                            PluginWatch.served_clause(
                              "(CASE WHEN s.carried_from_run_id IS NULL THEN r.run_id ELSE b.run_id END)"
                            ) <>
                            " AND " <>
                            (@withheld_lock_clause
                             |> String.replace(
                               "$L",
                               "coalesce(s.deps_lock, CASE WHEN s.carried_from_run_id IS NULL " <>
                                 "THEN r.deps_lock ELSE b.deps_lock END)"
                             )
                             |> String.replace(
                               "$E",
                               "(s.compile_env_rule = 1 AND s.compile_env IS NOT NULL " <>
                                 "AND s.system_pkg = 'pure_elixir')"
                             ))
  withheld_lock_clause = @withheld_lock_clause

  # `Withheld.withheld?/4`'s foreign priv rule for the build `table` of `p`: counted foreign
  # entries withhold it when its own package is listed. `to_jsonb/1` reads the column and an
  # earlier build's entry alike.
  withheld_foreign = fn table ->
    "NOT (p.name = ANY($W::text[]) " <>
      "AND #{table}.foreign_priv_run_id = #{table}.run_id " <>
      "AND coalesce(to_jsonb(#{table}.foreign_priv), '[]'::jsonb) <> '[]'::jsonb)"
  end

  # `Withheld.withheld?/4`'s relocation rule: a build whose record counts is withheld when its
  # own package is listed.
  withheld_relocated = fn table ->
    "NOT (p.name = ANY($W::text[]) " <>
      "AND coalesce(#{table}.relocation_run_id = #{table}.run_id, false))"
  end

  # `Withheld.withheld?/4` for the toolchain build aliased `table`.
  withheld_toolchain = fn table ->
    (withheld_lock_clause
     |> String.replace("$L", "#{table}.deps_lock")
     |> String.replace("$E", records_config_reads.(table))) <>
      " AND " <> withheld_foreign.(table) <> " AND " <> withheld_relocated.(table)
  end

  # `Withheld.config_variant_served?/2`: a default always; a named variant only when it records
  # its config reads and its default (same version, toolchain, builder version and
  # optional-deps variant) is served.
  withheld_default_clause = withheld_toolchain.("dd")

  config_variant_served = fn table ->
    """
    (#{table}.config_variant = 'default'
     OR (#{records_config_reads.(table)}
         AND EXISTS (SELECT 1 FROM catalog_toolchain_builds dd
                     WHERE dd.package_id = #{table}.package_id
                       AND dd.version = #{table}.version
                       AND dd.toolchain = #{table}.toolchain
                       AND dd.builder_version = #{table}.builder_version
                       AND dd.variant = #{table}.variant
                       AND dd.config_variant = 'default'
                       AND dd.status = 'pass'
                       AND dd.revoked_at IS NULL
                       AND #{withheld_default_clause})))
    """
  end

  # The one predicate that serves a toolchain build `table` (`serve_toolchain/3` in Elixir): a
  # pass, not revoked, a known variant, not withheld, and a named config variant only beside
  # its served default.
  served_toolchain = fn table ->
    "#{table}.revoked_at IS NULL AND #{table}.status = 'pass' " <>
      "AND #{table}.variant IN #{ToolchainBuild.variants_sql()} " <>
      "AND #{withheld_toolchain.(table)} AND #{config_variant_served.(table)} " <>
      "AND #{PluginWatch.served_clause("#{table}.run_id")}"
  end

  # The OTP floors as a SQL jsonb literal, for `ncc_otp_side/3`.
  @otp_floors_sql "'" <> JSON.encode!(Portal.Precompiled.OtpFloors.floors()) <> "'::jsonb"

  @doc false
  # Tests compare this with `Portal.Precompiled.OtpFloors.side/2`.
  @spec otp_floors_sql() :: String.t()
  def otp_floors_sql, do: @otp_floors_sql

  # A build's side of its major's compiler floor, as `EarlierBuilds.side/1`: its
  # `otp_compiler` only while the run that recorded it is its own, else unknown.
  otp_side = fn release, recorded_by, run, major ->
    "ncc_otp_side(CASE WHEN #{recorded_by} = #{run} THEN #{release} END, #{major}, #{@otp_floors_sql})"
  end

  # The toolchain builds a published-files selector judges, aliased `t`: the row itself and,
  # beside a served row, its earlier builds as virtual rows (`EarlierBuilds.virtual_rows/1`),
  # each with its own lock, config reads and files. Every such selector uses this.
  @served_toolchain_builds """
  CROSS JOIN LATERAL (
    SELECT r.id, r.package_id, r.version, r.toolchain, r.builder_version, r.variant,
           r.config_variant, r.status, r.revoked_at, r.deps_lock,
           to_jsonb(r.compile_env) AS compile_env, r.compile_env_rule,
           r.compile_env_run_id, r.run_id, r.file_manifest,
           to_jsonb(r.foreign_priv) AS foreign_priv, r.foreign_priv_run_id,
           r.relocation_run_id, r.relocated_file_manifest
    UNION ALL
    SELECT r.id, r.package_id, r.version, r.toolchain, r.builder_version, r.variant,
           r.config_variant, r.status, r.revoked_at, e->'deps_lock',
           CASE WHEN jsonb_typeof(e->'compile_env') = 'array' THEN e->'compile_env' END,
           CASE WHEN jsonb_typeof(e->'compile_env_rule') = 'number'
                 AND e->>'compile_env_rule' ~ '^[0-9]{1,9}$'
                THEN (e->>'compile_env_rule')::integer END,
           e->>'compile_env_run_id', e->>'run_id', e->'file_manifest',
           CASE WHEN jsonb_typeof(e->'foreign_priv') = 'array' THEN e->'foreign_priv' END,
           e->>'foreign_priv_run_id', e->>'relocation_run_id', e->'relocated_file_manifest'
    FROM unnest(r.earlier_builds) AS e
    WHERE (e->'deps_lock' IS DISTINCT FROM r.deps_lock
           OR #{otp_side.("e->>'otp_compiler'", "e->>'otp_compiler_run_id'", "e->>'run_id'", "e->>'otp'")}
              IS DISTINCT FROM
              #{otp_side.("r.otp_compiler", "r.otp_compiler_run_id", "r.run_id", "r.otp")})
      AND #{served_toolchain.("r")}
  ) t
  """
  @served_toolchain_clause served_toolchain.("t")

  # The one predicate that serves a host-native build `h` (`Portal.HostNative`): the setting
  # on, a pass with the exact-origin record (`selection`, `system_architecture`, checked at
  # ingest), not revoked, not withheld. Its config reads are written with its run.
  @served_host_native_clause """
  EXISTS (SELECT 1 FROM settings st WHERE st.host_native_enabled)
  AND h.status = 'pass' AND h.revoked_at IS NULL
  AND h.selection IS NOT NULL AND h.system_architecture IS NOT NULL
  AND to_jsonb(h.compile_inputs) @> jsonb_build_array(jsonb_build_object('kind', 'system_info', 'key', 'system_architecture', 'value', h.system_architecture))
  AND to_jsonb(h.compile_inputs) @> jsonb_build_array(jsonb_build_object('kind', 'system_info', 'key', 'nif_version', 'value', h.nif_version))
  AND #{PluginWatch.served_clause("h.run_id")}
  AND #{withheld_lock_clause |> String.replace("$L", "h.deps_lock") |> String.replace("$E", "(h.compile_env_rule = 1 AND h.compile_env IS NOT NULL AND h.run_id IS NOT NULL)")}
  """

  # The one predicate that serves a pinned build `pb` (`Portal.Pins.Served`): a pass, not
  # revoked or withdrawn, the default config variant of a target this release builds, built
  # here or by an enrolled publishing builder, not withheld. The per-version cap
  # (`Portal.Pins.Served.cap/1`) decides what is listed, not what is served.
  @served_pinned_clause """
  pb.status = 'pass' AND pb.revoked_at IS NULL AND pb.unpublished_at IS NULL
  AND pb.config_variant = 'default'
  AND #{PluginWatch.served_clause("pb.run_id")}
  AND pb.target IN (#{Enum.map_join(Portal.Workers.PinnedBuild.targets(), ", ", &"'#{&1}'")})
  AND (pb.builder_id IS NULL
       OR EXISTS (SELECT 1 FROM builders pbb
                  WHERE pbb.id = pb.builder_id AND pbb.publishing AND pbb.status = 'enrolled'))
  AND #{withheld_lock_clause |> String.replace("$L", "pb.deps_lock") |> String.replace("$E", "(pb.compile_env_rule = 1 AND pb.compile_env IS NOT NULL AND pb.run_id IS NOT NULL)")}
  AND #{withheld_foreign.("pb")}
  """

  # A pinned build's deterministic sibling `d`: the setting on, a pass, not
  # revoked, of the pinned build's own run, and the pinned build served.
  @served_pinned_deterministic_clause """
  EXISTS (SELECT 1 FROM settings st WHERE st.deterministic_builds_enabled)
  AND d.status = 'pass' AND d.revoked_at IS NULL AND d.run_id = pb.run_id
  AND #{@served_pinned_clause}
  """

  # The one predicate that serves a deterministic sibling `d` of the toolchain build `r`: the
  # setting on, a pass, not revoked, of `r`'s run, and `r` itself served, so every lever that
  # withdraws `r` withdraws `d`.
  @served_deterministic_clause """
  EXISTS (SELECT 1 FROM settings st WHERE st.deterministic_builds_enabled)
  AND d.status = 'pass' AND d.revoked_at IS NULL AND d.run_id = r.run_id
  AND #{served_toolchain.("r")}
  """

  # Whether `table` lists `sha` in its own file manifest: a row's memberships also hold its
  # earlier builds' files, which only those builds publish.
  in_own_manifest = fn table, sha ->
    "(#{table}.file_manifest @> jsonb_build_object('ebin', " <>
      "jsonb_build_array(jsonb_build_object('sha256', #{sha}))) " <>
      "OR #{table}.file_manifest @> jsonb_build_object('priv', " <>
      "jsonb_build_array(jsonb_build_object('sha256', #{sha}))))"
  end

  # Whether `table` lists `sha` among its counted foreign priv entries, only while
  # `foreign_priv_enabled` is on: with it off no foreign build is listed, so none is served.
  in_foreign_priv = fn table, sha ->
    "(EXISTS (SELECT 1 FROM settings st WHERE st.foreign_priv_enabled) " <>
      "AND #{table}.foreign_priv_run_id = #{table}.run_id " <>
      "AND coalesce(to_jsonb(#{table}.foreign_priv), '[]'::jsonb) @> " <>
      "jsonb_build_array(jsonb_build_object('sha256', #{sha})))"
  end

  # A relocated build's files are in `relocated_file_manifest`, served only while
  # `relocated_enabled` is on.
  in_relocated = fn table, sha ->
    "(EXISTS (SELECT 1 FROM settings st WHERE st.relocated_enabled) " <>
      "AND coalesce(#{table}.relocation_run_id = #{table}.run_id, false) " <>
      "AND (#{table}.relocated_file_manifest @> jsonb_build_object('ebin', " <>
      "jsonb_build_array(jsonb_build_object('sha256', #{sha}))) " <>
      "OR #{table}.relocated_file_manifest @> jsonb_build_object('priv', " <>
      "jsonb_build_array(jsonb_build_object('sha256', #{sha})))))"
  end

  # A row whose record counts serves nothing from its `file_manifest` (nil).
  plain_files_served = fn table ->
    "NOT coalesce(#{table}.relocation_run_id = #{table}.run_id, false)"
  end

  @served_toolchain_file_clause "((#{in_own_manifest.("t", "m.sha256")} AND #{plain_files_served.("t")}) OR #{in_foreign_priv.("t", "m.sha256")} OR #{in_relocated.("t", "m.sha256")})"

  @served_host_native_file_clause in_own_manifest.("h", "m.sha256")

  @served_pinned_file_clause "(#{in_own_manifest.("pb", "m.sha256")} OR #{in_foreign_priv.("pb", "m.sha256")})"

  @served_deterministic_file_clause "(#{in_own_manifest.("d", "m.sha256")} OR #{in_foreign_priv.("d", "m.sha256")})"

  @packages_with_precompiled_files_sql_template """
  SELECT p.name
  FROM catalog_packages p
  JOIN catalog_runs r ON r.package_id = p.id
  JOIN catalog_system_results s ON s.run_id = r.id
  JOIN catalog_artifact_memberships m ON m.system_result_id = s.id
  LEFT JOIN catalog_runs b ON b.id = s.carried_from_run_id
  LEFT JOIN builders rb ON rb.id = r.builder_id
  LEFT JOIN builders bb ON bb.id = b.builder_id
  WHERE r.revoked_at IS NULL
    AND (s.carried_from_run_id IS NULL OR b.revoked_at IS NULL)
    AND (r.builder_id IS NULL OR (rb.publishing AND rb.status = 'enrolled'))
    AND (s.carried_from_run_id IS NULL OR b.builder_id IS NULL OR (bb.publishing AND bb.status = 'enrolled'))
    AND #{@withheld_result_clause}
  UNION
  SELECT p.name
  FROM catalog_packages p
  JOIN catalog_toolchain_builds r ON r.package_id = p.id
  #{@served_toolchain_builds}
  WHERE #{@served_toolchain_clause}
    AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m
                WHERE m.toolchain_build_id = r.id AND #{@served_toolchain_file_clause})
  UNION
  SELECT p.name
  FROM catalog_packages p
  JOIN catalog_host_native_builds h ON h.package_id = p.id
  WHERE #{@served_host_native_clause}
    AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m
                WHERE m.host_native_build_id = h.id AND #{@served_host_native_file_clause})
  UNION
  SELECT p.name
  FROM catalog_packages p
  JOIN catalog_pinned_builds pb ON pb.package_id = p.id
  WHERE #{@served_pinned_clause}
    AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m
                WHERE m.pinned_build_id = pb.id AND #{@served_pinned_file_clause})
  ORDER BY 1
  """
  @packages_with_precompiled_files_sql String.replace(
                                         @packages_with_precompiled_files_sql_template,
                                         "$W",
                                         "$1"
                                       )

  @doc """
  Names of packages with at least one stored precompiled file on a run that is
  not revoked, or on a passing toolchain build that is not revoked. A remote
  builder's run (and a result carried from one) counts only while the
  builder is enrolled and publishing, as in `precompiled_manifest/1`. A
  result or build whose closure has a withheld package
  (`Portal.Precompiled.Withheld`) does not count, nor does a named config
  variant that is not served beside its default
  (`Portal.Precompiled.Withheld.config_variant_served?/2`). A toolchain
  build's earlier builds count as virtual rows of it, by the same predicate
  (`@served_toolchain_builds`). One query over the catalog, for
  `Portal.Precompiled.Batches`, with the fingerprints' bound: on production
  it takes 15 s on a quiet host, and has outrun the pool's 60 s timeout under
  load.
  """
  @spec packages_with_precompiled_files() :: [String.t()]
  def packages_with_precompiled_files do
    %{rows: rows} =
      Portal.Repo.query!(@packages_with_precompiled_files_sql, [Withheld.packages()],
        timeout: @precompiled_read_timeout
      )

    List.flatten(rows)
  end

  # When a reopenable row is due: 7 days after its build or its last attempt
  # ($4), a day after a transient attempt ($3), never once it has had
  # `ToolchainBuild.transient_cap/0` ($8) transient results in a row.
  @reopen_due """
  (t.transient_attempts < $8::integer
   AND coalesce(t.attempted_at, t.finished_at, t.updated_at)
       <= CASE WHEN t.transient_attempts > 0 THEN $3::timestamp ELSE $4::timestamp END)
  """

  # A pass row that serves nothing: no `file_manifest` and no counted relocation record. Only
  # an older release writes one (for a relocated result). Rebuilt when due.
  @pass_without_files """
  (t.file_manifest IS NULL AND NOT coalesce(t.relocation_run_id = t.run_id, false))
  """

  # A skipped row refused before rule 2 for a reason rule 2 no longer has (a runtime program
  # call, executable lookup or shell, or the OS grep). Rebuilt once: a day after its build or
  # a transient attempt, a week after any other attempt (an error rebuild keeps the row), and
  # only once a newer rule-2 build exists on the toolchain, so a rollback does not loop. Keep
  # the two comparisons apart: `least()` drops a NULL and would reopen everything. Every NULL
  # reads as "not reopened", as the clause sits under a NOT. Other reasons are left to
  # `@judge_reopen`.
  @rule1_reopen """
  coalesce(coalesce(t.portability_rule, 1) < 2
   AND (t.reason ~ '^calls (System\\.(cmd|shell|find_executable)|os:(cmd|find_executable)|erlang:open_port|Port\\.open)/'
        OR t.reason IN ('calls a shell', 'runs an OS command', 'calls an executable lookup')
        OR t.reason ~ '^OS-specific \\(.*: (:os\\.type\\(|os:type\\(|system_architecture)\\)$')
   AND t.transient_attempts < $8::integer
   AND coalesce(t.attempted_at, t.finished_at, t.updated_at)
       <= CASE WHEN t.attempted_at IS NULL OR t.transient_attempts > 0
               THEN $3::timestamp ELSE $4::timestamp END
   AND coalesce(t.attempted_at, t.finished_at, t.updated_at) <
       (SELECT max(r2.finished_at) FROM catalog_toolchain_builds r2
        WHERE r2.toolchain = $1 AND r2.builder_version = $2 AND r2.portability_rule = 2),
   false)
  """

  # A skipped row judged under an older judge revision: NULL, or below the newest full
  # revision of its toolchain and builder version. Reopened once per revision, whatever its
  # reason: at once while its last activity predates the first build at that revision, then
  # only when due (`@reopen_due`), and never once it is newer than the latest build at that
  # revision (a rollback). NULL reads as "not reopened". Keyed on the revision, never on
  # reason text.
  #
  # A scoped revision (`Compatibility.Portability.scoped_judge_revisions/0`) reopens only the
  # rows its `@scoped_reopens` predicate names; the full rule reads the newest revision
  # outside every scoped range (`@full_revision`).
  #
  # Every node on the `:toolchain` queue must run the same worker image and the same
  # `NCC_JUDGE_MAKEFILE_RULE2` and `NCC_JUDGE_NATIVE_SIDE` (both feed the revision): a node at
  # a lower revision rebuilds a reopened row the next sweep reopens again, every week. A
  # reopen ranks after every new build.
  scoped_revisions = Compatibility.Portability.scoped_judge_revisions()

  # The SQL boolean for a revision `column` outside every scoped range.
  full_revision? = fn column ->
    Enum.map_join(scoped_revisions, " AND ", fn {first, last, _scope} ->
      "NOT (coalesce(#{column}, 0) BETWEEN #{first} AND #{last})"
    end)
    |> case do
      "" -> "true"
      clause -> clause
    end
  end

  # The newest full revision of the toolchain and builder version, for alias `a`.
  full_revision = fn a ->
    "(SELECT max(#{a}.judge_revision) FROM catalog_toolchain_builds #{a} " <>
      "WHERE #{a}.toolchain = $1 AND #{a}.builder_version = $2 " <>
      "AND #{full_revision?.("#{a}.judge_revision")})"
  end

  # The skipped rows each scoped revision reopens, on `t`. Revision 43: a loaded-now
  # `function_exported?/3` probe refusal (own or a closure dependency's) of a build that
  # locked a release the revision reviewed (phoenix_live_view 1.2.16, plug 1.20.5).
  @scoped_reopens %{
    reviewed_site_releases_2026_12: """
    (strpos(t.reason, 'compile-time probe of whether a module is loaded: ') > 0
     AND strpos(t.reason, ' via erlang:function_exported/3') > 0
     AND (t.deps_lock -> 'phoenix_live_view' ->> 'version' = '1.2.16'
          OR t.deps_lock -> 'plug' ->> 'version' = '1.20.5'
          OR EXISTS (
            SELECT 1 FROM catalog_packages sp
            WHERE sp.id = t.package_id
              AND ((sp.name = 'phoenix_live_view' AND t.version = '1.2.16')
                   OR (sp.name = 'plug' AND t.version = '1.20.5')))))
    """
  }

  for {_first, _last, scope} <- scoped_revisions,
      not Map.has_key?(@scoped_reopens, scope),
      do: raise(CompileError, description: "no @scoped_reopens predicate for #{scope}")

  # One scoped revision's reopen: below its first revision, named by its
  # predicate, timed against the builds at one of its revisions.
  scoped_reopen = fn {first, last, scope} ->
    at = fn a -> "#{a}.judge_revision BETWEEN #{first} AND #{last}" end

    """
    (coalesce(t.judge_revision, 0) < #{first}
     AND #{Map.fetch!(@scoped_reopens, scope)}
     AND t.transient_attempts < $8::integer
     AND (#{@reopen_due}
          OR coalesce(t.attempted_at, t.finished_at, t.updated_at) <
            (SELECT min(ss.finished_at) FROM catalog_toolchain_builds ss
             WHERE ss.toolchain = $1 AND ss.builder_version = $2 AND #{at.("ss")}))
     AND coalesce(t.attempted_at, t.finished_at, t.updated_at) <
       (SELECT max(sf.finished_at) FROM catalog_toolchain_builds sf
        WHERE sf.toolchain = $1 AND sf.builder_version = $2 AND #{at.("sf")}))
    """
  end

  @judge_reopen """
  coalesce((coalesce(t.judge_revision, 0) < #{full_revision.("jr")}
   AND t.transient_attempts < $8::integer
   AND (#{@reopen_due}
        OR coalesce(t.attempted_at, t.finished_at, t.updated_at) <
          (SELECT min(js.finished_at) FROM catalog_toolchain_builds js
           WHERE js.toolchain = $1 AND js.builder_version = $2
             AND js.judge_revision = #{full_revision.("jn")}))
   AND coalesce(t.attempted_at, t.finished_at, t.updated_at) <
     (SELECT max(jf.finished_at) FROM catalog_toolchain_builds jf
      WHERE jf.toolchain = $1 AND jf.builder_version = $2
        AND jf.judge_revision = #{full_revision.("jm")}))
   #{Enum.map_join(scoped_revisions, "", &("OR " <> scoped_reopen.(&1)))},
   false)
  """

  # An `error` row of a version only the version backfill nominates is rebuilt only under a
  # newer full judge revision: an old release that does not resolve or compile errors the same
  # way every day, and the row cannot tell that from a transient error. A `builder_version`
  # bump builds it once (`@older_identity_clause`). NULL reads as "not reopened".
  @backfill_error_reopen """
  coalesce(coalesce(t.attempted_at, t.finished_at, t.updated_at) <
     (SELECT min(bf.finished_at) FROM catalog_toolchain_builds bf
      WHERE bf.toolchain = $1 AND bf.builder_version = $2
        AND bf.judge_revision = #{full_revision.("bm")}),
   false)
  """

  # A `fail` whose compile a signal killed (exit 128 + signal, or exit 1 from a killed C or
  # C++ compiler, `NccWorker.CompileError`). Memory pressure or a watchdog says nothing about
  # the package, so unlike every other `fail` it is no verdict. NULL reads as a verdict.
  @killed_compile_template """
  coalesce($T.reason ~ '^compile failed: .*exited with code (12[89]|1[3-9][0-9]|2[0-5][0-9])$'
    OR $T.reason ~ '^compile failed: .*exited with code 1 \\(\\S+: fatal error: Killed signal terminated program \\S+\\)$',
    false)
  """

  @killed_compile String.replace(@killed_compile_template, "$T", "t")

  @doc """
  The SQL boolean for a `fail` toolchain row of alias `table` whose compile a
  signal killed: no verdict on the package (the backlog builds it again).
  `Portal.Catalog.CoverageMetrics` leaves such a row out of its compile
  failures.
  """
  @spec killed_compile_sql(String.t()) :: String.t()
  def killed_compile_sql(table) when is_binary(table),
    do: String.replace(@killed_compile_template, "$T", table)

  # A live row of the identity (see `@toolchain_candidates_template`): `t` is the row; each
  # query fills in `$PKG`, `$VERSION`, `$VARIANT` and `$CONFIG`.
  @live_row_clause """
  EXISTS (
    SELECT 1 FROM catalog_toolchain_builds t
    WHERE t.package_id = $PKG
      AND t.version = $VERSION
      AND t.toolchain = $1
      AND t.builder_version = $2
      AND t.variant = $VARIANT
      AND t.config_variant = $CONFIG
      AND (
        (
          t.revoked_at IS NOT NULL
          AND NOT (
            -- `ToolchainBuild.withheld_revocation/0`
            t.revoked_reason IS NOT DISTINCT FROM 'withheld closure'
            AND NOT #{records_config_reads.("t")}
            AND #{@reopen_due}
            -- its rebuild landed as a verdict that cannot un-revoke it
            AND NOT (t.status IN ('skipped', 'fail')
                     AND coalesce(t.finished_at > t.revoked_at, false))
          )
        )
        OR (
          t.revoked_at IS NULL
          AND t.status = 'pass'
          AND NOT (
            (
              coalesce(t.optional_deps ->> 'reason', '') IN ('deps_get_failed', 'timeout')
              OR NOT #{records_config_reads.("t")}
              OR t.transient_attempts > 0
              OR #{@pass_without_files}
            )
            AND #{@reopen_due}
          )
        )
        OR (
          t.revoked_at IS NULL
          AND t.status = 'skipped'
          AND NOT (
            (
              (t.reason IS NOT DISTINCT FROM 'ships priv files' OR t.transient_attempts > 0)
              AND #{@reopen_due}
            )
            OR #{@rule1_reopen}
            OR $JUDGE_REOPEN
          )
        )
        OR (
          t.revoked_at IS NULL
          AND t.status = 'error'
          AND (
            coalesce(t.finished_at, t.updated_at) > $3::timestamp
            OR ($BACKFILL AND NOT #{@backfill_error_reopen})
          )
        )
        OR (
          t.revoked_at IS NULL
          AND t.status = 'fail'
          AND NOT (#{@killed_compile} AND coalesce(t.finished_at, t.updated_at) <= $4::timestamp)
        )
      )
  )
  """

  # The identity has a non-`error` row at an older `builder_version` than $2 and none at $2.
  # The freeze: a version bump must not queue every old build again ahead of new releases,
  # so the backlog leaves such an identity out. An identity whose older rows are all errors
  # serves nothing and is built as a new one. Filled in as `@live_row_clause` is.
  @older_identity_clause """
  (EXISTS (
     SELECT 1 FROM catalog_toolchain_builds ob
     WHERE ob.package_id = $PKG
       AND ob.version = $VERSION
       AND ob.toolchain = $1
       AND ob.builder_version < $2
       AND ob.variant = $VARIANT
       AND ob.config_variant = $CONFIG
       AND ob.status <> 'error'
   )
   AND NOT EXISTS (
     SELECT 1 FROM catalog_toolchain_builds nb
     WHERE nb.package_id = $PKG
       AND nb.version = $VERSION
       AND nb.toolchain = $1
       AND nb.builder_version = $2
       AND nb.variant = $VARIANT
       AND nb.config_variant = $CONFIG
       AND nb.status <> 'error'
   ))
  """

  older_identity = fn package_id, version, variant, config_variant ->
    @older_identity_clause
    |> String.replace("$PKG", package_id)
    |> String.replace("$VERSION", version)
    |> String.replace("$VARIANT", variant)
    |> String.replace("$CONFIG", config_variant)
  end

  # `@live_row_clause` for one query's columns; `backfill` is SQL for a backfill-only
  # version. `judge_reopen?` false leaves `@judge_reopen` out, to tell its reopens apart.
  live_row = fn package_id, version, variant, config_variant, judge_reopen?, backfill ->
    @live_row_clause
    |> String.replace("$JUDGE_REOPEN", if(judge_reopen?, do: @judge_reopen, else: "false"))
    |> String.replace("$BACKFILL", backfill)
    |> String.replace("$PKG", package_id)
    |> String.replace("$VERSION", version)
    |> String.replace("$VARIANT", variant)
    |> String.replace("$CONFIG", config_variant)
  end

  # A pure BEAM package `p`: no NIF or port language (as `native_breakdown/0` reads them); no
  # `native_components` at all counts as pure, as the worker writes it whenever it sees the
  # source. Or one whose own unrevoked passing target builds publish no ELF priv file, and no
  # passing target build holds one (rustler_precompiled is tagged `rust` but builds nothing
  # native). This only decides what is tried: the judge decides what is served.
  @pure_beam_clause """
  ((p.native_components ->> 'nif_language' IS NULL
    AND NOT EXISTS (
      SELECT 1
      FROM jsonb_array_elements_text(
        CASE
          WHEN jsonb_typeof(p.native_components -> 'port_languages') = 'array'
          THEN p.native_components -> 'port_languages'
        END
      ) AS l(lang)
      WHERE l.lang IS NOT NULL
    ))
   OR (EXISTS (
         SELECT 1
         FROM catalog_runs nr
         JOIN catalog_system_results ns ON ns.run_id = nr.id
         WHERE nr.package_id = p.id
           AND ns.system_pkg NOT IN ('host', 'registry_deps', 'pure_elixir')
           AND ns.status = 'pass'
           AND ns.native = false
           AND ns.carried_from_run_id IS NULL
           AND nr.revoked_at IS NULL
       )
       AND NOT EXISTS (
         SELECT 1
         FROM catalog_runs nr
         JOIN catalog_system_results ns ON ns.run_id = nr.id
         WHERE nr.package_id = p.id
           AND ns.status = 'pass'
           AND ns.native = true
       )))
  """

  # The system result `s` of the run `r` is evidence the version is pure: a
  # passing `host` compile or `registry_deps` assessment of its own (not
  # carried from an earlier run) in a run that is not revoked.
  @pure_evidence_clause """
  (s.system_pkg IN ('host', 'registry_deps')
   AND s.status = 'pass'
   AND s.carried_from_run_id IS NULL
   AND r.revoked_at IS NULL)
  """

  # Toolchain builds wanted (`toolchain_backlog/3`): one row per version and variant, with the
  # newest `finished_at` of its qualifying runs and the package's recent downloads.
  #
  # A version qualifies on its own (not carried) passing `host` compile in an unrevoked run
  # (`@pure_evidence_clause`) of a pure BEAM package (`@pure_beam_clause`), or on a passing
  # `registry_deps` assessment: that only nominates it, and the toolchain build still
  # compiles and judges it. Also qualifying, with no run of their own: the backfill pairs
  # $BACKFILL_PACKAGES/$BACKFILL_VERSIONS (`Portal.Catalog.VersionBackfill`; only
  # `toolchain_backlog/3` fills them in) and a pure package's `hex_latest_version`
  # (`Portal.Workers.UpdateCheck`; a new build, not a backfill). `backfill` rows follow
  # `@backfill_error_reopen`, and `Portal.Workers.ToolchainSweep` caps them per run.
  #
  # `with` is wanted for every version; `without` only once an unrevoked `with` pass or rule-2
  # skip reports an added optional dependency, as otherwise the two builds are the same.
  # $5/$6 are `with` builds from before that was recorded
  # (`Portal.Catalog.UnrecordedOptionalDeps`).
  #
  # A live row of the identity removes it: `pass`, `skipped` and `fail` at any age, `error`
  # younger than a day ($3), and any revoked row. A failed compile is a verdict: a rebuild on
  # the same `builder_version` compiles the same thing. A revoke is a human decision, never
  # rebuilt, not even on a version bump (`@older_identity_clause`). Exceptions:
  # - a signal-killed compile (`@killed_compile`), rebuilt 7 days after its build ($4);
  # - rows due under `@reopen_due`: a `pass` that dropped optional deps transiently or does
  #   not record its config reads, a `skipped` for priv files, a row whose rebuild came back
  #   "could not be judged", and a row revoked for its withheld closure that does not record
  #   its config reads (`mark_withheld_revoked/2`; only a pass un-revokes it);
  # - `@rule1_reopen`, with its own timing.
  # Each row stays until its rebuild replaces it; a failed rebuild records `attempted_at` (and
  # `transient_attempts`) on the kept row, and the age counts from there.
  #
  # `refresh`: the only reason to build is an unwithheld `pass` that does not record its
  # config reads ($7); it is already served, so it ranks last. Only `default` config rows
  # decide a default's candidacy; named variants come from `@config_variant_candidates_sql`.
  @toolchain_candidates_template """
  SELECT e.package, e.version, v.variant, 'default'::text AS config_variant,
         e.finished_at, e.recent,
         EXISTS (
           SELECT 1 FROM catalog_toolchain_builds o
           WHERE o.package_id = e.package_id
             AND o.version = e.version
             AND o.toolchain = $1
             AND o.builder_version = $2
             AND o.variant = v.variant
             AND o.config_variant = 'default'
             AND o.status = 'pass'
             AND o.revoked_at IS NULL
             AND NOT #{records_config_reads.("o")}
             AND NOT (cardinality($7::text[]) > 0
                      AND (e.package = ANY($7::text[])
                           OR CASE WHEN jsonb_typeof(o.deps_lock) = 'object'
                                   THEN o.deps_lock ?| $7::text[] ELSE true END))
         ) AS refresh,
         0 AS rank,
         #{live_row.("e.package_id", "e.version", "v.variant", "'default'", false, "e.backfill")} AS reopen,
         e.backfill
  FROM (
    SELECT q.package_id, q.package, q.version, max(q.finished_at) AS finished_at, q.recent,
           bool_and(q.backfill) AS backfill
    FROM (
      SELECT p.id AS package_id, p.name AS package, r.version_tested AS version,
             r.finished_at, p.hex_downloads_recent AS recent, false AS backfill
      FROM catalog_packages p
      JOIN catalog_runs r ON r.package_id = p.id
      JOIN catalog_system_results s ON s.run_id = r.id
      WHERE #{@pure_evidence_clause}
        AND #{@pure_beam_clause}
      UNION ALL
      SELECT p.id, p.name, b.version, NULL, p.hex_downloads_recent, true
      FROM unnest($BACKFILL_PACKAGES::text[], $BACKFILL_VERSIONS::text[]) AS b(package, version)
      JOIN catalog_packages p ON p.name = b.package
      UNION ALL
      SELECT p.id, p.name, p.hex_latest_version, NULL, p.hex_downloads_recent, false
      FROM catalog_packages p
      WHERE p.hex_latest_version IS NOT NULL
        AND #{@pure_beam_clause}
        AND EXISTS (
          SELECT 1
          FROM catalog_runs r
          JOIN catalog_system_results s ON s.run_id = r.id
          WHERE r.package_id = p.id
            AND #{@pure_evidence_clause}
        )
    ) q
    GROUP BY q.package_id, q.package, q.version, q.recent
  ) e
  CROSS JOIN (VALUES ('with'), ('without')) AS v(variant)
  WHERE (
      v.variant = 'with'
      OR (e.package, e.version) IN (SELECT * FROM unnest($5::text[], $6::text[]))
      OR EXISTS (
        SELECT 1 FROM catalog_toolchain_builds w
        WHERE w.package_id = e.package_id
          AND w.version = e.version
          AND w.toolchain = $1
          AND w.builder_version = $2
          AND w.variant = 'with'
          AND w.config_variant = 'default'
          AND (
            w.status = 'pass'
            OR (w.status = 'skipped' AND w.portability_rule = 2)
          )
          AND w.revoked_at IS NULL
          AND jsonb_typeof(w.optional_deps -> 'added') = 'array'
          AND jsonb_array_length(w.optional_deps -> 'added') > 0
      )
    )
    AND NOT #{live_row.("e.package_id", "e.version", "v.variant", "'default'", true, "e.backfill")}
    AND NOT #{older_identity.("e.package_id", "e.version", "v.variant", "'default'")}
  """

  # `major.minor.patch` as a numeric array, so 1.10.0 sorts above 1.9.0; NULL (last) otherwise.
  @candidate_version_order "(regexp_match(c.version, '^(\\d+)\\.(\\d+)\\.(\\d+)'))::numeric[]"

  # `toolchain_backlog/3`'s ranking of the candidates `c` (release downloads
  # `d`), most wanted first: new builds, then reopens, then world builds.
  @backlog_order """
  left(c.variant, 6) = 'world_' AND NOT c.reopen,
  c.reopen,
  c.config_variant = 'default',
  c.recent DESC NULLS LAST,
  d.downloads DESC NULLS LAST,
  c.finished_at DESC NULLS LAST,
  #{@candidate_version_order} DESC NULLS LAST,
  c.version DESC,
  CASE c.variant WHEN 'with' THEN 0 WHEN 'without' THEN 1 ELSE 2 END,
  c.rank,
  c.package
  """

  @toolchain_candidates_sql @toolchain_candidates_template
                            |> String.replace("$BACKFILL_PACKAGES", "'{}'")
                            |> String.replace("$BACKFILL_VERSIONS", "'{}'")
  @toolchain_candidates_backfill_sql @toolchain_candidates_template
                                     |> String.replace("$BACKFILL_PACKAGES", "$16")
                                     |> String.replace("$BACKFILL_VERSIONS", "$17")

  # `withheld_toolchain` for the default row `d`, with the withheld list in $7.
  default_not_withheld = withheld_toolchain.("d") |> String.replace("$W", "$7")

  # Named config variants wanted: for a served `default` pass that records its config reads,
  # one candidate per enabled variant whose overlay, cut down to the pairs the row's
  # `compile_env` read, is non-empty and first of its kind in rank order
  # (`Compatibility.ConfigVariants.wanted/2`, which a test holds this to). $9: variants can be
  # stored and some are enabled; $10..$14: `ConfigVariants.rows/1` column-wise. A live row of
  # the variant's identity removes it. Never a refresh. Only a default of a known
  # optional-deps variant wants any, and a world default only while its world is enabled
  # ($WV).
  @config_variant_candidates_template """
  SELECT p.name AS package, d.version, d.variant, cv.name AS config_variant,
         d.finished_at, p.hex_downloads_recent AS recent, false AS refresh,
         cv.rank,
         #{live_row.("d.package_id", "d.version", "d.variant", "cv.name", false, "false")} AS reopen,
         false AS backfill
  FROM catalog_toolchain_builds d
  JOIN catalog_packages p ON p.id = d.package_id
  CROSS JOIN LATERAL (
    SELECT w.name, w.rank
    FROM (
      SELECT o.name, o.rank,
             row_number() OVER (
               PARTITION BY array_agg(o.item ORDER BY o.item) ORDER BY o.rank
             ) AS first
      FROM unnest($10::text[], $11::integer[], $12::text[], $13::text[], $14::text[])
             AS o(name, rank, app, key, item)
      WHERE (o.app, o.key) IN (
        SELECT ce ->> 'app', ce -> 'path' ->> 0 FROM unnest(d.compile_env) AS ce
      )
      GROUP BY o.name, o.rank
    ) w
    WHERE w.first = 1
  ) cv
  WHERE $9::boolean
    AND d.toolchain = $1
    AND d.builder_version = $2
    AND (d.variant IN #{ToolchainBuild.optional_deps_variants_sql()}
         OR (d.variant IN #{ToolchainBuild.variants_sql()} AND d.variant = ANY($WV::text[])))
    AND d.config_variant = 'default'
    AND d.status = 'pass'
    AND d.revoked_at IS NULL
    AND #{records_config_reads.("d")}
    AND #{default_not_withheld}
    AND NOT #{live_row.("d.package_id", "d.version", "d.variant", "cv.name", true, "false")}
    AND NOT #{older_identity.("d.package_id", "d.version", "d.variant", "cv.name")}
  """
  @config_variant_candidates_sql String.replace(@config_variant_candidates_template, "$WV", "$18")
  @config_variant_candidates_count_sql String.replace(
                                         @config_variant_candidates_template,
                                         "$WV",
                                         "$15"
                                       )

  # World builds wanted (`Compatibility.Worlds`): for each version of the $WTOP most
  # downloaded packages (all when NULL) whose `with` default is an unrevoked pass or skip with
  # a non-empty lock, one candidate per enabled world variant in $WV (empty while
  # `world_variants_enabled` is off; the `cardinality` guard then scans nothing). A live row
  # of the world's identity removes it. A world whose closure equals the with or without
  # build's is stored as a skip without files at ingest, so it is not wanted again. Never a
  # refresh or a backfill.
  @world_candidates_template """
  SELECT p.name AS package, w.version, wv.variant, 'default'::text AS config_variant,
         w.finished_at, p.hex_downloads_recent AS recent, false AS refresh,
         0 AS rank,
         #{live_row.("w.package_id", "w.version", "wv.variant", "'default'", false, "false")} AS reopen,
         false AS backfill
  FROM catalog_toolchain_builds w
  JOIN catalog_packages p ON p.id = w.package_id
  CROSS JOIN unnest($WV::text[]) AS wv(variant)
  WHERE cardinality($WV::text[]) > 0
    AND w.toolchain = $1
    AND w.builder_version = $2
    AND w.variant = 'with'
    AND w.config_variant = 'default'
    AND w.status IN ('pass', 'skipped')
    AND w.revoked_at IS NULL
    AND jsonb_typeof(w.deps_lock) = 'object'
    AND w.deps_lock <> '{}'::jsonb
    AND ($WTOP::integer IS NULL OR p.id IN (
      SELECT tp.id FROM catalog_packages tp
      WHERE tp.hex_downloads_recent IS NOT NULL
      ORDER BY tp.hex_downloads_recent DESC, tp.name
      LIMIT $WTOP::integer
    ))
    AND NOT #{live_row.("w.package_id", "w.version", "wv.variant", "'default'", true, "false")}
    AND NOT #{older_identity.("w.package_id", "w.version", "wv.variant", "'default'")}
  """

  # `@world_candidates_template` with its `variants` and `top` parameters.
  world_candidates = fn variants, top ->
    @world_candidates_template
    |> String.replace("$WV", variants)
    |> String.replace("$WTOP", top)
  end

  @world_candidates_backlog_sql world_candidates.("$18", "$19")
  @world_candidates_count_sql world_candidates.("$9", "$10")

  @doc """
  Toolchain builds to make on `toolchain` at `builder_version`, at most
  `limit` that are not refreshes and at most `limit` refreshes (see below),
  each a package version and its optional-deps `variant`
  (see `Portal.Catalog.ToolchainBuild`): every version whose own `host`
  compile passed on a non-revoked run, or whose registry assessment
  (`registry_deps`, `Portal.Catalog.RegistryAssessment`) passed on one, of a
  package with no native components, is wanted `:with` its optional
  dependencies, and also
  `:without` them once a `:with` build reports adding one, or, for a `:with`
  build from before builds reported them, once the registry shows the
  version declares one (`Portal.Catalog.UnrecordedOptionalDeps`, the one
  part of the backlog that asks Hex). A variant with a
  live `Portal.Catalog.ToolchainBuild` of its own is left out (see the
  query's comment for what is live). An already served build that only
  needs its compile-time config reads recorded comes after every other
  candidate, and says so as `refresh: true`. The limit applies to each of
  the two kinds on its own, so a backlog of new builds longer than `limit`
  never cuts the refreshes off: `Portal.Workers.ToolchainSweep` reserves part
  of its cap for them, and has to see them to fill it.

  A registry pass compiled nothing: it only nominates the version. The
  toolchain build compiles it on the host and the portability judge runs on
  that compile, so nothing unbuilt is ever served. A registry-only version is
  new work, so it ranks with the other new defaults, ahead of every reopen.

  Older Hex releases of popular packages are wanted too, with no run of their
  own (`Portal.Catalog.VersionBackfill`, the `:backfill` option, default its
  `wanted/0`): of the packages already known to be pure (a `host` or
  `registry_deps` pass of any version, no native components), the 100 most
  downloaded on hex.pm get their last 10 releases and the 500 most
  downloaded their last 4, retired releases and pre-releases left out
  (`Portal.Toolchains.version_backfill/0`). Each is a new default under the
  same variant and live-row rules, judged on its own build, so it ranks with
  the other new defaults and ahead of every reopen. Reading the release lists
  is the other part of the backlog that asks Hex, from `repo.hex.pm` and
  through `Portal.HexDeps`'s one-hour cache. Such a version says so as
  `backfill: true` (a reopen or refresh never does), and the limit applies to it on its
  own as well, so a long backfill never pushes other new builds past
  `limit`: `Portal.Workers.ToolchainSweep` gives backfill only a share of its
  defaults. Its `error` rows are built again only under a newer judge
  revision or `builder_version`, not a day later (see the query's comment).
  Callers that build every toolchain pass `:backfill` once
  (`VersionBackfill.wanted/0`), so the registry is read once per sweep.

  Each row names its `config_variant`: `"default"`, or a named
  `Compatibility.ConfigVariants` variant of a served default build. Only rows
  of the default config variant decide whether a default build is wanted, so
  a named variant's row never stands in for the default's. Named rows that
  are not refreshes come first, ahead of every new default: they are bounded
  (at most a few per served default build), and a long default backlog would
  otherwise leave them past `limit` on every call.

  `reopen: true` marks a candidate whose only reason to build is that its
  skipped row was judged under an older judge revision (`@judge_reopen`): not
  a new identity, and not reopened by any other rule. Those rank after every
  other candidate that is not a refresh, named or default, so a revision bump
  never pushes a new build past `limit`; `Portal.Workers.ToolchainSweep`
  gives them only the slots the new builds leave free.
  This assumes every node running the `:toolchain` queue runs the same worker
  image and the same `NCC_JUDGE_MAKEFILE_RULE2`; a fleet at mixed judge
  revisions rebuilds the same reopened rows every week.

  World builds (`Compatibility.Worlds`, variant `:world_<name>`) are wanted
  only while the `world_variants_enabled` setting is on
  (`Portal.Toolchains.world_variants/0`): for every version of one of the
  `Portal.Toolchains.world_top_packages/0` most downloaded packages whose
  `with` default build passed or was skipped, unrevoked, with a recorded
  lock that is not empty, and whose world identity has no live row. A world build that comes
  out with the closure of the with or without build is stored as a skip
  (`Portal.Catalog.Ingestion`), so it is not wanted again. They rank after
  every new build and every reopen, and the limit applies to them on their
  own, so `Portal.Workers.ToolchainSweep` can give them their share.

  A `builder_version` bump makes nothing new: an identity (variant and
  config variant included) that has a verdict of an older builder version
  (a pass, fail or skipped row, revoked or not) and no verdict at
  `builder_version`, no row there whose status is other than `error`, is
  left out of every tier, so the bump does not queue every old build again
  ahead of new releases. Those rows stay as they are (the freeze,
  `Portal.Toolchains.stale?/1`), and nothing builds such an identity at
  the new version yet. An identity whose older rows are all errors serves
  nothing a new build could take away: it is built as one with no older
  row. An identity with a verdict at `builder_version` follows the rules
  above; a version with no row at any version is a new build.

  Most wanted first, so a capped sweep builds what projects resolve before
  what nobody asks for: by the package's hex.pm recent downloads, then, within
  a package, by the release's own downloads
  (`Portal.Catalog.ReleaseDownloads`), then newest run first (a backfilled
  release has none, so it follows the versions with a run), then newest
  version first by `major.minor.patch`, and `:with` ahead of `:without`. So
  an old release of a much downloaded package comes before the newest release
  of a little downloaded one. An unknown count sorts
  after every known one, zero included: it is not known demand.
  """
  @spec toolchain_backlog(String.t(), pos_integer(), non_neg_integer(), keyword()) :: [
          %{
            package: String.t(),
            version: String.t(),
            variant: atom(),
            config_variant: String.t(),
            refresh: boolean(),
            reopen: boolean(),
            backfill: boolean()
          }
        ]
  def toolchain_backlog(toolchain, builder_version, limit, opts \\ []) do
    backfill = Keyword.get_lazy(opts, :backfill, &VersionBackfill.wanted/0)

    %{rows: rows} =
      Repo.query!(
        """
        WITH candidates AS (
          #{@toolchain_candidates_backfill_sql}
          UNION ALL
          #{@config_variant_candidates_sql}
          UNION ALL
          #{@world_candidates_backlog_sql}
        )
        SELECT package, version, variant, config_variant, refresh, reopen, backfill
        FROM (
          SELECT c.package, c.version, c.variant, c.config_variant, c.refresh, c.reopen,
                 c.backfill AND NOT c.reopen AND NOT c.refresh AS backfill,
                 row_number() OVER (
                   PARTITION BY c.refresh, c.backfill AND NOT c.reopen AND NOT c.refresh,
                                left(c.variant, 6) = 'world_' AND NOT c.reopen
                   ORDER BY #{@backlog_order}
                 ) AS place,
                 row_number() OVER (
                   PARTITION BY c.refresh
                   ORDER BY #{@backlog_order}
                 ) AS overall
          FROM candidates c
          LEFT JOIN catalog_release_downloads d
            ON d.package = c.package AND d.version = c.version
        ) ranked
        WHERE place <= $15
        ORDER BY refresh, overall
        """,
        toolchain_params(
          toolchain,
          builder_version,
          UnrecordedOptionalDeps.wanted(toolchain, builder_version)
        ) ++ config_variant_params() ++ [limit | backfill_params(backfill)] ++ world_params()
      )

    for [package, version, variant, config_variant, refresh, reopen, backfill] <- rows,
        {:ok, variant} <- [variant(variant)] do
      %{
        package: package,
        version: version,
        variant: variant,
        config_variant: config_variant,
        refresh: refresh,
        reopen: reopen,
        backfill: backfill
      }
    end
  end

  # The queries name only known variants; a row of any other is dropped
  # rather than built as one this release knows.
  defp variant(name), do: ToolchainBuild.parse_variant(name)

  # The newest older verdict of each toolchain identity on $1 below $2: the
  # identities `@older_identity_clause` leaves out of the backlog.
  @rebuild_sql """
  SELECT p.name, o.version, o.variant, o.config_variant,
         (o.status = 'pass' AND o.revoked_at IS NULL) AS served
  FROM (
    SELECT DISTINCT ON (ob.package_id, ob.version, ob.variant, ob.config_variant) ob.*
    FROM catalog_toolchain_builds ob
    WHERE ob.toolchain = $1 AND ob.builder_version < $2 AND ob.status <> 'error'
    ORDER BY ob.package_id, ob.version, ob.variant, ob.config_variant, ob.builder_version DESC
  ) o
  JOIN catalog_packages p ON p.id = o.package_id
  LEFT JOIN catalog_release_downloads d ON d.package = p.name AND d.version = o.version
  WHERE (o.revoked_at IS NULL OR o.revoked_reason IS NOT DISTINCT FROM $3)
    AND (o.variant IN #{ToolchainBuild.optional_deps_variants_sql()}
         OR o.variant = ANY($4::text[]))
    AND (o.config_variant = 'default' OR o.config_variant = ANY($7::text[]))
    AND CASE
          WHEN o.config_variant <> 'default' THEN EXISTS (
            SELECT 1 FROM catalog_toolchain_builds g
            WHERE g.package_id = o.package_id AND g.version = o.version
              AND g.toolchain = $1 AND g.builder_version = $2
              AND g.variant = o.variant AND g.config_variant = 'default'
              AND g.status = 'pass' AND g.revoked_at IS NULL)
          WHEN o.variant IN #{ToolchainBuild.optional_deps_variants_sql()} THEN true
          ELSE EXISTS (
            SELECT 1 FROM catalog_toolchain_builds g
            WHERE g.package_id = o.package_id AND g.version = o.version
              AND g.toolchain = $1 AND g.builder_version = $2
              AND g.variant = 'with' AND g.config_variant = 'default'
              AND g.status IN ('pass', 'skipped') AND g.revoked_at IS NULL
              AND jsonb_typeof(g.deps_lock) = 'object' AND g.deps_lock <> '{}'::jsonb)
        END
    AND NOT EXISTS (
      SELECT 1 FROM catalog_toolchain_builds c
      WHERE c.package_id = o.package_id AND c.version = o.version
        AND c.toolchain = $1 AND c.builder_version = $2
        AND c.variant = o.variant AND c.config_variant = o.config_variant
        AND (c.status <> 'error' OR c.revoked_at IS NOT NULL
             OR coalesce(c.finished_at, c.updated_at) > $5::timestamp))
  ORDER BY served DESC,
           p.hex_downloads_recent DESC NULLS LAST,
           d.downloads DESC NULLS LAST,
           #{String.replace(@candidate_version_order, "c.version", "o.version")} DESC NULLS LAST,
           o.version DESC,
           CASE o.variant WHEN 'with' THEN 0 WHEN 'without' THEN 1 ELSE 2 END,
           o.config_variant <> 'default',
           o.config_variant,
           p.name
  LIMIT $6
  """

  @doc """
  The toolchain builds a `builder_version` bump froze on `toolchain`, to
  build again at `builder_version` (OTP slow-rebuild design, T5;
  `Portal.Workers.ToolchainSweep`'s rebuild step), at most `limit`: every
  identity whose newest row below `builder_version` that is not an `error`
  (its older verdict) is not revoked, or revoked only for its withheld
  closure (`ToolchainBuild.withheld_revocation/0`), and that has no verdict
  at `builder_version`: no row there that is not an `error`, is revoked, or
  is an `error` younger than a day. An identity whose older rows are all
  errors is the backlog's (`toolchain_backlog/3`), not this.

  A default `:with` or `:without` build always qualifies. A named config
  variant (only one this release still builds,
  `Portal.Toolchains.config_variants/0`) needs a passing, unrevoked default of its variant at
  `builder_version`; a world build (only while world builds are on,
  `Portal.Toolchains.world_variants/0`) a passing or skipped, unrevoked
  `:with` default there with a lock that is not empty.

  Served builds (`served: true`, a pass that is not revoked) first, then by
  the package's hex.pm recent downloads, the release's own downloads, the
  newest version, `:with` before `:without`, the default before named
  variants, and the package name.
  """
  @spec rebuild_backlog(String.t(), pos_integer(), non_neg_integer(), keyword()) :: [
          %{
            package: String.t(),
            version: String.t(),
            variant: atom(),
            config_variant: String.t(),
            served: boolean()
          }
        ]
  def rebuild_backlog(toolchain, builder_version, limit, opts \\ []) do
    %{rows: rows} =
      Repo.query!(
        @rebuild_sql,
        [
          toolchain,
          builder_version,
          ToolchainBuild.withheld_revocation(),
          Enum.map(Portal.Toolchains.world_variants(), &Atom.to_string/1),
          NaiveDateTime.add(NaiveDateTime.utc_now(), -1, :day),
          limit,
          Portal.Toolchains.config_variants()
        ],
        timeout: Keyword.get(opts, :timeout, :timer.minutes(2))
      )

    for [package, version, variant, config_variant, served] <- rows,
        {:ok, variant} <- [variant(variant)] do
      %{
        package: package,
        version: version,
        variant: variant,
        config_variant: config_variant,
        served: served
      }
    end
  end

  # As `@rebuild_sql`, for the `pure_elixir` pinned builds: the newest older
  # verdict of each pinned identity, not revoked or withdrawn.
  @pinned_rebuild_sql """
  SELECT p.name, o.version, o.pin_hash, o.pins, o.status = 'pass' AS served
  FROM (
    SELECT DISTINCT ON (ob.package_id, ob.version, ob.pin_hash) ob.*
    FROM catalog_pinned_builds ob
    WHERE ob.toolchain = $1 AND ob.builder_version < $2 AND ob.status <> 'error'
      AND ob.target = 'pure_elixir' AND ob.system_version = ''
      AND ob.config_variant = 'default'
    ORDER BY ob.package_id, ob.version, ob.pin_hash, ob.builder_version DESC
  ) o
  JOIN catalog_packages p ON p.id = o.package_id
  WHERE o.revoked_at IS NULL AND o.unpublished_at IS NULL
    AND NOT EXISTS (
      SELECT 1 FROM catalog_pinned_builds c
      WHERE c.package_id = o.package_id AND c.version = o.version
        AND c.pin_hash = o.pin_hash AND c.target = o.target
        AND c.system_version = o.system_version AND c.toolchain = $1
        AND c.builder_version = $2 AND c.config_variant = o.config_variant
        AND (c.status <> 'error' OR c.revoked_at IS NOT NULL OR c.unpublished_at IS NOT NULL
             OR coalesce(c.finished_at, c.updated_at) > $3::timestamp))
  ORDER BY served DESC,
           o.reporters DESC,
           p.hex_downloads_recent DESC NULLS LAST,
           #{String.replace(@candidate_version_order, "c.version", "o.version")} DESC NULLS LAST,
           o.version DESC,
           p.name,
           o.pin_hash
  LIMIT $4
  """

  @doc """
  `rebuild_backlog/3` for the `pure_elixir` pinned builds
  (`Portal.Catalog.PinnedBuild`) of the default config variant on
  `toolchain`: each identity whose newest older verdict is neither revoked
  nor withdrawn and that has no verdict at `builder_version` (as there, a
  withdrawn row counts as one too), with the `pins` and `pin_hash` its job
  needs. Served builds first, then the most distinct reporters, then the
  package's hex.pm recent downloads.
  """
  @spec pinned_rebuild_backlog(String.t(), pos_integer(), non_neg_integer(), keyword()) :: [
          %{
            package: String.t(),
            version: String.t(),
            pin_hash: String.t(),
            pins: map(),
            served: boolean()
          }
        ]
  def pinned_rebuild_backlog(toolchain, builder_version, limit, opts \\ []) do
    %{rows: rows} =
      Repo.query!(
        @pinned_rebuild_sql,
        [toolchain, builder_version, NaiveDateTime.add(NaiveDateTime.utc_now(), -1, :day), limit],
        timeout: Keyword.get(opts, :timeout, :timer.minutes(2))
      )

    for [package, version, pin_hash, pins, served] <- rows do
      %{package: package, version: version, pin_hash: pin_hash, pins: pins, served: served}
    end
  end

  @doc """
  The packages `Portal.Catalog.VersionBackfill` may reach back into, as
  `{name, rank}` in rank order: of the `limit` packages with the most hex.pm
  recent downloads (rank 1 the most; a package without a count is unranked),
  those already known to be pure. Known: at least one non-revoked run of the
  package, any version, has a `host` or `registry_deps` pass of its own, and
  the package records no native components or its firmware builds show it
  builds nothing native, as `toolchain_backlog/3` reads both. The rank is among every counted package, so a native package in the
  top still takes its place.
  """
  @spec version_backfill_packages(non_neg_integer()) :: [{String.t(), pos_integer()}]
  def version_backfill_packages(limit) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT p.name, p.rank
        FROM (
          SELECT id, name, native_components,
                 row_number() OVER (ORDER BY hex_downloads_recent DESC, name) AS rank
          FROM catalog_packages
          WHERE hex_downloads_recent IS NOT NULL
        ) p
        WHERE p.rank <= $1
          AND #{@pure_beam_clause}
          AND EXISTS (
            SELECT 1
            FROM catalog_runs r
            JOIN catalog_system_results s ON s.run_id = r.id
            WHERE r.package_id = p.id
              AND #{@pure_evidence_clause}
          )
        ORDER BY p.rank
        """,
        [limit]
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  # `@toolchain_candidates_backfill_sql`'s $16/$17: the backfill pairs, column-wise.
  defp backfill_params(pairs) do
    {packages, versions} = Enum.unzip(pairs)
    [packages, versions]
  end

  @doc """
  The backlog versions whose release downloads are worth asking hex.pm for
  (`Portal.Workers.ReleaseDownloadsRefresh`): across every configured
  toolchain at the current `builder_version`, the `top_packages` packages
  with the most recent downloads that still have backlog, and of each at
  most `versions_per_package`, newest run first.

  Older releases the version backfill nominates (`Portal.Catalog.VersionBackfill`)
  are not ranked here: asking for them would read the registry, and they
  already rank after the versions with a run inside their package.

  A package without a recent download count is left out: release counts only
  order versions inside a package, and a package with no count of its own
  sorts after every counted one whatever its releases say. The result is
  most downloaded package first, and never holds more than
  `top_packages * versions_per_package` entries.

  A package whose only backlog, on every toolchain, refreshes builds already
  served (`refresh` in `toolchain_backlog/3`) comes after every package with
  something new to build, however downloaded; inside a package such a
  version comes after the others the same way.
  """
  @spec toolchain_backlog_to_rank(pos_integer(), pos_integer()) :: [
          %{package: String.t(), version: String.t()}
        ]
  def toolchain_backlog_to_rank(top_packages, versions_per_package) do
    builder_version = Portal.Toolchains.builder_version()

    # Each toolchain's rows are bounded by the same caps, so the merge below
    # holds at most toolchains * caps rows.
    rows =
      for %{toolchain: toolchain} <- Portal.Toolchains.images(),
          row <- backlog_to_rank(toolchain, builder_version, top_packages, versions_per_package),
          uniq: true,
          do: row

    rows
    |> Enum.group_by(fn {package, recent, _finished_at, _version, _refresh} ->
      {package, recent}
    end)
    |> Enum.sort_by(fn {{package, recent}, rows} -> {all_refresh?(rows), -recent, package} end)
    |> Enum.take(top_packages)
    |> Enum.flat_map(fn {{package, _recent}, rows} ->
      rows
      |> Enum.group_by(fn {_package, _recent, _finished_at, version, _refresh} -> version end)
      |> Enum.map(fn {_version, [row | _] = same} -> put_elem(row, 4, all_refresh?(same)) end)
      |> Enum.sort(&ranks_before?/2)
      |> Enum.take(versions_per_package)
      |> Enum.map(fn {_package, _recent, _finished_at, version, _refresh} ->
        %{package: package, version: version}
      end)
    end)
  end

  # A package or version is only a refresh when it is one on every toolchain.
  defp all_refresh?(rows), do: Enum.all?(rows, &elem(&1, 4))

  # A version to build before a version to refresh, then newest run first.
  defp ranks_before?({_, _, _, _, false}, {_, _, _, _, true}), do: true
  defp ranks_before?({_, _, _, _, true}, {_, _, _, _, false}), do: false
  defp ranks_before?(a, b), do: newer_run?(a, b)

  defp backlog_to_rank(toolchain, builder_version, top_packages, versions_per_package) do
    %{rows: rows} =
      Repo.query!(
        """
        WITH candidates AS (#{@toolchain_candidates_sql}),
        -- Both variants of a version share its release's downloads; a
        -- version is a refresh only when every variant it wants is one.
        versions AS (
          SELECT package, recent, max(finished_at) AS finished_at, version,
                 bool_and(refresh) AS refresh
          FROM candidates
          GROUP BY package, recent, version
        ),
        -- Packages with something to build before packages that only
        -- refresh what is already served.
        top AS (
          SELECT package, recent
          FROM versions
          WHERE recent IS NOT NULL
          GROUP BY package, recent
          ORDER BY bool_and(refresh), recent DESC, package
          LIMIT $9
        ),
        ranked AS (
          SELECT c.package, c.recent, c.finished_at, c.version, c.refresh,
                 row_number() OVER (
                   PARTITION BY c.package
                   ORDER BY c.refresh, c.finished_at DESC NULLS LAST, c.version DESC
                 ) AS rank
          FROM versions c
          JOIN top t ON t.package = c.package
        )
        SELECT package, recent, finished_at, version, refresh
        FROM ranked
        WHERE rank <= $10
        """,
        toolchain_params(toolchain, builder_version) ++ [top_packages, versions_per_package]
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  # Newest run first, no run time last, version breaking a tie: the order the
  # query above ranks a package's versions in, kept across toolchains.
  defp newer_run?({_, _, same, a, _}, {_, _, same, b, _}), do: a >= b
  defp newer_run?({_, _, nil, _, _}, _other), do: false
  defp newer_run?(_row, {_, _, nil, _, _}), do: true
  defp newer_run?({_, _, a, _, _}, {_, _, b, _, _}), do: NaiveDateTime.compare(a, b) == :gt

  # `toolchain_counts/0`'s statuses: rows of the default config variant and of
  # `with` or `without` only; world rows are counted on their own.
  @toolchain_counts_sql """
  SELECT toolchain, status, count(*)
  FROM catalog_toolchain_builds
  WHERE builder_version = $1 AND revoked_at IS NULL AND config_variant = 'default'
    AND variant IN #{ToolchainBuild.optional_deps_variants_sql()}
  GROUP BY toolchain, status
  """

  @doc """
  Per configured toolchain (`Portal.Toolchains.images/0`), at the current
  `builder_version`: how many non-revoked toolchain builds of the default
  config variant have each status, and how many builds `toolchain_backlog/3` would still make (a version
  wanted with and without its optional dependencies counts twice). The count
  asks Hex nothing, so it leaves out the `without` builds that only the
  registry shows a pre-recording `with` build needs
  (`Portal.Catalog.UnrecordedOptionalDeps`) and the older releases of popular
  packages (`Portal.Catalog.VersionBackfill`).
  """
  @spec toolchain_counts() :: %{
          String.t() => %{
            pass: non_neg_integer(),
            skipped: non_neg_integer(),
            error: non_neg_integer(),
            fail: non_neg_integer(),
            backlog: non_neg_integer()
          }
        }
  def toolchain_counts do
    builder_version = Portal.Toolchains.builder_version()

    %{rows: rows} = Repo.query!(@toolchain_counts_sql, [builder_version])

    statuses = Map.new(rows, fn [toolchain, status, count] -> {{toolchain, status}, count} end)

    Map.new(Portal.Toolchains.images(), fn %{toolchain: toolchain} ->
      counts =
        Map.new(~w(pass skipped error fail)a, fn status ->
          {status, Map.get(statuses, {toolchain, Atom.to_string(status)}, 0)}
        end)

      {toolchain, Map.put(counts, :backlog, toolchain_backlog_count(toolchain, builder_version))}
    end)
  end

  # `toolchain_world_counts/0`'s statuses: unrevoked default rows of a world
  # variant, and how many of each status are same-closure skips.
  @toolchain_world_counts_sql """
  SELECT toolchain, status, count(*),
         count(*) FILTER (WHERE reason LIKE 'same closure as %')
  FROM catalog_toolchain_builds
  WHERE builder_version = $1 AND revoked_at IS NULL AND config_variant = 'default'
    AND variant = ANY($2::text[])
  GROUP BY toolchain, status
  """

  @doc """
  World builds (`Compatibility.Worlds`) per configured toolchain at the
  current `builder_version`, for the admin Maintenance tab: whether they are
  `enabled` (the `world_variants_enabled` setting), the unrevoked default
  world rows by status, how many of the skips only repeat the closure of the
  with or without build (`same_closure`), and how many world builds the
  backlog wants (`candidates`) for the configured worlds
  (`Portal.Toolchains.worlds/0`). The candidates are counted whether or not
  world builds are on, so the count is known before they are turned on;
  while they are off none of them is queued. A world's config variants are
  counted in the backlog of `toolchain_counts/0`.
  """
  @spec toolchain_world_counts() :: %{
          String.t() => %{
            enabled: boolean(),
            pass: non_neg_integer(),
            skipped: non_neg_integer(),
            error: non_neg_integer(),
            fail: non_neg_integer(),
            same_closure: non_neg_integer(),
            candidates: non_neg_integer()
          }
        }
  def toolchain_world_counts do
    builder_version = Portal.Toolchains.builder_version()

    variants =
      for name <- Portal.Toolchains.worlds(),
          {:ok, variant} <- [Compatibility.Worlds.variant(name)],
          do: Atom.to_string(variant)

    enabled = Portal.Settings.get().world_variants_enabled

    %{rows: rows} = Repo.query!(@toolchain_world_counts_sql, [builder_version, variants])

    statuses =
      Map.new(rows, fn [toolchain, status, count, same] ->
        {{toolchain, status}, {count, same}}
      end)

    Map.new(Portal.Toolchains.images(), fn %{toolchain: toolchain} ->
      counts =
        Map.new(~w(pass skipped error fail)a, fn status ->
          {count, _same} = Map.get(statuses, {toolchain, Atom.to_string(status)}, {0, 0})
          {status, count}
        end)

      {_count, same} = Map.get(statuses, {toolchain, "skipped"}, {0, 0})

      %{rows: [[candidates]]} =
        Repo.query!(
          # The query reads neither the `unrecorded` pairs nor the withheld
          # list ($5..$7, `toolchain_params/3`), which still need a type.
          """
          SELECT count(*) FROM (#{@world_candidates_count_sql}) candidates
          WHERE cardinality($5::text[]) + cardinality($6::text[]) + cardinality($7::text[]) >= 0
          """,
          toolchain_params(toolchain, builder_version) ++
            [variants, Portal.Toolchains.world_top_packages()]
        )

      {toolchain,
       Map.merge(counts, %{enabled: enabled, same_closure: same, candidates: candidates})}
    end)
  end

  defp toolchain_backlog_count(toolchain, builder_version) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*) FROM (
          #{@toolchain_candidates_sql}
          UNION ALL
          #{@config_variant_candidates_count_sql}
        ) candidates
        """,
        toolchain_params(toolchain, builder_version) ++
          config_variant_params() ++ [hd(world_params())]
      )

    count
  end

  # `@world_candidates_template`'s parameters: the enabled world variants as text (none while
  # `world_variants_enabled` is off) and how many top packages they cover.
  defp world_params do
    [
      Enum.map(Portal.Toolchains.world_variants(), &Atom.to_string/1),
      Portal.Toolchains.world_top_packages()
    ]
  end

  # `@config_variant_candidates_sql`'s $9..$14: whether named variants can be
  # stored and some are enabled, then the enabled overlays' rows column-wise.
  defp config_variant_params do
    enabled = Portal.Toolchains.config_variants()
    rows = Compatibility.ConfigVariants.rows(enabled)
    ready = enabled != [] and Portal.Catalog.ToolchainIdentity.config_variants_ready?()

    [ready | Enum.map(0..4, fn i -> Enum.map(rows, &elem(&1, i)) end)]
  end

  # Only the sweep's own backlog passes `unrecorded` (`UnrecordedOptionalDeps.wanted/2` asks
  # Hex); the download ranking and the admin counts leave those `without` builds out.
  defp toolchain_params(toolchain, builder_version, unrecorded \\ {[], []}) do
    now = NaiveDateTime.utc_now()
    {packages, versions} = unrecorded

    [
      toolchain,
      builder_version,
      NaiveDateTime.add(now, -1, :day),
      NaiveDateTime.add(now, -7, :day),
      packages,
      versions,
      Withheld.packages(),
      ToolchainBuild.transient_cap()
    ]
  end

  @doc """
  Pulls a run's files from precompiled publication. Manifests and batches skip
  a revoked run; the next batch drops it for every client. A pinned build
  (`Portal.Catalog.PinnedBuild`) is no run, but it was built by a run of its
  own id: that id revokes it the same way (`revoked_at`, reason
  `"run revoked"`), so one lever pulls either.
  """
  @spec revoke_run(String.t()) :: {:ok, Run.t() | PinnedBuild.t()} | {:error, :not_found}
  def revoke_run(run_id) do
    case Run |> Ash.Query.filter(run_id == ^run_id) |> Ash.read_one!(domain: __MODULE__) do
      nil -> revoke_pinned_run(run_id)
      run -> run |> Ash.Changeset.for_update(:revoke, %{}) |> Ash.update(domain: __MODULE__)
    end
  end

  defp revoke_pinned_run(run_id) do
    case PinnedBuild
         |> Ash.Query.filter(run_id == ^run_id)
         |> Ash.read_one!(domain: __MODULE__) do
      nil ->
        {:error, :not_found}

      pinned ->
        pinned
        |> Ash.Changeset.for_update(:revoke, %{revoked_reason: "run revoked"})
        |> Ash.update(domain: __MODULE__)
    end
  end

  @doc "Revokes what rule 2 alone published (`Portal.Precompiled.ToolchainRevocation.revoke/1`)."
  defdelegate revoke_toolchain_builds(opts),
    to: Portal.Precompiled.ToolchainRevocation,
    as: :revoke

  @withheld_revocation ToolchainBuild.withheld_revocation()

  @doc """
  Marks revoked toolchain builds as revoked for their withheld closure
  (`ToolchainBuild.withheld_revocation/0`), so the backlog rebuilds each once
  with its compile-time config reads recorded and the rebuild un-revokes it
  (`Portal.Catalog.Ingestion`). Only a row that is revoked, records no config
  reads (`Portal.Precompiled.Withheld.records_config_reads?/1`) and whose
  closure has a withheld package
  (`Portal.Precompiled.Withheld`) is marked; every other id comes back under
  `skipped` with the reason. `dry_run: true`, the default, changes nothing.

  Each row is marked in its own transaction under the toolchain build
  identity's lock (`Portal.Catalog.Ingestion.lock_toolchain_identity/1`),
  checked again there, so an ingest of the same identity cannot interleave.
  """
  @spec mark_withheld_revoked([String.t()], keyword()) :: %{
          marked: [String.t()],
          skipped: [{String.t(), String.t()}]
        }
  def mark_withheld_revoked(ids, opts \\ []) when is_list(ids) do
    dry_run = Keyword.get(opts, :dry_run, true)
    packages = Withheld.packages()
    rows = toolchain_builds_by_id(ids)

    %{marked: marked, skipped: skipped} =
      Enum.reduce(ids, %{marked: [], skipped: []}, fn id, acc ->
        case mark_one(Map.get(rows, id), packages, dry_run) do
          :ok -> %{acc | marked: [id | acc.marked]}
          {:skip, why} -> %{acc | skipped: [{id, why} | acc.skipped]}
        end
      end)

    %{marked: Enum.reverse(marked), skipped: Enum.reverse(skipped)}
  end

  defp toolchain_builds_by_id(ids) do
    uuids = for id <- ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

    ToolchainBuild
    |> Ash.Query.filter(id in ^uuids)
    |> Ash.Query.load(:package)
    |> Ash.read!(domain: __MODULE__)
    |> Map.new(&{&1.id, &1})
  end

  defp mark_one(row, packages, true), do: markable(row, packages)

  defp mark_one(row, packages, false) do
    with :ok <- markable(row, packages) do
      {:ok, result} = Repo.transaction(fn -> mark_locked(row, packages) end)
      result
    end
  end

  # Re-reads the row under the identity lock: what the first read saw may
  # have changed before the lock was taken.
  defp mark_locked(row, packages) do
    :ok = Portal.Catalog.Ingestion.lock_toolchain_identity(toolchain_lock_identity(row))

    current = toolchain_builds_by_id([row.id])[row.id]

    with :ok <- markable(current, packages) do
      current
      |> Ash.Changeset.for_update(:mark_withheld_revoked, %{})
      |> Ash.update(domain: __MODULE__)
      |> marked()
    end
  end

  # The action's filter matches only a revoked row: a stale record is one
  # that was un-revoked meanwhile. Any other error is reported as itself.
  defp marked({:ok, _row}), do: :ok

  defp marked({:error, %Ash.Error.Invalid{errors: errors} = error}) do
    if Enum.all?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1)),
      do: {:skip, "not revoked"},
      else: {:skip, "not marked: " <> Exception.message(error)}
  end

  defp marked({:error, error}), do: {:skip, "not marked: " <> Exception.message(error)}

  @doc false
  # The identity a stored toolchain build's ingest locks on
  # (`Portal.Catalog.Ingestion.lock_toolchain_identity/1`). `row` has its
  # package loaded.
  def toolchain_lock_identity(%ToolchainBuild{} = row) do
    %{
      package: row.package.name,
      version: row.version,
      toolchain: row.toolchain,
      builder_version: row.builder_version,
      variant: row.variant,
      config_variant: row.config_variant
    }
  end

  defp markable(nil, _packages), do: {:skip, "no such toolchain build"}
  defp markable(%ToolchainBuild{revoked_at: nil}, _packages), do: {:skip, "not revoked"}

  defp markable(%ToolchainBuild{revoked_reason: reason}, _packages)
       when is_binary(reason) and reason != @withheld_revocation,
       do: {:skip, "revoked for another reason: " <> reason}

  defp markable(row, packages) do
    cond do
      Withheld.records_config_reads?(row) -> {:skip, "already records its config reads"}
      Withheld.withheld?(row.package.name, row.deps_lock, packages) -> :ok
      true -> {:skip, "closure has no withheld package"}
    end
  end

  @doc """
  Returns a stored artifact by SHA256, or `nil` if unknown.
  """
  def artifact_by_sha256(sha256) do
    Artifact
    |> Ash.Query.filter(sha256 == ^sha256)
    |> Ash.read!(domain: __MODULE__)
    |> List.first()
  end

  # The one predicate that serves the system result `s` of the run `r` of
  # the package `p` (`b` the run it was carried from, `rb` and `bb` their
  # builders, `$W` the withheld list): neither run revoked, both builders
  # enrolled and publishing, and the result neither withdrawn nor withheld.
  @served_result_clause """
  r.revoked_at IS NULL
    AND (s.carried_from_run_id IS NULL OR b.revoked_at IS NULL)
    AND (r.builder_id IS NULL OR (rb.publishing AND rb.status = 'enrolled'))
    AND (s.carried_from_run_id IS NULL OR b.builder_id IS NULL OR (bb.publishing AND bb.status = 'enrolled'))
    AND #{@withheld_result_clause}
  """

  # A firmware target's deterministic sibling `d` of the result `s`: the setting on, a pass,
  # not revoked, of the result's own run, and the result's own build served (a pass, not
  # refused for a missing lock).
  @served_result_deterministic_clause """
  EXISTS (SELECT 1 FROM settings st WHERE st.deterministic_builds_enabled)
  AND d.status = 'pass' AND d.revoked_at IS NULL AND d.run_id = s.run_id::text
  AND s.status = 'pass'
  AND NOT (s.deps_lock IS NULL
           AND EXISTS (SELECT 1 FROM unnest(s.published_variants) v
                       WHERE v->>'variant' = 'without'))
  AND #{@served_result_clause}
  """

  @published_sha256_sql_template """
  SELECT 1
  FROM catalog_artifact_memberships m
  JOIN catalog_system_results s ON s.id = m.system_result_id
  JOIN catalog_runs r ON r.id = s.run_id
  JOIN catalog_packages p ON p.id = r.package_id
  LEFT JOIN catalog_runs b ON b.id = s.carried_from_run_id
  LEFT JOIN builders rb ON rb.id = r.builder_id
  LEFT JOIN builders bb ON bb.id = b.builder_id
  WHERE m.sha256 = $1
    AND #{@served_result_clause}
  UNION ALL
  SELECT 1
  FROM catalog_artifact_memberships m
  JOIN catalog_toolchain_builds r ON r.id = m.toolchain_build_id
  JOIN catalog_packages p ON p.id = r.package_id
  #{@served_toolchain_builds}
  WHERE m.sha256 = $1
    AND #{@served_toolchain_clause}
    AND #{@served_toolchain_file_clause}
  UNION ALL
  SELECT 1
  FROM catalog_artifact_memberships m
  JOIN catalog_host_native_builds h ON h.id = m.host_native_build_id
  JOIN catalog_packages p ON p.id = h.package_id
  WHERE m.sha256 = $1
    AND #{@served_host_native_clause}
    AND #{@served_host_native_file_clause}
  UNION ALL
  SELECT 1
  FROM catalog_artifact_memberships m
  JOIN catalog_deterministic_builds d ON d.id = m.deterministic_build_id
  JOIN catalog_toolchain_builds r ON r.id = d.toolchain_build_id
  JOIN catalog_packages p ON p.id = r.package_id
  WHERE m.sha256 = $1
    AND #{@served_deterministic_clause}
    AND #{@served_deterministic_file_clause}
  UNION ALL
  SELECT 1
  FROM catalog_artifact_memberships m
  JOIN catalog_pinned_builds pb ON pb.id = m.pinned_build_id
  JOIN catalog_packages p ON p.id = pb.package_id
  WHERE m.sha256 = $1
    AND #{@served_pinned_clause}
    AND #{@served_pinned_file_clause}
  UNION ALL
  SELECT 1
  FROM catalog_artifact_memberships m
  JOIN catalog_deterministic_builds d ON d.id = m.deterministic_build_id
  JOIN catalog_pinned_builds pb ON pb.id = d.pinned_build_id
  JOIN catalog_packages p ON p.id = pb.package_id
  WHERE m.sha256 = $1
    AND #{@served_pinned_deterministic_clause}
    AND #{@served_deterministic_file_clause}
  UNION ALL
  SELECT 1
  FROM catalog_artifact_memberships m
  JOIN catalog_deterministic_builds d ON d.id = m.deterministic_build_id
  JOIN catalog_system_results s ON s.id = d.system_result_id
  JOIN catalog_runs r ON r.id = s.run_id
  JOIN catalog_packages p ON p.id = r.package_id
  LEFT JOIN catalog_runs b ON b.id = s.carried_from_run_id
  LEFT JOIN builders rb ON rb.id = r.builder_id
  LEFT JOIN builders bb ON bb.id = b.builder_id
  WHERE m.sha256 = $1
    AND #{@served_result_deterministic_clause}
    AND #{@served_deterministic_file_clause}
  LIMIT 1
  """
  @published_sha256_sql String.replace(@published_sha256_sql_template, "$W", "$2")

  @doc """
  Whether some published build's file manifest names `sha256`: the blob
  endpoint serves only those. The same gate as `packages_with_precompiled_files/0`
  and the manifests: an unrevoked run whose builder, if any, is enrolled and
  publishing (for a carried result, the carrying run's builder too), or a
  passing unrevoked toolchain build, either one not withheld
  (`Portal.Precompiled.Withheld`). A blob a non-publishing or revoked
  builder uploaded, or one only withheld builds own, has an `Artifact` row
  and a file but is not served; so has one only named config variants own
  whose default is not served
  (`Portal.Precompiled.Withheld.config_variant_served?/2`). A toolchain
  build serves only the files its own manifest lists, and its earlier
  builds (`ToolchainBuild.EarlierBuilds`) theirs, each judged as a virtual
  row of it (`@served_toolchain_builds`): a withheld earlier build's file is
  not served, though it is a membership of a served row. A deterministic
  sibling serves the files its own manifest lists while it is served
  (`@served_deterministic_clause`: the setting on and its toolchain build
  served; a pinned build's or a firmware target's beside that build while
  it is served).
  """
  @spec published_sha256?(String.t()) :: boolean()
  # The SQL is a module constant; the digest and the withheld list are bound parameters.
  # sobelow_skip ["SQL.Query"]
  def published_sha256?(sha256) when is_binary(sha256) do
    %{rows: rows} = Portal.Repo.query!(@published_sha256_sql, [sha256, Withheld.packages()])
    rows != []
  end

  @doc """
  The stored build log for one system of a package's latest run.

  Resolves the same run the package page renders. Returns `:error` when the
  package, the system, or the log is missing — logs exist for failures only,
  and only for builds that ran after this feature shipped.
  """
  @spec system_log(String.t(), String.t()) :: {:ok, map()} | :error
  def system_log(package_name, system_pkg) do
    with [package] <- packages(package_name),
         %{} = run <- Map.get(latest_runs([package]), package.id),
         %{} = result <- system_result_for(run.id, system_pkg),
         %{} = log <- log_for_system_result(result.id) do
      {:ok,
       %{
         package_name: package_name,
         system_pkg: system_pkg,
         status: Atom.to_string(result.status),
         run_id: run.run_id,
         version_tested: run.version_tested,
         body: log.body,
         byte_size: log.byte_size,
         truncated: log.truncated
       }}
    else
      _ -> :error
    end
  end

  # Verdicts, not builds: `pure_elixir`, `registry_deps` and `nerves_tooling` (never built).
  # Each always has the same status, so counting them shows a phantom system at 100% or 0%.
  @assessment_systems ~w(pure_elixir registry_deps nerves_tooling)

  @doc """
  Whether `system_pkg` names an assessment (a compatibility verdict with no
  firmware build behind it) rather than a Nerves system.
  """
  @spec assessment_system?(String.t() | atom()) :: boolean()
  def assessment_system?(system_pkg), do: to_string(system_pkg) in @assessment_systems

  @doc """
  Whether `system_pkg` belongs in a per-system breakdown. False for
  assessments and for the synthetic `forced@...` placeholder.
  """
  @spec real_system?(String.t() | atom()) :: boolean()
  def real_system?(system_pkg) do
    not (synthetic_system?(system_pkg) or assessment_system?(system_pkg))
  end

  @doc """
  Per-system pass counts over the latest run of every package.

  Cached like `stats_json/0`, for the stats page's board cards; the
  dashboard computes its own copy inside its cached entry.
  """
  def pass_rate_per_system do
    Cache.fetch(:pass_rate_per_system, &compute_pass_rate_per_system/0)
  end

  defp compute_pass_rate_per_system do
    from([s, _r] in latest_results(),
      group_by: s.system_pkg,
      select: {s.system_pkg, count(), filter(count(), s.status == "pass")}
    )
    |> Repo.all()
    |> Enum.filter(fn {system_pkg, _, _} -> real_system?(system_pkg) end)
    |> Enum.map(fn {system_pkg, total, pass} ->
      %{system_pkg: system_pkg, pass: pass, total: total, rate: pass / total}
    end)
    |> Enum.sort_by(& &1.system_pkg)
  end

  # `forced@admin@unknown` is the placeholder system of an administratively skipped package,
  # not a Nerves system; counting it would add a permanent 0% row.
  defp synthetic_system?(system_pkg) do
    String.starts_with?(to_string(system_pkg), "forced")
  end

  @doc """
  Most recently finished passing (:pass) or failing (:fail/:error) runs.

  One row per package, at its newest qualifying run. A package that gets
  re-checked often (jason, while the build pipeline was being tuned) would
  otherwise fill the whole list with its own history and hide every other
  package. Every run counts here, not only each package's latest.
  """
  def recent_runs(status, limit \\ 5) do
    wanted = if status == :pass, do: ["pass"], else: ["fail", "error"]

    newest_per_package =
      from(r in "catalog_runs",
        where: r.overall_status in ^wanted and not is_nil(r.finished_at),
        distinct: r.package_id,
        order_by: [asc: r.package_id, desc: r.finished_at, desc: r.inserted_at],
        select: %{
          package_id: r.package_id,
          version: r.version_tested,
          finished_at: r.finished_at,
          overall_status: r.overall_status
        }
      )

    from(r in subquery(newest_per_package),
      left_join: p in "catalog_packages",
      on: p.id == r.package_id,
      order_by: [desc: r.finished_at],
      limit: ^limit,
      select: %{
        package: p.name,
        version: r.version,
        finished_at: type(r.finished_at, :utc_datetime_usec),
        overall_status: r.overall_status
      }
    )
    |> Repo.all()
    |> Enum.map(&%{&1 | overall_status: String.to_existing_atom(&1.overall_status)})
  end

  @failure_meta %{
    "NIF built for wrong architecture" =>
      {"NIF built for wrong architecture",
       "A dependency's NIF was compiled for the host, not the Nerves target — the scrub-otp step rejects it at firmware-build time. Usually fixable by forcing a clean rebuild of the dep for the target."},
    "Precompiled NIF missing for target" =>
      {"Precompiled NIF missing for this target",
       "The package ships a precompiled NIF but no build exists for the Nerves target triple. The package vendor would need to add the triple to their release."},
    "Dependency resolution failed" =>
      {"Dependency resolution failed",
       "A dependency could not be resolved or fetched. Often a version skew or a git/path dep that Hex can't satisfy."},
    "Compilation error" =>
      {"Compilation error",
       "The package's own source failed to compile — often a syntax issue triggered by a newer Elixir, or a missing macro dependency."},
    "Build timeout" =>
      {"Build timeout",
       "The build was still running when it hit the wall-clock limit and was stopped. Usually a package that compiles a large native library from source for every target."},
    "Too big for the root partition" =>
      {"Too big for the root partition",
       "The root filesystem is larger than the partition the Nerves system reserves for it. The code builds; a custom system with a larger root partition fixes it."},
    "Other / unclassified" =>
      {"Other / unclassified",
       "Build failures that don't match a known pattern. See the representative log for the specific cause."}
  }

  # Words for a target's architecture (`Portal.Catalog.Architecture.label/1`); anything else
  # reads as "this board".
  @failure_arch_words %{
    "arm32" => "32-bit ARM",
    "arm64" => "64-bit ARM",
    "riscv64" => "64-bit RISC-V",
    "x86_64" => "x86_64"
  }

  @doc """
  A failed system's failure category, read for a human: `title` and `hint`
  from `@failure_meta` (falling back to its "Other / unclassified" entry for
  a category the map doesn't name, including `nil`), and `short` — one
  plain sentence for the package page's result table.

  "Precompiled NIF missing for target" gets a sentence naming the target's
  architecture (`arch`, as `Portal.Catalog.Architecture.label/1` returns
  it: "arm32", "arm64", "riscv64", "x86_64"). Anything else `arch` could be
  -- an architecture this map doesn't name, or `nil` -- reads as "this
  board". Every other category's `short` is the first sentence of its
  `hint`.
  """
  @spec failure_summary(String.t() | nil, String.t() | nil) :: %{
          title: String.t(),
          hint: String.t(),
          short: String.t()
        }
  def failure_summary(category, arch) do
    {title, hint} =
      Map.get(@failure_meta, category, Map.fetch!(@failure_meta, "Other / unclassified"))

    short =
      if category == "Precompiled NIF missing for target" do
        "No prebuilt NIF for #{failure_arch_words(arch)}"
      else
        failure_first_sentence(hint)
      end

    %{title: title, hint: hint, short: short}
  end

  defp failure_arch_words(arch), do: Map.get(@failure_arch_words, arch, "this board")

  defp failure_first_sentence(hint) do
    case String.split(hint, ~r/(?<=[.!?])\s+/, parts: 2) do
      [first, _rest] -> first
      [only] -> only
    end
  end

  @doc "One bucket per package via Rollup.overall_status over its latest run's systems."
  def package_status_counts do
    Cache.fetch(:package_status_counts, &compute_package_status_counts/0)
  end

  # `Portal.Catalog.Rollup.overall_status/1` in SQL: the WHENs are its `cond` clauses, in
  # order. A package whose latest run has no system results is not counted.
  defp compute_package_status_counts do
    buckets =
      from([s, r] in latest_results(),
        group_by: r.package_id,
        select: %{
          bucket:
            fragment(
              """
              CASE
                WHEN bool_or(? IN ('fail', 'error')) THEN 'fail'
                WHEN bool_and(? = 'pass') THEN 'pass'
                WHEN bool_and(? = 'skipped') THEN 'skipped'
                WHEN bool_or(? = 'pass') THEN 'partial'
                ELSE 'unknown'
              END
              """,
              s.status,
              s.status,
              s.status,
              s.status
            )
        }
      )

    counted =
      from(b in subquery(buckets), group_by: b.bucket, select: {b.bucket, count()})
      |> Repo.all()
      |> Map.new()

    %{
      unique: counted |> Map.values() |> Enum.sum(),
      pass: Map.get(counted, "pass", 0),
      fail: Map.get(counted, "fail", 0),
      partial: Map.get(counted, "partial", 0),
      skipped: Map.get(counted, "skipped", 0),
      unknown: Map.get(counted, "unknown", 0)
    }
  end

  @doc "Non-pass systems grouped by failure_category with occurrence + distinct-package counts."
  def failure_clusters(limit \\ 10) do
    Cache.fetch({:failure_clusters, limit}, fn -> compute_failure_clusters(limit) end)
  end

  # Three queries: the ranked categories, their entries, one sample log each. A tie in
  # `systems` goes to the category that sorts first by bytes.
  defp compute_failure_clusters(limit) do
    ranked =
      from([s, r] in failing_latest_results(),
        group_by: s.failure_category,
        order_by: [
          desc: selected_as(:systems),
          asc: fragment("? COLLATE \"C\"", s.failure_category)
        ],
        limit: ^limit,
        select: %{
          category: s.failure_category,
          systems: selected_as(count(), :systems),
          packages: count(r.package_id, :distinct)
        }
      )
      |> Repo.all()

    categories = Enum.map(ranked, & &1.category)
    entries = cluster_entries(categories)
    samples = sample_logs(categories)

    Enum.map(ranked, fn %{category: category} = cluster ->
      {title, hint} =
        Map.get(@failure_meta, category, {category, "Build failures in this category."})

      Map.merge(cluster, %{
        title: title,
        hint: hint,
        entries: Map.get(entries, category, []),
        sample_log: Map.get(samples, category)
      })
    end)
  end

  @doc """
  Packages whose newest tested versions all failed, longest streak first.

  A streak counts distinct versions from the newest down until one whose latest
  run did not fail or error: a package that fails on three releases in a row
  and passed on the fourth-newest has a streak of 3. A version counts by its
  latest run, so a rebuild that passed clears it. Each entry carries the newest
  `:versions` as a `chain`, newest first, with the version's status and the
  failure category most of its failing systems were sorted into, so the reader
  can see at a glance whether every release fails the same way (likely genuine,
  or systemic on our side) or the cause moves between releases.

  Options: `:min_streak` (2), `:limit` packages (100), `:versions` per chain (4).
  Cached like the other dashboard aggregates.
  """
  @spec failing_version_streaks(keyword()) :: [map()]
  def failing_version_streaks(opts \\ []) do
    min_streak = Keyword.get(opts, :min_streak, 2)
    limit = Keyword.get(opts, :limit, 100)
    versions = Keyword.get(opts, :versions, 4)

    Cache.fetch({:failing_version_streaks, min_streak, limit, versions}, fn ->
      compute_failing_version_streaks(min_streak, limit, versions)
    end)
  end

  # The latest run per (package, version), ranked newest first, and the streak up to the first
  # non-failing version. `finished_at` ties fall to `inserted_at`, as the latest-run index does.
  @streaks_sql """
  WITH per_version AS (
    SELECT DISTINCT ON (r.package_id, r.version_tested)
           r.id AS run_id, r.package_id, r.version_tested, r.overall_status,
           r.finished_at, r.inserted_at
    FROM catalog_runs r
    WHERE r.finished_at IS NOT NULL AND r.overall_status IS NOT NULL
    ORDER BY r.package_id, r.version_tested, r.finished_at DESC, r.inserted_at DESC
  ), ranked AS (
    SELECT pv.*,
           row_number() OVER (PARTITION BY pv.package_id
                              ORDER BY pv.finished_at DESC, pv.inserted_at DESC) AS rn
    FROM per_version pv
  ), totals AS (
    SELECT package_id, max(rn) AS total FROM ranked GROUP BY package_id
  ), first_ok AS (
    SELECT package_id, min(rn) AS rn FROM ranked
    WHERE overall_status NOT IN ('fail', 'error') GROUP BY package_id
  ), top AS (
    SELECT t.package_id, p.name, t.total, COALESCE(f.rn, t.total + 1) - 1 AS streak
    FROM totals t
    JOIN catalog_packages p ON p.id = t.package_id
    LEFT JOIN first_ok f ON f.package_id = t.package_id
    WHERE COALESCE(f.rn, t.total + 1) - 1 >= $1
    ORDER BY streak DESC, p.name ASC
    LIMIT $2
  )
  SELECT top.name, top.streak, top.total,
         k.run_id, k.version_tested, k.overall_status, k.finished_at
  FROM top
  JOIN ranked k ON k.package_id = top.package_id AND k.rn <= $3
  ORDER BY top.streak DESC, top.name ASC, k.rn ASC
  """

  defp compute_failing_version_streaks(min_streak, limit, versions) do
    rows = Repo.query!(@streaks_sql, [min_streak, limit, versions]).rows
    categories = rows |> Enum.map(&Enum.at(&1, 3)) |> run_failure_categories()

    rows
    |> Enum.chunk_by(&hd/1)
    |> Enum.map(fn [[name, streak, total | _] | _] = package_rows ->
      chain =
        for [_, _, _, run_id, version, status, finished_at] <- package_rows do
          %{
            version: version,
            status: String.to_existing_atom(status),
            category: Map.get(categories, run_id),
            # The column is UTC by convention.
            finished_at: DateTime.from_naive!(finished_at, "Etc/UTC")
          }
        end

      %{
        package: name,
        streak: streak,
        versions_tested: total,
        last_failed_at: hd(chain).finished_at,
        chain: chain
      }
    end)
  end

  # The failure category most of a run's failing systems fell into, per run.
  # Ties go to the category that sorts first, so a run reads the same every time.
  defp run_failure_categories([]), do: %{}

  defp run_failure_categories(run_ids) do
    from(s in "catalog_system_results",
      where: s.run_id in ^run_ids,
      where: s.status in ["fail", "error"] and not is_nil(s.failure_category),
      group_by: [s.run_id, s.failure_category],
      order_by: [asc: s.run_id, desc: count(), asc: s.failure_category],
      select: {s.run_id, s.failure_category}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {run_id, category}, acc -> Map.put_new(acc, run_id, category) end)
  end

  defp failing_latest_results do
    from([s, _r] in latest_results(),
      where: s.status in ["fail", "error"] and not is_nil(s.failure_category)
    )
  end

  defp cluster_entries([]), do: %{}

  defp cluster_entries(categories) do
    from([s, r] in failing_latest_results(),
      join: p in "catalog_packages",
      on: p.id == r.package_id,
      where: s.failure_category in ^categories,
      order_by: [asc: s.system_pkg, asc: p.name],
      select: {s.failure_category, p.name, s.hex_version_tested, s.system_pkg}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, package, version, system_pkg} ->
      %{
        package: package,
        version: version,
        arch_label: Portal.Catalog.Architecture.label(system_pkg),
        nif_language: nil,
        detail: nil
      }
    end)
  end

  # The shortest non-empty log_tail per cluster, last 40 lines, chosen in Postgres: the latest
  # runs' log tails are tens of MB and a cluster shows one.
  defp sample_logs([]), do: %{}

  defp sample_logs(categories) do
    from([s, _r] in failing_latest_results(),
      where: s.failure_category in ^categories,
      where: not is_nil(s.log_tail) and s.log_tail != "",
      distinct: s.failure_category,
      order_by: [asc: s.failure_category, asc: fragment("octet_length(?)", s.log_tail)],
      select: {s.failure_category, s.log_tail}
    )
    |> Repo.all()
    |> Map.new(fn {category, log} ->
      {category, log |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n")}
    end)
  end

  @doc """
  Packages grouped by native implementation language (NIF + ports), plus a
  pure-Elixir bucket.

  Counted in Postgres rather than by reading every package's
  `native_components` blob into the node. A package lists its NIF language and
  its port languages; nulls are dropped, a package with none left is pure
  Elixir, and a package is counted once per language however often it lists
  it. A `port_languages` that is not a list counts as empty.
  """
  def native_breakdown do
    %{rows: rows} =
      Repo.query!("""
      SELECT coalesce(l.lang, 'Pure Elixir / none'), count(DISTINCT p.name)
      FROM catalog_packages p
      LEFT JOIN LATERAL (
        SELECT p.native_components ->> 'nif_language' AS lang
        UNION ALL
        SELECT jsonb_array_elements_text(
          CASE
            WHEN jsonb_typeof(p.native_components -> 'port_languages') = 'array'
            THEN p.native_components -> 'port_languages'
          END
        )
      ) l ON l.lang IS NOT NULL
      GROUP BY 1
      """)

    rows
    |> Enum.map(fn [language, packages] -> %{language: language, packages: packages} end)
    # Byte order, then a stable sort by count, so ties keep a fixed order.
    |> Enum.sort_by(& &1.language)
    |> Enum.sort_by(& &1.packages, :desc)
  end

  @doc """
  Name and last-run timestamp of every package, sorted by name.

  For `/sitemap.xml`, which needs one `<url>` per package and nothing else.
  Two columns rather than the row: `catalog_packages` also carries a
  description and a `native_components` blob the sitemap never looks at.
  """
  def package_slugs do
    Package
    |> Ash.Query.select([:name, :last_run_at])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read!(domain: __MODULE__)
  end

  defp packages(nil) do
    Package
    |> Ash.Query.sort(name: :asc)
    |> Ash.read!(domain: __MODULE__)
  end

  defp packages(name) do
    Package
    |> Ash.Query.filter(name == ^name)
    |> Ash.read!(domain: __MODULE__)
  end

  defp latest_runs([]), do: %{}

  # The rule of `LatestRun`: each package's newest run of its latest version.
  defp latest_runs(packages) do
    package_ids = Enum.map(packages, & &1.id)

    Run
    |> Ash.Query.filter(package_id in ^package_ids)
    |> Ash.Query.sort(finished_at: :desc, inserted_at: :desc)
    |> Ash.Query.select(@run_fields)
    |> Ash.read!(domain: __MODULE__)
    |> LatestRun.pick(Map.new(packages, &{&1.id, &1.latest_version}))
  end

  defp json_results_for_runs([]), do: []

  defp json_results_for_runs(run_ids) do
    SystemResult
    |> Ash.Query.filter(run_id in ^run_ids)
    |> Ash.Query.sort(system_pkg: :asc)
    |> Ash.Query.select(@json_fields)
    |> Ash.read!(domain: __MODULE__)
  end

  defp summary_results_for_runs(run_ids) do
    SystemResult
    |> Ash.Query.filter(run_id in ^run_ids)
    |> Ash.Query.sort(system_pkg: :asc)
    |> Ash.Query.select(@summary_fields)
    |> Ash.read!(domain: __MODULE__)
  end

  defp manifest_results_for_runs([]), do: []

  defp manifest_results_for_runs(run_ids) do
    SystemResult
    |> Ash.Query.filter(run_id in ^run_ids)
    |> Ash.Query.sort(system_pkg: :asc)
    |> Ash.Query.select(@manifest_fields)
    |> Ash.read!(domain: __MODULE__)
  end

  # Named columns: this table carries the large jsonb blobs this page never renders.
  defp system_result_for(run_id, system_pkg) do
    SystemResult
    |> Ash.Query.filter(run_id == ^run_id and system_pkg == ^system_pkg)
    |> Ash.Query.select([:id, :system_pkg, :status])
    |> Ash.read_one!(domain: __MODULE__)
  end

  defp log_for_system_result(system_result_id) do
    SystemLog
    |> Ash.Query.filter(system_result_id == ^system_result_id)
    |> Ash.read_one!(domain: __MODULE__)
  end

  # Which stored blobs each system result's manifest may publish, as a sha set per result id.
  # Reads memberships, not `catalog_artifacts`: that table is keyed by sha alone and would only
  # name the owner ingested first (see `Portal.Catalog.ArtifactMembership`).
  defp manifest_shas_for_system_results([]), do: %{}

  defp manifest_shas_for_system_results(system_result_ids) do
    ArtifactMembership
    |> Ash.Query.filter(system_result_id in ^system_result_ids)
    |> Ash.Query.select([:system_result_id, :sha256])
    |> Ash.read!(domain: __MODULE__)
    |> Enum.group_by(& &1.system_result_id, & &1.sha256)
    |> Map.new(fn {id, shas} -> {id, MapSet.new(shas)} end)
  end

  defp package_json(package, run, system_results) do
    %{
      description: package.description,
      latest_version: package.latest_version,
      last_run_at: iso8601(package.last_run_at),
      native_components: package.native_components,
      systems:
        system_results
        |> Enum.map(fn result -> {system_key(result), system_result_json(result, run)} end)
        |> Map.new()
    }
  end

  defp system_result_json(result, run) do
    %{
      system_pkg: result.system_pkg,
      system_version: result.system_version,
      status: Atom.to_string(result.status),
      firmware_size_bytes: result.firmware_size_bytes,
      hex_version_tested: result.hex_version_tested,
      run_id: run && run.run_id,
      log_path: result.log_path
    }
  end

  # Everything a manifest is rendered from, read once: unrevoked runs and results (minus those
  # carried from a revoked run), published toolchain builds, the blobs each owns and which of
  # them this host holds. Withheld closures (`Portal.Precompiled.Withheld`) and named config
  # variants without a served default are dropped here, before rendering.
  defp precompiled_sources(package_name) do
    case packages(package_name) do
      [package] ->
        withheld = Withheld.packages()
        runs = precompiled_runs(package.id)

        results =
          package.id
          |> unrevoked_manifest_results(runs)
          |> reject_withheld_results(package.name, runs, withheld)
          |> Enum.map(&reject_withheld_variants(&1, package.name, withheld))

        shas_by_system_result_id =
          results |> Enum.map(& &1.id) |> manifest_shas_for_system_results()

        # Rows and their earlier builds as virtual rows, through the predicate the files route
        # and the package list use (`@served_toolchain_builds`).
        rows = serve_toolchain(published_toolchain_builds(package.id), package.name, withheld)

        toolchain_builds =
          serve_toolchain(
            rows ++ Enum.flat_map(rows, &EarlierBuilds.virtual_rows/1),
            package.name,
            withheld
          )

        shas_by_toolchain_build_id =
          toolchain_builds |> Enum.map(& &1.id) |> manifest_shas_for_toolchain_builds()

        # Empty while the `host_native_enabled` setting is off (`Portal.HostNative`).
        host_native_builds = HostNative.served(package.id, package.name, withheld)

        shas_by_host_native_id =
          host_native_builds |> Enum.map(& &1.id) |> HostNative.membership_shas()

        # Pinned builds (`Portal.Pins.Served`), listed as `closure_only`.
        pinned_builds = Portal.Pins.Served.served(package.id, package.name, withheld)

        shas_by_pinned_id =
          pinned_builds |> Enum.map(& &1.id) |> Portal.Pins.Served.membership_shas()

        # Empty while `deterministic_builds_enabled` is off; only beside a toolchain or pinned
        # build served here (`Portal.Deterministic`).
        deterministic_builds =
          Deterministic.served(toolchain_builds) ++
            Deterministic.served_pinned(pinned_builds) ++ Deterministic.served_results(results)

        shas_by_deterministic_id =
          deterministic_builds |> Enum.map(& &1.id) |> Deterministic.membership_shas()

        stored =
          shas_by_system_result_id
          |> Map.merge(shas_by_toolchain_build_id)
          |> Map.merge(shas_by_host_native_id)
          |> Map.merge(shas_by_pinned_id)
          |> Map.merge(shas_by_deterministic_id)
          |> stored_shas()

        present = MapSet.filter(stored, &ArtifactStore.present?/1)

        %{
          package_name: package.name,
          own_config_keys: own_config_keys(package),
          foreign_enabled: ForeignPriv.enabled?(),
          relocated_enabled: Relocated.enabled?(),
          runs: runs,
          results: results,
          shas_by_system_result_id: shas_by_system_result_id,
          toolchain_builds: toolchain_builds,
          shas_by_toolchain_build_id: shas_by_toolchain_build_id,
          host_native_builds: host_native_builds,
          shas_by_host_native_id: shas_by_host_native_id,
          pinned_builds: pinned_builds,
          shas_by_pinned_id: shas_by_pinned_id,
          deterministic_builds: deterministic_builds,
          shas_by_deterministic_id: shas_by_deterministic_id,
          present_shas: present,
          absent_shas: stored |> MapSet.difference(present) |> Enum.sort()
        }

      _ ->
        nil
    end
  end

  # Whether a toolchain build or an earlier build's virtual row is served: not withheld by its
  # own lock and config reads, and a named config variant only beside its served default.
  # The files route and package list apply the same rule in SQL (`@served_toolchain_clause`).
  defp serve_toolchain(builds, package_name, withheld) do
    plugins = PluginWatch.withheld_runs(Enum.map(builds, & &1.run_id))

    kept =
      Enum.reject(builds, fn build ->
        Withheld.withheld?(package_name, build.deps_lock, withheld, build) or
          MapSet.member?(plugins, build.run_id)
      end)

    Enum.filter(kept, &Withheld.config_variant_served?(&1, kept))
  end

  # A result's closure is its own lock, else that of the run that built it,
  # as `build_inputs/2` publishes it. A withdrawn result (`unpublished_at`) is
  # left out the same way.
  defp reject_withheld_results(results, package_name, runs, withheld) do
    runs_by_id = Map.new(runs, &{&1.id, &1})
    built_by = fn result -> Map.get(runs_by_id, result.carried_from_run_id || result.run_id) end

    # A firmware result's run that ran a watched or unreviewed rebar3 plugin
    # (`PluginWatch.record_firmware/3`), as `@withheld_result_clause` reads it.
    plugins = PluginWatch.withheld_runs(for r <- results, run = built_by.(r), do: run.run_id)

    Enum.reject(results, fn result ->
      run = built_by.(result)
      deps = result.deps_lock || (run && run.deps_lock)

      not is_nil(result.unpublished_at) or
        (run != nil and MapSet.member?(plugins, run.run_id)) or
        Withheld.withheld?(package_name, deps, withheld, result)
    end)
  end

  # A result's published variants are left out with it (above), and each one
  # is also judged by its own lock: a variant is its own build.
  defp reject_withheld_variants(
         %{published_variants: [_ | _] = variants} = result,
         name,
         withheld
       ) do
    kept = Enum.reject(variants, &Withheld.withheld?(name, &1["deps_lock"], withheld, result))
    %{result | published_variants: kept}
  end

  defp reject_withheld_variants(result, _name, _withheld), do: result

  defp unrevoked_manifest_results(_package_id, []), do: []

  defp unrevoked_manifest_results(package_id, runs) do
    hidden = MapSet.union(revoked_run_ids(package_id), unpublished_run_ids(package_id))

    runs
    |> Enum.map(& &1.id)
    |> manifest_results_for_runs()
    |> Enum.reject(&(&1.carried_from_run_id in hidden))
  end

  defp manifest(sources, format), do: sources |> manifest_plan() |> render_manifest(format)

  # What a manifest lists: tagged builds (`listed/1`), host-native builds and tagged
  # deterministic siblings. Builds stay `{version, finished_at, build}` so the newest per key
  # can be picked and `updated_at` taken over what is published.
  defp manifest_plan(sources) do
    builds =
      (Enum.map(run_builds(sources), &put_foreign_target(&1, sources)) ++
         toolchain_builds(sources) ++ pinned_builds(sources))
      |> listed()
      |> drop_foreign(sources.foreign_enabled)
      |> drop_relocated(sources.relocated_enabled)
      |> one_pinned_per_closure()

    %{
      package: sources.package_name,
      builds: builds,
      host_native: host_native_builds(sources),
      deterministic:
        sources
        |> deterministic_builds(builds)
        |> listed()
        |> drop_foreign(sources.foreign_enabled)
    }
  end

  defp render_manifest(plan, format),
    do: Portal.Precompiled.ManifestDocument.render(plan, format)

  # Each build a client can match, tagged `:plain`, `:checked` or `:closure`, newest per key
  # within each tag (`Portal.Precompiled.ManifestDocument` lists them in that order). Foreign
  # and relocated builds are tagged `{:foreign, tag}` and `{:relocated, tag}`; the writer holds
  # each entry to its tag (`Portal.Precompiled.ManifestEntry`).
  defp listed(builds) do
    {relocated, builds} =
      builds
      |> Enum.filter(&matchable?/1)
      |> Enum.split_with(&relocated_build?/1)

    {foreign, regular} = Enum.split_with(builds, &foreign_build?/1)

    tagged(regular) ++
      Enum.map(tagged(foreign), fn {tag, build} -> {{:foreign, tag}, build} end) ++
      Enum.map(tagged(relocated), fn {tag, build} -> {{:relocated, tag}, build} end)
  end

  defp tagged(builds) do
    {closure, builds} = Enum.split_with(builds, &closure_build?/1)

    builds
    |> Enum.split_with(&needs_check?/1)
    |> then(fn {checked, plain} ->
      Enum.map(newest_per_key(checked), &{:checked, &1}) ++
        Enum.map(newest_per_key(plain), &{:plain, &1})
    end)
    |> Kernel.++(Enum.map(newest_per_key(closure), &{:closure, &1}))
  end

  defp foreign_build?({_version, _at, entry}), do: Map.get(entry, :foreign) == true
  defp relocated_build?({_version, _at, entry}), do: Map.get(entry, :relocated) == true

  # `Portal.Pins.Served.cap/1` keeps every builder version of a pinned
  # closure; once the host's filters and tags have run, only the newest one
  # left is listed, whatever its tag.
  @doc false
  def one_pinned_per_closure(list) do
    winners =
      list
      |> Enum.filter(&pinned_entry?/1)
      |> Enum.group_by(fn {_tag, build} -> build_key(build) end)
      |> MapSet.new(fn {_key, group} -> Enum.max_by(group, fn {_tag, b} -> recency(b) end) end)

    Enum.filter(list, &(not pinned_entry?(&1) or MapSet.member?(winners, &1)))
  end

  # A toolchain-path pinned build only (`pinned_builds/1`): firmware run
  # variants and firmware pinned builds keep their own per-tag pick.
  defp pinned_entry?(
         {_tag,
          {_version, _at,
           %{"target" => "pure_elixir", "build" => %{"variant" => "pinned"}, closure_only: true}}}
       ),
       do: true

  defp pinned_entry?(_entry), do: false

  # With `relocated_enabled` off nothing relocated is listed, and a version
  # with only relocated builds is not listed at all.
  defp drop_relocated(list, true), do: list
  defp drop_relocated(list, _off), do: Enum.reject(list, &match?({{:relocated, _}, _}, &1))

  # With the setting off nothing foreign is listed, nor a version with only foreign builds.
  # kino's own builds always count as foreign, so with it off no client is served kino.
  defp drop_foreign(list, true), do: list
  defp drop_foreign(list, _off), do: Enum.reject(list, &match?({{:foreign, _}, _}, &1))

  # Each served sibling whose files this host holds, rendered as its build is (same lock,
  # inputs and run) with its own files and `erl_compiler_options`; a pinned build's sibling is
  # `closure_only`. A firmware sibling is listed only beside the build that won its key.
  defp deterministic_builds(sources, listed) do
    builds =
      Map.new(sources.toolchain_builds, &{{&1.id, &1.run_id}, {:toolchain, &1}})
      |> Map.merge(
        Map.new(
          sources.pinned_builds,
          &{{&1.id, &1.run_id}, {:pinned, &1, Map.get(sources.own_config_keys, &1.version, %{})}}
        )
      )
      |> Map.merge(sibling_results(sources, listed))

    for d <- sources.deterministic_builds,
        build =
          Map.get(
            builds,
            {d.toolchain_build_id || d.pinned_build_id || d.system_result_id, d.run_id}
          ),
        build != nil,
        not relocated_source?(build),
        stored = Map.get(sources.shas_by_deterministic_id, d.id, MapSet.new()),
        files = toolchain_files(d.file_manifest, stored, sources.present_shas),
        files != nil,
        foreign = foreign_files(d, stored, sources.present_shas),
        foreign != :absent do
      {version, at, entry} = sibling_build(build, files)

      {version, at, put_in(entry, ["build", "erl_compiler_options"], d.erl_compiler_options)}
      |> put_foreign(d, foreign, sources)
    end
  end

  # A relocated build has no sibling (the worker never relocates one); one
  # stored beside it anyway is listed nowhere.
  defp relocated_source?({:toolchain, tb}), do: Relocated.counted(tb) != nil
  defp relocated_source?(_build), do: false

  defp sibling_build({:toolchain, tb}, files), do: toolchain_build(tb, files)
  defp sibling_build({:pinned, pb, keys}, files), do: pinned_build(pb, files, keys)

  defp sibling_build({:result, version, at, target, build}, files),
    do: {version, at, Map.merge(files, %{"target" => target, "build" => build})}

  # The served firmware results that own a sibling, only while their own build is the entry
  # `listed/1` picked as `:plain` or `:checked`: a sibling is never served where its build is
  # not, nor beside a newer build of its key.
  defp sibling_results(sources, listed) do
    owners = MapSet.new(sources.deterministic_builds, & &1.system_result_id)
    runs_by_id = Map.new(sources.runs, &{&1.id, &1})

    winners =
      for {tag, {version, _at, entry}} <- listed,
          tag in [:plain, :checked],
          into: MapSet.new(),
          do: {version, entry}

    for result <- sources.results,
        MapSet.member?(owners, result.id),
        stored = Map.get(sources.shas_by_system_result_id, result.id, MapSet.new()),
        built_by = built_by(runs_by_id, result),
        version = Map.fetch!(runs_by_id, result.run_id).version_tested,
        keys = Map.get(sources.own_config_keys, version, %{}),
        build = result_build(built_by, result, keys),
        [{files, ^build}] <- [own_build(result, build, stored, sources.present_shas)],
        entry = Map.merge(files, %{"target" => result.system_pkg, "build" => build}),
        MapSet.member?(winners, {version, entry}),
        into: %{} do
      {{result.id, result.run_id},
       {:result, version, built_by.finished_at, result.system_pkg, build}}
    end
  end

  # Pinned builds render as the toolchain build of their closure (`variant` "pinned",
  # informational) and `closure_only`: a client takes one only where its env closure equals
  # the build's `deps` (its own `deps_lock`), and a device never.
  defp pinned_builds(sources) do
    for pb <- sources.pinned_builds,
        stored = Map.get(sources.shas_by_pinned_id, pb.id, MapSet.new()),
        files = toolchain_files(pb.file_manifest, stored, sources.present_shas),
        files != nil,
        foreign = foreign_files(pb, stored, sources.present_shas),
        foreign != :absent,
        keys = Map.get(sources.own_config_keys, pb.version, %{}),
        do: pb |> pinned_build(files, keys) |> put_foreign(pb, foreign, sources)
  end

  # A firmware pinned build renders as its target's build at its release, with its own lock
  # as `deps` and ABI facts that keep it to that release (`put_pinned_abi_facts/2`).
  defp pinned_build(%{target: "nerves_system_" <> _} = pb, files, keys) do
    build =
      %{
        "elixir" => pb.elixir,
        "otp" => pb.otp,
        "dep_env" => "prod",
        "mix_target" => mix_target(pb.target),
        "system_version" => pb.system_version,
        "deps" => pb.deps_lock,
        "compile_env" => pb.compile_env,
        "package_checksum" => pb.package_checksum,
        "run_id" => pb.run_id,
        "image_digest" => pb.image_digest,
        "variant" => "pinned"
      }
      |> put_known("otp_compiler", own_otp_compiler(pb))
      |> put_declared(pb.declared)
      |> put_manager(pb.manager)
      |> put_pinned_abi_facts(pb)
      |> put_inputs(pb.compile_inputs)
      |> put_untraced_keys(pb.target, pb.compile_inputs, keys)

    {pb.version, pb.finished_at,
     Map.merge(files, %{"target" => pb.target, "build" => build, closure_only: true})}
  end

  defp pinned_build(pb, files, _keys) do
    {version, at, entry} =
      pb
      |> Map.take([
        :version,
        :finished_at,
        :elixir,
        :otp,
        :otp_compiler,
        :otp_compiler_run_id,
        :deps_lock,
        :compile_env
      ])
      |> Map.merge(Map.take(pb, [:package_checksum, :run_id, :image_digest, :declared, :manager]))
      |> Map.merge(%{
        variant: :pinned,
        config_variant: pb.config_variant,
        compile_inputs: pb.compile_inputs,
        defined_modules: Map.get(pb, :defined_modules)
      })
      |> toolchain_build(files)

    {version, at, Map.put(entry, :closure_only, true)}
  end

  # `:checked` builds are picked apart from plain ones, so a newer build a client may refuse
  # on its inputs never hides an older plain one it can use.
  defp needs_check?({_version, _at, %{"build" => build}}),
    do: CompileInputs.needs_check?(build["compile_inputs"])

  # A build's counted foreign entries as a manifest lists them, when every blob is stored for
  # the build and present here; `:absent` leaves the build out whole.
  defp foreign_files(row, stored, present) do
    entries = ForeignPriv.counted(row)

    if Enum.all?(
         entries,
         &(MapSet.member?(stored, &1["sha256"]) and
             MapSet.member?(present, &1["sha256"]))
       ),
       do: Enum.map(entries, &Compatibility.ForeignPriv.manifest_entry/1),
       else: :absent
  end

  # Tags a writer's build as foreign, and every build of kino itself (`put_foreign_target/2`).
  defp put_foreign({version, at, entry}, row, [_ | _] = foreign, _sources) do
    entry =
      entry
      |> Map.put("foreign_priv", foreign)
      |> put_in(["build", "foreign_priv_rule"], row.foreign_priv_rule)
      |> Map.put(:foreign, true)

    {version, at, entry}
  end

  defp put_foreign(build, _row, [], sources), do: put_foreign_target(build, sources)

  # A build of kino itself is listed only under `foreign_priv`, which only clients from 0.8.0
  # read: 0.7.x replaces an installed kino whole and loses every writer's archives.
  defp put_foreign_target({version, at, entry}, sources) do
    if ForeignPriv.target?(sources.package_name) do
      entry =
        entry
        |> put_in(["build", "foreign_priv_target"], Compatibility.ForeignPriv.target())
        |> Map.put(:foreign, true)

      {version, at, entry}
    else
      {version, at, entry}
    end
  end

  # A served host-native build whose files this host holds and a client can
  # match: its triple, NIF version, full OTP version and ELF needs known.
  # One per version, triple, toolchain and dependency lock, the newest.
  defp host_native_builds(sources) do
    for hn <- sources.host_native_builds,
        stored = Map.get(sources.shas_by_host_native_id, hn.id, MapSet.new()),
        files = toolchain_files(hn.file_manifest, stored, sources.present_shas),
        files != nil,
        is_binary(hn.otp_full) and is_binary(hn.nif_version) and is_map(hn.elf_needs) do
      build =
        %{
          "triple" => hn.triple,
          "libc" => hn.libc,
          "elixir" => hn.elixir,
          "otp" => hn.otp,
          "otp_full" => hn.otp_full,
          "nif_version" => hn.nif_version,
          "dep_env" => "prod",
          "mix_target" => "host",
          "system_version" => nil,
          "deps" => hn.deps_lock,
          "compile_env" => hn.compile_env,
          "package_checksum" => hn.package_checksum,
          "run_id" => hn.run_id,
          "image_digest" => hn.image_digest,
          "native" => true,
          "elf" => %{"needs" => hn.elf_needs},
          "origins" => hn.origins || [],
          # Served builds all carry it; a client takes `exact` by default, any other by opt-in.
          "system_architecture" => hn.system_architecture,
          "selection" => hn.selection,
          "exact" => true
        }
        |> put_declared(hn.declared)
        |> put_manager(hn.manager)
        |> put_inputs(hn.compile_inputs)

      {hn.version, hn.finished_at,
       Map.merge(files, %{"target" => "host_native", "build" => build})}
    end
    |> Enum.filter(&matchable?/1)
    |> Enum.group_by(fn {version, _at, %{"build" => build}} ->
      # A host-native build's compiler is its own `otp_full` (the builder
      # VM's): one per side of the floor, as `newest_per_key/1`.
      {version, build["triple"], "#{elixir_minor(build["elixir"])}/#{build["otp"]}",
       build["deps"], OtpFloors.side(build["otp_full"], build["otp"])}
    end)
    |> Enum.map(fn {_key, group} -> Enum.max_by(group, &recency/1) end)
  end

  # World builds and firmware builds without their optional deps are `closure_only`: a client
  # takes one only when its project's env closure equals the build's `deps`, and a device,
  # which never refuses on rule 8, never takes one.
  defp closure_build?({_version, _at, %{closure_only: true}}), do: true

  defp closure_build?({_version, _at, %{"build" => build}}),
    do: ToolchainBuild.world?(build["variant"])

  # Every publishable result, not only the newest per system, so an older build under another
  # toolchain stays reachable. A result's published variants are builds of their own.
  defp run_builds(sources) do
    runs_by_id = Map.new(sources.runs, &{&1.id, &1})

    for result <- sources.results,
        result.system_pkg != "host",
        stored = Map.get(sources.shas_by_system_result_id, result.id, MapSet.new()),
        built_by = built_by(runs_by_id, result),
        version = Map.fetch!(runs_by_id, result.run_id).version_tested,
        keys = Map.get(sources.own_config_keys, version, %{}),
        build = result_build(built_by, result, keys),
        {files, build} <-
          own_build(result, build, stored, sources.present_shas) ++
            variant_builds(result, {build, keys}, stored, sources.present_shas) do
      {version, built_by.finished_at,
       Map.merge(files, %{"target" => result.system_pkg, "build" => build})}
    end
  end

  # A target that publishes a variant without its optional deps built its own files against
  # its own lock; without that lock the run's (the variant's) would stand in, so the own build
  # is refused. A world build alone says nothing about the row's own build.
  defp own_build_refused?(%{published_variants: [_ | _] = variants, deps_lock: nil}),
    do: Enum.any?(variants, &(&1["variant"] == "without"))

  defp own_build_refused?(_result), do: false

  defp result_build(built_by, result, keys) do
    built_by
    |> build_inputs(result)
    |> Map.put("dep_env", "prod")
    |> Map.put("mix_target", mix_target(result.system_pkg))
    |> put_declared(built_by.declared)
    |> put_abi_facts(result)
    |> put_inputs(result.compile_inputs)
    |> put_untraced_keys(result.system_pkg, result.compile_inputs, keys)
  end

  # Compile-time config an untraced firmware build depends on but its `.app` does not list
  # (`Portal.Catalog.UntracedConfig`). `NCC_FIRMWARE_LOGGER_KEYS=0` and
  # `NCC_FIRMWARE_OWN_CONFIG_KEYS=0` turn each set off; the first also drops the package's own
  # Logger keys.
  defp put_untraced_keys(%{"compile_env" => env} = build, "nerves_system_" <> _, nil, own)
       when is_list(env) do
    opts = [
      logger: Application.get_env(:portal, :firmware_logger_keys, true) != false,
      own: Application.get_env(:portal, :firmware_own_config_keys, true) != false
    ]

    Map.put(build, "compile_env", UntracedConfig.items(env, build["elixir"], own, opts))
  end

  defp put_untraced_keys(build, _target, _inputs, _own), do: build

  # The package's own keys by version (`UntracedConfig.own_keys/2`); none
  # while `NCC_FIRMWARE_OWN_CONFIG_KEYS=0`.
  defp own_config_keys(package) do
    if Application.get_env(:portal, :firmware_own_config_keys, true) == false,
      do: %{},
      else: UntracedConfig.own_keys(package.id, package.name)
  end

  defp own_build(result, build, stored, present) do
    case not own_build_refused?(result) && file_manifest(result, stored, present) do
      files when is_map(files) -> [{files, build}]
      _ -> []
    end
  end

  # A firmware target that kept optional deps also publishes its first build, made without
  # them (`SystemResult.published_variants`), `closure_only`, with the run's lock as `deps`.
  # A variant with a file this row does not own or this host lacks is left out whole. ABI
  # facts come from the row's own priv files (a variant whose priv differs gets none) and
  # `compile_inputs` from its own build (a variant carries none).
  defp variant_builds(
         %{published_variants: [_ | _] = variants} = result,
         {build, keys},
         stored,
         present
       ) do
    own_priv = priv_set(get_in(result.beam_scan || %{}, ["footprint", "file_manifest"]))

    for variant <- variants,
        files = toolchain_files(variant["file_manifest"], stored, present),
        files != nil do
      variant_build =
        build
        |> Map.put("deps", variant["deps_lock"])
        |> Map.put("compile_env", variant["compile_env"])
        |> Map.delete("compile_inputs")
        |> put_untraced_keys(result.system_pkg, nil, keys)
        |> keep_abi_facts(priv_set(variant["file_manifest"]) == own_priv)

      {Map.put(files, :closure_only, true), variant_build}
    end
  end

  defp variant_builds(_result, _build, _stored, _present), do: []

  defp priv_set(%{} = manifest),
    do: manifest |> manifest_entries("priv") |> MapSet.new(&{&1["path"], &1["sha256"]})

  defp priv_set(_manifest), do: nil

  defp keep_abi_facts(build, true), do: build
  defp keep_abi_facts(build, false), do: Map.drop(build, ["native", "portable", "elf"])

  # The portal makes every build with the dependency compiled as `prod`, which
  # is what Mix compiles any dependency as unless the project overrides it.
  defp toolchain_builds(sources) do
    for tb <- sources.toolchain_builds,
        stored = Map.get(sources.shas_by_toolchain_build_id, tb.id, MapSet.new()),
        files = toolchain_files(listed_manifest(tb), stored, sources.present_shas),
        files != nil,
        foreign = foreign_files(tb, stored, sources.present_shas),
        foreign != :absent,
        listed = tb |> toolchain_build(files) |> put_foreign(tb, foreign, sources),
        listed = put_relocated(listed, tb),
        listed != nil,
        do: listed
  end

  # A relocated build's files are in `relocated_file_manifest`, only while its record counts.
  defp listed_manifest(tb) do
    if Relocated.counted(tb), do: Map.get(tb, :relocated_file_manifest), else: tb.file_manifest
  end

  # Tags a build whose relocation record counts as relocated. One that is foreign too is
  # listed nowhere: ingest stores none, and no client applies both.
  defp put_relocated({version, at, entry} = listed, tb) do
    case {Relocated.counted(tb), Map.get(entry, :foreign) == true} do
      {nil, _} ->
        listed

      {%{}, true} ->
        nil

      {%{} = record, false} ->
        {version, at, Map.merge(entry, %{"relocation" => record, relocated: true})}
    end
  end

  defp toolchain_build(tb, files) do
    build = %{
      "elixir" => tb.elixir,
      "otp" => tb.otp,
      "dep_env" => "prod",
      "mix_target" => "host",
      "system_version" => nil,
      "deps" => tb.deps_lock,
      "compile_env" => tb.compile_env,
      "package_checksum" => tb.package_checksum,
      "run_id" => tb.run_id,
      "image_digest" => tb.image_digest
    }

    build =
      build
      |> put_known("otp_compiler", own_otp_compiler(tb))
      |> put_variant(tb.variant)
      |> put_config_variant(tb.config_variant)
      |> put_declared(tb.declared)
      |> put_manager(tb.manager)
      |> put_inputs(tb.compile_inputs)
      |> put_defined(Map.get(tb, :defined_modules))

    {tb.version, tb.finished_at, Map.merge(files, %{"target" => "pure_elixir", "build" => build})}
  end

  # The release that compiled a toolchain or pinned build, only while the run that recorded
  # it is the build's own.
  defp own_otp_compiler(%{otp_compiler: v, otp_compiler_run_id: run, run_id: run})
       when is_binary(v) and is_binary(run),
       do: v

  defp own_otp_compiler(_build), do: nil

  # Informational, for world builds only; left out for `with` and `without` so other
  # manifests keep their bytes.
  defp put_variant(build, variant) when variant in [:with, :without], do: build
  defp put_variant(build, variant), do: Map.put(build, "variant", Atom.to_string(variant))

  # Informational; left out for the default so manifests without named variants keep their
  # bytes.
  defp put_config_variant(build, "default"), do: build
  defp put_config_variant(build, name), do: Map.put(build, "config_variant", name)

  # Left out when the row has none, so older builds' manifests keep their bytes.
  defp put_declared(build, nil), do: build
  defp put_declared(build, declared), do: Map.put(build, "declared", declared)

  # A client skips a build whose Mix manager differs from its own dependency's. Left out when
  # unknown.
  defp put_manager(build, nil), do: build
  defp put_manager(build, manager), do: Map.put(build, "manager", manager)

  # The compile-time inputs a client checks (`Compatibility.CompileInputs`); left out when nil.
  defp put_inputs(build, nil), do: build
  defp put_inputs(build, inputs), do: Map.put(build, "compile_inputs", inputs)

  # Modules the compile defined outside its ebin; with `ebin`, the exact module list a client
  # reads for a dependency outside a probe build's closure. Left out while unknown.
  defp put_defined(build, nil), do: build
  defp put_defined(build, modules), do: Map.put(build, "defined_modules", modules)

  # Each left out while unknown: `native` (priv holds ELF files), `portable` (judgeable on
  # another system release), the full OTP version, the lock's toolchain and the ELF needs.
  defp put_abi_facts(build, result) do
    build
    |> put_known("native", result.native)
    |> put_known("portable", result.portable)
    |> put_known("otp_full", result.otp_full)
    |> put_known("toolchain", toolchain_fact(result))
    |> put_known("elf", elf_fact(result))
  end

  # A pinned firmware build was made for one project's exact release, so it is never
  # `portable`, and `native` only when true (with its `elf` needs): a client takes it at its
  # own release only. Except one the firmware judge passed with recorded inputs: its trace ran
  # at paths of its own (`NccWorker.FirmwareInputs`), so it carries a system result's facts.
  defp put_pinned_abi_facts(build, pb) do
    if pinned_judged?(pb) do
      put_abi_facts(build, pb)
    else
      build
      |> put_known("otp_full", pb.otp_full)
      |> put_known("toolchain", toolchain_fact(pb))
      |> put_pinned_native(pb)
    end
  end

  defp pinned_judged?(%{firmware_judge: %{"status" => "pass"}, compile_inputs: inputs}),
    do: is_list(inputs)

  defp pinned_judged?(_pb), do: false

  defp put_pinned_native(build, %{native: true} = pb),
    do: build |> Map.put("native", true) |> put_known("elf", elf_fact(pb))

  defp put_pinned_native(build, _pb), do: build

  defp put_known(build, _key, nil), do: build
  defp put_known(build, key, value), do: Map.put(build, key, value)

  defp toolchain_fact(%{toolchain_pkg: package, toolchain_version: version})
       when is_binary(package) and is_binary(version),
       do: %{"package" => package, "version" => version}

  defp toolchain_fact(_result), do: nil

  defp elf_fact(%{native: true, elf_needs: needs}) when is_map(needs), do: %{"needs" => needs}
  defp elf_fact(_result), do: nil

  # The MIX_TARGET the build compiled under (`NccWorker.Systems`); a client checks it for a
  # dependency that reads `Mix.target()` at compile time.
  defp mix_target("nerves_system_" <> name), do: name
  defp mix_target(_), do: "host"

  defp matchable?({_version, _finished_at, %{"build" => build}}) do
    Enum.all?(["elixir", "otp", "deps", "package_checksum", "compile_env"], &(build[&1] != nil))
  end

  # Each system version is its own key: a client takes a system build only at its own version.
  # Config variants are keys side by side; a variant rebuild replaces its predecessor. The
  # compiler's side of its OTP floor (`OtpFloors.side/2`) is in the key too, so builds from
  # both sides of a compiler fix are listed, each for its own users.
  defp newest_per_key(builds) do
    builds
    |> Enum.group_by(&build_key/1)
    |> Enum.map(fn {_key, group} -> Enum.max_by(group, &recency/1) end)
  end

  defp build_key({version, _finished_at, %{"target" => target, "build" => build}}) do
    {version, target, "#{elixir_minor(build["elixir"])}/#{build["otp"]}", build["system_version"],
     build["deps"], build["config_variant"] || "default",
     OtpFloors.side(build["otp_compiler"], build["otp"])}
  end

  defp elixir_minor(elixir), do: elixir |> String.split(".") |> Enum.take(2) |> Enum.join(".")

  # A build without a finished_at is older than any with one; the run id breaks
  # a tie so the pick, and so the manifest's bytes, do not depend on read order.
  defp recency({_version, nil, %{"build" => build}}), do: {-1, build["run_id"] || ""}

  defp recency({_version, finished_at, %{"build" => build}}),
    do: {DateTime.to_unix(finished_at, :microsecond), build["run_id"] || ""}

  defp published_toolchain_builds(package_id) do
    ToolchainBuild
    |> Ash.Query.filter(package_id == ^package_id and status == :pass and is_nil(revoked_at))
    |> Ash.Query.select([
      :id,
      :version,
      :toolchain,
      :builder_version,
      :variant,
      :config_variant,
      :status,
      :revoked_at,
      :elixir,
      :otp,
      :otp_compiler,
      :otp_compiler_run_id,
      :image_digest,
      :run_id,
      :deps_lock,
      :package_checksum,
      :declared,
      :manager,
      :compile_env,
      :compile_inputs,
      :defined_modules,
      :compile_env_rule,
      :compile_env_run_id,
      :file_manifest,
      :foreign_priv,
      :foreign_priv_rule,
      :foreign_priv_run_id,
      :relocation,
      :relocation_run_id,
      :relocated_file_manifest,
      :finished_at,
      :earlier_builds
    ])
    |> Ash.read!(domain: __MODULE__)
  end

  defp manifest_shas_for_toolchain_builds([]), do: %{}

  defp manifest_shas_for_toolchain_builds(toolchain_build_ids) do
    ArtifactMembership
    |> Ash.Query.filter(toolchain_build_id in ^toolchain_build_ids)
    |> Ash.Query.select([:toolchain_build_id, :sha256])
    |> Ash.read!(domain: __MODULE__)
    |> Enum.group_by(& &1.toolchain_build_id, & &1.sha256)
    |> Map.new(fn {id, shas} -> {id, MapSet.new(shas)} end)
  end

  # A toolchain build's manifest is only the package's own files, so unlike a
  # run's, every entry must be publishable: a file with no membership, an
  # unsafe path or mode, or a blob this host lacks leaves the build out rather
  # than shipping it without that file.
  defp toolchain_files(%{} = manifest, stored_shas, present_shas) do
    count =
      length(manifest_entries(manifest, "ebin")) + length(manifest_entries(manifest, "priv"))

    case published_files(manifest, stored_shas, present_shas) do
      %{"ebin" => ebin, "priv" => priv} = files when length(ebin) + length(priv) == count -> files
      _ -> nil
    end
  end

  defp toolchain_files(_manifest, _stored_shas, _present_shas), do: nil

  # The newest run first, with what a client needs to know about how it was
  # built: a precompiled file is usable only with the exact Elixir, OTP and
  # system it was built against.
  defp precompiled_runs(package_id) do
    Run
    |> Ash.Query.filter(package_id == ^package_id)
    |> Ash.Query.filter(is_nil(revoked_at))
    # A remote builder's runs publish only while it is enrolled and an admin
    # has turned its publishing on; local runs (no builder) always do.
    |> Ash.Query.filter(
      is_nil(builder_id) or (builder.publishing == true and builder.status == :enrolled)
    )
    |> Ash.Query.sort(finished_at: :desc, inserted_at: :desc)
    |> Ash.Query.select([
      :id,
      :run_id,
      :version_tested,
      :finished_at,
      :inserted_at,
      :toolchain,
      :image_digest,
      :deps_lock,
      :package_checksum,
      :declared,
      :revoked_at
    ])
    |> Ash.read!(domain: __MODULE__)
  end

  # A carried result keeps the carrying run's `run_id` and names its builder in
  # `carried_from_run_id`; revoking that run must still hide it wherever it was carried.
  defp revoked_run_ids(package_id) do
    Run
    |> Ash.Query.filter(package_id == ^package_id and not is_nil(revoked_at))
    |> Ash.Query.select([:id])
    |> Ash.read!(domain: __MODULE__)
    |> MapSet.new(& &1.id)
  end

  # The remote runs `precompiled_runs/1` leaves out (builder not publishing or
  # not enrolled). A result carried from one onto a local run is hidden with
  # it, as `packages_with_precompiled_files/0` hides it.
  defp unpublished_run_ids(package_id) do
    Run
    |> Ash.Query.filter(package_id == ^package_id and not is_nil(builder_id))
    |> Ash.Query.filter(not (builder.publishing == true and builder.status == :enrolled))
    |> Ash.Query.select([:id])
    |> Ash.read!(domain: __MODULE__)
    |> MapSet.new(& &1.id)
  end

  # `deps` is the closure the build locked: its macros are expanded into the BEAMs, so a
  # client uses the entry only when its lock matches every one. A system's own lock (from the
  # per-target optional-deps pass) takes priority over the run's.
  defp build_inputs(run, result) do
    toolchain = run.toolchain || %{}

    %{
      "elixir" => toolchain["elixir"],
      "otp" => toolchain["erlang"],
      "system_version" => result.system_version,
      "run_id" => run.run_id,
      "image_digest" => run.image_digest,
      "deps" => result.deps_lock || run.deps_lock,
      "compile_env" => result.compile_env,
      "package_checksum" => run.package_checksum
    }
    |> put_known("otp_compiler", Ingestion.otp_compiler(%{"toolchain" => toolchain}))
  end

  # A carried result was built by an earlier run, so its entry describes that run. A nil
  # `carried_from_run_id` (never carried, or its builder deleted) falls back to the carrying
  # run.
  defp built_by(runs_by_id, %{carried_from_run_id: nil} = result) do
    Map.fetch!(runs_by_id, result.run_id)
  end

  defp built_by(runs_by_id, result) do
    Map.fetch!(runs_by_id, result.carried_from_run_id)
  end

  defp file_manifest(result, stored_shas, present_shas) do
    case get_in(result.beam_scan || %{}, ["footprint", "file_manifest"]) do
      %{} = manifest -> published_files(manifest, stored_shas, present_shas)
      _ -> nil
    end
  end

  # The entries a client may fetch: owned by this build, safe to write, each under the key its
  # path names, and present on this host. An owned file that fails any of these leaves the
  # whole manifest out, so a client compiles rather than installs without it. A path whose
  # key disagrees is something no build writes; it is served under neither.
  defp published_files(manifest, stored_shas, present_shas) do
    owned =
      Map.new(@manifest_keys, &{&1, owned_entries(manifest_entries(manifest, &1), stored_shas)})

    files = owned |> Map.values() |> Enum.concat()

    cond do
      files == [] -> nil
      not Enum.all?(owned, &all_publishable?/1) -> nil
      Enum.all?(files, &MapSet.member?(present_shas, &1["sha256"])) -> Map.new(owned, &publish/1)
      true -> nil
    end
  end

  defp owned_entries(entries, stored_shas),
    do: Enum.filter(entries, &(is_map(&1) and MapSet.member?(stored_shas, &1["sha256"])))

  defp all_publishable?({key, entries}), do: Enum.all?(entries, &publishable?(&1, key))

  defp publishable?(entry, key),
    do:
      safe_path?(entry["path"]) and under_key?(entry["path"], key) and
        publish_mode(entry["mode"]) != nil

  defp under_key?(path, key), do: String.starts_with?(path, key <> "/")

  # The row keeps what the build saw; a client gets 0644 or 0755.
  defp publish({key, entries}),
    do: {key, Enum.map(entries, &Map.put(&1, "mode", publish_mode(&1["mode"])))}

  defp manifest_entries(manifest, key) do
    case Map.get(manifest, key) do
      entries when is_list(entries) -> entries
      _ -> []
    end
  end

  # Builders keep blobs in their own store and the web host pulls them later, so a row can
  # name a blob this host cannot serve yet. This is the file endpoint's own test.
  defp stored_shas(shas_by_owner_id) do
    shas_by_owner_id
    |> Map.values()
    |> Enum.reduce(MapSet.new(), &MapSet.union/2)
  end

  # `path` and `mode` come from JSON the build container wrote, which the
  # package under test can control, and a client writes each file at `path`
  # with `mode`. Only plain files under the package's own ebin/ and priv/.
  defp safe_path?(path) when is_binary(path) do
    segments = String.split(path, "/")

    hd(segments) in @manifest_keys and length(segments) > 1 and
      Enum.all?(segments, &(&1 not in ["", ".", ".."])) and not String.contains?(path, <<0>>)
  end

  defp safe_path?(_path), do: false

  @doc """
  The mode a manifest publishes for a file whose build recorded `mode`, or
  `nil` when it publishes none.

  A published mode is exactly rw-r--r-- or rwxr-xr-x (`0o100644`,
  `0o100755`), which is all a client accepts: 0755 when the build saw any
  execute bit, 0644 otherwise. Builds leave files 0664, 0555, 0700 and the
  like, and publishing those as is would make the client refuse the whole
  dependency. A mode that is missing, not an integer, not a regular file's (a
  symlink, a device) or carries setuid, setgid or sticky publishes none.
  """
  @spec publish_mode(term()) :: 0o100644 | 0o100755 | nil
  def publish_mode(mode) when is_integer(mode) and mode >= 0 and mode <= 0o177777 do
    type = Bitwise.band(mode, 0o170000)
    special = Bitwise.band(mode, 0o7000)

    cond do
      type not in [0, 0o100000] or special != 0 -> nil
      Bitwise.band(mode, 0o111) != 0 -> 0o100755
      true -> 0o100644
    end
  end

  def publish_mode(_mode), do: nil

  # Over `{system_pkg, system_version, status, count}` groups.
  defp counts(groups, include_total? \\ true) do
    base = Map.new(@statuses, &{&1, 0})

    counted =
      Enum.reduce(groups, base, fn {_, _, status, n}, acc ->
        Map.update!(acc, status, &(&1 + n))
      end)

    if include_total?,
      do: Map.put(counted, "total", Enum.sum_by(groups, &elem(&1, 3))),
      else: counted
  end

  defp last_finished_at do
    from(r in "catalog_runs", select: type(max(r.finished_at), :utc_datetime_usec))
    |> Repo.one()
  end

  # The system results of every package's latest run (the `LatestRun` rule), as `[s, r]`.
  # Public so `Portal.Catalog.TopFailing` shares the rule; it selects `version_tested` and
  # `finished_at` for it.
  @doc false
  def latest_results do
    latest =
      from([r] in LatestRun.query(),
        select: %{
          id: r.id,
          package_id: r.package_id,
          version_tested: r.version_tested,
          finished_at: r.finished_at
        }
      )

    from(s in "catalog_system_results", join: r in subquery(latest), on: r.id == s.run_id)
  end

  defp system_key(result), do: "#{result.system_pkg}@#{result.system_version}"

  defp generated_at, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
end
