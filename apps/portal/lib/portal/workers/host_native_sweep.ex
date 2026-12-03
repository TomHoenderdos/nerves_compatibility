defmodule Portal.Workers.HostNativeSweep do
  @moduledoc """
  Oban worker (queue `:maintenance`, an hourly cron) that queues host-native
  builds (B1, `Portal.HostNative.enqueue/3`) of the packages
  `Portal.HostNative.Selector` names: each candidate's version on every
  configured toolchain (`Portal.Toolchains.images/0`) and every glibc Linux
  triple (`Compatibility.HostTriple.all/0`), each on its triple's own
  `host_native_<arch>` queue, most downloaded package first, at most
  `max_per_run` builds a run.

  An identity (package, version, toolchain, triple, current
  `Portal.HostNative.builder_version/0`) with a row is not queued again,
  unless the row is an `error` older than a week, or a refusal for a
  missing selection older than a day (a builder still running a worker from
  before judge revision 43, which records no selection: the next build, on
  a new worker, records it); one already queued is not either
  (`Portal.Workers.HostNativeBuild`'s uniqueness). A row of an
  older builder version is rebuilt: bumping the builder version rebuilds
  every package once. A run that finds `max_per_run` or more host-native
  builds still waiting queues nothing.

  Does nothing while the `host_native_enabled` setting is off or the sweep
  is (`config :portal, #{inspect(__MODULE__)}, enabled:`, `NCC_HOST_NATIVE_SWEEP`,
  off by default, `NCC_HOST_NATIVE_SWEEP_MAX` for `max_per_run`).
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: [period: 3000, states: :incomplete]

  import Ecto.Query

  require Logger

  alias Compatibility.HostTriple
  alias Portal.HostNative
  alias Portal.HostNative.Selector

  @retry_errors_after_days 7
  @retry_unselected_after_days 1
  @unselected "refused at ingest: no exact origin: records no selection"
  @waiting ["available", "scheduled", "retryable"]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    cond do
      not enabled?() ->
        :ok

      not HostNative.enabled?() ->
        :ok

      waiting() >= max_per_run() ->
        Logger.info("host-native sweep: #{waiting()} builds waiting, queueing none")
        :ok

      true ->
        queued = sweep(max_per_run())
        Logger.info("host-native sweep: queued #{queued} builds")
        :ok
    end
  end

  @doc "Whether the sweep runs (`enabled:`, default false)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, false) == true

  @doc "The most builds one run queues (`max_per_run:`, default 20)."
  @spec max_per_run() :: non_neg_integer()
  def max_per_run, do: Keyword.get(config(), :max_per_run, 20)

  defp config, do: Application.get_env(:portal, __MODULE__, [])

  defp waiting do
    Portal.Repo.aggregate(
      from(j in Oban.Job,
        where: j.worker == "Portal.Workers.HostNativeBuild" and j.state in @waiting
      ),
      :count
    )
  end

  # The candidates' identities without a row to keep, in order, until `max`
  # are queued; a job Oban's uniqueness finds queued already counts nothing.
  defp sweep(max) do
    done = built()
    toolchains = Enum.map(Portal.Toolchains.images(), & &1.toolchain)

    Selector.candidates()
    |> Stream.flat_map(fn %{package: package, version: version} ->
      for toolchain <- toolchains,
          triple <- HostTriple.all(),
          not MapSet.member?(done, {package, version, toolchain, triple}),
          do: {package, version, toolchain, triple}
    end)
    |> Enum.reduce_while(0, fn
      _identity, n when n >= max -> {:halt, n}
      identity, n -> {:cont, n + queue(identity)}
    end)
  end

  # 1 when this call queued the build, 0 when it was queued already or could
  # not be.
  defp queue({package, version, toolchain, triple}) do
    case HostNative.enqueue(package, version, toolchain: toolchain, triple: triple) do
      {:ok, %Oban.Job{conflict?: true}} ->
        0

      {:ok, _job} ->
        1

      {:error, reason} ->
        Logger.warning(
          "host-native sweep: #{package} #{version} #{toolchain} #{triple} not queued: " <>
            inspect(reason)
        )

        0
    end
  end

  # Every identity of the current builder version whose row stands: any but
  # an error older than a week and a missing-selection refusal older than a
  # day.
  defp built do
    now = DateTime.utc_now()
    errors = DateTime.add(now, -@retry_errors_after_days * 86_400, :second)
    unselected = DateTime.add(now, -@retry_unselected_after_days * 86_400, :second)

    from(h in "catalog_host_native_builds",
      join: p in "catalog_packages",
      on: p.id == h.package_id,
      where:
        h.builder_version == ^HostNative.builder_version() and
          (h.status != "error" or h.updated_at > ^errors) and
          (h.status != "fail" or is_nil(h.reason) or h.reason != @unselected or
             h.updated_at > ^unselected),
      select: {p.name, h.version, h.toolchain, h.triple}
    )
    |> Portal.Repo.all()
    |> MapSet.new()
  end
end
