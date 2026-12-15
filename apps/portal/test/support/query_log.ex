defmodule Portal.Test.QueryLog do
  @moduledoc """
  The SQL of every `Portal.Repo` query run while a function runs, from any
  process. Meant for sync tests: an async test's queries would be caught too.
  """

  @event [:portal, :repo, :query]

  @spec capture((-> result)) :: {result, [String.t()]} when result: term()
  def capture(fun) do
    ref = :telemetry_test.attach_event_handlers(self(), [@event])

    try do
      result = fun.()
      {result, drain(ref, [])}
    after
      :telemetry.detach(ref)
    end
  end

  @doc "The Ecto SELECTs of `table` among `queries`."
  @spec selects([String.t()], String.t()) :: [String.t()]
  def selects(queries, table),
    do: Enum.filter(queries, &(&1 =~ ~r/^SELECT .* FROM "#{table}"/s))

  defp drain(ref, acc) do
    receive do
      {@event, ^ref, _measurements, %{query: query}} -> drain(ref, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
