defmodule Portal.Workers.ArtifactRemoteRevoke do
  @moduledoc """
  Oban worker that takes a revoked builder's files out of the object store
  (`Portal.ArtifactStore.Remote.Revoke`), on `:artifact_remote` (the web host).

  `enqueue/1`, called by `Portal.Builders.revoke/1` after its commit, queues
  two passes: one now, and one an hour later for an upload that finished
  during the first. Does nothing (`{:ok, :off}`) unless this node uploads
  (`Portal.ArtifactStore.Remote.Config.uploading?/0`). Runs under the writer
  lock; while another run holds it the job snoozes for five minutes.
  """

  use Oban.Worker,
    queue: :artifact_remote,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:builder_id, :pass], states: :incomplete]

  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.{Config, Revoke}

  @second_pass_after_s 3_600

  @doc "Queues both passes for the builder `builder_id`."
  @spec enqueue(Ecto.UUID.t()) :: :ok
  def enqueue(builder_id) do
    {:ok, _} = Oban.insert(new(%{builder_id: builder_id, pass: 1}))

    {:ok, _} =
      Oban.insert(new(%{builder_id: builder_id, pass: 2}, schedule_in: @second_pass_after_s))

    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"builder_id" => builder_id}}) do
    if Config.uploading?(), do: locked_run(builder_id), else: {:ok, :off}
  end

  defp locked_run(builder_id) do
    case Remote.with_writer_lock(fn -> Revoke.run(builder_id) end) do
      {:ok, summary} -> {:ok, summary}
      :busy -> {:snooze, 300}
    end
  end
end
