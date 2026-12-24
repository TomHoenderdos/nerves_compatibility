defmodule Portal.Precompiled.Stream do
  @moduledoc """
  The precompiled streams the portal publishes. Each has its own manifest
  format: the official stream follows config, the beta stream is always 3.
  """

  alias Portal.Precompiled.Manifests

  @type t :: :official | :beta

  @doc "The manifest format a stream writes."
  @spec format(t()) :: 2 | 3
  def format(:official), do: Manifests.format()
  def format(:beta), do: 3
end
