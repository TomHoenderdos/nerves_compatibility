defmodule Portal.Workers.Backfill do
  @moduledoc """
  Turns one upstream package name into a scan request, and through it a
  build. Runs on `intake`, not `builds`: the work is a hex.pm lookup, and a
  multi-thousand package sweep must never compete with the builds it queues.
  `Portal.ScanRequests.create_once/1` and `Portal.Workers.Build`'s uniqueness
  make a re-run sweep re-check packages without duplicating work.

  ## The `source` argument

  The source decides the build's Oban priority (`Portal.ScanRequests`):
  `update_check` for a new release of a package we show (stale data),
  `catalog_seed` for a package never tested (merely absent), default
  `backfill`. Unknown values are cancelled, not defaulted: a typo landing
  everything at the default priority is the failure this argument prevents.

  ## The queue filter

  With `NCC_QUEUE_FILTER` on, a package with no native code in its closure
  (`Portal.NativeClosure`) is recorded as a `registry_deps` pass
  (`Portal.Catalog.RegistryAssessment`) and never reaches Docker. Bulk
  sources classify a package never built or whose latest run was itself a
  registry assessment; `update_check` only the latter, or every release of
  the packages a filtered seed adds would go to Docker. A registry verdict
  may only replace another registry verdict or fill a gap: over a real build
  it would flip a failing package green. A registry outage returns an error
  and Oban retries; falling through to a build would turn a CDN hiccup
  during a seed into thousands of Docker runs.
  """

  @sources ~w(backfill update_check catalog_seed)

  use Oban.Worker,
    queue: :intake,
    max_attempts: 5,
    # A day: a re-run inside a sweep is a no-op, tomorrow's re-sweep goes
    # through. A named sweep and an update check's `version` make new jobs.
    unique: [keys: [:package, :sweep_id, :version], period: 86_400]

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Portal.Catalog.RegistryAssessment
  alias Portal.Catalog.ToolingSkip
  alias Portal.ScanRequests
  alias Portal.ScanRequests.ScanRequest

  # Oban compares unique keys by JSONB containment: without an explicit null
  # `sweep_id`, every sweep job of a package would contain an ordinary job.
  @impl Oban.Worker
  def new(args, opts) when is_map(args) and is_list(opts) do
    args
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.put_new("sweep_id", nil)
    |> super(opts)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"package" => package} = args}) do
    source = Map.get(args, "source", "backfill")

    # Instructions for the build job; only `Portal.BulkRebuild` sets them.
    build = %{
      force: args["force"] == true,
      scope: args["scope"],
      systems: args["systems"],
      sweep_id: args["sweep_id"],
      pin_local: args["pin_local"] == true
    }

    if source in @sources do
      build(package, String.to_existing_atom(source), build)
    else
      {:cancel, {:unknown_source, source}}
    end
  end

  defp build(package, source, build) do
    if classify?(package, source) do
      classify(package, source)
    else
      request(package, source, build)
    end
  end

  defp request(package, source, build) do
    attrs = Map.merge(%{package_name: package, source: source}, build)

    case ScanRequests.create_once(attrs) do
      {:ok, _request} ->
        :ok

      # Retrying will not make hex.pm know it.
      {:error, reason} when reason in [:unknown_package, :unknown_package_version] ->
        Logger.info("Backfill skipping #{package}: #{inspect(reason)}")
        {:cancel, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # An open request already has a build on the way. Nerves tooling is left to
  # `Portal.Workers.Build`, which records it as skipped, not passed.
  defp classify?(package, source) do
    filter_enabled?() and not ToolingSkip.tooling?(package) and eligible?(package, source) and
      is_nil(ScanRequests.open_request_for_package(package))
  end

  # A registry verdict only replaces another registry verdict or fills a gap:
  # over a real build it would supersede the real result.
  defp eligible?(package, source) when source in [:catalog_seed, :backfill] do
    latest_run_digest(package) in [nil, RegistryAssessment.image_digest()]
  end

  defp eligible?(package, :update_check) do
    latest_run_digest(package) == RegistryAssessment.image_digest()
  end

  defp eligible?(_package, _source), do: false

  defp classify(package, source) do
    case version_resolver().latest_version(package) do
      {:ok, version} ->
        case native_closure().classify(package, version) do
          :pure ->
            record(package, version, source)

          {:native, reason} ->
            Logger.info("Queue filter: #{package} #{version} is native: #{inspect(reason)}")
            request(package, source, %{})

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} when reason in [:unknown_package, :unknown_package_version] ->
        Logger.info("Backfill skipping #{package}: #{inspect(reason)}")
        {:cancel, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Created already `built` so `create_once/1` queues nothing. A request that
  # opened during the hex.pm round trips comes back instead; recording on it
  # would close a queued admin build or skip review, so it is left alone.
  defp record(package, version, source) do
    case ScanRequests.create_once(%{
           package_name: package,
           version: version,
           source: source,
           status: :built
         }) do
      {:ok, %ScanRequest{status: :built} = request} ->
        with {:ok, run} <- RegistryAssessment.record(package, version, request.id),
             {:ok, _request} <- ScanRequests.set_status(request, :built, run_id: run.id) do
          :ok
        end

      {:ok, %ScanRequest{} = request} ->
        Logger.info(
          "Queue filter: #{package} gained an open request " <>
            "(#{request.status}) while classifying; leaving it to its own build"
        )

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A real run without a digest reads as `""`, so it never looks "never built".
  defp latest_run_digest(package) do
    Portal.Repo.one(
      from(r in "catalog_runs",
        join: p in "catalog_packages",
        on: p.id == r.package_id,
        where: p.name == ^package,
        order_by: [desc_nulls_last: r.finished_at, desc: r.inserted_at],
        limit: 1,
        select: fragment("coalesce(?, '')", r.image_digest)
      )
    )
  end

  defp filter_enabled? do
    :portal |> Application.get_env(:queue_filter, []) |> Keyword.get(:enabled, false)
  end

  defp native_closure, do: Application.get_env(:portal, :native_closure, Portal.NativeClosure)

  defp version_resolver,
    do: Application.get_env(:portal, :package_version_resolver, Portal.HexPm)
end
