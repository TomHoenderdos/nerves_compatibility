defmodule Portal.Workers.PinnedBuild do
  @moduledoc """
  Oban worker for one pinned build: a package version built against exactly
  the closure in `pins` (`Compatibility.Pins`), on one of two paths by
  `target`. Enqueued by `Portal.Pins.from_lock/2`.

    * `"pure_elixir"` (queue `:toolchain`): `Portal.Workers.ToolchainBuild`'s
      own code path, not a copy. It differs only in the input it sends
      (`pins`), the ingest it enqueues (`kind: "pinned"`) and the row it
      writes when no ingest will (`write_row/5`).
    * a `nerves_system_*` (queue `:builds`): a firmware build of that one
      target at its exact `system_version` (`Portal.Pins.FirmwareBuild`),
      never through `Portal.Workers.Build`: no Run, no scan request, and a
      package's latest version is never touched.

  Its own worker name and `unique` keys keep it apart from toolchain and
  firmware build jobs and their backlogs.

  A job of an older `builder_version` (`Portal.Toolchains.stale?/1`), a set
  that does not validate, a hash that is not the job's, or an unknown or
  inexact target is cancelled before anything runs.

  A sibling backfill (`sibling_backfill: true`) replaces the key's row only
  with a pass whose deterministic sibling held. Any other outcome leaves the
  row, its files and status as they were and records only the attempt
  (`Portal.Catalog.Ingestion.backfill_attempted/2`).
  """

  use Oban.Worker,
    queue: :toolchain,
    max_attempts: 2,
    # `Portal.Pins.from_lock/2`'s, for a job inserted without one.
    priority: 3,
    unique: [
      fields: [:args, :worker],
      keys: [
        :package,
        :version,
        :pin_hash,
        :target,
        :system_version,
        :toolchain,
        :builder_version
      ],
      period: :infinity,
      states: :incomplete
    ]

  require Logger

  alias Portal.Catalog.{Ingestion, PinnedBuild}
  alias Portal.Pins.FirmwareBuild
  alias Portal.Workers.ToolchainBuild

  @doc """
  The targets this release builds pinned: `pure_elixir` (phase 1) and every
  firmware target (`firmware_targets/0`, phase 2).
  """
  @spec targets() :: [String.t()]
  def targets, do: ["pure_elixir" | firmware_targets()]

  @doc """
  The firmware targets a pinned build may have: the systems the worker
  builds (`Portal.BulkRebuild.targets/0`).
  """
  @spec firmware_targets() :: [String.t()]
  def firmware_targets, do: Portal.BulkRebuild.targets()

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    if Portal.Toolchains.stale?(args["builder_version"]),
      do: {:cancel, Portal.Toolchains.stale_message(args["builder_version"])},
      else: perform_current(job)
  end

  defp perform_current(%Oban.Job{args: args} = job) do
    with {:ok, path} <- check_target(args["target"], args["system_version"]),
         {:ok, pins} <-
           Compatibility.Pins.validate(args["package"], args["version"], args["pins"]),
         true <- pins["hash"] == args["pin_hash"] || {:error, :pin_hash_differs} do
      case path do
        :toolchain -> ToolchainBuild.perform(job)
        :firmware -> FirmwareBuild.perform(job)
      end
    else
      {:error, reason} -> {:cancel, "pinned build #{describe(args)}: #{inspect(reason)}"}
    end
  end

  defp check_target("pure_elixir", version) when version in [nil, ""], do: {:ok, :toolchain}

  defp check_target(target, version) do
    if target in firmware_targets() and exact_version?(version),
      do: {:ok, :firmware},
      else: {:error, {:unknown_target, target, version}}
  end

  defp exact_version?(version),
    do: is_binary(version) and match?({:ok, _}, Version.parse(version))

  @impl Oban.Worker
  def backoff(%Oban.Job{} = job), do: ToolchainBuild.backoff(job)

  @doc false
  @spec identity(map()) :: map()
  def identity(args) do
    %{
      package: args["package"],
      version: args["version"],
      pin_hash: args["pin_hash"],
      target: args["target"],
      system_version: args["system_version"] || "",
      toolchain: args["toolchain"],
      builder_version: args["builder_version"],
      config_variant: "default"
    }
  end

  @doc false
  # An `error` never replaces a pass or skipped row, and a `fail` never a
  # served pass: a stale attempt must not take a finished build down.
  @spec write_row(map(), atom(), String.t(), String.t(), String.t() | nil) :: :ok
  def write_row(args, status, reason, run_id, image_digest) do
    if Portal.Toolchains.stale?(args["builder_version"]) do
      Logger.warning(
        "Pinned row for #{describe(args)} not written: " <>
          Portal.Toolchains.stale_message(args["builder_version"])
      )
    else
      write_current_row(args, status, reason, run_id, image_digest)
    end
  end

  defp write_current_row(args, status, reason, run_id, image_digest) do
    identity = identity(args)

    Portal.Repo.transaction(fn ->
      :ok = Ingestion.lock_pinned_identity(identity)
      write_locked(args, identity, status, reason, run_id, image_digest)
    end)

    :ok
  rescue
    exception -> Logger.error("Pinned row for #{describe(args)}: #{Exception.message(exception)}")
  end

  # Without the package row, the next `from_lock` would queue the build again.
  defp write_locked(args, identity, status, reason, run_id, image_digest) do
    {:ok, package_id} = Ingestion.ensure_package_id(args["package"])

    case backfill_kept(args, package_id, identity) do
      {:ok, _row} -> :ok
      {:error, error} -> raise Ash.Error.to_error_class(error)
      nil -> write_verdict(package_id, args, identity, status, reason, run_id, image_digest)
    end
  end

  defp backfill_kept(args, package_id, identity) do
    if backfill?(args), do: Ingestion.backfill_attempted(package_id, identity)
  end

  defp write_verdict(package_id, args, identity, status, reason, run_id, image_digest) do
    case kept(status, package_id, identity) do
      nil ->
        upsert(package_id, args, identity, status, reason, run_id, image_digest)

      kept ->
        kept |> Ash.Changeset.for_update(:retried, %{}) |> Ash.update!(domain: Portal.Catalog)
    end
  end

  @doc "Whether a job is a sibling backfill (`Portal.Pins.from_lock/2`)."
  @spec backfill?(map()) :: boolean()
  def backfill?(args), do: Map.get(args, "sibling_backfill") == true

  defp kept(:error, package_id, identity),
    do: Ingestion.pinned_row(package_id, identity, [:pass, :skipped], false)

  defp kept(:fail, package_id, identity),
    do: Ingestion.pinned_row(package_id, identity, [:pass], true)

  defp kept(_status, _package_id, _identity), do: nil

  defp upsert(package_id, args, identity, status, reason, run_id, image_digest) do
    identity
    |> Map.drop([:package])
    |> Map.merge(%{
      package_id: package_id,
      pins: args["pins"],
      status: status,
      reason: reason,
      run_id: run_id,
      image_digest: image_digest,
      sibling_attempted: backfill?(args),
      finished_at: DateTime.utc_now()
    })
    |> then(&Ash.Changeset.for_create(PinnedBuild, :upsert, &1))
    |> Ash.create!(domain: Portal.Catalog)
  end

  @doc false
  def describe(args),
    do:
      "#{args["package"]} #{args["version"]} pinned #{String.slice(to_string(args["pin_hash"]), 0, 12)} " <>
        "on #{args["toolchain"]}" <> describe_system(args)

  defp describe_system(%{"target" => "nerves_system_" <> _ = target} = args),
    do: " for #{target} #{args["system_version"]}"

  defp describe_system(_args), do: ""
end
