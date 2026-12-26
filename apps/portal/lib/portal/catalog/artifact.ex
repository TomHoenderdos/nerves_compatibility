defmodule Portal.Catalog.Artifact do
  @moduledoc """
  Registry of content-addressed build artifacts (precompiled BEAM, NIFs, priv
  files). Blob lives on disk at `disk_path`; the database stores metadata only.

  One row per distinct sha256: a blob is shared by every build that produced
  those bytes, so ownership lives in `Portal.Catalog.ArtifactMembership`.

  `remote_verified_at` is the object store ledger: set once the blob was
  uploaded and a HEAD confirmed its size and sha, cleared (and the clear
  committed) before the object is deleted. NULL means no verified remote copy.
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("catalog_artifacts")
    repo(Portal.Repo)
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([:sha256, :byte_size, :disk_path])
    end

    create :upsert do
      accept([:sha256, :byte_size, :disk_path])
      upsert?(true)
      upsert_identity(:unique_sha256)
      upsert_fields([:byte_size, :disk_path])
    end

    update :update do
      accept([:byte_size, :disk_path])
    end
  end

  identities do
    identity(:unique_sha256, [:sha256])
  end

  attributes do
    uuid_primary_key(:id)

    attribute :sha256, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :byte_size, :integer do
      public?(true)
    end

    attribute :disk_path, :string do
      allow_nil?(false)
      public?(true)
    end

    # Written only by raw SQL in `Portal.ArtifactStore.Remote*`; no action accepts it.
    attribute :remote_verified_at, :utc_datetime_usec do
      allow_nil?(true)
      public?(true)
    end

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end
end
