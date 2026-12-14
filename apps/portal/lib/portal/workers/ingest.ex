defmodule Portal.Workers.Ingest do
  @moduledoc """
  Oban worker that turns one finished build's `result.json` into Catalog rows,
  on this node's own queue (`Portal.NodeQueue`) for a local build and on
  `:remote` for a remote one.

  It is split from `Portal.Workers.Build` because an ingest failure (a busy
  database, a constraint, the blob store) must never cost a rebuild. The
  run's scratch dir is the handoff: `Build` leaves it in place, this worker
  reads it (`Portal.Builder.load_run/1`) and removes it once the rows are
  committed or the last attempt is spent.

  A remote build (`source: "remote"`, `lease_id`, `builder_id`) reads the
  lease's upload dir on the web host (`Portal.Builders.Upload`) and records
  its `builder_id`. A missing upload, a revoked builder or a last failed
  attempt fails the lease. A request deleted while the build ran leaves the
  run unlinked instead of failing it. Toolchain, pinned and host-native
  builds (`kind:`) go to their own `Portal.Catalog.Ingestion` entry points
  and write no `Run`.

  ## The job's identity

  Ingest checks the result against the job it was enqueued for: `package`
  and `version`, and for a toolchain build also `toolchain`, `variant` and
  `config_variant`; for a remote build the lease's `package` and `version`.
  `result.json` must name the same; the rows are then written under the
  job's identity, never the result's. A toolchain job without `variant` is a
  `with` build and without `config_variant` a `"default"` one; an unknown
  value is no identity.

  The identity is required on every path. A job whose result names something
  else, or that carries no identity, is refused: nothing is recorded, a
  `security:` line naming both sides is logged, the request is errored, the
  output is dropped (a remote lease is failed) and the job is cancelled,
  since a retry would read the same result. Resuming an already committed
  run reads no `result.json` and needs no identity.
  """

  # No `queue:`: `new/2` defaults to this node's own queue, where the scratch
  # dir is.
  use Oban.Worker,
    max_attempts: 5,
    unique: [keys: [:run_id]]

  require Logger

  alias Portal.Builder
  alias Portal.Builders.{Leases, Upload}
  alias Portal.Catalog.Ingestion
  alias Portal.NodeQueue
  alias Portal.Workers.PackageMeta
  alias Portal.Workers.Progress

  @impl Oban.Worker
  def new(args, opts) when is_map(args) and is_list(opts),
    do: super(args, Keyword.put_new_lazy(opts, :queue, &NodeQueue.name/0))

  @doc """
  The queues a builder deploy pauses and drains on `node` before restarting it
  (`ops/builder-deploy.sh`): the builds, the node's own queue
  (`Portal.NodeQueue`), where a build that finishes while draining puts its
  ingest, and the node's Nerves cache warm queue (`Portal.Workers.WarmNerves`), the
  `system_abi` queue (`Portal.Workers.SystemAbiRun`) when the node runs
  builds, and the
  `toolchain` and `toolchain_big` queues (`Portal.Workers.ToolchainBuild`)
  each when the node runs it.

  The toolchain queues are conditional because the deploy refuses to go ahead
  when a listed queue has no producer on the node (`Oban.check_queue/1` finds
  none), and a build host only runs it once its `OBAN_QUEUES` names it.
  """
  @spec builder_queues(node(), keyword() | false | nil) :: [String.t()]
  def builder_queues(node \\ node(), queues \\ configured_queues()) do
    [
      "builds",
      NodeQueue.name(node),
      Portal.Workers.WarmNerves.local_queue(node)
    ] ++
      if(NodeQueue.build_node?(queues), do: ["system_abi"], else: []) ++
      if(runs_queue?(queues, :toolchain), do: ["toolchain"], else: []) ++
      if(runs_queue?(queues, :toolchain_big), do: ["toolchain_big"], else: []) ++
      host_native_queues(queues)
  end

  defp host_native_queues(queues) when is_list(queues) do
    with queue when is_binary(queue) <- Portal.HostNative.local_queue(),
         {name, _limit} <- Enum.find(queues, fn {key, _} -> to_string(key) == queue end),
         true <- runs_queue?(queues, name) do
      [queue]
    else
      _ -> []
    end
  end

  defp host_native_queues(_queues), do: []

  defp configured_queues, do: :portal |> Application.get_env(Oban, []) |> Keyword.get(:queues)

  defp runs_queue?(queues, name) when is_list(queues) do
    case Keyword.get(queues, name, 0) do
      limit when is_integer(limit) -> limit > 0
      # Oban also takes a keyword of queue options, e.g. `[limit: 1]`.
      opts when is_list(opts) -> Keyword.get(opts, :limit, 0) > 0
      _ -> false
    end
  end

  defp runs_queue?(_queues, _name), do: false

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"kind" => "toolchain"} = args} = job) do
    run_id = args["run_id"]

    case builder().load_run(run_id) do
      {:ok, build} ->
        case toolchain_identity(args) do
          nil -> refuse_unidentified(%{kind: :local}, run_id, nil, build.result)
          identity -> ingest_toolchain(build, args, identity, job)
        end

      {:error, reason} ->
        Logger.error("Ingest found no toolchain build output for #{run_id}: #{inspect(reason)}")
        {:cancel, "build output missing: #{inspect(reason)}"}
    end
  end

  def perform(%Oban.Job{args: %{"kind" => "pinned"} = args} = job) do
    run_id = args["run_id"]

    case builder().load_run(run_id) do
      {:ok, build} ->
        ingest_pinned(build, args, job)

      {:error, reason} ->
        Logger.error("Ingest found no pinned build output for #{run_id}: #{inspect(reason)}")
        {:cancel, "build output missing: #{inspect(reason)}"}
    end
  end

  def perform(%Oban.Job{args: %{"kind" => "host_native"} = args} = job) do
    run_id = args["run_id"]

    case builder().load_run(run_id) do
      {:ok, build} ->
        ingest_host_native(build, args, job)

      {:error, reason} ->
        Logger.error("Ingest found no host-native build output for #{run_id}: #{inspect(reason)}")
        {:cancel, "build output missing: #{inspect(reason)}"}
    end
  end

  def perform(%Oban.Job{args: args, attempt: attempt, max_attempts: max_attempts}) do
    run_id = args["run_id"]
    image_digest = args["image_digest"]
    source = source(args)
    scan_request_id = live_request_id(source, args["scan_request_id"])

    with {:ok, run} <- Portal.Catalog.committed_run(run_id) do
      case run do
        nil ->
          ingest_unless_revoked(
            source,
            run_id,
            image_digest,
            scan_request_id,
            attempt,
            max_attempts
          )

        run ->
          complete(source, run, scan_request_id, run.package.name)
      end
    end
  end

  defp source(%{"source" => "remote", "lease_id" => lease_id} = args),
    do: %{
      kind: :remote,
      lease_id: lease_id,
      builder_id: args["builder_id"],
      arch: args["arch"],
      firmware_world: args["firmware_world"],
      identity: Upload.lease_identity(lease_id)
    }

  # A local ingest runs on its build's node, so this node's arch is the build's.
  defp source(args),
    do: %{
      kind: :local,
      arch: args["arch"] || Compatibility.Arch.current(),
      firmware_world: args["firmware_world"],
      identity: run_identity(args)
    }

  defp run_identity(%{"package" => package, "version" => version})
       when is_binary(package) and package != "" and is_binary(version) and version != "",
       do: %{package: package, version: version}

  defp run_identity(_args), do: nil

  defp toolchain_identity(%{"toolchain" => toolchain} = args)
       when is_binary(toolchain) and toolchain != "" do
    with %{} = identity <- run_identity(args),
         variant when variant != nil <- job_variant(args),
         config_variant when config_variant != nil <- job_config_variant(args) do
      Map.merge(identity, %{
        toolchain: toolchain,
        variant: variant,
        config_variant: config_variant
      })
    end
  end

  defp toolchain_identity(_args), do: nil

  # The job's side decides, never the result's.
  defp job_variant(args) do
    case Map.fetch(args, "variant") do
      :error ->
        :with

      {:ok, name} ->
        case Portal.Catalog.ToolchainBuild.parse_variant(name) do
          {:ok, variant} -> variant
          :error -> nil
        end
    end
  end

  defp job_config_variant(args) do
    name = Map.get(args, "config_variant", "default")
    if Compatibility.ConfigVariants.known?(name), do: name
  end

  # A remote build can outlive its request; ingest it unlinked rather than trip
  # the foreign key on every attempt and lose the upload.
  defp live_request_id(%{kind: :remote}, id) when is_binary(id) do
    case Portal.ScanRequests.get_request(id) do
      {:error, :not_found} ->
        Logger.warning("Ingest: request #{id} is gone, ingesting the run unlinked")
        nil

      _found_or_unknown ->
        id
    end
  end

  defp live_request_id(_source, id), do: id

  defp ingest_unless_revoked(source, run_id, image_digest, scan_request_id, attempt, max) do
    if builder_revoked?(source),
      do: revoked(source, run_id),
      else: load_and_ingest(source, run_id, image_digest, scan_request_id, attempt, max)
  end

  # A builder revoked after it uploaded is not trusted, so neither is its upload.
  defp builder_revoked?(%{kind: :remote, builder_id: builder_id}) when is_binary(builder_id) do
    match?(
      {:ok, %Portal.Builders.Builder{status: :revoked}},
      Ash.get(Portal.Builders.Builder, builder_id, domain: Portal.Builders)
    )
  end

  defp builder_revoked?(_source), do: false

  defp revoked(%{lease_id: lease_id} = source, run_id) do
    Logger.error("Ingest dropped #{run_id}: its builder was revoked")

    case Leases.fail_by_id(lease_id, "builder revoked") do
      {:ok, _lease} -> :ok
      {:error, _} -> cleanup(source, run_id)
    end

    {:cancel, "builder revoked"}
  end

  defp load(%{kind: :remote, lease_id: lease_id}, _run_id), do: Upload.load_run(lease_id)
  defp load(%{kind: :local}, run_id), do: builder().load_run(run_id)

  defp cleanup(%{kind: :remote, lease_id: lease_id}, _run_id), do: Upload.cleanup(lease_id)
  defp cleanup(%{kind: :local}, run_id), do: Builder.cleanup(run_id)

  defp load_and_ingest(source, run_id, image_digest, scan_request_id, attempt, max_attempts) do
    case load(source, run_id) do
      {:ok, build} ->
        ingest(source, build, run_id, image_digest, scan_request_id, attempt, max_attempts)

      {:error, {:identity_mismatch, job, reported}} ->
        refuse_mismatch(source, run_id, scan_request_id, job, reported)

      {:error, reason} ->
        Logger.error("Ingest found no build output for #{run_id}: #{inspect(reason)}")
        message = "build output missing: #{inspect(reason)}"
        output_missing(source, scan_request_id, message)
        {:cancel, message}
    end
  end

  defp output_missing(%{kind: :remote, lease_id: lease_id}, scan_request_id, message) do
    case Leases.fail_by_id(lease_id, "upload missing") do
      {:ok, _lease} -> :ok
      {:error, _} -> error_request(scan_request_id, message)
    end
  end

  defp output_missing(%{kind: :local}, scan_request_id, message),
    do: error_request(scan_request_id, message)

  defp error_request(scan_request_id, message) do
    Progress.mark(scan_request_id, :error, error_reason: message)
    Progress.broadcast(scan_request_id, :error, %{reason: message})
  end

  defp ingest(%{identity: nil} = source, build, run_id, _digest, request, _, _),
    do: refuse_unidentified(source, run_id, request, build.result)

  defp ingest(source, build, run_id, image_digest, scan_request_id, attempt, max_attempts) do
    ingest_opts =
      Map.merge(source.identity, %{
        run_id: run_id,
        image_digest: image_digest,
        files_dir: build.files_dir,
        output_dir: build.output_dir,
        scan_request_id: scan_request_id,
        log: build.log,
        builder_id: Map.get(source, :builder_id),
        arch: source.arch,
        firmware_world: Map.get(source, :firmware_world)
      })

    case safe_ingest(&Ingestion.ingest/2, build.result, ingest_opts) do
      {:ok, run} ->
        complete(source, run, scan_request_id, ingest_opts.package)

      {:error, {:identity_mismatch, job, reported}} ->
        refuse_mismatch(source, run_id, scan_request_id, job, reported)

      {:error, {:identity_missing, _keys}} ->
        refuse_unidentified(source, run_id, scan_request_id, build.result)

      {:error, reason} ->
        Logger.error("Ingestion failed for #{run_id}: #{inspect(reason)}")

        # The output is the only copy a retry can work from.
        if attempt >= max_attempts,
          do:
            give_up(
              source,
              run_id,
              scan_request_id,
              "ingestion failed: #{inspect(reason)}"
            )

        {:error, reason}
    end
  end

  defp give_up(%{kind: :remote, lease_id: lease_id} = source, run_id, request, message) do
    case Leases.fail_by_id(lease_id, message) do
      {:ok, _lease} -> :ok
      {:error, _} -> cleanup_and_error(source, run_id, request, message)
    end
  end

  defp give_up(source, run_id, scan_request_id, message),
    do: cleanup_and_error(source, run_id, scan_request_id, message)

  defp cleanup_and_error(source, run_id, scan_request_id, message) do
    cleanup(source, run_id)
    error_request(scan_request_id, message)
  end

  # An upsert of the same row, so no committed-row check.
  defp ingest_toolchain(build, args, identity, %Oban.Job{} = job) do
    run_id = args["run_id"]

    opts = %{
      run_id: run_id,
      image_digest: args["image_digest"],
      files_dir: build.files_dir,
      output_dir: build.output_dir,
      package: identity.package,
      version: identity.version,
      toolchain: identity.toolchain,
      variant: identity.variant,
      config_variant: identity.config_variant,
      builder_version: args["builder_version"]
    }

    case safe_ingest(&Ingestion.ingest_toolchain/2, build.result, opts) do
      {:ok, _toolchain_build} ->
        Builder.cleanup(run_id)
        :ok

      {:error, {:identity_mismatch, job_identity, reported}} ->
        refuse_mismatch(%{kind: :local}, run_id, nil, job_identity, reported)

      {:error, {:identity_missing, _keys}} ->
        refuse_unidentified(%{kind: :local}, run_id, nil, build.result)

      {:error, reason} ->
        Logger.error("Toolchain ingestion failed for #{run_id}: #{inspect(reason)}")
        out_of_attempts(job, run_id, reason)
        {:error, reason}
    end
  end

  # The `error` row stops the sweep queueing the build again at once.
  defp out_of_attempts(%Oban.Job{attempt: attempt, max_attempts: max} = job, run_id, reason)
       when attempt >= max do
    Builder.cleanup(run_id)

    Portal.Workers.ToolchainBuild.record_ingest_failure(
      job.args,
      "ingest failed: " <> inspect(reason, limit: 5, printable_limit: 200)
    )
  end

  defp out_of_attempts(_job, _run_id, _reason), do: :ok

  defp ingest_pinned(build, args, %Oban.Job{} = job) do
    run_id = args["run_id"]

    opts =
      args
      |> Portal.Workers.PinnedBuild.identity()
      |> Map.merge(%{
        run_id: run_id,
        image_digest: args["image_digest"],
        files_dir: build.files_dir,
        output_dir: build.output_dir,
        pins: args["pins"],
        sibling_backfill: args["sibling_backfill"] == true
      })

    case safe_ingest(&Ingestion.ingest_pinned/2, build.result, opts) do
      {:ok, _row} ->
        Builder.cleanup(run_id)
        :ok

      {:error, {:identity_mismatch, job_identity, reported}} ->
        refuse_mismatch(%{kind: :local}, run_id, nil, job_identity, reported)

      {:error, {:identity_missing, _keys}} ->
        refuse_unidentified(%{kind: :local}, run_id, nil, build.result)

      {:error, reason} ->
        Logger.error("Pinned ingestion failed for #{run_id}: #{inspect(reason)}")
        out_of_attempts(job, run_id, reason)
        {:error, reason}
    end
  end

  defp ingest_host_native(build, args, %Oban.Job{} = job) do
    run_id = args["run_id"]

    opts = %{
      run_id: run_id,
      image_digest: args["image_digest"],
      files_dir: build.files_dir,
      package: args["package"],
      version: args["version"],
      toolchain: args["toolchain"],
      triple: args["triple"],
      builder_version: args["builder_version"]
    }

    case safe_ingest(&Portal.HostNative.Ingest.ingest/2, build.result, opts) do
      {:ok, _row} ->
        Builder.cleanup(run_id)
        :ok

      {:error, {:identity_mismatch, job_identity, reported}} ->
        refuse_mismatch(%{kind: :local}, run_id, nil, job_identity, reported)

      {:error, {:identity_missing, _keys}} ->
        refuse_unidentified(%{kind: :local}, run_id, nil, build.result)

      {:error, reason} ->
        Logger.error("Host-native ingestion failed for #{run_id}: #{inspect(reason)}")
        if job.attempt >= job.max_attempts, do: Builder.cleanup(run_id)
        {:error, reason}
    end
  end

  defp refuse_unidentified(source, run_id, scan_request_id, result) do
    reported = describe_identity(reported_identity(result))

    refuse(
      source,
      run_id,
      scan_request_id,
      "the ingest job for #{run_id} does not say what it built (result.json: #{reported})"
    )
  end

  defp refuse_mismatch(source, run_id, scan_request_id, job, reported) do
    refuse(
      source,
      run_id,
      scan_request_id,
      "the ingest job for #{run_id} is for #{describe_identity(job)}, " <>
        "but result.json is for #{describe_identity(reported)}"
    )
  end

  defp refuse(source, run_id, scan_request_id, message) do
    Logger.error("security: #{message}; recording nothing")
    reason = "ingest refused: #{message}"
    give_up(source, run_id, scan_request_id, reason)
    {:cancel, reason}
  end

  defp reported_identity(%{"package" => %{} = package}),
    do: %{package: package["name"], version: package["version"]}

  defp reported_identity(_result), do: %{package: nil, version: nil}

  defp describe_identity(identity) do
    base = "#{inspect(identity[:package])} #{inspect(identity[:version])}"

    base =
      case Map.fetch(identity, :toolchain) do
        {:ok, toolchain} -> "#{base} on #{inspect(toolchain)}"
        :error -> base
      end

    base =
      case Map.fetch(identity, :variant) do
        {:ok, variant} -> "#{base} (variant #{inspect(variant)})"
        :error -> base
      end

    base =
      case Map.fetch(identity, :triple) do
        {:ok, triple} -> "#{base} for #{inspect(triple)}"
        :error -> base
      end

    case Map.fetch(identity, :config_variant) do
      {:ok, config_variant} -> "#{base} (config variant #{inspect(config_variant)})"
      :error -> base
    end
  end

  # Once committed, a retry must finish these steps even after cleanup; a
  # failed request update retries the job.
  defp complete(source, run, scan_request_id, package) do
    with :ok <- mark_built(scan_request_id, run.id) do
      enqueue_package_meta(package)
      cleanup(source, run.run_id)
      Progress.broadcast(scan_request_id, :done, %{run_id: run.id, status: run.overall_status})
      :ok
    end
  end

  defp mark_built(nil, _run_id), do: :ok

  defp mark_built(scan_request_id, run_id) do
    case Portal.ScanRequests.set_status(scan_request_id, :built, run_id: run_id) do
      {:ok, _request} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # After the commit, outside the transaction: metadata is decoration, and a
  # hex.pm outage must not roll back a build result.
  defp enqueue_package_meta(package) do
    case package do
      name when is_binary(name) and name != "" ->
        case Oban.insert(PackageMeta.new(%{package: name})) do
          {:ok, _job} ->
            :ok

          {:error, reason} ->
            Logger.warning("PackageMeta enqueue failed for #{name}: #{inspect(reason)}")
        end

      _ ->
        :ok
    end
  end

  # A raise would skip the last attempt's cleanup and request update.
  defp safe_ingest(fun, result, opts) do
    fun.(result, opts)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp builder, do: Application.get_env(:portal, :build_runner, Builder)
end
