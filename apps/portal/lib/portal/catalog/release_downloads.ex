defmodule Portal.Catalog.ReleaseDownloads do
  @moduledoc """
  hex.pm's all-time download count for one package version, as
  `Portal.Workers.ReleaseDownloadsRefresh` last fetched it.

  `Portal.Catalog.toolchain_backlog/3` orders versions by it, so the release
  projects actually lock builds first. Keyed by name and version, not a package
  row, because the backlog joins on names. A nil `downloads` means hex.pm gave
  no usable count; that version sorts last.
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("catalog_release_downloads")
    repo(Portal.Repo)
  end

  actions do
    defaults([:read])

    create :upsert do
      accept([:package, :version, :downloads, :fetched_at])
      upsert?(true)
      upsert_identity(:unique_release)
      upsert_fields([:downloads, :fetched_at])
    end
  end

  identities do
    identity(:unique_release, [:package, :version])
  end

  attributes do
    uuid_primary_key(:id)

    attribute :package, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :version, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :downloads, :integer do
      public?(true)
      constraints(min: 0)
    end

    attribute :fetched_at, :utc_datetime_usec do
      allow_nil?(false)
      public?(true)
    end

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end
end
