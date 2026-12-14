defmodule Portal.Workers.HostNativeSweep do
  @moduledoc """
  Oban worker (queue `:maintenance`, an hourly cron) that queues host-native
  builds (`Portal.HostNative.enqueue/3`) of the packages
  `Portal.HostNative.Selector` names: each candidate's version on every
  configured toolchain (`Portal.Toolchains.images/0`) and every glibc Linux
  triple (`Compatibility.HostTriple.all/0`), each on its triple's own
  `host_native_<arch>` queue, most downloaded package first, at most
  `max_per_run` builds a run.

  An identity (package, version, toolchain, triple, current
  `Portal.HostNative.builder_version/0`) with a row is not queued again,
  unless the row is an `error` older than a week, or a row without
  `system_architecture` (an older worker's, refused at ingest) older than a
  day; one already queued is not either. A
  row of an older builder version is rebuilt: bumping the builder version
  rebuilds every package once. Each architecture's queue takes builds until
  it has `max_per_run` waiting, so a slow or offline builder of one
  architecture does not hold the other's.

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
  @retry_pre_b1_after_days 1
  @waiting ["available", "scheduled", "retryable"]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    cond do
      not enabled?() ->
        :ok

      not HostNative.enabled?() ->
        :ok

      true ->
        run(room(max_per_run()))
    end
  end

  defp run(room) do
    if Enum.all?(room, fn {_queue, n} -> n <= 0 end) do
      Logger.info("host-native sweep: every queue holds its waiting builds, queueing none")
    else
      queued = sweep(max_per_run(), room)
      Logger.info("host-native sweep: queued #{queued} builds")
    end

    :ok
  end

  @doc "Whether the sweep runs (`enabled:`, default false)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, false) == true

  @doc "The most builds one run queues (`max_per_run:`, default 20)."
  @spec max_per_run() :: non_neg_integer()
  def max_per_run, do: Keyword.get(config(), :max_per_run, 20)

  defp config, do: Application.get_env(:portal, __MODULE__, [])

  defp room(max) do
    waiting =
      from(j in Oban.Job,
        where: j.worker == "Portal.Workers.HostNativeBuild" and j.state in @waiting,
        group_by: j.queue,
        select: {j.queue, count()}
      )
      |> Portal.Repo.all()
      |> Map.new()

    for triple <- HostTriple.all(), {:ok, queue} <- [HostNative.queue(triple)], into: %{} do
      {queue, max - Map.get(waiting, queue, 0)}
    end
  end

  defp sweep(max, room) do
    done = built()
    toolchains = Enum.map(Portal.Toolchains.images(), & &1.toolchain)

    Selector.candidates()
    |> Stream.flat_map(fn %{package: package, version: version} ->
      for toolchain <- toolchains,
          triple <- HostTriple.all(),
          not MapSet.member?(done, {package, version, toolchain, triple}),
          do: {package, version, toolchain, triple}
    end)
    |> Enum.reduce_while({0, room}, fn
      _identity, {n, room} when n >= max ->
        {:halt, {n, room}}

      {_, _, _, triple} = identity, {n, room} ->
        {:ok, queue} = HostNative.queue(triple)

        if Map.get(room, queue, 0) > 0 do
          added = queue(identity)
          {:cont, {n + added, Map.update!(room, queue, &(&1 - added))}}
        else
          {:cont, {n, room}}
        end
    end)
    |> elem(0)
  end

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

  # An error older than a week, or a row without `system_architecture` older
  # than a day, no longer stands.
  defp built do
    now = DateTime.utc_now()
    errors = DateTime.add(now, -@retry_errors_after_days * 86_400, :second)
    pre_b1 = DateTime.add(now, -@retry_pre_b1_after_days * 86_400, :second)

    from(h in "catalog_host_native_builds",
      join: p in "catalog_packages",
      on: p.id == h.package_id,
      where:
        h.builder_version == ^HostNative.builder_version() and
          (h.status != "error" or h.updated_at > ^errors) and
          (h.status == "error" or not is_nil(h.system_architecture) or
             h.updated_at > ^pre_b1),
      select: {p.name, h.version, h.toolchain, h.triple}
    )
    |> Portal.Repo.all()
    |> MapSet.new()
  end
end
