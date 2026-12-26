defmodule Portal.Workers.ArtifactRemoteRevoke do
  @moduledoc """
  Oban worker that takes a revoked builder's files out of the object store
  (`Portal.ArtifactStore.Remote.Revoke`), on `:artifact_remote` (the web host).

  `enqueue/1`, called by `Portal.Builders.revoke/1` after its commit, queues
  two passes: one now, and one an hour later for an upload that finished
  during the first. Does nothing (`{:ok, :off}`) unless this node uploads
  (`Portal.ArtifactStore.Remote.Config.uploading?/0`). Runs under the writer
  lock; while another run holds it the job snoozes for five minutes. A pass
  with a failure or stopped by the store returns an error, so Oban tries it
  again, three attempts in all.
  """

  use Oban.Worker,
    queue: :artifact_remote,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:builder_id, :pass], states: :incomplete]

  require Logger

  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.{Config, Revoke}

  @second_pass_after_s 3_600

  @doc """
  Queues both passes for the builder `builder_id`. A failed insert is logged,
  not raised: the revocation it follows has committed.
  """
  @spec enqueue(Ecto.UUID.t()) :: :ok
  def enqueue(builder_id) do
    insert(new(%{builder_id: builder_id, pass: 1}), builder_id)
    insert(new(%{builder_id: builder_id, pass: 2}, schedule_in: @second_pass_after_s), builder_id)
  end

  defp insert(changeset, builder_id) do
    case Oban.insert(changeset) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "artifact remote revoke: builder=#{builder_id} pass not queued: #{inspect(reason)}"
        )

        :ok
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"builder_id" => builder_id}}) do
    if Config.uploading?() do
      locked_run(builder_id)
    else
      Logger.warning(
        "artifact remote revoke: builder=#{builder_id} skipped, this node does not upload; " <>
          "queue the pass again once it does if the store still holds its files"
      )

      {:ok, :off}
    end
  end

  # An incomplete pass is an error, so Oban's attempts send its failures again.
  defp locked_run(builder_id) do
    case Remote.with_writer_lock(fn -> Revoke.run(builder_id) end) do
      {:ok, %{failed: 0, stopped_by_store: false} = summary} -> {:ok, summary}
      {:ok, summary} -> {:error, {:incomplete, summary}}
      :busy -> {:snooze, 300}
    end
  end
end
