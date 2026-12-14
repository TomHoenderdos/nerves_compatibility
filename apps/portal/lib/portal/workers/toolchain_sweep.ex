defmodule Portal.Workers.ToolchainSweep do
  @moduledoc """
  Oban worker (queue `:maintenance`, cron every 15 minutes, and the admin
  Maintenance button via `enqueue/0`) that enqueues a `Portal.Workers.ToolchainBuild`
  for each package version and variant still missing a build on a configured
  toolchain (`Portal.Catalog.toolchain_backlog/3`), at most
  `Portal.Toolchains.max_per_run/0` per run.

  Top-up guard: an unforced run returns early when at least
  `Portal.Toolchains.sweep_skip_when_queued/0` builds already wait on `:toolchain`.
  Jobs on `:toolchain_big`, release fast path jobs and rebuilds do not count; they
  have their own budgets. `enqueue/0` sets `force: true` and always runs.

  The cap is shared round-robin over the toolchains (so one long backlog cannot
  starve the others), in tiers:

    1. named config variants that are not reopens, up to the whole cap;
    2. defaults that are not reopens, up to the cap less the refresh reserve and
       the named variants; old releases (`Portal.Catalog.VersionBackfill`) take
       at most `Portal.Toolchains.backfill_share/0` of these slots;
    3. refreshes, up to the reserve (a quarter of the cap);
    4. world builds, up to `Portal.Toolchains.world_share/0` of the cap, taken out
       of the defaults' slots, only while `world_variants_enabled` is on;
    5. free slots: leftover defaults, then reopens, then leftover world builds,
       then leftover refreshes.

  Named variants go first and the reserve exists because a new toolchain's
  defaults would otherwise take the whole cap for days; reopens come after every
  new build. Oban priority is separate: `with` 0, `without` 1, named 2, rest 3.
  Jobs are inserted one at a time: `Oban.insert_all/1` skips the `unique` check.

  Big packages go to `:toolchain_big` (`Portal.Toolchains.MemoryRouting`). Every
  run first moves stranded jobs back from it. While
  `Portal.Toolchains.sweep_hold_big_when_queued/0` jobs wait there, a run holds
  back the refresh, old-release, reopen and world builds it would send there,
  refetching the backlog up to four times the cap; otherwise conflicts on those
  jobs would take the whole cap.

  ## Rebuild

  After a `builder_version` bump, each unskipped run ends with `rebuild/1`: it
  keeps at most `rebuild_per_sweep` (`Portal.Settings`, 0 = off) rebuild jobs
  waiting, at priority 3 with `reason: "builder_rebuild"` (priority 9 starved).
  It prepares candidates outside any transaction under a time bound, then
  inserts in one short transaction under a try advisory lock, so two nodes never
  let 2n wait. Candidates held for `:toolchain_big`, refused by the registry
  (`Portal.Pins.registry_check/4`) or cancelled in the last day are passed over.
  The step is best effort: errors are logged, never fail the sweep.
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

  # `executing` is left out: that job is about to leave the backlog.
  @queued_states ~w(available scheduled retryable)

  @tiers [:named, :refresh, :default, :backfill, :reopen, :world]

  @rebuild_reason "builder_rebuild"
  @rebuild_waiting_states ~w(available scheduled executing retryable)

  # New builds still go to a full `:toolchain_big`, so a new release never waits.
  @held_tiers [:refresh, :backfill, :reopen, :world]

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

  # Existence check for the threshold-th row, not a full count of a backlog
  # that runs into the thousands. Fast path and rebuild jobs have their own
  # budgets; counting a burst of them would stop new releases being queued.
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

  # Outside any transaction: registry requests must not hold a connection.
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

  # Once the registry is unreachable, no pinned candidate asks it again this run.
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

  # One step at a time across nodes, count to last insert, so two sweeps
  # never let 2n wait.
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

  # In a transaction only for the local statement timeout.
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

  # A cancelled rebuild wrote no row, so without this its identity would top
  # the backlog every run.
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

  # Refetches deeper while held builds leave the run short of `cap`, up to
  # `@max_fetch_caps` times the cap.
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

  # Tier order as in the moduledoc.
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

  # Backfill takes at most its share unless other defaults leave slots free,
  # so old releases of top packages never hold back a new release.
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
