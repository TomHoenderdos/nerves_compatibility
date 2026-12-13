defmodule Portal.Precompiled.SigningKeyList do
  @moduledoc """
  A signing key list this portal fetched and checked (`Portal.Precompiled.SigningKeys`):
  its version, dates, the envelope bytes exactly as fetched, and the payload.
  Rows are never deleted. Under a tiered served root, a row its intermediate
  keys do not sign gets `refused_at` once a list they sign arrives with a
  version at most the row's; a refused row never counts again. Versions are
  unique among the rows not refused. `root_version` is the tiered root a row
  was verified under when stored; a store under an older root never refuses
  it.
  """
  use Ash.Resource, domain: Portal.Precompiled, data_layer: AshPostgres.DataLayer

  postgres do
    table("precompiled_signing_key_lists")
    repo(Portal.Repo)
    identity_wheres_to_sql(unique_version: "refused_at IS NULL")
  end

  actions do
    defaults([:read])

    create :create do
      accept([:version, :issued_at, :expires_at, :body, :payload, :root_version])
    end

    update :refuse do
      accept([:refused_at])
    end
  end

  identities do
    identity(:unique_version, [:version], where: expr(is_nil(refused_at)))
  end

  # Bytes, not strings: a string attribute would trim them, and both are
  # served or compared exactly as fetched.
  attributes do
    uuid_primary_key(:id)
    attribute(:version, :integer, allow_nil?: false, public?: true)
    attribute(:issued_at, :utc_datetime_usec, allow_nil?: false, public?: true)
    attribute(:expires_at, :utc_datetime_usec, allow_nil?: false, public?: true)
    attribute(:body, :binary, allow_nil?: false, public?: true)
    attribute(:payload, :binary, allow_nil?: false, public?: true)
    attribute(:refused_at, :utc_datetime_usec, allow_nil?: true, public?: true)
    attribute(:root_version, :integer, allow_nil?: true, public?: true)
    create_timestamp(:inserted_at)
  end
end
