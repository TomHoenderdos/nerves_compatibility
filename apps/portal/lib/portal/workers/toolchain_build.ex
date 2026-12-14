defmodule Portal.Workers.ToolchainBuild do
  @moduledoc """
  Oban worker (queue `:toolchain`, or `:toolchain_big` per
  `Portal.Toolchains.MemoryRouting`) that builds one pure-BEAM package version
  on one toolchain image (`mode: "toolchain"`) and hands the result to
  `Portal.Workers.Ingest` with `kind: "toolchain"` and the job's own identity,
  which the ingest checks the result against.

  Enqueued by `Portal.Workers.ToolchainSweep`. Args: `package`, `version`,
  `toolchain` (`"1.19/28"`), `image`, `builder_version`, `variant` (`"with"`,
  `"without"` or a world, see `Portal.Catalog.ToolchainBuild`) and
  `config_variant` (`Compatibility.ConfigVariants`). A missing `variant` means
  `with`, a missing `config_variant` means `"default"`; the sweep always sets
  both because Oban's unique match is a containment a missing key would widen.
  An unknown variant, an unknown config variant or a stale `builder_version`
  cancels the job before any docker call and writes no row. The image comes from
  this node's own `Portal.Toolchains.images/0`; the job's `image` is a fallback.

  Exit-code contract, as `Portal.Workers.Build`'s:

      worker   0  -> a written result (pass, skipped, or a failed host
                     compile, which the ingest stores as `fail`) → ingest
                     on this node's queue
      worker  11  -> lock policy violation → `fail` row, cancel
      worker  10  -> no result at all (e.g. `mix new` or `deps.get` failed)
                     → retry
      host 20/21  -> runner error on the build host → retry

  The worker writes a row itself only when no ingest will: `fail` for exit 11,
  and `error` once the last attempt is spent, so the sweep's day-old-error rule
  can retry it. An `error` never replaces a `pass` or `skipped` row of the same
  identity (a host problem is not news about a build that worked); it only
  records `attempted_at`.

  `max_attempts` is 2: a compile failure is a verdict and never retried, and
  what is left either clears in one more try or fails the same way every time.
  """

  use Oban.Worker,
    queue: :toolchain,
    max_attempts: 2,
    # No `:queue` in `fields`: a `:toolchain_big` job conflicts with a `:toolchain` one.
    unique: [
      fields: [:args, :worker],
      keys: [:package, :version, :toolchain, :builder_version, :variant, :config_variant],
      period: :infinity,
      states: :incomplete
    ]

  require Ash.Query
  require Logger

  alias Compatibility.ConfigVariants
  alias Portal.Builder
  alias Portal.Builder.AutoPause
  alias Portal.Catalog.Ingestion
  alias Portal.Catalog.LogSanitizer
  alias Portal.Catalog.Package
  alias Portal.Catalog.RunMemory
  alias Portal.NodeQueue
  alias Portal.Toolchains.MemoryRouting
  alias Portal.Workers.{Ingest, OomRetry}

  @zero_digest "sha256:" <> String.duplicate("0", 64)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    name = config_variant(args)

    cond do
      Portal.Toolchains.stale?(args["builder_version"]) ->
        {:cancel, Portal.Toolchains.stale_message(args["builder_version"])}

      not known_variant?(args) ->
        {:cancel, "unknown variant #{inspect(args["variant"])}"}

      not ConfigVariants.known?(name) ->
        {:cancel, "unknown config variant #{inspect(name)}"}

      true ->
        perform_known(job)
    end
  end

  # A newer release's variant is never built as one of these.
  defp known_variant?(args) do
    case Map.fetch(args, "variant") do
      :error -> true
      {:ok, variant} -> match?({:ok, _}, Portal.Catalog.ToolchainBuild.parse_variant(variant))
    end
  end

  defp perform_known(%Oban.Job{args: args} = job) do
    case split_toolchain(args["toolchain"]) do
      {:ok, toolchain} ->
        image = local_image(args)
        build_on(job, toolchain, image, builder().image_digest(image))

      :error ->
        {:cancel, "malformed toolchain #{inspect(args["toolchain"])}"}
    end
  end

  # Zero digest: image missing or docker down. Not news about the package, so
  # wait without spending an attempt or writing a row.
  defp build_on(job, _toolchain, image, @zero_digest) do
    Logger.warning(
      "Toolchain build #{describe(job)} waiting: image #{inspect(image)} has no digest"
    )

    AutoPause.defer_image(job.queue)
  end

  defp build_on(%Oban.Job{args: args} = job, toolchain, image, image_digest) do
    run_id = run_id(args["package"], args["version"])

    with_crash_cleanup(job, run_id, fn ->
      job
      |> build(run_id, image, image_digest, toolchain)
      |> handle(job, run_id, image_digest)
    end)
  end

  # The sweep names the web host's image; this node's own config wins.
  defp local_image(args) do
    case Enum.find(Portal.Toolchains.images(), &(&1.toolchain == args["toolchain"])) do
      %{image: image} ->
        image

      nil ->
        Logger.warning(
          "Toolchain #{args["toolchain"]} is not configured on this node; " <>
            "building on the job's image #{inspect(args["image"])}"
        )

        args["image"]
    end
  end

  defp build(%Oban.Job{args: args} = job, run_id, image, image_digest, toolchain) do
    build_args =
      %{
        package: args["package"],
        version: args["version"],
        run_id: run_id,
        image: image,
        image_digest: image_digest,
        mode: "toolchain",
        toolchain: toolchain,
        optional_deps: optional_deps(variant(args)),
        config_variant: input_config_variant(config_variant(args)),
        deterministic: Portal.Deterministic.enabled?()
      }
      |> put_world(variant(args))
      |> put_pins(args)
      |> Map.merge(oom_overrides(job))

    started_at = DateTime.utc_now()
    outcome = builder().build(build_args)

    RunMemory.record(:toolchain, build_args, outcome, %{
      attempt: job.attempt,
      toolchain: args["toolchain"],
      started_at: started_at
    })

    outcome
  end

  # After an OOM (exit 137) with no `:toolchain_big` node, retry here at the
  # full build limit.
  defp oom_overrides(%Oban.Job{queue: "toolchain_big"}),
    do: %{memory: Builder.toolchain_big_memory()}

  defp oom_overrides(job) do
    if OomRetry.oom_retry?(job) do
      Logger.info(
        "Retrying toolchain build #{describe(job)} after exit 137 at the build memory limit"
      )

      %{memory: Builder.memory_for(%{mode: nil})}
    else
      %{}
    end
  end

  # Only after `known_variant?/1`: a missing `variant` is `with`.
  defp variant(args) when not is_map_key(args, "variant"), do: :with

  defp variant(%{"variant" => name}) do
    {:ok, variant} = Portal.Catalog.ToolchainBuild.parse_variant(name)
    variant
  end

  defp optional_deps(:with), do: "include"
  defp optional_deps(:without), do: "exclude"
  defp optional_deps(_world), do: "world"

  # Members are sent so the worker image needs no copy of the list.
  defp put_world(build_args, variant) when variant in [:with, :without], do: build_args

  defp put_world(build_args, variant) do
    {:ok, name} = Compatibility.Worlds.world(variant)
    {:ok, members} = Compatibility.Worlds.members(name)
    Map.merge(build_args, %{world: name, world_members: members})
  end

  defp put_pins(build_args, %{"pins" => %{} = pins}),
    do: Map.merge(build_args, %{optional_deps: "pinned", pins: pins})

  defp put_pins(build_args, _args), do: build_args

  defp config_variant(args), do: Map.get(args, "config_variant", "default")

  # The worker's NCC_INPUT names a variant only when it has an overlay.
  defp input_config_variant("default"), do: nil
  defp input_config_variant(name), do: name

  defp handle({:ok, %{exit_code: 0, result: result}}, job, run_id, image_digest)
       when is_map(result) do
    # No cleanup: the ingest reads the scratch dir and removes it.
    enqueue_ingest(job, run_id, image_digest)
  end

  defp handle({:ok, %{exit_code: 0} = build}, job, run_id, image_digest) do
    retry(job, run_id, image_digest, "missing result.json", excerpt_from(build.log))
  end

  defp handle({:ok, %{exit_code: 11}}, job, run_id, image_digest) do
    builder().cleanup(run_id)
    reason = "lock policy violation"
    write_row(job, :fail, reason, run_id, image_digest)
    {:cancel, reason}
  end

  defp handle({:ok, %{exit_code: 137} = build}, job, run_id, image_digest) do
    move_after_oom(job)
    retry(job, run_id, image_digest, "worker/runner exit 137", excerpt_from(build.log))
  end

  defp handle({:ok, %{exit_code: exit_code} = build}, job, run_id, image_digest) do
    retry(job, run_id, image_digest, "worker/runner exit #{exit_code}", excerpt_from(build.log))
  end

  # Host problems: wait with this node off the queue rather than spend attempts.
  defp handle({:error, {:insufficient_disk, _free, _needed} = reason}, job, run_id, _digest) do
    Logger.error("Toolchain build deferred for #{describe(job)}: not enough disk")
    defer(job, run_id, reason)
  end

  defp handle({:error, :scratch_noexec}, job, run_id, _digest) do
    Logger.error("Scratch root cannot execute files; refusing toolchain build #{describe(job)}")
    defer(job, run_id, :scratch_noexec)
  end

  defp handle({:error, :egress_filter_missing}, job, run_id, _digest) do
    Logger.error("Build egress filter missing; refusing toolchain build #{describe(job)}")
    defer(job, run_id, :egress_filter_missing)
  end

  defp handle({:error, :build_memory_limit_missing}, job, run_id, _digest) do
    Logger.error("No build memory limit on this host; refusing toolchain build #{describe(job)}")
    defer(job, run_id, :build_memory_limit_missing)
  end

  defp handle({:error, reason}, job, run_id, image_digest) do
    # Read before cleanup removes it.
    log = excerpt_from_file(Builder.runner_log_path(run_id))
    retry(job, run_id, image_digest, "builder error: #{inspect(reason)}", log, reason)
  end

  defp defer(job, run_id, reason) do
    builder().cleanup(run_id)
    AutoPause.defer(job.queue, AutoPause.check_for(reason, "toolchain"))
  end

  # Oban's retry keeps the row's queue, so moving the executing row moves the
  # next attempt to `:toolchain_big` within the same attempt cap.
  defp move_after_oom(%Oban.Job{queue: "toolchain", attempt: attempt, max_attempts: max} = job)
       when attempt < max do
    if MemoryRouting.move_to_big(job.id) do
      Logger.info("Toolchain build #{describe(job)} OOM-killed; retrying on toolchain_big")
    end
  end

  defp move_after_oom(_job), do: :ok

  defp retry(job, run_id, image_digest, message, log, error \\ nil) do
    Logger.warning("Toolchain build retry for #{describe(job)}: #{message}")
    builder().cleanup(run_id)

    if job.attempt >= job.max_attempts do
      write_row(job, :error, reason(message, log), run_id, image_digest)
    end

    {:error, error || message}
  end

  defp enqueue_ingest(%Oban.Job{args: args}, run_id, image_digest) do
    ingest_args = %{
      "kind" => "toolchain",
      "run_id" => run_id,
      "image_digest" => image_digest,
      # The job's identity, not the result's, so the row and the backlog agree.
      "package" => args["package"],
      "version" => args["version"],
      "toolchain" => args["toolchain"],
      "builder_version" => args["builder_version"],
      "variant" => Atom.to_string(variant(args)),
      "config_variant" => config_variant(args)
    }

    ingest_args = pinned_ingest_args(ingest_args, args)

    # This node's own queue: the scratch dir the ingest reads is on this disk.
    case ingest_args |> Ingest.new(queue: NodeQueue.name()) |> Oban.insert() do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.error("Could not enqueue toolchain ingest for #{run_id}: #{inspect(reason)}")
        builder().cleanup(run_id)
        {:error, reason}
    end
  end

  defp pinned_ingest_args(ingest_args, %{"pins" => %{}} = args) do
    ingest_args
    |> Map.delete("variant")
    |> Map.merge(%{
      "kind" => "pinned",
      "pins" => args["pins"],
      "pin_hash" => args["pin_hash"],
      "target" => args["target"]
    })
    |> Map.merge(Map.take(args, ["sibling_backfill"]))
  end

  defp pinned_ingest_args(ingest_args, _args), do: ingest_args

  @doc """
  Records an `error` row for the build a toolchain or pinned ingest job
  (`Portal.Workers.Ingest`, its `args`) names, once that ingest has spent
  its attempts. A build whose result never ingests otherwise leaves no row,
  and the sweep queues the same build again on its next run, every 15
  minutes, for as long as the ingest keeps failing. The row is written as
  this worker writes one for a build that spent its attempts: a `pass` or
  `skipped` row of the identity is kept and only records the attempt, and
  the sweep's day-old-error rule decides when to try again.
  """
  @spec record_ingest_failure(map(), String.t()) :: :ok
  def record_ingest_failure(args, reason) when is_map(args) and is_binary(reason) do
    write_row(%Oban.Job{args: args}, :error, reason, args["run_id"], args["image_digest"])
  end

  # Best effort, under the identity's lock as an ingest does. `:error` is no
  # verdict and keeps the transient count; `:fail` resets it.
  defp write_row(%Oban.Job{args: args} = job, status, reason, run_id, digest) do
    if Portal.Toolchains.stale?(args["builder_version"]) do
      Logger.warning(
        "Toolchain build #{describe(job)}: no #{status} row, " <>
          Portal.Toolchains.stale_message(args["builder_version"])
      )
    else
      write_current_row(job, status, reason, run_id, digest)
    end
  end

  defp write_current_row(%Oban.Job{args: %{"pins" => %{}} = args}, status, reason, run_id, dg),
    do: Portal.Workers.PinnedBuild.write_row(args, status, reason, run_id, dg)

  defp write_current_row(%Oban.Job{args: args} = job, status, reason, run_id, image_digest) do
    identity = %{
      package: args["package"],
      version: args["version"],
      toolchain: args["toolchain"],
      builder_version: args["builder_version"],
      variant: variant(args),
      config_variant: config_variant(args)
    }

    Portal.Repo.transaction(fn ->
      :ok = Ingestion.lock_toolchain_identity(identity)
      write_locked_row(job, identity, status, reason, run_id, image_digest)
    end)
    |> case do
      {:error, error} -> Logger.error("Toolchain row for #{describe(job)}: #{inspect(error)}")
      {:ok, _} -> :ok
    end

    :ok
  rescue
    exception ->
      Logger.error("Toolchain row for #{describe(job)}: #{Exception.message(exception)}")
  end

  defp write_locked_row(job, identity, status, reason, run_id, image_digest) do
    with %Package{id: package_id} <- package(identity.package),
         nil <- kept(package_id, job.args) do
      Portal.Catalog.ToolchainBuild
      |> Ash.Changeset.for_create(:upsert, %{
        package_id: package_id,
        version: identity.version,
        toolchain: identity.toolchain,
        builder_version: identity.builder_version,
        variant: identity.variant,
        config_variant: identity.config_variant,
        status: status,
        reason: reason,
        image_digest: image_digest,
        run_id: run_id,
        transient_attempts: transient_attempts(status, package_id, identity),
        finished_at: DateTime.utc_now()
      })
      |> Ash.create(domain: Portal.Catalog)
      |> case do
        {:ok, _row} -> :ok
        {:error, error} -> Logger.error("Toolchain row for #{describe(job)}: #{inspect(error)}")
      end
    else
      nil -> Logger.warning("No package #{identity.package} to record #{describe(job)} against")
      %Portal.Catalog.ToolchainBuild{} = row -> retried(row, job)
    end
  end

  defp transient_attempts(:error, package_id, identity),
    do: Ingestion.previous_transient_attempts(package_id, identity)

  defp transient_attempts(_verdict, _package_id, _identity), do: 0

  defp package(name) do
    Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Portal.Catalog)
  end

  defp kept(package_id, args) do
    variant = variant(args)
    config_variant = config_variant(args)

    Portal.Catalog.ToolchainBuild
    |> Ash.Query.filter(
      package_id == ^package_id and version == ^args["version"] and
        toolchain == ^args["toolchain"] and builder_version == ^args["builder_version"] and
        variant == ^variant and config_variant == ^config_variant and
        status in [:pass, :skipped]
    )
    |> Ash.Query.limit(1)
    |> Ash.read_one!(domain: Portal.Catalog)
  end

  # Recording the attempt makes an aged row wait out the week again instead of
  # returning in every sweep.
  defp retried(row, job) do
    case row |> Ash.Changeset.for_update(:retried, %{}) |> Ash.update(domain: Portal.Catalog) do
      {:ok, _row} -> :ok
      {:error, error} -> Logger.error("Toolchain row for #{describe(job)}: #{inspect(error)}")
    end
  end

  defp reason(message, nil), do: message
  defp reason(message, log), do: message <> "\n\n" <> log

  defp with_crash_cleanup(job, run_id, fun) do
    fun.()
  rescue
    exception ->
      crash_cleanup(job, run_id, Exception.message(exception))
      reraise exception, __STACKTRACE__
  end

  defp crash_cleanup(job, run_id, message) do
    Logger.error("Toolchain build crashed for run #{run_id}: #{message}")
    log = safely(fn -> excerpt_from_file(Builder.runner_log_path(run_id)) end)
    safely(fn -> builder().cleanup(run_id) end)

    if job.attempt >= job.max_attempts do
      safely(fn ->
        write_row(job, :error, reason("build crashed: #{message}", log), run_id, nil)
      end)
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    _ -> nil
  end

  defp excerpt_from(raw) when is_binary(raw) and raw != "", do: LogSanitizer.runner_excerpt(raw)
  defp excerpt_from(_raw), do: nil

  defp excerpt_from_file(path) do
    case LogSanitizer.runner_excerpt_file(path) do
      {:ok, ""} -> nil
      {:ok, excerpt} -> excerpt
      {:error, _reason} -> nil
    end
  end

  @doc false
  # `"1.19/28"` → `%{elixir: "1.19", otp: "28"}`, the shape `NCC_INPUT.toolchain` takes.
  @spec split_toolchain(term()) :: {:ok, %{elixir: String.t(), otp: String.t()}} | :error
  def split_toolchain(toolchain) when is_binary(toolchain) do
    case String.split(toolchain, "/") do
      [elixir, otp] when elixir != "" and otp != "" -> {:ok, %{elixir: elixir, otp: otp}}
      _ -> :error
    end
  end

  def split_toolchain(_toolchain), do: :error

  defp describe(%Oban.Job{args: %{"pins" => %{}} = args}),
    do: Portal.Workers.PinnedBuild.describe(args)

  defp describe(%Oban.Job{args: args}),
    do:
      "#{args["package"]} #{args["version"]} (#{Map.get(args, "variant", "with")}) " <>
        "on #{args["toolchain"]}" <>
        describe_config_variant(config_variant(args))

  defp describe_config_variant("default"), do: ""
  defp describe_config_variant(name), do: " [#{name}]"

  # Builds on two toolchains can start in the same millisecond.
  defp run_id(package, version),
    do:
      "tc-#{package}-#{version}-#{System.system_time(:millisecond)}-" <>
        "#{System.unique_integer([:positive])}"

  # A snooze raises `attempt` and the default backoff is quartic: cap at an hour.
  @impl Oban.Worker
  def backoff(%Oban.Job{} = job), do: job |> Oban.Worker.backoff() |> min(3600)

  # Injectable for tests via `config :portal, :build_runner`, as in `Build`.
  defp builder, do: Application.get_env(:portal, :build_runner, Builder)
end
