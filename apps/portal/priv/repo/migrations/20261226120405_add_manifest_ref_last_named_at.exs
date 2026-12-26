defmodule Portal.Repo.Migrations.AddManifestRefLastNamedAt do
  @moduledoc """
  Updates resources based on their most recent snapshots.

  Generated with `mix ash_postgres.generate_migrations`, trimmed to this table.
  """

  use Ecto.Migration

  def up do
    alter table(:precompiled_manifest_refs) do
      add(:last_named_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end
  end

  def down do
    alter table(:precompiled_manifest_refs) do
      remove(:last_named_at)
    end
  end
end
