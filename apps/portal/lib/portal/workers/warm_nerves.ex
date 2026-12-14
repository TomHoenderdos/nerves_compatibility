defmodule Portal.Workers.WarmNerves do
  @moduledoc """
  Oban worker that fills this host's Nerves cache. `Portal.Workers.Build` asks
  for one through `Portal.NervesCache.request_warm/3` with the pairs that passed
  the host-side limits. It runs the worker container in `mode: "warm_nerves"`
  (`NccWorker.WarmNerves`), the only container that mounts the cache read-write.

  It runs on this node's own warm queue (`local_queue/0`, concurrency 1), not
  the node queue: Oban without Pro has no per-worker limit, so several
  minutes-long warms there would hold ingest slots. Jobs are unique on digest
  and pairs for a day over Oban's `:successful` states, so repeated misses
  cannot churn the download while a failed warm can retry at once. Unique
  `fields` include the queue, so each host warms its own cache.
  """

  use Oban.Worker,
    # Never used: `enqueue/2` always puts the job on `local_queue/0`.
    queue: :warm_nerves,
    max_attempts: 3,
    unique: [period: 86_400, keys: [:image_digest, :pairs], states: :successful]

  require Logger

  alias Portal.Builder
  alias Portal.Builder.AutoPause
  alias Portal.Catalog.RunMemory
  alias Portal.NodeQueue

  @doc "This node's own warm queue."
  @spec local_queue(node()) :: String.t()
  def local_queue(node \\ node()), do: "warm_nerves_" <> NodeQueue.slug(node)

  @doc """
  `oban_config` with `node`'s warm queue added, limit 1, when the node runs
  builds (`Portal.NodeQueue.build_node?/1`).
  """
  @spec with_local_queue(keyword(), node()) :: keyword()
  # The atom comes from the node name at boot, never from a request.
  # sobelow_skip ["DOS.StringToAtom"]
  def with_local_queue(oban_config, node \\ node()) do
    queues = Keyword.get(oban_config, :queues)

    if NodeQueue.build_node?(queues) do
      name = node |> local_queue() |> String.to_atom()
      queues = if Keyword.has_key?(queues, name), do: queues, else: queues ++ [{name, 1}]
      Keyword.put(oban_config, :queues, queues)
    else
      oban_config
    end
  end

  @doc "Queue a warm of `pairs` for `image_digest` on this node."
  @spec enqueue(String.t(), [map()]) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(image_digest, pairs) do
    %{"image_digest" => image_digest, "pairs" => pairs}
    |> new(queue: local_queue())
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"image_digest" => digest, "pairs" => pairs}, attempt: attempt} = job
      )
      when is_binary(digest) and is_list(pairs) do
    run_id = "warm_nerves-#{System.system_time(:millisecond)}"

    build_args = %{
      run_id: run_id,
      mode: "warm_nerves",
      nerves_packages: pairs,
      image_digest: digest
    }

    try do
      started_at = DateTime.utc_now()
      result = builder().build(build_args)
      RunMemory.record(:warm, build_args, result, %{attempt: attempt, started_at: started_at})
      outcome(result, pairs, job)
    after
      builder().cleanup(run_id)
    end
  end

  def perform(%Oban.Job{args: args}), do: {:cancel, "malformed warm args: #{inspect(args)}"}

  defp outcome({:ok, %{exit_code: 0, result: %{"warm" => warm}}}, pairs, _job)
       when is_map(warm) do
    Logger.info(
      "Nerves cache warm of #{describe(pairs)}: installed #{inspect(warm["installed"])}, " <>
        "replaced #{inspect(warm["replaced"])}, not warmed #{inspect(warm["not_warmed"])}"
    )

    :ok
  end

  defp outcome({:ok, %{exit_code: 0}}, _pairs, _job), do: {:error, :missing_warm_result}

  defp outcome({:ok, %{exit_code: code}}, _pairs, _job),
    do: {:error, "warm container exited #{code}"}

  # Host conditions: wait with this node's warm queue paused (`AutoPause`).
  defp outcome({:error, reason}, _pairs, job) do
    case AutoPause.check_for(reason, "warm_nerves") do
      nil -> {:error, reason}
      check -> AutoPause.defer(job.queue, check)
    end
  end

  defp describe([]), do: "the template"
  defp describe(pairs), do: Enum.map_join(pairs, ", ", &"#{&1["name"]} #{&1["version"]}")

  defp builder, do: Application.get_env(:portal, :build_runner, Builder)
end
