defmodule Portal.Workers.HostNativeOriginCheck do
  @moduledoc """
  Oban worker (queue `:intake`, the web host's, an hourly cron) that runs B1's
  origin re-check (`Portal.HostNative.OriginCheck`): each served
  exact-origin build's upstream archive fetched again, its builds revoked on
  another sum or a missing asset. HTTP to third parties, not a compile.

  Runs while the `host_native_enabled` setting is on and the check is
  (`config :portal, #{inspect(__MODULE__)}, enabled:`, on by default,
  `NCC_HOST_NATIVE_ORIGIN_CHECK=0` turns it off; `max_per_run` archives,
  default 50, `NCC_HOST_NATIVE_ORIGIN_CHECK_MAX`): up to 1,200 archive checks
  a day, raise it when more archives are due than that.
  """

  use Oban.Worker,
    queue: :intake,
    max_attempts: 1,
    unique: [period: 3000, states: :incomplete]

  require Logger

  alias Portal.HostNative.{OriginCheck, OriginFetch}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    config = Application.get_env(:portal, __MODULE__, [])

    if Keyword.get(config, :enabled, true) == true and Portal.HostNative.enabled?() do
      summary =
        OriginCheck.run(
          max: Keyword.get(config, :max_per_run, 50),
          fetch: Keyword.get(config, :fetch, &OriginFetch.fetch/1)
        )

      Logger.info("host-native origin check: #{inspect(summary)}")
    end

    :ok
  end
end
