defmodule Portal.Repo.Migrations.AddPrecompiledSigningKeyLists do
  @moduledoc """
  `precompiled_signing_key_lists`: each signing key list version this portal
  fetched and checked (`Portal.Precompiled.SigningKeyList`). Add-only: a new
  table and a unique index on `version` among the rows not refused; the
  release before this one never reads it.
  """

  use Ecto.Migration

  def up do
    create table(:precompiled_signing_key_lists, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version, :bigint, null: false)
      add(:issued_at, :utc_datetime_usec, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:body, :binary, null: false)
      add(:payload, :binary, null: false)
      add(:refused_at, :utc_datetime_usec)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:precompiled_signing_key_lists, [:version],
        name: "precompiled_signing_key_lists_unique_version_index",
        where: "refused_at IS NULL"
      )
    )
  end

  def down do
    drop_if_exists(
      unique_index(:precompiled_signing_key_lists, [:version],
        name: "precompiled_signing_key_lists_unique_version_index",
        where: "refused_at IS NULL"
      )
    )

    drop(table(:precompiled_signing_key_lists))
  end
end
