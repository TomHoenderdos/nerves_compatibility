defmodule Portal.Workers.ArtifactRemoteVerify do
  @moduledoc """
  Oban worker that runs one `Portal.ArtifactStore.Remote.Verify` report on
  `:artifact_remote`. It has no cron entry: an operator inserts it. It does
  nothing (`{:ok, :off}`) unless the node uploads
  (`Portal.ArtifactStore.Remote.Config.uploading?/0`), and takes no writer lock
  because it never PUTs or DELETEs.

  Optional args: `"sample_pct"` (a number from 0 to 100) and `"max_sample"`
  (a non-negative integer). Any other value is ignored.
  """

  use Oban.Worker,
    queue: :artifact_remote,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias Portal.ArtifactStore.Remote.{Config, Verify}

  @args [{"sample_pct", :sample_pct}, {"max_sample", :max_sample}]

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    if Config.uploading?(), do: {:ok, Verify.run(opts(args))}, else: {:ok, :off}
  end

  @doc false
  def opts(args) do
    for {name, key} <- @args, value = args[name], valid?(key, value), do: {key, value}
  end

  defp valid?(:sample_pct, value), do: is_number(value) and value >= 0 and value <= 100
  defp valid?(:max_sample, value), do: is_integer(value) and value >= 0
end
