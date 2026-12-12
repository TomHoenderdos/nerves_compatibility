defmodule Portal.Repo.Migrations.AddPrecompiledBatchSignerRefs do
  @moduledoc """
  `precompiled_batches`: the SHA-256 of the signed message and the signer
  names of each batch (`Portal.Precompiled.Batch`), for audit. Add-only: two
  nullable columns and no index; the release before this one never reads
  them, and its inserts leave them null.
  """

  use Ecto.Migration

  def up do
    alter table(:precompiled_batches) do
      add(:signed_digest, :text)
      add(:signer_refs, {:array, :text})
    end
  end

  def down do
    alter table(:precompiled_batches) do
      remove(:signer_refs)
      remove(:signed_digest)
    end
  end
end
