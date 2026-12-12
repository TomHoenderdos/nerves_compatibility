defmodule Portal.Precompiled.SigningKeyList do
  @moduledoc """
  A signing key list this portal fetched and checked (`Portal.Precompiled.SigningKeys`):
  its version, dates, the envelope bytes exactly as fetched, and the payload.
  Inserted once per version and never changed; the newest is served at
  `keys/signing.json`.
  """
  use Ash.Resource, domain: Portal.Precompiled, data_layer: AshPostgres.DataLayer

  postgres do
    table("precompiled_signing_key_lists")
    repo(Portal.Repo)
  end

  actions do
    defaults([:read])

    create :create do
      accept([:version, :issued_at, :expires_at, :body, :payload])
    end
  end

  identities do
    identity(:unique_version, [:version])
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
    create_timestamp(:inserted_at)
  end
end
