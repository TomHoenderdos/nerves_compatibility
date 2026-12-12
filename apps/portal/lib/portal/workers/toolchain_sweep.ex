defmodule Portal.Workers.ToolchainSweep do
  @moduledoc """
  Oban worker (queue `:maintenance`, a cron every 15 minutes and the admin
  Maintenance button) that enqueues a `Portal.Workers.ToolchainBuild` for
  every package version and optional-deps variant still missing a build on a
  configured toolchain (`Portal.Catalog.toolchain_backlog/3`), at most
  `Portal.Toolchains.max_per_run/0` in total.

  The backlog runs tens of thousands deep and the builders drain several times
  `max_per_run/0` a day, so the cron runs every 15 minutes. An unforced run
  first counts the `Portal.Workers.ToolchainBuild` jobs already `available`,
  `scheduled` or `retryable` on the `:toolchain` queue, except the release
  fast path's (`Portal.Workers.ReleaseFastPath`), which has its own budget.
  At `Portal.Toolchains.sweep_skip_when_queued/0` or more, it logs one line
  and returns without touching the backlog query or the Hex registry. This is
  what makes the frequent cron cheap: the expensive part of a run only
  happens when the queue actually needs topping up. The jobs waiting on
  `:toolchain_big` do not count: only the few nodes that run that queue
  drain them, one slot each, and counting them kept the sweep skipping while
  `:toolchain` stood empty. The manual/admin trigger (`enqueue/0`, the
  Maintenance button) sets `force: true` in the job's args and always runs,
  queue or no queue.

  A `with` build is queued ahead of a `without` one (a lower Oban priority):
  it is the build a fresh project resolves, and the `without` build is only
  wanted because a `with` build exists.

  The cap is shared round-robin: each toolchain's backlog is taken in its own
  priority order (most downloaded first, see `Catalog.toolchain_backlog/3`)
  and the toolchains take turns, so one toolchain with a long backlog cannot
  starve the others inside a run. A toolchain with less backlog than its
  share leaves the rest to the others.

  The run is taken in five tiers, each round-robin over the toolchains: the
  named config variants (`config_variant` in `Catalog.toolchain_backlog/3`: a
  served default build's variants under the pinned
  `Compatibility.ConfigVariants` overlays it read), every `default` build
  that is not a refresh, the refreshes (`refresh`: a rebuild of a build
  already served, only to record its compile-time config reads), and the
  reopens (`reopen`: a skipped row, named or default, judged under an older
  judge revision and rebuilt only for that). They share the cap in this
  order:

    1. every named variant that is not a reopen, up to the whole cap;
    2. defaults that are not reopens, up to the cap less the refresh
       reserve and the named variants taken;
    3. refreshes, up to the reserve, a quarter of the cap;
    4. world builds (`Compatibility.Worlds`, a `with` build's version
       built again in a world's closure), up to
       `Portal.Toolchains.world_share/0` of the cap (a quarter by default),
       taken out of the defaults' slots;
    5. any slot still free, to the defaults left over, then the reopens,
       then the world builds left over, then the refreshes left over, so no
       slot goes unused.

  World builds are proposed only while the `world_variants_enabled` setting
  is on (`Portal.Toolchains.world_variants/0`); with none in the backlog
  their share goes back to the defaults.

  An older Hex release of a popular package (`Portal.Catalog.VersionBackfill`,
  `backfill` in `Catalog.toolchain_backlog/3`) is a new default build: it
  sits in tier 2 and ranks with the rest by package downloads, ahead of every
  reopen. It takes at most `Portal.Toolchains.backfill_share/0` (a third by
  default) of tier 2's slots, so the thousands of old releases of the top
  packages never hold back a new release of a lower-ranked one; a share the
  backfill does not fill goes to the other defaults, and slots the other
  defaults leave free go to the backfill. The registry is read for it once
  per run, not per toolchain.

  Reopens come after every new build: a full judge revision reopens the
  whole skipped backlog of a toolchain at once (a scoped one only the rows
  it concerns, `Compatibility.Portability.scoped_judge_revisions/0`), and it
  must not hold back a new version of a package, however few downloads it
  has.

  Named variants go first because a long default backlog (a new toolchain
  makes every version new on it) would otherwise take
  the whole cap on every run and never leave them a slot; they are bounded
  (at most a few per served default build), so new defaults slip by at most
  that many. The reserve exists for the same reason: on a new toolchain the
  new defaults alone exceed the cap for days, and without it no refresh would be
  queued until they ran out. A run with fewer refreshes than the reserve
  gives the rest back to the defaults.

  Oban priorities are independent of the tiers: defaults at 0 and 1, named
  variants at 2, refreshes, reopens and world builds at 3. The tiers decide what a capped run
  enqueues, the priority what the queue runs first, so no build waits in the
  queue for a refresh.

  Jobs are inserted one at a time rather than with `Oban.insert_all/1`, which
  does not check `unique`: a build the previous sweep enqueued and the
  single-slot `:toolchain` queue has not reached yet is still backlog, and has
  to conflict rather than be queued twice. A conflict still counts against the
  cap; the queue's limit of 1, not the count, bounds the load.

  Each build goes on `:toolchain`, or on `:toolchain_big` for a package
  whose memory record shows an OOM or a near-limit peak, while a node runs
  that queue (`Portal.Toolchains.MemoryRouting.router/2`, one record query
  for the whole run). Every run, skipped or not, first moves the builds left
  waiting on `:toolchain_big` with no node to run them back to `:toolchain`
  (`MemoryRouting.rescue_stranded/1`). `ToolchainBuild`'s `unique` ignores
  the queue, so the same build never waits on both.

  `:toolchain_big` has a bound of its own,
  `Portal.Toolchains.sweep_hold_big_when_queued/0`: while that many of these
  jobs wait there (counted as above, on that queue), a run holds back the
  refreshes, old releases, reopens and world builds the router would send
  there, and takes them out of the backlog before the cap. New builds, named
  variants and defaults, still go there at their priority, so a new release
  of a big package never waits for the queue to drain. The backlog does not
  know what is queued, so the builds still waiting there stay at its top and
  every run picks them again as conflicts that count against the cap;
  without the bound a slow `:toolchain_big` would grow until those conflicts
  took the whole cap and left nothing for `:toolchain`. When taking them out
  leaves a run short of its cap, it fetches the backlog again, deeper by as
  many rows as it took out, up to four times the cap. A held-back build stays
  in the backlog for a later run. The bound starts the hold; it does not cap
  the depth: a run below it sends there every big build it picks, which on
  a new toolchain can be hundreds.

  ## Rebuild

  A `builder_version` bump freezes every build of an older version, and
  the backlog leaves out an identity with an older verdict and none at the
  current version (`Catalog.toolchain_backlog/3`). Each run that is not
  skipped ends with a rebuild step for those (`rebuild/1`):
  `rebuild_per_sweep` (`Portal.Settings`, 0 by default, which queues
  nothing and reads nothing) is the most rebuild jobs that wait at once,
  so a run queues only what that leaves free. Candidates come from
  `Catalog.rebuild_backlog/3` for every toolchain and
  `Catalog.pinned_rebuild_backlog/3`: every served build of every list
  before any unserved one, the lists taking turns, the most downloaded
  first. Each is a `Portal.Workers.ToolchainBuild` or a
  `Portal.Workers.PinnedBuild` at priority 3, with `reason:
  "builder_rebuild"` (`rebuild_reason/0`): level with the speculative
  backlog, so it runs (a job at 9 starved below a backlog refilled every
  run), while new releases and scan requests (0-2) still go first; the
  budget is the only brake. A candidate the router would send to a full
  `:toolchain_big`, a pinned set the registry no longer vouches for
  (`Portal.Pins.registry_check/4`) and an identity whose rebuild job was
  cancelled in the last day (it wrote no row) are passed over without
  using the budget; the lists are fetched four times the pace deep for
  that. An unreachable registry stops the pinned part of the run at its
  first answer. The step prepares its candidates outside any transaction
  (the backlog queries under a statement timeout, the registry requests,
  all within the same time bound), then inserts them in one short
  transaction with no request in it: a try advisory lock, the count of
  waiting jobs, at most the rest of the budget, commit. So one step runs at
  a time across nodes (another skips) and at most `rebuild_per_sweep` wait.
  The step is best effort: an exception is logged, never failing the
  sweep. The top-up guard
  and the `:toolchain_big` bound leave these jobs out. No other enqueuer
  queues a frozen identity, so a waiting rebuild never turns a
  higher-priority insert into a conflict (OTP slow-rebuild design, section
  6), with one exception: `Portal.Reports.Requeue` skips a report of an
  identity a rebuild already waits for, which then builds at 3, not 8.
  Setting the pace back to 0 stops new rebuilds; waiting ones stay queued
  until cancelled by their reason.

  This worker's own `unique` (24 h, `states: :incomplete`) only blocks a new
  cron insert while an earlier one is still `available`, `scheduled`,
  `executing` or `retryable` -- not while one has `completed`, which is every
  run that returned `:ok`, skipped or not. Each cron insert carries the
  same args (`%{}`) as the last, so this only ever matters if a run is still
  in flight at the next tick; it does not turn the cron back into a daily one.
  """

  use Oban.Worker,
    queue: :maintenance,
    unique: [period: 86_400, states: :incomplete]

  import Ecto.Query

  require Logger

  alias Portal.Catalog
  alias Portal.Catalog.VersionBackfill
  alias Portal.Repo
  alias Portal.Toolchains
  alias Portal.Toolchains.MemoryRouting
  alias Portal.Workers.PinnedBuild
  alias Portal.Workers.ReleaseFastPath
  alias Portal.Workers.ToolchainBuild

  # Oban states in which a ToolchainBuild job is still backlog: not yet run,
  # or waiting to be retried. `executing` is left out deliberately -- a job
  # the single-slot `:toolchain` queue is actively running is about to leave
  # this count, not stay in it, and counting it would make the guard trigger
  # one job sooner than the threshold says.
  @queued_states ~w(available scheduled retryable)

  @tiers [:named, :refresh, :default, :backfill, :reopen, :world]

  @rebuild_reason "builder_rebuild"
  @rebuild_waiting_states ~w(available scheduled executing retryable)

  # The tiers a run holds back from a full `:toolchain_big`. New builds,
  # named variants and defaults, still go there at their priority, so a new
  # release of a big package never waits for that queue to drain.
  @held_tiers [:refresh, :backfill, :reopen, :world]

  # How deep a run that holds back big builds may fetch the backlog, in
  # multiples of the cap.
  @max_fetch_caps 4

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    MemoryRouting.rescue_stranded()

    threshold = Toolchains.sweep_skip_when_queued()

    if args["force"] == true or not queued_at_least?(:toolchain, threshold) do
      sweep()
    else
      Logger.info(
        "Toolchain sweep skipped: at least #{threshold} " <>
          "ToolchainBuild jobs are already queued on toolchain"
      )

      :ok
    end
  end

  # Whether at least `threshold` ToolchainBuild jobs are already queued on
  # `queue`, without counting past it: an existence check for the
  # threshold-th row (`offset` skips to it, `limit: 1` asks for no more), one
  # indexed scan bounded by the threshold rather than a full count of a
  # backlog that can run into the thousands.
  #
  # One queue only: the top-up guard asks about `:toolchain`, and the jobs
  # waiting on `:toolchain_big`, which only its few single-slot nodes drain,
  # say nothing about whether `:toolchain` needs topping up.
  #
  # The release fast path's rebuilds and the builder-version rebuilds are
  # left out: each has its own budget (`Portal.Workers.ReleaseFastPath`,
  # `rebuild_per_sweep`), and counting a burst of them here would stop the
  # sweep queueing any new release until it drained. On `:toolchain_big`
  # that means a burst of them never starts the hold; their own budgets
  # bound what they add there.
  defp queued_at_least?(queue, threshold) do
    from(j in Oban.Job,
      where: j.worker == "Portal.Workers.ToolchainBuild",
      where: j.queue == ^Atom.to_string(queue),
      where: j.state in @queued_states,
      where: fragment("(?->>'reason') IS DISTINCT FROM ?", j.args, ^ReleaseFastPath.reason()),
      where: fragment("(?->>'reason') IS DISTINCT FROM ?", j.args, ^@rebuild_reason),
      offset: ^(threshold - 1),
      limit: 1
    )
    |> Repo.exists?()
  end

  defp sweep do
    cap = Toolchains.max_per_run()
    builder_version = Toolchains.builder_version()
    hold_big = Toolchains.sweep_hold_big_when_queued()
    backfill = VersionBackfill.wanted()

    fetch = fn limit ->
      Enum.map(Toolchains.images(), fn image ->
        image.toolchain
        |> Catalog.toolchain_backlog(builder_version, limit, backfill: backfill)
        |> Enum.map(&{build_args(&1, image, builder_version), tier(&1)})
      end)
    end

    {picked, queue_for} =
      if queued_at_least?(MemoryRouting.big_queue(), hold_big) do
        held_run(fetch, cap, hold_big, cap, -1)
      else
        picked = pick(fetch.(cap), cap)
        {picked, MemoryRouting.router(Enum.map(picked, fn {args, _tier} -> args.package end))}
      end

    counts = Enum.frequencies_by(picked, &enqueue(&1, queue_for))

    for %{toolchain: toolchain} <- Toolchains.images() do
      [named, refresh, default, backfill, reopen, world] =
        for tier <- @tiers, do: Map.get(counts, {toolchain, :enqueued, tier}, 0)

      pending =
        for tier <- @tiers, reduce: 0 do
          sum -> sum + Map.get(counts, {toolchain, :pending, tier}, 0)
        end

      Logger.info(
        "Toolchain sweep #{toolchain} (builder #{builder_version}): " <>
          "enqueued #{named + default + backfill + refresh + reopen + world} " <>
          "(#{named} config variants, #{backfill} old releases, #{refresh} refreshes, " <>
          "#{reopen} judge-revision reopens, #{world} world builds), already queued #{pending}"
      )
    end

    rebuild(Portal.Settings.get().rebuild_per_sweep)
    :ok
  end

  @doc "The `reason` a builder-version rebuild carries, which the top-up guard leaves out."
  @spec rebuild_reason() :: String.t()
  def rebuild_reason, do: @rebuild_reason

  @doc """
  The rebuild step (see "Rebuild" above): queues builds a `builder_version`
  bump froze at priority 3 until `n` rebuild jobs wait, and returns how
  many it queued. `n` 0 queues nothing and runs no query. Best effort: an
  exception or a timeout is logged and queues nothing (the inserts commit
  together).
  """
  @spec rebuild(non_neg_integer()) :: non_neg_integer()
  def rebuild(0), do: 0

  def rebuild(n) when is_integer(n) and n > 0 do
    case n - rebuilds_waiting(n) do
      budget when budget > 0 ->
        {prepared, counts} = prepare(n, budget, rebuild_timeout())

        counts
        |> Map.merge(insert_prepared(n, prepared), fn _key, a, b -> a + b end)
        |> log_rebuild()

      _ ->
        log_rebuild(%{waiting: n})
    end
  rescue
    e -> rebuild_failed(Exception.message(e))
  catch
    :exit, reason -> rebuild_failed(inspect(reason))
  end

  @doc false
  def rebuild_lock_key, do: "toolchain_sweep_rebuild"

  # Step (a), outside any transaction: the backlog queries, the routing and
  # the registry requests, bounded by `timeout`. At most `budget` candidates
  # that are neither waiting already, held back, cancelled nor refused.
  defp prepare(n, budget, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    {served, unserved} = rebuild_candidates(@max_fetch_caps * n, timeout)
    waiting = rebuild_job_keys(:waiting)
    cancelled = rebuild_job_keys(:cancelled)

    {pending, candidates} =
      (round_robin(served) ++ round_robin(unserved))
      |> Enum.split_with(&MapSet.member?(waiting, rebuild_key(&1)))

    {skipped, candidates} =
      Enum.split_with(candidates, &MapSet.member?(cancelled, rebuild_key(&1)))

    queue_for = MemoryRouting.router(candidates |> Enum.map(&elem(&1, 1)) |> Enum.uniq())

    hold =
      if queued_at_least?(MemoryRouting.big_queue(), Toolchains.sweep_hold_big_when_queued()),
        do: MemoryRouting.big_queue()

    hex = Application.get_env(:portal, :hex_deps, Portal.HexDeps)
    counts = %{pending: length(pending), cancelled: length(skipped), prepared: []}

    counts =
      Enum.reduce_while(candidates, counts, fn candidate, counts ->
        cond do
          length(counts.prepared) >= budget ->
            {:halt, counts}

          System.monotonic_time(:millisecond) > deadline ->
            {:halt, Map.put(counts, :deadline, true)}

          true ->
            {:cont, prepare_one(candidate, queue_for, hold, hex, counts)}
        end
      end)

    {counts.prepared |> Enum.reverse() |> Enum.map(&{&1, queue_for}),
     Map.delete(counts, :prepared)}
  end

  # Held and refused candidates do not use the budget. Once the registry is
  # unreachable no pinned candidate asks it again in this run.
  defp prepare_one({worker, package, _args} = candidate, queue_for, hold, hex, counts) do
    outcome =
      cond do
        hold != nil and queue_for.(package) == hold -> :held
        worker == PinnedBuild and counts[:registry_down] != nil -> :registry_skipped
        true -> registry_outcome(registry(candidate, hex))
      end

    case outcome do
      :ok -> %{counts | prepared: [candidate | counts.prepared]}
      other -> Map.update(counts, other, 1, &(&1 + 1))
    end
  end

  defp registry_outcome(:queue), do: :ok
  defp registry_outcome("registry_unavailable: " <> _), do: :registry_down
  defp registry_outcome(_reason), do: :refused

  # Step (b), one short transaction with no request in it: one step at a
  # time across nodes (the other skips), from the count of waiting jobs to
  # the last insert, so two sweeps never let 2n wait.
  defp insert_prepared(n, prepared) do
    {:ok, counts} =
      Repo.transaction(
        fn ->
          %{rows: [[locked?]]} =
            Repo.query!("SELECT pg_try_advisory_xact_lock(hashtext($1))", [rebuild_lock_key()])

          if locked?, do: insert_within_budget(n, prepared), else: %{locked_out: true}
        end,
        timeout: :timer.minutes(1)
      )

    counts
  end

  defp insert_within_budget(n, prepared) do
    waiting = rebuilds_waiting(n)

    prepared
    |> Enum.take(max(n - waiting, 0))
    |> Enum.frequencies_by(fn {candidate, queue_for} -> enqueue_rebuild(candidate, queue_for) end)
    |> Map.put(:waiting, waiting)
  end

  # The pin feed's check (`Portal.Pins.registry_check/4`) before a pinned set
  # is built again.
  defp registry({PinnedBuild, package, args}, hex),
    do: Portal.Pins.registry_check(package, args["version"], args["pins"], hex)

  defp registry(_candidate, _hex), do: :queue

  defp log_rebuild(%{locked_out: true}) do
    Logger.info("Toolchain sweep rebuilds skipped: another rebuild step is running")
    0
  end

  defp log_rebuild(counts) do
    count = &Map.get(counts, &1, 0)

    Logger.info(
      "Toolchain sweep (builder #{Toolchains.builder_version()}) rebuilds: " <>
        "enqueued #{count.(:enqueued)}, already queued #{count.(:pending)}, " <>
        "held back for toolchain_big #{count.(:held)}, " <>
        "refused by the registry #{count.(:refused)}, " <>
        "cancelled in the last day #{count.(:cancelled)}, failed #{count.(:failed)}, " <>
        "waiting before #{count.(:waiting)}" <>
        if(counts[:registry_down],
          do: "; registry unreachable, pinned rebuilds stopped",
          else: ""
        ) <>
        if(counts[:deadline], do: "; stopped at the time bound", else: "")
    )

    count.(:enqueued)
  end

  defp rebuild_failed(message) do
    Logger.error("Toolchain sweep rebuild step failed: #{message}")
    0
  end

  # Rebuild jobs not yet finished, on either queue, counted up to `n`.
  defp rebuilds_waiting(n) do
    from(j in Oban.Job,
      where: j.worker in ["Portal.Workers.ToolchainBuild", "Portal.Workers.PinnedBuild"],
      where: j.state in ^@rebuild_waiting_states,
      where: fragment("(?->>'reason') = ?", j.args, ^@rebuild_reason),
      select: j.id,
      limit: ^n
    )
    |> subquery()
    |> Repo.aggregate(:count)
  end

  # Each list fetched `depth` deep, split into its served and its unserved
  # part. Queries only, in a transaction for the local statement timeout.
  defp rebuild_candidates(depth, timeout) do
    {:ok, lists} =
      Repo.transaction(
        fn ->
          Repo.query!("SELECT set_config('statement_timeout', $1, true)", [
            Integer.to_string(timeout)
          ])

          backlog_lists(depth, Toolchains.builder_version(), timeout: timeout + 5_000)
        end,
        timeout: timeout + 10_000
      )

    {Enum.map(lists, &for({true, job} <- &1, do: job)),
     Enum.map(lists, &for({false, job} <- &1, do: job))}
  end

  defp backlog_lists(depth, builder_version, query) do
    images = Toolchains.images()

    toolchain =
      for image <- images do
        image.toolchain
        |> Catalog.rebuild_backlog(builder_version, depth, query)
        |> Enum.map(&{&1.served, rebuild_job(&1, image, builder_version)})
      end

    pinned =
      for image <- images do
        image.toolchain
        |> Catalog.pinned_rebuild_backlog(builder_version, depth, query)
        |> Enum.map(&{&1.served, pinned_rebuild_job(&1, image, builder_version)})
      end

    toolchain ++ pinned
  end

  defp rebuild_timeout,
    do: Application.get_env(:portal, __MODULE__, []) |> Keyword.get(:rebuild_timeout_ms, 60_000)

  # The identities with a rebuild job still waiting (`:waiting`, already
  # queued), or cancelled in the last day (`:cancelled`: such a job wrote no
  # row, so the identity would be first again every run; Oban keeps a
  # finished job 12 hours, so it comes back at most twice a day).
  defp rebuild_job_keys(which) do
    from(j in Oban.Job,
      where: j.worker in ["Portal.Workers.ToolchainBuild", "Portal.Workers.PinnedBuild"],
      where: fragment("(?->>'reason') = ?", j.args, ^@rebuild_reason),
      select: {j.worker, j.args},
      limit: 10_000
    )
    |> rebuild_job_state(which)
    |> Repo.all()
    |> MapSet.new(fn {worker, args} -> job_key(worker, args) end)
  end

  defp rebuild_job_state(query, :waiting),
    do: where(query, [j], j.state in ^@rebuild_waiting_states)

  defp rebuild_job_state(query, :cancelled) do
    since = DateTime.add(DateTime.utc_now(), -1, :day)
    where(query, [j], j.state == "cancelled" and j.cancelled_at > ^since)
  end

  defp rebuild_key({ToolchainBuild, _package, args}),
    do: job_key("Portal.Workers.ToolchainBuild", args)

  defp rebuild_key({PinnedBuild, _package, args}),
    do: job_key("Portal.Workers.PinnedBuild", args)

  defp job_key("Portal.Workers.PinnedBuild", args) do
    {:pinned, field(args, :package), field(args, :version), field(args, :toolchain),
     field(args, :pin_hash)}
  end

  defp job_key(_worker, args) do
    {:toolchain, field(args, :package), field(args, :version), field(args, :toolchain),
     to_string(field(args, :variant)), field(args, :config_variant)}
  end

  defp field(args, key), do: Map.get(args, key, Map.get(args, Atom.to_string(key)))

  defp rebuild_job(candidate, image, builder_version) do
    args =
      candidate
      |> build_args(image, builder_version)
      |> Map.put(:reason, @rebuild_reason)

    {ToolchainBuild, candidate.package, args}
  end

  defp pinned_rebuild_job(candidate, image, builder_version) do
    args = %{
      "package" => candidate.package,
      "version" => candidate.version,
      "toolchain" => image.toolchain,
      "image" => image.image,
      "builder_version" => builder_version,
      "target" => "pure_elixir",
      "pin_hash" => candidate.pin_hash,
      "pins" => candidate.pins,
      "reason" => @rebuild_reason
    }

    {PinnedBuild, candidate.package, args}
  end

  defp enqueue_rebuild({worker, package, args}, queue_for) do
    case args |> worker.new(priority: 3, queue: queue_for.(package)) |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        :pending

      {:ok, _job} ->
        :enqueued

      {:error, reason} ->
        Logger.error(
          "Toolchain sweep could not queue a rebuild of #{package}: #{inspect(reason)}"
        )

        :failed
    end
  end

  @doc """
  Queue a sweep now (the admin button). Carries `force: true`, so it always
  runs `perform/1`'s backlog query and Hex calls even when the cron's
  top-up guard would otherwise skip -- a different `args` from the cron's
  `%{}`, so it never conflicts with a pending cron run either.
  `{:error, :already_queued}` while a forced sweep of its own is pending.
  """
  @spec enqueue() :: {:ok, Oban.Job.t()} | {:error, :already_queued | term()}
  def enqueue do
    case %{force: true} |> new() |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} -> {:error, :already_queued}
      other -> other
    end
  end

  # The builds and the router of a run that found `hold_big` builds already
  # waiting on `:toolchain_big`: the backlog fetched `limit` rows deep,
  # without the `@held_tiers` builds the router sends there. Taken out before
  # `pick/2`, they leave the run's cap to the builds `:toolchain` can run and
  # stay in the backlog for a later run. Big builds rank anywhere in the
  # backlog, so taking them out can leave the run short of `cap`: while it
  # does and the last fetch found more rows than the one before, it fetches
  # again with as many more rows as it took out, up to `@max_fetch_caps`
  # times the cap.
  defp held_run(fetch, cap, hold_big, limit, fetched_before) do
    backlogs = fetch.(limit)

    queue_for =
      MemoryRouting.router(for backlog <- backlogs, {args, _tier} <- backlog, do: args.package)

    kept = Enum.map(backlogs, fn backlog -> Enum.reject(backlog, &held?(&1, queue_for)) end)
    fetched = length(List.flatten(backlogs))
    held = fetched - length(List.flatten(kept))
    picked = pick(kept, cap)
    ceiling = @max_fetch_caps * cap

    if length(picked) < cap and held > 0 and fetched > fetched_before and limit < ceiling do
      held_run(fetch, cap, hold_big, min(limit + held, ceiling), fetched)
    else
      if held > 0 do
        Logger.info(
          "Toolchain sweep: at least #{hold_big} ToolchainBuild jobs already wait on " <>
            "toolchain_big; set aside #{held} of its refreshes, old releases, reopens " <>
            "and world builds from the backlog (some already waiting there)"
        )
      end

      {picked, queue_for}
    end
  end

  defp held?({args, tier}, queue_for),
    do: tier in @held_tiers and queue_for.(args.package) == MemoryRouting.big_queue()

  # The run's builds, in enqueue order: each tier round-robin over the
  # toolchains, the cap shared as the moduledoc lays out. Named variants take
  # what they need; then the defaults and the refreshes each get their share
  # (the refreshes a quarter of the cap), and whatever either leaves goes to
  # the other's leftovers, defaults first. Reopens only fill what is left
  # after the leftover defaults, ahead of the leftover refreshes.
  defp pick(backlogs, cap) do
    [named, defaults, refreshes, reopens, worlds] =
      Enum.map([:named, :default, :refresh, :reopen, :world], &round_robin(only(backlogs, &1)))

    named = Enum.take(named, cap)
    reserve = div(cap, 4)
    {worlds, more_worlds} = Enum.split(worlds, trunc(cap * Toolchains.world_share()))

    {defaults, more_defaults} =
      split_defaults(defaults, max(cap - reserve - length(named) - length(worlds), 0))

    {refreshes, more_refreshes} = Enum.split(refreshes, reserve)

    Enum.take(
      named ++
        defaults ++
        refreshes ++ worlds ++ more_defaults ++ reopens ++ more_worlds ++ more_refreshes,
      cap
    )
  end

  # Tier 2: `slots` of the defaults, backfill included, in backlog order, and
  # the rest, other defaults ahead of backfill. Backfill takes at most its
  # share of the slots unless the other defaults leave some free; a share it
  # does not fill goes to them.
  defp split_defaults(defaults, slots) do
    {backfill, others} = Enum.split_with(defaults, &(elem(&1, 1) == :backfill))
    share = trunc(slots * Toolchains.backfill_share())
    others_taken = min(length(others), slots - min(length(backfill), share))
    backfill_taken = min(length(backfill), slots - others_taken)

    taken =
      MapSet.new(Enum.take(others, others_taken) ++ Enum.take(backfill, backfill_taken))

    {picked, rest} = Enum.split_with(defaults, &MapSet.member?(taken, &1))
    {more_backfill, more_others} = Enum.split_with(rest, &(elem(&1, 1) == :backfill))
    {picked, more_others ++ more_backfill}
  end

  # Each toolchain's backlog, keeping only the entries of `tier` (`:default`
  # includes `:backfill`), in their order.
  defp only(backlogs, :default) do
    Enum.map(backlogs, fn backlog ->
      Enum.filter(backlog, &(elem(&1, 1) in [:default, :backfill]))
    end)
  end

  defp only(backlogs, tier) do
    Enum.map(backlogs, fn backlog -> Enum.filter(backlog, &(elem(&1, 1) == tier)) end)
  end

  defp tier(%{refresh: true}), do: :refresh
  defp tier(%{reopen: true}), do: :reopen

  defp tier(%{config_variant: "default", variant: variant})
       when variant not in [:with, :without],
       do: :world

  defp tier(%{config_variant: "default", backfill: true}), do: :backfill
  defp tier(%{config_variant: "default"}), do: :default
  defp tier(%{config_variant: _named}), do: :named

  defp build_args(
         %{package: package, version: version, variant: variant, config_variant: config_variant},
         image,
         builder_version
       ) do
    %{
      package: package,
      version: version,
      toolchain: image.toolchain,
      image: image.image,
      builder_version: builder_version,
      variant: variant,
      config_variant: config_variant
    }
  end

  defp enqueue({args, tier}, queue_for) do
    opts = [priority: priority(args.variant, tier), queue: queue_for.(args.package)]

    case args |> ToolchainBuild.new(opts) |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        {args.toolchain, :pending, tier}

      {:ok, _job} ->
        {args.toolchain, :enqueued, tier}

      {:error, reason} ->
        Logger.error(
          "Toolchain sweep could not enqueue #{args.package} #{args.version} " <>
            "(#{args.variant}, #{args.config_variant}) on #{args.toolchain}: #{inspect(reason)}"
        )

        {args.toolchain, :failed, tier}
    end
  end

  defp priority(_variant, :refresh), do: 3
  defp priority(_variant, :reopen), do: 3
  defp priority(_variant, :world), do: 3
  defp priority(_variant, :named), do: 2
  defp priority(:with, :default), do: 0
  defp priority(:without, :default), do: 1
  defp priority(variant, :backfill), do: priority(variant, :default)

  # [[a1, a2, a3], [b1]] -> [a1, b1, a2, a3]
  defp round_robin(lists) do
    case Enum.reject(lists, &(&1 == [])) do
      [] -> []
      lists -> Enum.map(lists, &hd/1) ++ round_robin(Enum.map(lists, &tl/1))
    end
  end
end
