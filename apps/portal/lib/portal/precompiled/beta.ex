defmodule Portal.Precompiled.Beta do
  @moduledoc """
  Whether the beta stream (`Portal.Precompiled.Stream`) is on: not switched off
  by `NCC_PRECOMPILED_BETA=0`, and the next root directory
  (`Portal.Precompiled.Roots.next_dir/0`) holds a root above the official one.
  A broken next-root directory turns it off and is logged once per message.
  """

  require Logger

  alias Portal.Precompiled.Roots

  @spec enabled?() :: boolean()
  def enabled? do
    with true <- config_on?(),
         {:ok, official, _bytes, _root} <- Roots.latest(),
         {:ok, all} <- Roots.all(:beta) do
      {beta, _bytes, _root} = List.last(all)
      beta > official
    else
      {:error, why} ->
        warn_once(why)
        false

      _ ->
        false
    end
  end

  defp config_on?, do: Application.get_env(:portal, __MODULE__, [])[:enabled] != false

  # One warning per distinct message, so an hourly job does not repeat itself.
  defp warn_once(why) do
    key = {__MODULE__, :warned, why}

    if :persistent_term.get(key, nil) == nil do
      :persistent_term.put(key, true)
      Logger.warning("precompiled beta stream off: #{inspect(why)}")
    end
  end
end
