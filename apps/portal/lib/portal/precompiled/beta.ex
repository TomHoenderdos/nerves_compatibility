defmodule Portal.Precompiled.Beta do
  @moduledoc """
  Whether the beta stream (`Portal.Precompiled.Stream`) is on: while the next
  root directory (`Portal.Precompiled.Roots.next_dir/0`) holds a root above
  the official one.
  """

  alias Portal.Precompiled.Roots

  @spec enabled?() :: boolean()
  def enabled? do
    with {:ok, official, _bytes, _root} <- Roots.latest(),
         {:ok, beta, _beta_bytes, _beta_root} <- Roots.latest(:beta) do
      beta > official
    else
      _ -> false
    end
  end
end
