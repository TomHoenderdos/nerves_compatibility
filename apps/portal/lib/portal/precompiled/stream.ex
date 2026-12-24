defmodule Portal.Precompiled.Stream do
  @moduledoc """
  The precompiled streams the portal publishes. Each has its own manifest
  format: the official stream follows config, the beta stream is always 3.
  Each also has its own batch table and its own memo of rendered manifests.
  """

  alias Portal.Precompiled.{Batch, BetaBatch, Manifests}

  @type t :: :official | :beta

  @doc "The manifest format a stream writes."
  @spec format(t()) :: 2 | 3
  def format(:official), do: Manifests.format()
  def format(:beta), do: 3

  @doc "The resource a stream's batches are stored as."
  @spec resource(t()) :: module()
  def resource(:official), do: Batch
  def resource(:beta), do: BetaBatch

  @doc "The ETS table that remembers a stream's manifests between batches."
  @spec memo(t()) :: atom()
  def memo(:official), do: Portal.Precompiled.Batches.Memo
  def memo(:beta), do: Portal.Precompiled.Batches.BetaMemo

  @doc """
  Whether a stream's batches carry content origins. The beta does not: the
  CDN pulls by-sha manifests from the official path, which has no format 3.
  """
  @spec content?(t()) :: boolean()
  def content?(:official), do: true
  def content?(:beta), do: false
end
