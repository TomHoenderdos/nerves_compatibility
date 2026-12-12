defmodule Portal.Repo.Migrations.AddRebuildPerSweepSetting do
  @moduledoc """
  The pace of the slow rebuild of builds a `builder_version` bump froze
  (`Portal.Workers.ToolchainSweep`): `rebuild_per_sweep`, 0 (off).

  Add-only for the release still running during the deploy window: an
  integer with a constant default, which an older release's upsert of the
  settings row leaves as it is.
  """

  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:settings) do
      add(:rebuild_per_sweep, :integer, null: false, default: 0)
    end
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:settings) do
      remove(:rebuild_per_sweep)
    end
  end
end
