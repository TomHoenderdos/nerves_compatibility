defmodule Portal.Catalog.RelocationMark do
  @moduledoc """
  Sets `relocation_run_id` on every toolchain build write: the write's own
  `run_id` when it sets a `relocation` record, else nil. The record counts only
  while that run is still the row's (`Portal.Precompiled.Relocated.counted/1`),
  so a release that rewrites `run_id` but not these columns cannot keep it alive.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    run_id =
      case Ash.Changeset.get_attribute(changeset, :relocation) do
        %{} -> Ash.Changeset.get_attribute(changeset, :run_id)
        _ -> nil
      end

    Ash.Changeset.force_change_attribute(changeset, :relocation_run_id, run_id)
  end
end
