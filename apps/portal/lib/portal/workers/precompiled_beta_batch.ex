defmodule Portal.Workers.PrecompiledBetaBatch do
  @moduledoc """
  Hourly, sign a batch of the beta stream (`Portal.Precompiled.Batches`,
  `Portal.Precompiled.Beta`). Does nothing while the beta is off. Same queue,
  uniqueness, timeout and failure handling as `Portal.Workers.PrecompiledBatch`;
  `Portal.ObanConfigTest` asserts Lifeline's `rescue_after` stays above it.
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger
  alias Portal.Precompiled.{Batches, Beta}

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(2)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Beta.enabled?(), do: sign(), else: :ok
  end

  defp sign do
    case Batches.build_and_sign(:beta) do
      {:ok, batch} ->
        Logger.info(
          "precompiled beta batch #{batch.sequence} signed, #{batch.manifest_count} manifests"
        )

        :ok

      {:error, :beta_off} ->
        :ok

      {:error, :no_signer} ->
        {:cancel, :no_signer}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
