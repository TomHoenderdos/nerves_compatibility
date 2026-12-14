defmodule Portal.Workers.PrecompiledBatch do
  @moduledoc """
  Every 15 minutes, sign a batch naming every package's precompiled manifest
  bytes, rendering only the packages whose inputs changed since the last batch
  (`Portal.Precompiled.Batches`). The job must finish inside its slot: the
  uniqueness below skips a cron insert while the previous job still runs,
  halving the cadence. Runs on `:maintenance`, which only the web host serves:
  the signers and the rsynced artifact files live there. With no signer
  configured (no file key and no KMS or local key) the job cancels; builders
  never sign. Every other failure errors, so Oban retries and the failure is
  visible: a signer refusal (`Portal.Precompiled.Signer`), KMS unavailable, or
  a storage error. Nothing is stored then; the last good batch keeps serving.

  Timeout 2 hours: a full render plus one KMS signature per configured key
  (`Signer.Kms.worst_case_ms/0`) fits inside it. Lifeline's `rescue_after`
  (3 hours) stays above it; `Portal.ObanConfigTest` asserts both.
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger
  alias Portal.Precompiled.Batches

  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(2)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case Batches.build_and_sign() do
      {:ok, batch} ->
        Logger.info(
          "precompiled batch #{batch.sequence} signed, #{batch.manifest_count} manifests"
        )

        :ok

      {:error, :no_signer} ->
        {:cancel, :no_signer}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
