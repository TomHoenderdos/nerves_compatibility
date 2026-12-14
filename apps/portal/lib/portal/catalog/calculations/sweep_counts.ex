defmodule Portal.Catalog.Calculations.SweepCounts do
  @moduledoc """
  A sweep's job counts (`Portal.BulkRebuild.status/1`), loaded for a whole page
  of sweeps in one call (`status_many/1`) instead of one query per row.
  """
  use Ash.Resource.Calculation

  @impl true
  def calculate(sweeps, _opts, _context) do
    counts = Portal.BulkRebuild.status_many(Enum.map(sweeps, & &1.id))
    Enum.map(sweeps, &Map.fetch!(counts, &1.id))
  end
end
