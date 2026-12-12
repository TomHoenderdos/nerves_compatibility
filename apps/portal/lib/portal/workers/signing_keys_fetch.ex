defmodule Portal.Workers.SigningKeysFetch do
  @moduledoc """
  Every 15 minutes on the web host: fetch the signing key list from the
  public bucket the weekly job writes (`PRECOMPILED_SIGNING_KEYS_URL`) and
  store a new version (`Portal.Precompiled.SigningKeys`). Without a URL the
  job cancels. A refused list errors, so Oban shows why; the stored list
  keeps serving.
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  require Logger
  alias Portal.Precompiled.SigningKeys

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case SigningKeys.fetch_and_store() do
      {:ok, :stored} ->
        Logger.info("precompiled signing key list stored")
        :ok

      {:ok, :unchanged} ->
        :ok

      {:error, :no_url} ->
        {:cancel, :no_signing_keys_url}

      {:error, why} ->
        Logger.error("precompiled signing key list refused: #{inspect(why)}")
        {:error, why}
    end
  end
end
