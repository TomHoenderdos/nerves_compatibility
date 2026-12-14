defmodule Portal.Workers.Build do
  @moduledoc """
  Oban worker (queue `:builds`) that builds one package against the Nerves
  systems and hands the result to `Portal.Workers.Ingest`.

  Steps:
    1. Dedupe — skip if a `Run` already exists for (package, version, image_digest),
       unless the job carries `"force" => true`.
    2. Run the build via `Portal.Builder.build/2`.
    3. Map the worker/runner exit code to an outcome (see `classify/1`).
    4. On success, promote the build cache candidates the build reported
       (`Portal.BuildCache.Promotion`) and the Hex tarballs it downloaded
       (`Portal.HexCache`), and queue a Nerves cache warm for its
       allowlisted misses (`Portal.NervesCache.request_warm/3`), all
       best-effort, then enqueue `Portal.Workers.Ingest` with this job's own
       `package` and `version`, which the ingest checks the result against,
       and leave the scratch dir in place for it to read.
    5. Update the linked `ScanRequest` status (rejected / error; `built` is the
       ingest job's to set).
    6. Broadcast progress to `"request:<scan_request_id>"` over `Portal.PubSub`.

  The Catalog write deliberately does not happen here. A retry of this job costs
  a full multi-target firmware rebuild, and a database-side failure is not a
  reason to pay it.

  Exit-code contract:

      worker   0  -> success → ingest
      worker  11  -> policy (git/path dep) → cancel, request rejected, no retry
      worker  10  -> internal → retry (Oban backoff)
      host    20  -> host/Docker invocation error → retry
      host    21  -> container non-zero → retry; on exhaustion request error
      (runner) wall-clock timeout → error run recorded, request built, no retry
      (pre-check) unknown package → cancel, request rejected
  """

  use Oban.Worker,
    queue: :builds,
    max_attempts: 3,
    # Containment: an omitted `force` still matches a forced job. `scope` and
    # `systems` are keys so an argus-only pass is not coalesced into a targets
    # pass. Neither worker nor queue is a field: Routing may send the same
    # request to `Portal.Workers.RemoteBuild`, and it must still get one job.
    unique: [
      period: 60,
      fields: [:args],
      keys: [:package, :version, :image_digest, :force, :scan_request_id, :scope, :systems]
    ]

  require Ash.Query
  require Logger

  import Ecto.Query, only: [from: 2]

  alias Portal.BuildCache.Promotion
  alias Portal.Builder
  alias Portal.Builder.AutoPause
  alias Portal.BulkRebuild
  alias Portal.Catalog.BuildTimeout
  alias Portal.Catalog.LatestRun
  alias Portal.Catalog.LogSanitizer
  alias Portal.Catalog.Run
  alias Portal.Catalog.RunMemory
  alias Portal.Catalog.ToolingSkip
  alias Portal.HexCache
  alias Portal.NervesCache
  alias Portal.NodeQueue
  alias Portal.Repo
  alias Portal.Workers.{Ingest, OomRetry, Progress}

  @attempt_key {__MODULE__, :attempt}
  @queue_key {__MODULE__, :queue}

  @impl Oban.Worker
  def perform(
        %Oban.Job{meta: meta, args: args, attempt: attempt, max_attempts: max_attempts} = job
      ) do
    Process.put(@attempt_key, {job.id, attempt, job.attempted_by})
    Process.put(@queue_key, job.queue)
    do_perform(args, attempt, max_attempts, meta["sweep_id"], oom_overrides(job))
  end

  # After an OOM kill (exit 137), build one target at a time: two targets at
  # once double the demand of exactly the packages that run out.
  defp oom_overrides(job) do
    if OomRetry.oom_retry?(job),
      do: %{build_concurrency: 1, memory: Builder.memory_for(%{mode: nil})},
      else: %{}
  end

  defp log_oom_retry(overrides, _package, _version) when overrides == %{}, do: :ok

  defp log_oom_retry(_overrides, package, version),
    do: Logger.info("Retrying #{package} #{version} after exit 137 with one target at a time")

  # A build can return hours late, after Lifeline rescued its job and another
  # attempt settled it; it must not write then. Checked by attempt number too:
  # Lifeline keeps `attempted_by` (as `Portal.Oban.OwnedAckEngine`).
  defp stale_attempt? do
    case Process.get(@attempt_key) do
      {id, attempt, attempted_by} when is_integer(id) and is_list(attempted_by) ->
        not Repo.exists?(
          from(j in Oban.Job,
            where:
              j.id == ^id and j.state == "executing" and j.attempt == ^attempt and
                j.attempted_by == ^attempted_by
          )
        )

      _ ->
        false
    end
  end

  # `sweep_id` is only handed on to the `Ingest` job; telemetry announces it.
  defp do_perform(args, attempt, max_attempts, sweep_id, overrides) do
    package = args["package"]
    version = args["version"]
    image_digest = args["image_digest"] || Builder.docker_image() |> Builder.image_digest()
    scan_request_id = args["scan_request_id"]

    # The dedup is blind to status, so a sweep never rebuilds what it built.
    # `force` bypasses it; only admin paths, `Portal.LogBackfill` and the
    # capped `Portal.Reports.Requeue` set it. Nothing else public may: a
    # visitor could spend firmware builds on results we already have.
    force = args["force"] == true

    run_id = run_id(package, version)
    Progress.broadcast(scan_request_id, :building, %{package: package, version: version})

    cond do
      ToolingSkip.tooling?(package) ->
        record_tooling_skip(package, version, scan_request_id, attempt, max_attempts)

      superseded_drift?(args) ->
        Logger.info(
          "Build of #{package} #{version}: a drift rebuild of a version no longer the latest tested; dropped"
        )

        {:cancel, :superseded}

      not force and run_exists?(package, version, image_digest) ->
        Logger.info("Build dedup: run already exists for #{package} #{version}")
        Progress.mark(scan_request_id, :built)
        Progress.broadcast(scan_request_id, :done, %{deduped: true})
        :ok

      true ->
        ctx =
          {package, version, image_digest, scan_request_id, run_id, attempt, max_attempts,
           sweep_id}

        with_crash_cleanup(scan_request_id, run_id, attempt, max_attempts, fn ->
          do_build(ctx, args, overrides)
        end)
    end
  end

  # Ahead of the dedup and regardless of `force`: no rebuild of a system or
  # toolchain can say anything new.
  defp record_tooling_skip(package, version, scan_request_id, attempt, max_attempts) do
    case ToolingSkip.record(package, version, scan_request_id) do
      {:ok, run} ->
        Progress.mark(scan_request_id, :built, run_id: run.id)
        Progress.broadcast(scan_request_id, :done, %{run_id: run.id, status: run.overall_status})
        :ok

      {:error, reason} ->
        message = "tooling skip failed: #{inspect(reason)}"
        on_retry_or_exhaust(scan_request_id, attempt, max_attempts, message, nil)
        {:error, reason}
    end
  end

  defp do_build(ctx, args, overrides) do
    {package, version, image_digest, _scan_request_id, run_id, attempt, _max, _sweep_id} = ctx

    log_oom_retry(overrides, package, version)

    settings = Portal.Settings.get()
    scope = scope_args(package, version, args)

    build_args =
      %{
        package: package,
        version: version,
        run_id: run_id,
        image_digest: image_digest,
        argus: Portal.Settings.worker_argus(settings),
        deterministic: Portal.Deterministic.enabled?()
      }
      |> Map.merge(scope)
      |> Map.merge(firmware_world(scope, settings))
      |> Map.merge(overrides)

    started_at = DateTime.utc_now()
    result = builder().build(build_args)

    meta =
      overrides
      |> Map.take([:build_concurrency])
      |> Map.merge(%{attempt: attempt, started_at: started_at})

    RunMemory.record(:firmware, build_args, result, meta)

    case if(stale_attempt?(), do: :stale_attempt, else: result) do
      :stale_attempt ->
        Logger.warning(
          "Build of #{package} #{version} returned after its job was rescued and taken over; " <>
            "recording nothing: #{inspect(result, limit: 5)}"
        )

        Builder.cleanup(run_id)
        {:cancel, :stale_attempt}

      {:ok, %{exit_code: exit_code} = build} ->
        build = Map.put(build, :firmware_world, firmware_world_name(build_args))
        handle_outcome(classify(exit_code), build, ctx)

      {:error, {:insufficient_disk, free, needed}} ->
        # A full disk usually frees up when other builds finish; failing would
        # mark every queued request `:error` for a host condition.
        Logger.error(
          "Build deferred for #{package} #{version}: " <>
            "#{gb(free)} GB free, need #{gb(needed)} GB"
        )

        defer(run_id, {:disk, nil})

      {:error, :scratch_noexec} ->
        # A host misconfiguration, not a package failure: defer, not fail.
        Logger.error(
          "Scratch root cannot execute files (noexec?); refusing to build #{package} #{version}"
        )

        defer(run_id, :scratch_exec)

      {:error, :egress_filter_missing} ->
        # Building would put the private network in reach of package code.
        Logger.error(
          "Build egress filter missing on this host; refusing to build #{package} #{version}"
        )

        defer(run_id, :egress)

      {:error, :build_memory_limit_missing} ->
        Logger.error(
          "No build memory limit on this host; refusing to build #{package} #{version}"
        )

        defer(run_id, :memory_limit)

      {:error, reason} ->
        handle_error(reason, ctx, build_args, started_at)
    end
  end

  # A host refusal: the request stays `:queued`, and this node leaves the
  # queue until the check passes again (`Portal.Builder.AutoPause`), so the
  # job, snoozed briefly, goes to a node that can build it.
  defp defer(run_id, check) do
    Builder.cleanup(run_id)
    AutoPause.defer(Process.get(@queue_key), check)
  end

  defp handle_error({:build_timeout, seconds, _container}, ctx, build_args, started_at),
    do: record_timeout(ctx, build_args, started_at, seconds)

  defp handle_error(reason, ctx, _build_args, _started_at) do
    {package, version, _digest, scan_request_id, run_id, attempt, max_attempts, _sweep_id} = ctx
    Logger.error("Builder failed for #{package} #{version}: #{inspect(reason)}")

    # Read before cleanup: the requester's only view of why.
    error_log = excerpt_from_file(Builder.runner_log_path(run_id))

    # No ingest job will read this scratch dir, so this branch owns it.
    Builder.cleanup(run_id)

    on_retry_or_exhaust(
      scan_request_id,
      attempt,
      max_attempts,
      "builder error: #{inspect(reason)}",
      error_log
    )

    {:error, reason}
  end

  # A wall-clock timeout is a result, recorded once and never retried: a
  # package that cannot finish inside the limit never will. A failed record
  # does not retry either, since that would rebuild.
  defp record_timeout(ctx, build_args, started_at, seconds) do
    {package, version, image_digest, scan_request_id, run_id, _attempt, _max, _sweep_id} = ctx
    Logger.warning("Build of #{package} #{version} exceeded the #{seconds}s wall clock")

    case timeout_systems(build_args) do
      :argus_only ->
        Builder.cleanup(run_id)
        close_on_version_run(package, version, scan_request_id)

      {scope, systems} ->
        attrs = %{
          package: package,
          version: version,
          run_id: run_id,
          image_digest: image_digest,
          seconds: seconds,
          started_at: started_at,
          finished_at: DateTime.utc_now(),
          output_dir: Builder.output_dir(run_id),
          systems: systems,
          scope: scope,
          scan_request_id: scan_request_id,
          arch: Compatibility.Arch.current(),
          runner_excerpt: excerpt_from_file(Builder.runner_log_path(run_id))
        }

        recorded = safe_record(attrs)
        Builder.cleanup(run_id)
        finish_timeout(recorded, package, version, scan_request_id, seconds)
    end
  end

  # Re-raised, a failure would reach Oban as a retry, which rebuilds.
  defp safe_record(attrs) do
    timeout_recorder().record(attrs)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp finish_timeout({:ok, run}, _package, _version, scan_request_id, _seconds) do
    Progress.mark(scan_request_id, :built, run_id: run.id)
    Progress.broadcast(scan_request_id, :done, %{run_id: run.id, status: run.overall_status})
    :ok
  end

  defp finish_timeout({:error, reason}, package, version, scan_request_id, seconds) do
    message = "build timed out after #{seconds}s; recording it failed: #{inspect(reason)}"
    Logger.error("#{package} #{version}: #{message}")
    Progress.mark(scan_request_id, :error, error_reason: message)
    Progress.broadcast(scan_request_id, :error, %{reason: message})
    {:cancel, message}
  end

  defp close_on_version_run(package, version, scan_request_id) do
    case version_run(package, version) do
      %{id: id, overall_status: status} ->
        Progress.mark(scan_request_id, :built, run_id: id)

        Progress.broadcast(scan_request_id, :done, %{
          run_id: id,
          status: String.to_existing_atom(status)
        })

      nil ->
        Progress.mark(scan_request_id, :built)
        Progress.broadcast(scan_request_id, :done, %{deduped: true})
    end

    :ok
  end

  defp timeout_systems(%{mode: "argus_only"}), do: :argus_only
  defp timeout_systems(%{systems_filter: [_ | _] = systems}), do: {"targets", systems}
  defp timeout_systems(_build_args), do: {nil, BulkRebuild.targets()}

  defp handle_outcome(:ingest, build, ctx) do
    {package, version, image_digest, scan_request_id, run_id, attempt, max, sweep_id} = ctx

    case build.result do
      nil ->
        error_log = excerpt_from(build.log)
        Builder.cleanup(run_id)
        on_retry_or_exhaust(scan_request_id, attempt, max, "missing result.json", error_log)
        {:error, :missing_result_json}

      result ->
        promote_cache(result, run_id, image_digest, package, version)
        promote_hex_cache(result, run_id, package, version)
        request_nerves_warm(result, image_digest, package, version)

        # No cleanup: the ingest job reads the scratch dir and removes it.
        enqueue_ingest(package, version, run_id, image_digest, {scan_request_id, sweep_id},
          firmware_world: build.firmware_world
        )
    end
  end

  defp handle_outcome({:reject, reason}, _build, ctx) do
    {_package, _version, _digest, scan_request_id, run_id, _attempt, _max, _sweep_id} = ctx
    Builder.cleanup(run_id)
    Progress.mark(scan_request_id, :rejected, error_reason: reason)
    Progress.broadcast(scan_request_id, :rejected, %{reason: reason})
    {:cancel, reason}
  end

  defp handle_outcome(:retry, build, ctx) do
    {package, version, _digest, scan_request_id, run_id, attempt, max, _sweep_id} = ctx
    reason = "worker/runner exit #{build.exit_code}"
    Logger.warning("Build retry for #{package} #{version}: #{reason}")
    error_log = excerpt_from(build.log)
    Builder.cleanup(run_id)
    on_retry_or_exhaust(scan_request_id, attempt, max, reason, error_log)
    {:error, reason}
  end

  # Before ingest, which consumes the scratch dir. Best-effort: the cache is an
  # optimisation and must not cost the build its result.
  defp promote_cache(result, run_id, image_digest, package, version) do
    safely("build cache promotion", fn ->
      %{promoted: _promoted, refused: refused} =
        Promotion.promote(
          result,
          Builder.output_dir(run_id),
          Builder.build_cache_slug_dir(image_digest),
          package,
          version,
          image: Builder.worker_image_ref(image_digest)
        )

      if refused > 0,
        do:
          Logger.warning("Refused #{refused} build cache candidate(s) from #{package} #{version}")
    end)
  end

  defp promote_hex_cache(result, run_id, package, version) do
    safely("Hex cache promotion", fn ->
      case HexCache.promote(result, run_id) do
        %{promoted: 0, refused: 0} ->
          :ok

        %{promoted: promoted, refused: refused, skipped: skipped} ->
          Logger.info(
            "Hex cache after #{package} #{version}: promoted #{promoted}, " <>
              "refused #{refused}, skipped #{skipped}"
          )
      end
    end)
  end

  defp request_nerves_warm(result, image_digest, package, version) do
    safely("nerves cache warm request", fn ->
      case NervesCache.request_warm(result, image_digest) do
        {:ok, []} ->
          :ok

        {:ok, :already_queued} ->
          Logger.info(
            "Nerves cache warm after #{package} #{version} was already queued by another run"
          )

        {:ok, pairs} ->
          Logger.info(
            "Queued a Nerves cache warm of " <>
              Enum.map_join(pairs, ", ", &"#{&1["name"]} #{&1["version"]}") <>
              " after #{package} #{version}"
          )

        {:error, reason} ->
          Logger.warning(
            "Could not queue a Nerves cache warm after #{package} #{version}: #{inspect(reason)}"
          )
      end
    end)
  end

  # `announce_sweep`, not `sweep_id`: a sweep cancel would otherwise take a
  # pending ingest and lose a finished build. `package`/`version` are what this
  # job was queued for; ingest checks the result against them.
  defp enqueue_ingest(package, version, run_id, image_digest, {scan_request_id, sweep_id}, opts) do
    args =
      %{
        "run_id" => run_id,
        "image_digest" => image_digest,
        "package" => package,
        "version" => version,
        "arch" => Compatibility.Arch.current()
      }
      |> maybe_put("scan_request_id", scan_request_id)
      |> maybe_put("firmware_world", Keyword.get(opts, :firmware_world))

    meta = if sweep_id, do: %{announce_sweep: sweep_id}, else: %{}

    # This node's own queue: the scratch dir is on this disk.
    case args |> Ingest.new(queue: NodeQueue.name(), meta: meta) |> Oban.insert() do
      {:ok, _job} ->
        # Nothing may raise now: crash cleanup would delete the scratch dir the
        # ingest job owns.
        safely("ingesting broadcast", fn ->
          Progress.broadcast(scan_request_id, :ingesting, %{run_id: run_id})
        end)

        :ok

      {:error, reason} ->
        Logger.error("Could not enqueue ingest for #{run_id}: #{inspect(reason)}")
        Builder.cleanup(run_id)
        {:error, reason}
    end
  end

  defp firmware_world(%{mode: nil}, settings) do
    case Portal.Settings.worker_firmware_world(settings) do
      nil -> %{}
      world -> %{firmware_world: world}
    end
  end

  defp firmware_world(_scope, _settings), do: %{}

  defp firmware_world_name(%{firmware_world: %{"name" => name}}), do: name
  defp firmware_world_name(_build_args), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc false
  # A partial scope needs a run of the same version to carry the other
  # systems from; anything else builds in full. So does a targets scope with
  # a system the worker does not build: its filter would match nothing.
  @spec scope_args(String.t(), String.t(), map()) :: %{
          systems_filter: [String.t()] | nil,
          mode: String.t() | nil
        }
  def scope_args(package, version, args) do
    case {args["scope"], args["systems"]} do
      {"argus_only", _systems} ->
        if version_run(package, version),
          do: %{systems_filter: nil, mode: "argus_only"},
          else: full_scope()

      {"targets", [_ | _] = systems} ->
        if version_run(package, version),
          do: targets_scope(package, version, systems),
          else: full_scope()

      _ ->
        full_scope()
    end
  end

  defp full_scope, do: %{systems_filter: nil, mode: nil}

  defp targets_scope(package, version, systems) do
    case systems -- BulkRebuild.targets() do
      [] ->
        %{systems_filter: systems, mode: nil}

      unknown ->
        Logger.warning(
          "Build of #{package} #{version}: unknown systems #{inspect(unknown)}, building all"
        )

        %{systems_filter: nil, mode: nil}
    end
  end

  defp version_run(package, version) do
    Repo.one(
      from([r] in LatestRun.of_version(package, version),
        select: %{id: type(r.id, Ecto.UUID), overall_status: r.overall_status}
      )
    )
  end

  @doc """
  Whether `args` are a targets rebuild that `Portal.Workers.ClosureDrift`
  queued (`reason` `"closure_drift"`) of a version that is no longer the
  package's latest tested one (`latest_version_tested/1`). Such a job waits
  at a low priority, behind the build of a new release, and `ClosureDrift`
  only judges the latest run of a package's newest release: the next drift
  run judges the new release's run, and rebuilding the old one's targets
  would spend a firmware build on a version nothing asked about.
  """
  @spec superseded_drift?(map()) :: boolean()
  def superseded_drift?(%{
        "reason" => "closure_drift",
        "scope" => "targets",
        "package" => package,
        "version" => version
      }),
      do: latest_version_tested(package) != version

  def superseded_drift?(_args), do: false

  @doc """
  The version of the package's latest run (`Portal.Catalog.LatestRun`): the
  newest run of its latest version, the run the pages, badge and API show.
  `nil` when the package has no run.
  """
  @spec latest_version_tested(String.t()) :: String.t() | nil
  def latest_version_tested(package) do
    Repo.one(
      from([r, p] in LatestRun.query(), where: p.name == ^package, select: r.version_tested)
    )
  end

  @doc """
  Map a worker/runner exit code to an outcome:

    * `:ingest` — success (worker exit 0)
    * `{:reject, reason}` — permanent policy rejection (worker exit 11)
    * `:retry` — transient failure worth retrying (worker 10, runner 20/21, other)
  """
  @spec classify(non_neg_integer()) :: :ingest | {:reject, String.t()} | :retry
  def classify(0), do: :ingest
  def classify(11), do: {:reject, "non-Hex dep"}
  def classify(10), do: :retry
  def classify(20), do: :retry
  def classify(21), do: :retry
  def classify(_other), do: :retry

  defp on_retry_or_exhaust(scan_request_id, attempt, max_attempts, reason, error_log) do
    if attempt >= max_attempts do
      Progress.mark(scan_request_id, :error, error_reason: reason, error_log: error_log)
      Progress.broadcast(scan_request_id, :error, %{reason: reason})
    end

    :ok
  end

  # `nil`, not `""`, so the request page shows no empty box.
  defp excerpt_from(raw) when is_binary(raw) and raw != "" do
    LogSanitizer.runner_excerpt(raw)
  end

  defp excerpt_from(_raw), do: nil

  # Tail only: on the crash path the disk is often full.
  defp excerpt_from_file(path) do
    case LogSanitizer.runner_excerpt_file(path) do
      {:ok, ""} -> nil
      {:ok, excerpt} -> excerpt
      {:error, _reason} -> nil
    end
  end

  # An exception skips every cleanup path above, leaking the scratch dir and
  # stranding the request; leaked dirs fill the disk and cause more crashes.
  # Clean up, then re-raise so Oban sees the real exception.
  defp with_crash_cleanup(scan_request_id, run_id, attempt, max_attempts, fun) do
    fun.()
  rescue
    exception ->
      crash_cleanup(scan_request_id, run_id, attempt, max_attempts, Exception.message(exception))
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      crash_cleanup(scan_request_id, run_id, attempt, max_attempts, "#{kind} #{inspect(reason)}")
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp crash_cleanup(scan_request_id, run_id, attempt, max_attempts, reason) do
    Logger.error("Build crashed for run #{run_id}: #{reason}")

    error_log =
      try do
        excerpt_from_file(Builder.runner_log_path(run_id))
      rescue
        _ -> nil
      end

    # Best-effort: raising here would replace the real error.
    safely("scratch cleanup", fn -> Builder.cleanup(run_id) end)

    safely("request status", fn ->
      on_retry_or_exhaust(
        scan_request_id,
        attempt,
        max_attempts,
        "build crashed: #{reason}",
        error_log
      )
    end)

    :ok
  end

  defp safely(label, fun) do
    fun.()
    :ok
  rescue
    exception -> Logger.error("#{label} failed: #{Exception.message(exception)}")
  catch
    kind, reason -> Logger.error("#{label} failed: #{kind} #{inspect(reason)}")
  end

  defp run_exists?(package, version, image_digest) do
    require Ash.Query

    Run
    |> Ash.Query.filter(
      version_tested == ^version and image_digest == ^image_digest and package.name == ^package
    )
    |> Ash.read!(domain: Portal.Catalog)
    |> Enum.any?()
  end

  defp run_id(package, version) do
    ts = System.system_time(:millisecond)
    "#{package}-#{version}-#{ts}"
  end

  # Snoozes raise `attempt`, and the quartic default backoff would reach days.
  @impl Oban.Worker
  def backoff(%Oban.Job{} = job) do
    job |> Oban.Worker.backoff() |> min(3600)
  end

  defp gb(bytes), do: Float.round(bytes / 1024 / 1024 / 1024, 1)

  defp builder, do: Application.get_env(:portal, :build_runner, Builder)

  defp timeout_recorder, do: Application.get_env(:portal, :build_timeout_recorder, BuildTimeout)
end
