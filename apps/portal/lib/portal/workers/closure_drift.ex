defmodule Portal.Workers.ClosureDrift do
  @moduledoc """
  Oban worker (queue `:intake`, a daily cron and a manual run) that
  rebuilds the toolchain builds a new dependency release left behind, and
  the firmware targets a dependency or system release left behind.

  ## Why

  A toolchain build records its dependency lock, and a client takes it only
  when its own lock agrees. When a closure dependency publishes a release the
  requirements allow, a fresh `mix deps.get` locks it and the build stops
  hitting, though the package did not change. Neither
  `Portal.Workers.UpdateCheck` nor `Portal.Workers.ToolchainSweep` rebuilds
  such a build, so hit rates decayed with every dependency release.

  ## Toolchain builds

  Each run reads the whole Hex registry, so it is stateless: a dependency
  release stays visible until its builds are rebuilt. It judges the passing
  builds of each package's newest stable release at the current
  `builder_version`, most downloaded first
  (`Portal.Catalog.ClosureDrift.candidates/2`, `drift/3`). A newer release
  counts only when every requirement on it in the closure allows it. Each
  drifted build is queued as an ordinary `Portal.Workers.ToolchainBuild`
  (priority 3, `reason: "closure_drift"`, `drift`), at most
  `max_per_run/0` a day.

  Before queueing, the old build is kept in the row's `earlier_builds` under
  the identity's ingest lock, so a project still locked at the older
  dependency keeps its hit whichever node ingests the rebuild.

  ## Firmware targets

  `Portal.Catalog.FirmwareDrift` judges each package's latest run of its
  newest release. A drifted run gets a forced targets build of only those
  targets, one per group whose systems want the same `nerves_system_br`
  (`Portal.Catalog.SystemGroups`), through `Portal.Builders.Routing` at
  priority 8. A package with a build or lease already on the way is not
  queued again; an attempt that landed no run is not repeated until its
  inputs change. The cap (`firmware_max_per_run/0`) counts waiting builds
  and those queued earlier the same day. Every run is its own row, so the
  replaced build keeps serving older locks.

  ## Bounds

  Hex is read once per closure member per run, a failure included, and a
  run stops at `budget_ms/0`, well under Lifeline's `rescue_after`, so a
  slow `repo.hex.pm` never makes it run twice at once. It runs on `:intake`,
  not the single `:maintenance` slot that signs the precompiled batch.

  `NCC_CLOSURE_DRIFT=0` switches the schedule off, `NCC_CLOSURE_DRIFT_MAX`
  sets the cap; `NCC_FIRMWARE_DRIFT=0` and `NCC_FIRMWARE_DRIFT_MAX` do the
  same for firmware. A `"manual"` run ignores the schedule switch; a
  `"dry_run"` one queues and writes nothing.
  """

  use Oban.Worker,
    queue: :intake,
    max_attempts: 2,
    unique: [period: :infinity, states: :incomplete]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Portal.Builders.Routing
  alias Portal.BulkRebuild
  alias Portal.Catalog.ClosureDrift
  alias Portal.Catalog.FirmwareDrift
  alias Portal.Catalog.FirmwareDrift.Attempts
  alias Portal.Catalog.Ingestion
  alias Portal.Catalog.SystemGroups
  alias Portal.Catalog.ToolchainBuild, as: ToolchainRow
  alias Portal.Catalog.ToolchainBuild.EarlierBuilds
  alias Portal.Precompiled.SystemAbi
  alias Portal.Repo
  alias Portal.Toolchains
  alias Portal.Toolchains.MemoryRouting
  alias Portal.Workers.ToolchainBuild

  @priority 3
  # Below a new release of a tracked package (7), above bulk sweeps (9).
  @firmware_priority 8
  @reason "closure_drift"
  @build_workers ~w(Portal.Workers.Build Portal.Workers.RemoteBuild)
  @incomplete ~w(available scheduled executing retryable)
  @lease_in_flight ~w(queued leased uploading)
  @outcomes %{enqueued: 0, pending: 0, failed: 0, unknown: 0}
  # Job args are shown in Oban Web.
  @changes_shown 10

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    if args["manual"] == true or enabled?() do
      with {:ok, summary} <- run(dry_run: args["dry_run"] == true) do
        record_summary(job, summary)
        {:ok, summary}
      end
    else
      :ok
    end
  end

  # Parked on the job row, as `UpdateCheck` does: Oban keeps and prunes it.
  defp record_summary(%Oban.Job{id: id, meta: meta}, summary) do
    merged = Map.merge(meta || %{}, Map.new(summary, fn {k, v} -> {Atom.to_string(k), v} end))
    Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [meta: merged])
    :ok
  end

  @doc """
  One run: judge the candidates and queue the drifted builds' rebuilds.
  Returns `{:ok, %{candidates, drifted, enqueued, pending, unknown}}`:
  builds judged, found drifted, newly queued, already queued (a unique
  conflict), and whose closure could not be read. While the firmware phase
  is on (`firmware_enabled?/0`) the summary also has `firmware`, the same
  counts for runs plus `targets`, the targets of the drifted runs. Option
  `:dry_run` judges without queueing or writing anything.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    dry_run? = Keyword.get(opts, :dry_run, false)

    toolchain_phase(
      [priority: @priority, reason: @reason, max: max_per_run(), dry_run: dry_run?],
      &put_firmware(&1, &2, &3, dry_run?, &4)
    )
  end

  @doc """
  The toolchain phase of a run for the builds that lock `dep` only, the
  release fast path's (`Portal.Workers.ReleaseFastPath`): the same judge,
  counting a build as drifted only when `dep` is among what moved, and the
  same kept build, with its own `:priority`, `:reason` and cap
  (`:max`), and no firmware phase. Returns the summary `run/1` does,
  without `firmware`, and with `capped: true` when it stopped at the cap
  with candidates left. Option `:dry_run` as for `run/1`. With `:release`,
  a version of `dep`, it judges nothing unless that is still `dep`'s newest
  stable, unretired release, and returns `{:ok, %{superseded: newest}}`:
  that newest release, older than `:release` when `:release` was retired,
  or nil when no stable release of `dep` is left.
  """
  @spec rebuild_dependents(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def rebuild_dependents(dep, opts) when is_binary(dep) do
    opts
    |> Keyword.take([:priority, :reason, :max, :dry_run, :release])
    |> Keyword.put(:dep, dep)
    |> toolchain_phase(fn summary, _index, _releases, _deadline -> summary end)
  end

  defp superseded(index, opts) do
    with release when is_binary(release) <- Keyword.get(opts, :release),
         newest when newest != release <- index |> Map.get(opts[:dep], %{}) |> Map.get(:newest) do
      {:superseded, newest}
    else
      _ -> :current
    end
  end

  defp toolchain_phase(opts, and_then) do
    dry_run? = Keyword.get(opts, :dry_run, false)
    deadline = System.monotonic_time(:millisecond) + budget_ms()

    with {:ok, registry} <- registry_source().snapshot(all_versions: true) do
      index = ClosureDrift.index(registry)

      case superseded(index, opts) do
        {:superseded, newest} -> {:ok, %{superseded: newest}}
        :current -> judge_phase(index, opts, deadline, dry_run?, and_then)
      end
    end
  end

  defp judge_phase(index, opts, deadline, dry_run?, and_then) do
    images = Map.new(Toolchains.images(), &{&1.toolchain, &1.image})
    builder_version = Toolchains.builder_version()

    candidates =
      ClosureDrift.candidates(index,
        builder_version: builder_version,
        toolchains: Map.keys(images),
        variants: ToolchainRow.optional_deps_variants() ++ Toolchains.world_variants(),
        limit: scan_limit(),
        dep: Keyword.get(opts, :dep)
      )

    queue_for = MemoryRouting.router(candidates |> Enum.map(& &1.package) |> Enum.uniq())
    {memo, releases} = memoized_releases(deadline)

    context = %{
      images: images,
      builder_version: builder_version,
      queue_for: queue_for,
      releases: releases,
      deadline: deadline,
      dep: Keyword.get(opts, :dep),
      priority: Keyword.fetch!(opts, :priority),
      reason: Keyword.fetch!(opts, :reason),
      max: Keyword.fetch!(opts, :max)
    }

    summary =
      try do
        candidates
        |> judge_all(index, context, dry_run?)
        |> log_summary()
        |> and_then.(index, releases, deadline)
      after
        Process.delete(memo)
      end

    {:ok, put_out_of_time(summary, deadline)}
  end

  defp judge_all(candidates, index, context, dry_run?) do
    max = context.max
    summary = %{candidates: length(candidates), drifted: 0, enqueued: 0, pending: 0, unknown: 0}

    Enum.reduce_while(candidates, summary, fn
      _candidate, %{enqueued: enqueued} = acc when enqueued >= max ->
        {:halt, Map.put(acc, :capped, true)}

      candidate, acc ->
        if out_of_time?(context.deadline),
          do: {:halt, acc},
          else: {:cont, judge(candidate, index, context, dry_run?, acc)}
    end)
  end

  defp out_of_time?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  defp put_out_of_time(summary, deadline) do
    if out_of_time?(deadline) do
      Logger.warning("Closure drift: stopped at its time budget of #{budget_ms()} ms")
      Map.put(summary, :out_of_time, true)
    else
      summary
    end
  end

  defp judge(candidate, index, context, dry_run?, acc) do
    case candidate |> ClosureDrift.drift(index, context.releases) |> moved(context.dep) do
      {:drift, changes} when dry_run? ->
        log_drift(candidate, changes)
        %{acc | drifted: acc.drifted + 1}

      {:drift, changes} ->
        log_drift(candidate, changes)
        outcome = rebuild(candidate, changes, context)
        Map.update!(%{acc | drifted: acc.drifted + 1}, outcome, &(&1 + 1))

      :current ->
        acc

      {:error, reason} ->
        Logger.info("Closure drift: #{describe(candidate)} not judged: #{inspect(reason)}")
        %{acc | unknown: acc.unknown + 1}
    end
  end

  # A build that drifted on another dependency is the daily run's to rebuild.
  defp moved({:drift, changes} = drift, dep) when is_binary(dep) do
    if Enum.any?(changes, &(&1["dep"] == dep)), do: drift, else: :current
  end

  defp moved(verdict, _dep), do: verdict

  defp log_drift(candidate, changes) do
    moved = Enum.map_join(changes, ", ", &"#{&1["dep"]} #{&1["from"]} -> #{&1["to"]}")
    Logger.info("Closure drift: #{describe(candidate)} drifted (#{moved})")
  end

  defp describe(%{targets: targets} = c),
    do: "#{c.package} #{c.version} (#{Enum.join(targets, ", ")})"

  defp describe(c),
    do: "#{c.package} #{c.version} (#{c.toolchain}, #{c.variant}, #{c.config_variant})"

  # Keep first: the rebuild may run on another node at once.
  defp rebuild(candidate, changes, context) do
    :ok = keep_build(candidate, context.builder_version)

    args = %{
      package: candidate.package,
      version: candidate.version,
      toolchain: candidate.toolchain,
      image: Map.fetch!(context.images, candidate.toolchain),
      builder_version: context.builder_version,
      variant: candidate.variant,
      config_variant: candidate.config_variant,
      reason: context.reason,
      drift: Enum.take(changes, @changes_shown)
    }

    opts = [priority: context.priority, queue: context.queue_for.(candidate.package)]

    case args |> ToolchainBuild.new(opts) |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        :pending

      {:ok, _job} ->
        :enqueued

      {:error, reason} ->
        Logger.error("Closure drift could not queue #{describe(candidate)}: #{inspect(reason)}")
        :unknown
    end
  end

  defp keep_build(candidate, builder_version) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        :ok =
          Ingestion.lock_toolchain_identity(%{
            package: candidate.package,
            version: candidate.version,
            toolchain: candidate.toolchain,
            builder_version: builder_version,
            variant: candidate.variant,
            config_variant: candidate.config_variant
          })

        row = Ash.get!(ToolchainRow, candidate.id, domain: Portal.Catalog)
        earlier = EarlierBuilds.keep(row)

        if earlier != List.wrap(row.earlier_builds) do
          row
          |> Ash.Changeset.for_update(:record_earlier_builds, %{earlier_builds: earlier})
          |> Ash.update!(domain: Portal.Catalog)
        end

        :ok
      end)

    :ok
  end

  defp log_summary(summary) do
    Logger.info(
      "Closure drift: #{summary.candidates} builds behind a release, #{summary.drifted} drifted, " <>
        "#{summary.enqueued} queued, #{summary.pending} already queued, #{summary.unknown} unread"
    )

    summary
  end

  defp put_firmware(summary, index, releases, dry_run?, deadline) do
    if firmware_enabled?() do
      firmware = firmware(index, releases, dry_run?, deadline)

      Logger.info(
        "Firmware drift: #{firmware.candidates} runs behind a release, #{firmware.drifted} " <>
          "drifted (#{firmware.targets} targets), #{firmware.enqueued} queued, " <>
          "#{firmware.pending} already on the way, " <>
          "#{firmware.failed} held after a rebuild that landed no run, #{firmware.unknown} unread, " <>
          "#{firmware.earlier} queued earlier against the cap"
      )

      Map.put(summary, :firmware, firmware)
    else
      summary
    end
  end

  defp firmware(index, releases, dry_run?, deadline) do
    earlier = if dry_run?, do: 0, else: firmware_spent()

    context = %{
      judge: {index, releases, SystemAbi.table()},
      worker_revision: Attempts.worker_revision(),
      dry_run?: dry_run?,
      max: max(firmware_max_per_run() - earlier, 0),
      page: firmware_scan_limit(),
      deadline: deadline
    }

    summary = Map.merge(%{candidates: 0, drifted: 0, targets: 0, earlier: earlier}, @outcomes)
    scan_firmware(nil, summary, context)
  end

  # Waiting drift builds hold back new ones rather than pile up. A remote
  # build's job finishes at its lease, so waiting leases count from attempts.
  defp firmware_spent do
    today = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")

    jobs =
      Repo.one(
        from(j in Oban.Job,
          where:
            j.worker in ^@build_workers and fragment("?->>'reason'", j.args) == ^@reason and
              fragment("?->>'scope'", j.args) == "targets" and
              (j.state in ^@incomplete or j.inserted_at >= ^today),
          select: count()
        )
      )

    jobs + Attempts.waiting_leases(DateTime.to_naive(today), @firmware_priority)
  end

  # A page can hold only current runs; the drifted ones below must be reached.
  defp scan_firmware(cursor, acc, context) do
    if out_of_time?(context.deadline),
      do: acc,
      else: scan_firmware_page(cursor, acc, context)
  end

  defp scan_firmware_page(cursor, acc, context) do
    {index, _releases, _systems} = context.judge

    page =
      FirmwareDrift.candidates(index,
        systems: BulkRebuild.targets(),
        limit: context.page,
        after: cursor
      )

    acc =
      Enum.reduce_while(
        page,
        %{acc | candidates: acc.candidates + length(page)},
        &judge_firmware_next(&1, &2, context)
      )

    if page == [] or length(page) < context.page or acc.enqueued >= context.max,
      do: acc,
      else: scan_firmware(page |> List.last() |> FirmwareDrift.cursor(), acc, context)
  end

  defp judge_firmware_next(run, acc, context) do
    if acc.enqueued >= context.max or out_of_time?(context.deadline),
      do: {:halt, acc},
      else: {:cont, judge_firmware(run, context, acc)}
  end

  defp judge_firmware(run, context, acc) do
    {index, releases, systems} = context.judge

    case FirmwareDrift.judge(run, index, releases, systems) do
      {:rebuild, targets, changes} ->
        log_drift(%{package: run.package, version: run.version, targets: targets}, changes)
        acc = %{acc | drifted: acc.drifted + 1, targets: acc.targets + length(targets)}
        fingerprint = Attempts.fingerprint(targets, changes, context.worker_revision)

        if context.dry_run?,
          do: acc,
          else:
            Map.update!(
              acc,
              rebuild_firmware(run, {targets, releases}, changes, fingerprint),
              &(&1 + 1)
            )

      :current ->
        acc

      {:error, reason} ->
        Logger.info(
          "Firmware drift: #{run.package} #{run.version} not judged: #{inspect(reason)}"
        )

        %{acc | unknown: acc.unknown + 1}
    end
  end

  # The unique window is a minute, but a build may wait for days: a build of
  # the package already on the way is what dedupes it.
  defp rebuild_firmware(run, {targets, releases}, changes, fingerprint) do
    cond do
      firmware_pending?(run.package) -> :pending
      Attempts.failed?(run.run_id, fingerprint) -> :failed
      true -> queue_firmware(run, {targets, releases}, changes, fingerprint)
    end
  end

  # One lock holds one `nerves_system_br`, so one build per group.
  defp queue_firmware(run, {targets, releases}, changes, fingerprint) do
    statuses =
      for group <- SystemGroups.split(targets, releases),
          do: queue_group(run, group, changes)

    if :enqueued in statuses do
      :ok = Attempts.record(run, targets, fingerprint)
      :enqueued
    else
      if :pending in statuses, do: :pending, else: :unknown
    end
  end

  defp queue_group(run, targets, changes) do
    args = %{
      package: run.package,
      version: run.version,
      force: true,
      scope: "targets",
      systems: targets,
      reason: @reason,
      drift: Enum.take(changes, @changes_shown)
    }

    case args |> Routing.build_job(priority: @firmware_priority) |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        :pending

      {:ok, _job} ->
        :enqueued

      {:error, reason} ->
        Logger.error(
          "Firmware drift could not queue #{run.package} #{run.version}: #{inspect(reason)}"
        )

        :unknown
    end
  end

  defp firmware_pending?(package) do
    Repo.exists?(
      from(j in Oban.Job,
        where:
          j.worker in ^@build_workers and j.state in ^@incomplete and
            fragment("?->>'package'", j.args) == ^package
      )
    ) or
      Repo.exists?(
        from(l in "builder_leases",
          where: l.package == ^package and l.state in ^@lease_in_flight
        )
      )
  end

  defp memoized_releases(deadline) do
    memo = {__MODULE__, :releases, make_ref()}
    Process.put(memo, %{})

    {memo, &memoized_release(memo, &1, deadline)}
  end

  defp memoized_release(memo, name, deadline) do
    case Map.fetch(Process.get(memo), name) do
      {:ok, answer} ->
        answer

      :error ->
        if out_of_time?(deadline),
          do: {:error, :out_of_time},
          else: read_releases(memo, name)
    end
  end

  defp read_releases(memo, name) do
    answer = hex_deps().releases(name, receive_timeout: 15_000, retry: false)
    Process.put(memo, Map.put(Process.get(memo), name, answer))
    answer
  end

  @doc "Whether the scheduled run is switched on (`NCC_CLOSURE_DRIFT`)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true) == true

  @doc "At most this many rebuilds per run (`NCC_CLOSURE_DRIFT_MAX`), one run a day."
  @spec max_per_run() :: non_neg_integer()
  def max_per_run, do: Keyword.get(config(), :max_per_run, 500)

  defp scan_limit, do: Keyword.get(config(), :scan_limit, 5_000)

  @doc """
  How long a run may judge, read Hex and queue, in milliseconds; past it a
  run stops and the next one picks up the rest. Well under
  `Oban.Plugins.Lifeline`'s `rescue_after`, so the run is never rescued and
  run a second time while it is still working.
  """
  @spec budget_ms() :: non_neg_integer()
  def budget_ms, do: Keyword.get(config(), :budget_ms, :timer.minutes(60))

  @doc "Whether a run also rebuilds drifted firmware targets (`NCC_FIRMWARE_DRIFT`)."
  @spec firmware_enabled?() :: boolean()
  def firmware_enabled?, do: Keyword.get(config(), :firmware, true) == true

  @doc """
  At most this many firmware drift rebuilds waiting or queued the same UTC
  day, across runs (`NCC_FIRMWARE_DRIFT_MAX`). A run counts once against it
  while it is judged, but its targets are queued as one Build per group of
  systems whose newest releases want the same `nerves_system_br`
  (`Portal.Catalog.SystemGroups`), two at most with the current systems, and the
  next run counts those jobs one by one (`firmware_spent/0`). So one run of
  this worker may queue up to that many Build jobs per counted run.
  """
  @spec firmware_max_per_run() :: non_neg_integer()
  def firmware_max_per_run, do: Keyword.get(config(), :firmware_max_per_run, 25)

  defp firmware_scan_limit, do: Keyword.get(config(), :firmware_scan_limit, 1_000)

  defp config, do: Application.get_env(:portal, __MODULE__, [])

  defp registry_source,
    do: Application.get_env(:portal, :hex_registry_source, Portal.HexRegistry)

  defp hex_deps, do: Application.get_env(:portal, :hex_deps, Portal.HexDeps)
end
