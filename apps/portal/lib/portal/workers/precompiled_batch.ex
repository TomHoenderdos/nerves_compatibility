defmodule Portal.Workers.PrecompiledBatch do
  @moduledoc """
  Every 15 minutes, sign a batch naming every package's precompiled manifest
  bytes, rendering only the packages whose inputs changed since the last batch
  (`Portal.Precompiled.Batches`). The job must finish inside its slot: the
  uniqueness below skips a cron insert while the previous job is still
  executing, which is how a ~15-minute render of every package made the
  cadence 30 minutes. Runs on `:maintenance`, which only the web host serves:
  the signers and the rsynced artifact files live there.

  With no signer configured (no file key and no KMS or local key) the job
  cancels; builders never sign. Every other failure errors, so Oban retries
  and the failure is visible: a signer refusal (`Portal.Precompiled.Signer`:
  no served root, a key the served root or the signing key list does not
  accept, a signature that does not verify), KMS unavailable, or a storage
  error. Nothing is stored then, and the last good batch keeps serving.

  Timeout 2 hours: a full render took up to about 38 minutes on production
  (`Batches`, "Renders run in lanes"), and one KMS signature takes at most
  about 3.7 minutes (`Signer.Kms.worst_case_ms/0`: 4 attempts, each a token
  and a sign request of at most 5 + 10 + 10 s, plus 1 + 4 + 16 s of backoff),
  once per configured KMS key. Lifeline's `rescue_after` (3 hours) stays
  above it; `Portal.ObanConfigTest` asserts both.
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
