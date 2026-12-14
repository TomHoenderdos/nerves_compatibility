defmodule Portal.Precompiled.ForeignPriv do
  @moduledoc """
  Foreign priv builds: a build whose compile wrote Kino.JS archives into
  kino's priv. Such a build counts only while its list's run mark is its own
  `run_id` (`counted/1`). It renders only as an entry of kind foreign while the
  `foreign_priv_enabled` setting is on (`Portal.Catalog`); kino's own builds
  render only as foreign too (`target?/1`).
  """

  @doc "A build's foreign entries while they are its own run's, else `[]`."
  @spec counted(map()) :: [map()]
  def counted(%{foreign_priv: [_ | _] = list, run_id: run_id, foreign_priv_run_id: run_id})
      when is_binary(run_id),
      do: list

  def counted(_build), do: []

  @spec enabled?() :: boolean()
  def enabled?, do: Portal.Settings.get().foreign_priv_enabled == true

  @doc "Whether `package` is the app foreign builds write into, whose own builds 0b moves."
  @spec target?(String.t() | nil) :: boolean()
  def target?(package), do: package == Compatibility.ForeignPriv.target()
end
