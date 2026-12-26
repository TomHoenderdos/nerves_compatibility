defmodule Portal.Repo.Migrations.AddArtifactLedgerClears do
  @moduledoc """
  One row counting the clears of verified object store marks
  (`Portal.ArtifactStore.Remote.clear_verified/1`), which the batch memo's
  fingerprint reads so that a clear renders every package again.

  A new table nothing else reads or writes, so the release still serving
  during the deploy window is unaffected.
  """

  use Ecto.Migration

  def up do
    create table(:catalog_artifact_ledger_clears, primary_key: false) do
      add(:id, :smallint, primary_key: true)
      add(:clears, :bigint, null: false, default: 0)
    end

    execute("INSERT INTO catalog_artifact_ledger_clears (id, clears) VALUES (1, 0)")
  end

  def down do
    drop(table(:catalog_artifact_ledger_clears))
  end
end
