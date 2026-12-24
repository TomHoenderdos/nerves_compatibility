defmodule Portal.Precompiled.BetaBatch do
  @moduledoc """
  One signed batch of the beta stream (`Portal.Precompiled.Stream`): the
  columns of `Portal.Precompiled.Batch` in a table of its own, so the
  official table, its index and its queries never meet a beta row.
  """
  use Ash.Resource, domain: Portal.Precompiled, data_layer: AshPostgres.DataLayer

  postgres do
    table("precompiled_beta_batches")
    repo(Portal.Repo)
  end

  actions do
    defaults([:read])

    create :create do
      accept([
        :sequence,
        :issued_at,
        :expires_at,
        :payload,
        :signatures,
        :manifest_count,
        :signed_digest,
        :signer_refs
      ])
    end
  end

  identities do
    identity(:unique_sequence, [:sequence])
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:sequence, :integer, allow_nil?: false, public?: true)
    attribute(:issued_at, :utc_datetime_usec, allow_nil?: false, public?: true)
    attribute(:expires_at, :utc_datetime_usec, allow_nil?: false, public?: true)
    attribute(:payload, :string, allow_nil?: false, public?: true)
    attribute(:signatures, {:array, :map}, allow_nil?: false, public?: true)
    attribute(:manifest_count, :integer, allow_nil?: false, public?: true)
    # Audit: the SHA-256 of the prefixed message, and the signer names (KMS key versions).
    attribute(:signed_digest, :string, allow_nil?: true, public?: true)
    attribute(:signer_refs, {:array, :string}, allow_nil?: true, public?: true)
    create_timestamp(:inserted_at)
  end
end
