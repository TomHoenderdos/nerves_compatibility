defmodule Portal.Repo.Migrations.AddPrecompiledSigningKeyListRootVersion do
  @moduledoc """
  `precompiled_signing_key_lists.root_version`: the tiered root a list was
  verified under when stored (`Portal.Precompiled.SigningKeyList`). Add-only:
  one nullable column; the release before this one never reads it.
  """

  use Ecto.Migration

  def up do
    alter table(:precompiled_signing_key_lists) do
      add(:root_version, :bigint)
    end
  end

  def down do
    alter table(:precompiled_signing_key_lists) do
      remove(:root_version)
    end
  end
end
