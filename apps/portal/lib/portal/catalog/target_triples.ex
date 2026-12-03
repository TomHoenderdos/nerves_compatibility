defmodule Portal.Catalog.TargetTriples do
  @moduledoc """
  The target triples a failed build asked for and did not get, read from its
  log. Only `rustler_precompiled`'s message has a known shape today:

      ** (RuntimeError) precompiled NIF is not available for this target: "arm-unknown-linux-gnueabihf".

  Other precompilers print different text; their logs yield nothing, and the
  package page then leaves the maintainer box out.
  """

  @rustler ~r/precompiled NIF is not available for this target: "([^"\s]+)"/

  @spec missing([String.t() | nil]) :: [String.t()]
  def missing(logs) do
    logs
    |> Enum.flat_map(fn
      log when is_binary(log) ->
        Regex.scan(@rustler, log, capture: :all_but_first) |> List.flatten()

      _ ->
        []
    end)
    |> Enum.uniq()
  end
end
