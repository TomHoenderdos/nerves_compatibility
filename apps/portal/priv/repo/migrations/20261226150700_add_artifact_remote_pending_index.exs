defmodule Portal.Repo.Migrations.AddArtifactRemotePendingIndex do
  @moduledoc """
  A partial index over the artifacts with no verified object store copy, for
  the uploader's sweep over pending rows. It shrinks as uploads verify.

  Non-unique and built `CONCURRENTLY`, so the release still serving keeps
  reading and ingesting while it builds; no `ON CONFLICT` targets it.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create_if_not_exists(
      index(:catalog_artifacts, [:sha256],
        name: "catalog_artifacts_remote_pending_index",
        where: "remote_verified_at IS NULL",
        concurrently: true
      )
    )
  end

  def down do
    drop_if_exists(
      index(:catalog_artifacts, [:sha256],
        name: "catalog_artifacts_remote_pending_index",
        concurrently: true
      )
    )
  end
end
