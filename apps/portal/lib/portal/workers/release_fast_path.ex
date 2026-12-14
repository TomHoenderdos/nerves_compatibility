defmodule Portal.Workers.ReleaseFastPath do
  @moduledoc """
  Oban worker (queue `:intake`) that rebuilds, as soon as its budget allows,
  the toolchain builds a release of a popular package left behind: a few
  hundred within the hour, thousands of dependents over several hours.

  ## Why

  A toolchain build serves a project only when their locks agree
  (`Portal.Workers.ClosureDrift`). When phoenix 1.8.17 came out, every build
  that locked 1.8.16 stopped serving a fresh `mix phx.new`, and the daily
  drift run, capped and behind every new build, caught up only slowly.

  ## When and what

  `Portal.Workers.UpdateCheck` hands each hourly registry to `offer/2`. A
  package is offered when the registry changed it within `window_hours/0`
  and its newest stable, unretired release is newer than what at least
  `min_dependents/0` packages' passing builds lock. One job per release.

  A job runs `ClosureDrift.rebuild_dependents/2` for the package: the daily
  judge, for builds that lock it only. Rebuilds run at priority 2 (behind new
  `with`/`without` builds, ahead of refreshes and daily drift) with
  `reason: "release_fast_path"`, and the old build is kept in
  `earlier_builds`. The toolchain sweep's top-up guard leaves these out, so
  new releases keep being queued.

  ## The budget

  At most `budget/0` rebuilds are incomplete at once across releases
  (`NCC_RELEASE_FAST_PATH_BUDGET`, below the builders' hourly drain, so
  priority 3 still gets a share), and one run queues at most
  `max_per_release/0`. One run at a time across nodes, by a Postgres
  advisory lock (`lock_key/0`); a held lock snoozes about a minute. A run
  with no room, or one that hit its share, snoozes an hour: the remainder
  carries over. Each run judges afresh, and a release that is no longer the
  newest stable one finishes at once. After `carry_over_hours/0` the job
  gives up and leaves the rest to the daily drift.

  ## Enablement

  On by default. `NCC_RELEASE_FAST_PATH=0` or `NCC_CLOSURE_DRIFT=0` switches
  it off after a restart of the `:intake` nodes: nothing is offered and
  queued jobs are cancelled. Rebuilds already queued stay; to cancel them:

      import Ecto.Query

      Oban.cancel_all_jobs(
        from(j in Oban.Job,
          where:
            j.worker == "Portal.Workers.ToolchainBuild" and
              fragment("?->>'reason'", j.args) == "release_fast_path" and
              j.state in ["available", "scheduled", "retryable"]
        )
      )
  """

  use Oban.Worker,
    queue: :intake,
    max_attempts: 2,
    # Longer than carry-over plus the offer window: never offered twice.
    unique: [keys: [:package, :version], period: 3 * 86_400, states: :all]

  require Logger

  alias Portal.Catalog.ClosureDrift, as: Drift
  alias Portal.Repo
  alias Portal.Toolchains
  alias Portal.Workers.ClosureDrift

  @priority 2
  @reason "release_fast_path"
  @carry_over_seconds 3600
  @lock_snooze_seconds 60
  @lock_snooze_jitter 30
  # The two-key form keeps it apart from the one-key `hashtext` identity locks.
  @lock_key {0x5246, 0x5000}

  @doc "The two-key advisory lock (`{classid, objid}`) a run holds while it runs."
  @spec lock_key() :: {integer(), integer()}
  def lock_key, do: @lock_key
  @incomplete ~w(available scheduled executing retryable)

  @doc "The `reason` its rebuilds carry, which the toolchain sweep's guard leaves out."
  @spec reason() :: String.t()
  def reason, do: @reason

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    if enabled?(),
      do: serialized(job),
      else: {:cancel, "the release fast path is off"}
  end

  # The session lock lives on its own linked connection, outside the pool: a
  # run that dies closes it and frees the lock, and the run's statements keep
  # their pool timeouts (`Repo.checkout/2` gives none). The shared Postgres
  # has few spare connections, so `pg_locks` is checked through the pool
  # first; `pg_try_advisory_lock` still decides.
  defp serialized(job) do
    case lock() do
      {:ok, conn} ->
        try do
          within_budget(job)
        after
          release(conn)
        end

      :busy ->
        lock_busy(job, "locked")

      :unreachable ->
        lock_busy(job, "its lock could not be reached")
    end
  end

  defp lock, do: if(held?(), do: :busy, else: take_lock())

  defp held? do
    %{rows: [[held]]} =
      Repo.query!(
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_locks
          WHERE locktype = 'advisory' AND granted
            AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
            AND classid = $1 AND objid = $2 AND objsubid = 2
        )
        """,
        lock_args()
      )

    held
  end

  defp take_lock do
    {:ok, conn} = Postgrex.start_link(lock_connection_opts())

    case Postgrex.query(conn, "SELECT pg_try_advisory_lock($1, $2)", lock_args(), timeout: 15_000) do
      {:ok, %{rows: [[true]]}} ->
        {:ok, conn}

      {:ok, _} ->
        GenServer.stop(conn)
        :busy

      {:error, error} ->
        Logger.warning("Release fast path could not reach its lock: #{Exception.message(error)}")
        GenServer.stop(conn)
        :unreachable
    end
  end

  # An unlock that is not true means the session dropped mid-run: another job
  # may have run beside this one, by at most one share of the budget.
  defp release(conn) do
    case Postgrex.query(conn, "SELECT pg_advisory_unlock($1, $2)", lock_args(), timeout: 15_000) do
      {:ok, %{rows: [[true]]}} ->
        :ok

      other ->
        Logger.warning(
          "Release fast path lost its lock during the run: the unlock gave " <>
            inspect(other, limit: 5, printable_limit: 200)
        )
    end

    GenServer.stop(conn)
  end

  defp lock_args, do: Tuple.to_list(@lock_key)

  @connection_keys ~w(hostname port username password database socket socket_dir ssl ssl_opts
                      socket_options parameters connect_timeout handshake_timeout)a
  # Short keepalives: a vanished client would keep the lock for ~2 h on Linux.
  @keepalive [tcp_keepalives_idle: "60", tcp_keepalives_interval: "10", tcp_keepalives_count: "3"]
  @doc false
  def lock_connection_opts do
    Repo.config()
    |> Keyword.take(@connection_keys)
    |> Keyword.update(:parameters, @keepalive, &Keyword.merge(&1, @keepalive))
    |> Keyword.merge(Keyword.get(config(), :lock_connection, []))
    |> Keyword.put(:pool_size, 1)
  end

  # Jittered so waiting jobs do not wake together.
  defp lock_busy(%Oban.Job{args: args, inserted_at: inserted_at}, why) do
    if hours_since(inserted_at) >= carry_over_hours(),
      do:
        {:cancel, "release fast path for #{args["package"]} #{args["version"]} gave up: #{why}"},
      else: {:snooze, @lock_snooze_seconds + :rand.uniform(@lock_snooze_jitter + 1) - 1}
  end

  @impl Oban.Worker
  @doc """
  A run stops at `Portal.Workers.ClosureDrift.budget_ms/0` between
  candidates; Oban stops the job ten minutes after that whatever it is
  doing, and the lock goes with it.
  """
  def timeout(_job), do: ClosureDrift.budget_ms() + :timer.minutes(10)

  defp within_budget(%Oban.Job{args: %{"package" => package, "version" => version}} = job) do
    case min(budget() - in_flight(), max_per_release()) do
      room when room > 0 -> rebuild(job, package, version, room)
      _none -> carry_over(job, "no room in the budget")
    end
  end

  defp rebuild(job, package, version, room) do
    case ClosureDrift.rebuild_dependents(package,
           priority: @priority,
           reason: @reason,
           max: room,
           release: version
         ) do
      {:ok, %{superseded: newest} = summary} ->
        Logger.info("Release fast path: #{package} #{version}: #{gone(package, newest)}")
        {:ok, summary}

      {:ok, summary} ->
        finish(job, package, version, summary)

      other ->
        other
    end
  end

  defp gone(package, nil), do: "no stable release of #{package} left on Hex"
  defp gone(_package, newest), do: "no longer the newest stable release (#{newest})"

  defp finish(job, package, version, summary) do
    Logger.info(
      "Release fast path: #{package} #{version}: #{summary.drifted} builds drifted, " <>
        "#{summary.enqueued} queued, #{summary.pending} already queued"
    )

    if summary[:capped],
      do: carry_over(job, "#{summary.enqueued} queued, more left"),
      else: {:ok, summary}
  end

  # By the job's age, not its snoozes: a lock snooze is no hour of carry-over.
  defp carry_over(%Oban.Job{args: args, inserted_at: inserted_at}, why) do
    if hours_since(inserted_at) >= carry_over_hours() do
      {:cancel, "release fast path for #{args["package"]} #{args["version"]} gave up: #{why}"}
    else
      {:snooze, @carry_over_seconds}
    end
  end

  defp hours_since(nil), do: 0
  defp hours_since(at), do: DateTime.diff(DateTime.utc_now(), at, :second) / 3600

  defp in_flight do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*) FROM (
          SELECT 1 FROM oban_jobs
          WHERE worker = 'Portal.Workers.ToolchainBuild' AND state::text = ANY($1)
            AND args->>'reason' = $2
          LIMIT $3
        ) j
        """,
        [@incomplete, @reason, budget()]
      )

    count
  end

  # Only default config builds count, so a package with config variants
  # counts once.
  @dependents_sql """
  SELECT r.name, r.version
  FROM unnest($1::text[], $2::text[]) AS r(name, version)
  JOIN catalog_toolchain_builds t ON t.deps_lock ? r.name
  WHERE t.status = 'pass' AND t.revoked_at IS NULL AND t.builder_version = $3
    AND t.config_variant = 'default'
    AND t.toolchain = ANY($4::text[])
    AND jsonb_typeof(t.deps_lock) = 'object'
    AND t.deps_lock -> r.name ->> 'version' IS DISTINCT FROM r.version
  GROUP BY r.name, r.version
  HAVING count(DISTINCT t.package_id) >= $5
  ORDER BY r.name
  """

  @doc """
  Queues a job for each release in `registry` (`Portal.HexRegistry.snapshot/1`
  with `all_versions: true`) that the moduledoc says is worth one, and
  returns how many it queued. A release queued before is not queued again.
  A query that fails is logged and offers nothing: the update check that
  calls this has already written its own work, and the next hour offers
  again. Option `:now` (tests) is the time the window ends.
  """
  @spec offer([map()], keyword()) :: non_neg_integer()
  def offer(registry, opts \\ []) do
    if enabled?() do
      since = DateTime.add(Keyword.get(opts, :now, DateTime.utc_now()), -window_hours(), :hour)

      registry
      |> Enum.filter(&changed_since?(&1, since))
      |> Drift.index()
      |> Enum.flat_map(&newest_release/1)
      |> popular()
      |> Enum.count(&queue/1)
    else
      0
    end
  rescue
    error in [DBConnection.ConnectionError, DBConnection.EncodeError, Postgrex.Error] ->
      Logger.warning("Release fast path could not offer: #{Exception.message(error)}")
      0
  end

  defp newest_release({_name, %{newest: nil}}), do: []
  defp newest_release({name, %{newest: newest}}), do: [{name, newest}]

  defp changed_since?(%{updated_at: %DateTime{} = at}, since),
    do: DateTime.compare(at, since) != :lt

  defp changed_since?(_entry, _since), do: false

  defp popular([]), do: []

  defp popular(releases) do
    {names, versions} = Enum.unzip(releases)

    %{rows: rows} =
      Repo.query!(
        @dependents_sql,
        [
          names,
          versions,
          Toolchains.builder_version(),
          Enum.map(Toolchains.images(), & &1.toolchain),
          min_dependents()
        ],
        timeout: :timer.minutes(2)
      )

    Enum.map(rows, fn [name, version] -> {name, version} end)
  end

  defp queue({package, version}) do
    case %{package: package, version: version} |> new() |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        false

      {:ok, _job} ->
        Logger.info("Release fast path: offered #{package} #{version}")
        true

      {:error, reason} ->
        Logger.warning(
          "Release fast path could not queue #{package} #{version}: #{inspect(reason)}"
        )

        false
    end
  end

  @doc """
  Whether releases are offered and rebuilt: `NCC_RELEASE_FAST_PATH`, and the
  drift rebuilds it is made of (`Portal.Workers.ClosureDrift.enabled?/0`).
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true) == true and ClosureDrift.enabled?()

  @doc """
  At most this many fast-path rebuilds incomplete at once, across releases
  (`NCC_RELEASE_FAST_PATH_BUDGET`).
  """
  @spec budget() :: non_neg_integer()
  def budget, do: Keyword.get(config(), :budget, 300)

  @doc """
  How many hours after its job was queued a release's remainder may carry
  over before it is left to the daily drift. With `window_hours/0` it must
  stay below the job's unique period, 72 hours.
  """
  @spec carry_over_hours() :: non_neg_integer()
  def carry_over_hours, do: Keyword.get(config(), :carry_over_hours, 48)

  @doc "How many packages' builds must lock a release behind for it to be offered."
  @spec min_dependents() :: pos_integer()
  def min_dependents, do: Keyword.get(config(), :min_dependents, 10)

  @doc "How recently the registry must have changed a package for it to be offered."
  @spec window_hours() :: pos_integer()
  def window_hours, do: Keyword.get(config(), :window_hours, 3)

  @doc "At most this many rebuilds per run of a release's job; the rest carries over."
  @spec max_per_release() :: non_neg_integer()
  def max_per_release, do: Keyword.get(config(), :max_per_release, 500)

  defp config, do: Application.get_env(:portal, __MODULE__, [])
end
