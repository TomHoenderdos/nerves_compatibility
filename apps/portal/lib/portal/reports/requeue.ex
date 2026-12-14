defmodule Portal.Reports.Requeue do
  @moduledoc """
  Turns a report's "not built" misses, and its `closure_mismatch` misses
  against a build whose closure has since moved on (`codes/0`), into builds,
  when the portal would build them anyway.

  A report is an anonymous trigger and a build runs third-party code, so a
  line is queued only for a package the catalog already has a run of: the
  update check builds every new release of those, and only a package's
  owners can publish one, so a report can only make a build happen sooner,
  never build a package an attacker published. The builds run in the usual
  sandbox (gVisor, egress filter, read-only root, no capabilities) and must
  never be enabled on a builder without it.

  Per line, in order; the first rule that applies is written to `requeue`:

    1. The tuple: `(package, version, system, system_version)` with a Nerves
       system, `(package, version, toolchain)` for a host report;
       `skipped:unbuildable` for a device report without a system.
    2. `skipped:unknown_package`: no unrevoked run of the package.
    3. `skipped:unbuildable`: no unrevoked run of the last 30 days recorded
       that system version, or no image builds that toolchain.
       `skipped:superseded`: a newer system version was recorded since; a
       build now would produce that one, so the old tuple is never judged.
    4. `skipped:not_on_hex`: Hex lists no such release. Hex is asked once per
       package, for at most 20 packages a run; later lines wait for `sweep/1`.
    5. `skipped:old_version` (system tuples only): neither the latest tested
       version nor Hex's newest release without a run yet. A report builds
       only the version the catalog shows or is about to.
    6. `skipped:judged`: a pass, fail or skipped result stands for the tuple
       (an error or unknown one does not). For `closure_mismatch` (args
       `[dep, built_version, lock_version]`) a standing pass is stale, and
       does not block, only when the release's own Hex requirement on `dep`
       admits `lock_version` and its recorded lock holds `dep` at
       `built_version`. A transitive or unreadable requirement never admits
       it: a rebuild could record the old version again and every report
       would queue another.
    7. `skipped:queued`: a job or remote lease that covers the tuple waits.
    8. `skipped:cap`: the day's global, package or reporter budget is spent
       (`Portal.Reports.Quotas`; a cleared reporter key shares
       `reporter:none`). Caps and job insert share one transaction, so a
       line that queues nothing spends nothing; a unique conflict is
       `skipped:queued`, any other insert failure `skipped:error`. Once the
       global cap refuses, the run stops.
    9. `queued`: a system build through `Portal.Builders.Routing.build_job/2`
       (one forced target for the latest tested version, a full build for
       Hex's newest release without a run), or a `with`/`default` toolchain
       build. `meta.report_id` names the report.

  `sweep/1` decides again, once a day, the lines a cap refused and the ones
  nothing decided.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Portal.Builders.Routing
  alias Portal.Reports.Quotas
  alias Portal.Repo
  alias Portal.Toolchains
  alias Portal.Workers.{Build, ToolchainBuild}

  @codes ["not_built_version", "not_built_target", "closure_mismatch"]
  @incomplete ~w(available scheduled executing retryable)
  @judged ~w(pass fail skipped)
  # Only rows of a variant this release knows are its verdicts.
  @variants Enum.map(Portal.Catalog.ToolchainBuild.variants(), &Atom.to_string/1)
  @buildable_days 30
  @max_hex_packages 20
  @sweep_limit 500
  # The lowest Oban priority: a report makes a build happen sooner than the
  # sweeps would, never ahead of them.
  @priority 9
  # One above, so a user's report goes before lowest-priority toolchain builds.
  @toolchain_priority 8
  @sweep_days 7
  # An undecided line is the sweep's only once its report's own job had time.
  @undecided_after 3_600

  # A cleared reporter key counts as one reporter.
  @sweep_sql """
  WITH candidates AS (
    SELECT l.id, l.package, l.version, l.report_id, l.reason_code, l.reason_args,
           l.inserted_at,
           coalesce(r.reporter_key, '') AS reporter, r.received_at
    FROM precompiled_report_lines l
    JOIN precompiled_reports r ON r.id = l.report_id
    WHERE r.received_at >= $1 AND l.status = 'miss' AND l.reason_code = ANY($3)
      AND (l.requeue = 'skipped:cap'
           OR (l.requeue IS NULL AND r.received_at < $2
               AND NOT EXISTS (
                 SELECT 1 FROM oban_jobs j
                 WHERE j.worker = 'Portal.Workers.ReportRequeue'
                   AND j.state::text = ANY($4)
                   AND j.args->>'report_id' = r.id::text)))
  ), ranked AS (
    SELECT package, version, count(DISTINCT reporter) AS reporters,
           min(received_at) AS first_seen
    FROM candidates
    GROUP BY package, version
  )
  SELECT c.id, c.package, c.version, c.report_id, c.reason_code, c.reason_args
  FROM candidates c
  JOIN ranked k USING (package, version)
  ORDER BY k.reporters DESC, k.first_seen ASC, c.package, c.version,
           c.received_at ASC, c.inserted_at ASC, c.id
  LIMIT $5
  """

  @doc "The reason codes a requeue acts on."
  @spec codes() :: [String.t()]
  def codes, do: @codes

  @doc "Decides every undecided miss of a report with one of `codes/0`. A retracted report is `:ok`."
  @spec run_report(Ecto.UUID.t(), keyword()) :: :ok | {:error, :hex_unavailable}
  def run_report(report_id, opts \\ []) do
    lines =
      Repo.all(
        from(l in "precompiled_report_lines",
          where:
            l.report_id == type(^report_id, Ecto.UUID) and is_nil(l.requeue) and
              l.status == "miss" and l.reason_code in ^@codes,
          order_by: [asc: l.inserted_at, asc: l.id],
          select: %{
            id: type(l.id, Ecto.UUID),
            package: l.package,
            version: l.version,
            report_id: type(l.report_id, Ecto.UUID),
            reason_code: l.reason_code,
            reason_args: l.reason_args
          }
        )
      )

    decide_lines(lines, opts)
  end

  @doc """
  The daily retry, just after the caps reset. It decides again, through
  `decide_lines/2`, the misses with one of `codes/0` of reports received in the last
  #{@sweep_days} days that either a cap refused (`skipped:cap`) or nothing
  decided: undecided lines of a report received over an hour ago whose own
  requeue job is no longer waiting (it gave up, say on a database error).

  The order is contested first: the package version the most distinct
  reporters asked for (a report whose reporter key retention cleared counts
  as one reporter), then the one first seen earliest, so one reporter cannot
  take the day's budget. Also prunes the counters of days more than a week
  before `:today`.

  At most `sweep_limit/0` lines a run (`:limit` overrides it), and it stops
  at the first refusal of the global cap; what is left waits a day.

  Options as `decide_lines/2`, plus `:now`, which stands in for the clock.
  """
  @spec sweep(keyword()) :: :ok | {:error, :hex_unavailable}
  def sweep(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    today = Keyword.get_lazy(opts, :today, &Date.utc_today/0)
    _ = Quotas.prune(Date.add(today, -@sweep_days))

    %{rows: rows} =
      Repo.query!(@sweep_sql, [
        DateTime.add(now, -@sweep_days * 86_400, :second),
        DateTime.add(now, -@undecided_after, :second),
        @codes,
        @incomplete,
        Keyword.get(opts, :limit, @sweep_limit)
      ])

    rows
    |> Enum.map(fn [id, package, version, report_id, reason_code, reason_args] ->
      %{
        id: Ecto.UUID.load!(id),
        package: package,
        version: version,
        report_id: Ecto.UUID.load!(report_id),
        reason_code: reason_code,
        reason_args: reason_args
      }
    end)
    |> decide_lines(opts)
  end

  @doc "How many lines one `sweep/1` reads at most."
  @spec sweep_limit() :: pos_integer()
  def sweep_limit, do: @sweep_limit

  @doc """
  Decides `lines` in the order given and writes each decision. Hex is asked
  first, for every known package at once; if it cannot answer, nothing is
  written and `{:error, :hex_unavailable}` asks the caller to retry.

  Options (also of `run_report/2`): `:today`, the UTC day whose caps are
  spent (default `Date.utc_today/0`); `:hex_deps`, the module asked for
  releases (default `config :portal, :hex_deps`); `:insert`, the function that
  inserts a job changeset (default `Oban.insert/1`).
  """
  @spec decide_lines([map()], keyword()) :: :ok | {:error, :hex_unavailable}
  def decide_lines([], _opts), do: :ok

  def decide_lines(lines, opts) do
    reports = reports(lines)
    known = known_packages(lines)

    keyed =
      Enum.map(lines, fn line ->
        report = Map.fetch!(reports, line.report_id)
        {line, report, precheck(report, line, known)}
      end)

    with {:ok, hex} <- hex_versions(keyed, opts) do
      Enum.reduce_while(keyed, :ok, fn {line, report, pre}, :ok ->
        step(line, decision(pre, line, report, hex, opts), opts)
      end)
    end
  end

  defp step(_line, nil, _opts), do: {:cont, :ok}

  defp step(line, "skipped:cap" = decision, opts) do
    write(line, decision)
    if global_spent?(opts), do: {:halt, :ok}, else: {:cont, :ok}
  end

  defp step(line, decision, _opts) do
    write(line, decision)
    {:cont, :ok}
  end

  defp write(line, decision) do
    Repo.update_all(
      from(l in "precompiled_report_lines", where: l.id == type(^line.id, Ecto.UUID)),
      set: [requeue: decision]
    )
  end

  defp precheck(report, line, known) do
    with {:ok, key} <- key(report, line),
         :ok <- known(known, line.package),
         :ok <- buildable(key) do
      {:ok, key}
    end
  end

  defp decision({:skip, why}, _line, _report, _hex, _opts), do: "skipped:" <> why

  defp decision({:ok, key}, line, report, hex, opts) do
    case Map.fetch(hex, line.package) do
      :error ->
        nil

      {:ok, versions} ->
        with :ok <- on_hex(versions, line.version),
             :ok <- current(key, versions),
             :ok <- not_judged(key, line, Map.fetch!(versions, line.version)),
             :ok <- not_queued(key),
             :ok <- reserve_and_queue(key, report, opts) do
          "queued"
        else
          {:skip, why} -> "skipped:" <> why
        end
    end
  end

  defp global_spent?(opts) do
    day = Keyword.get_lazy(opts, :today, &Date.utc_today/0)

    used =
      Repo.one(
        from(q in "precompiled_report_quotas",
          where: q.key == "global" and q.day == ^day,
          select: q.used
        )
      )

    is_integer(used) and used >= Quotas.caps().global
  end

  defp reports(lines) do
    ids = lines |> Enum.map(& &1.report_id) |> Enum.uniq()

    from(r in "precompiled_reports",
      where: r.id in type(^ids, {:array, Ecto.UUID}),
      select:
        {type(r.id, Ecto.UUID),
         %{
           id: type(r.id, Ecto.UUID),
           elixir: r.elixir,
           otp: r.otp,
           target: r.target,
           system: r.system,
           system_version: r.system_version,
           reporter_key: r.reporter_key
         }}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp known_packages(lines) do
    packages = lines |> Enum.map(& &1.package) |> Enum.uniq()

    from(p in "catalog_packages",
      join: r in "catalog_runs",
      on: r.package_id == p.id,
      where: p.name in ^packages and is_nil(r.revoked_at),
      distinct: true,
      select: p.name
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp hex_versions(keyed, opts) do
    hex =
      Keyword.get_lazy(opts, :hex_deps, fn ->
        Application.get_env(:portal, :hex_deps, Portal.HexDeps)
      end)

    keyed
    |> Enum.flat_map(fn
      {line, _report, {:ok, _key}} -> [line.package]
      _ -> []
    end)
    |> Enum.uniq()
    |> Enum.take(@max_hex_packages)
    |> Enum.reduce_while({:ok, %{}}, fn name, {:ok, acc} ->
      case hex.releases(name, receive_timeout: 10_000) do
        {:ok, releases} ->
          {:cont, {:ok, Map.put(acc, name, Map.new(releases, &{&1.version, &1.deps}))}}

        {:error, :not_found} ->
          {:cont, {:ok, Map.put(acc, name, %{})}}

        {:error, _unavailable} ->
          {:halt, {:error, :hex_unavailable}}
      end
    end)
  end

  defp key(%{system: system, system_version: sv}, line) when is_binary(system) and is_binary(sv),
    do: {:ok, {:system, line.package, line.version, system, sv}}

  defp key(%{target: "host"} = report, line) do
    case Toolchains.from_versions(report.elixir, Integer.to_string(report.otp)) do
      nil -> {:skip, "unbuildable"}
      toolchain -> {:ok, {:toolchain, line.package, line.version, toolchain}}
    end
  end

  defp key(_report, _line), do: {:skip, "unbuildable"}

  defp known(known, package),
    do: if(MapSet.member?(known, package), do: :ok, else: {:skip, "unknown_package"})

  defp on_hex(versions, version),
    do: if(Map.has_key?(versions, version), do: :ok, else: {:skip, "not_on_hex"})

  defp buildable({:system, _package, _version, system, sv}) do
    since = DateTime.add(DateTime.utc_now(), -@buildable_days * 86_400, :second)

    seen =
      Repo.all(
        from(sr in "catalog_system_results",
          join: r in "catalog_runs",
          on: r.id == sr.run_id,
          where:
            sr.system_pkg == ^system and not is_nil(sr.system_version) and
              is_nil(r.revoked_at) and r.inserted_at > type(^since, :utc_datetime_usec),
          distinct: true,
          select: sr.system_version
        )
      )

    cond do
      sv not in seen -> {:skip, "unbuildable"}
      sv == newest(seen) -> :ok
      true -> {:skip, "superseded"}
    end
  end

  defp buildable({:toolchain, _package, _version, toolchain}) do
    if Enum.any?(Toolchains.images(), &(&1.toolchain == toolchain)),
      do: :ok,
      else: {:skip, "unbuildable"}
  end

  defp not_judged(key, %{reason_code: "closure_mismatch"} = line, declared) do
    args = Map.get(line, :reason_args)

    case standing(key) do
      %{status: "pass", lock: lock} ->
        if admits?(declared, args) and stale?(lock, args),
          do: :ok,
          else: {:skip, "judged"}

      _other ->
        not_judged(key)
    end
  end

  defp not_judged(key, _line, _declared), do: not_judged(key)

  # A transitive or unreadable requirement never admits: a rebuild could
  # record the old version again, and every later report would queue another.
  defp admits?(declared, [dep, _built, wanted]) when is_binary(dep) and is_binary(wanted) do
    case Enum.find(declared, &(&1.package == dep)) do
      %{requirement: requirement} when is_binary(requirement) ->
        try do
          Version.match?(wanted, requirement)
        rescue
          _invalid -> false
        end

      _none ->
        false
    end
  end

  defp admits?(_declared, _args), do: false

  # A lock that holds another version was rebuilt since the client read the
  # manifest.
  defp stale?(lock, [dep, built, wanted])
       when is_binary(dep) and is_binary(built) and is_binary(wanted) and built != wanted do
    match?(%{^dep => %{"version" => ^built}}, lock)
  end

  defp stale?(_lock, _args), do: false

  defp standing({:system, package, version, system, sv}) do
    Repo.one(
      from(sr in "catalog_system_results",
        join: r in "catalog_runs",
        on: r.id == sr.run_id,
        join: p in "catalog_packages",
        on: p.id == r.package_id,
        where:
          p.name == ^package and r.version_tested == ^version and sr.system_pkg == ^system and
            sr.system_version == ^sv and is_nil(sr.carried_from_run_id) and
            is_nil(r.revoked_at),
        order_by: [
          desc_nulls_last: r.finished_at,
          desc: r.inserted_at,
          desc: sr.inserted_at
        ],
        limit: 1,
        select: %{
          status: sr.status,
          lock: fragment("coalesce(?, ?)", sr.deps_lock, r.deps_lock)
        }
      )
    )
  end

  defp standing({:toolchain, package, version, toolchain}) do
    Repo.one(
      from(t in "catalog_toolchain_builds",
        join: p in "catalog_packages",
        on: p.id == t.package_id,
        where:
          p.name == ^package and t.version == ^version and t.toolchain == ^toolchain and
            t.builder_version == ^Toolchains.builder_version() and t.variant == "with" and
            t.config_variant == "default" and is_nil(t.revoked_at),
        select: %{status: t.status, lock: t.deps_lock}
      )
    )
  end

  defp not_judged({:system, package, version, system, sv}) do
    judged? =
      Repo.exists?(
        from(sr in "catalog_system_results",
          join: r in "catalog_runs",
          on: r.id == sr.run_id,
          join: p in "catalog_packages",
          on: p.id == r.package_id,
          where:
            p.name == ^package and r.version_tested == ^version and sr.system_pkg == ^system and
              sr.system_version == ^sv and is_nil(sr.carried_from_run_id) and
              is_nil(r.revoked_at) and sr.status in ^@judged
        )
      )

    if judged?, do: {:skip, "judged"}, else: :ok
  end

  defp not_judged({:toolchain, package, version, toolchain}) do
    judged? =
      Repo.exists?(
        from(t in "catalog_toolchain_builds",
          join: p in "catalog_packages",
          on: p.id == t.package_id,
          where:
            p.name == ^package and t.version == ^version and t.toolchain == ^toolchain and
              t.builder_version == ^Toolchains.builder_version() and is_nil(t.revoked_at) and
              t.status in ^@judged and not (t.status == "skipped" and t.transient_attempts > 0),
          where: t.variant in ^@variants
        )
      )

    if judged?, do: {:skip, "judged"}, else: :ok
  end

  defp not_queued({:toolchain, package, version, toolchain}) do
    job? =
      Repo.exists?(
        from(j in "oban_jobs",
          where:
            j.worker == "Portal.Workers.ToolchainBuild" and j.state in ^@incomplete and
              fragment("?->>'package'", j.args) == ^package and
              fragment("?->>'version'", j.args) == ^version and
              fragment("?->>'toolchain'", j.args) == ^toolchain
        )
      )

    if job?, do: {:skip, "queued"}, else: :ok
  end

  defp not_queued({:system, package, version, system, _sv}) do
    if build_waiting?(package, version, system) or lease_waiting?(package, version, system),
      do: {:skip, "queued"},
      else: :ok
  end

  defp build_waiting?(package, version, system) do
    Repo.exists?(
      from(j in "oban_jobs",
        where:
          j.worker in ["Portal.Workers.Build", "Portal.Workers.RemoteBuild"] and
            j.state in ^@incomplete and fragment("?->>'package'", j.args) == ^package and
            fragment("?->>'version'", j.args) == ^version and
            fragment(
              "(coalesce(?->>'scope', 'full') = 'full' OR (?->>'scope' = 'targets' AND coalesce(?->'systems', '[]'::jsonb) @> jsonb_build_array(?::text)))",
              j.args,
              j.args,
              j.args,
              ^system
            )
      )
    )
  end

  defp lease_waiting?(package, version, system) do
    Repo.exists?(
      from(l in "builder_leases",
        where:
          l.package == ^package and l.version == ^version and
            l.state in ["queued", "leased", "uploading"] and
            fragment("coalesce(?->>'mode', '') = ''", l.args) and
            fragment(
              "(jsonb_typeof(coalesce(?->'systems_filter', 'null'::jsonb)) <> 'array' OR ?->'systems_filter' @> jsonb_build_array(?::text))",
              l.args,
              l.args,
              ^system
            )
      )
    )
  end

  # A job Oban did not insert rolls back the caps: a line that queued
  # nothing spent nothing.
  defp reserve_and_queue(key, report, opts) do
    day = Keyword.get_lazy(opts, :today, &Date.utc_today/0)
    insert = Keyword.get(opts, :insert, &Oban.insert/1)
    caps = Quotas.caps()
    package = elem(key, 1)

    keys = [
      {"global", caps.global},
      {"package:" <> package, caps.package},
      {"reporter:" <> reporter_bucket(report.reporter_key), caps.reporter}
    ]

    Repo.transaction(fn ->
      with :ok <- Quotas.reserve(keys, day),
           {:ok, %Oban.Job{conflict?: false}} <- insert.(job(key, report)) do
        :ok
      else
        {:error, :cap} -> Repo.rollback(:cap)
        {:ok, %Oban.Job{conflict?: true}} -> Repo.rollback(:conflict)
        {:error, reason} -> Repo.rollback({:insert, reason})
        other -> Repo.rollback({:insert, other})
      end
    end)
    |> case do
      {:ok, :ok} ->
        :ok

      {:error, :cap} ->
        {:skip, "cap"}

      {:error, :conflict} ->
        {:skip, "queued"}

      {:error, {:insert, reason}} ->
        Logger.warning(
          "Report requeue could not queue #{package} #{elem(key, 2)}: #{inspect(reason)}"
        )

        {:skip, "error"}
    end
  end

  defp reporter_bucket(key) when is_binary(key), do: key
  defp reporter_bucket(nil), do: "none"

  defp job({:system, package, version, system, _sv}, report) do
    args =
      if version == Build.latest_version_tested(package),
        do: %{
          package: package,
          version: version,
          force: true,
          scope: "targets",
          systems: [system]
        },
        else: %{package: package, version: version}

    Routing.build_job(args, priority: @priority, meta: %{report_id: report.id})
  end

  defp job({:toolchain, package, version, toolchain}, report) do
    %{image: image} = Enum.find(Toolchains.images(), &(&1.toolchain == toolchain))

    ToolchainBuild.new(
      %{
        package: package,
        version: version,
        toolchain: toolchain,
        image: image,
        builder_version: Toolchains.builder_version(),
        variant: "with",
        config_variant: "default"
      },
      priority: @toolchain_priority,
      queue: Portal.Toolchains.MemoryRouting.router([package]).(package),
      meta: %{report_id: report.id}
    )
  end

  # Hex's newest includes pre-releases, as the update check picks it.
  defp current({:toolchain, _package, _version, _toolchain}, _versions), do: :ok

  defp current({:system, package, version, _system, _sv}, versions) do
    latest = Build.latest_version_tested(package)

    cond do
      version == latest -> :ok
      run_exists?(package, version) -> {:skip, "old_version"}
      version == newest(Map.keys(versions)) -> :ok
      true -> {:skip, "old_version"}
    end
  end

  defp newest(versions) do
    Enum.max(versions, fn a, b ->
      case {Version.parse(a), Version.parse(b)} do
        {{:ok, va}, {:ok, vb}} -> Version.compare(va, vb) != :lt
        {{:ok, _}, :error} -> true
        {:error, {:ok, _}} -> false
        {:error, :error} -> a >= b
      end
    end)
  end

  defp run_exists?(package, version) do
    Repo.exists?(
      from(r in "catalog_runs",
        join: p in "catalog_packages",
        on: p.id == r.package_id,
        where: p.name == ^package and r.version_tested == ^version
      )
    )
  end
end
