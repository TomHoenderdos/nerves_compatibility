defmodule Portal.Catalog.Package do
  @moduledoc """
  One row per Hex package.
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("catalog_packages")
    repo(Portal.Repo)

    # No unique index on `name` here: the `:unique_name` identity creates it.
    custom_indexes do
      # `/packages` search is `name LIKE '%term%'`, which no btree serves. Needs `pg_trgm`.
      index(["name gin_trgm_ops"], name: "catalog_packages_name_trgm_index", using: "gin")
    end
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([:name, :description, :latest_version, :last_run_at, :native_components])
    end

    update :update do
      accept([:description, :latest_version, :last_run_at])
    end

    # Only a run of the latest version or a newer one writes here (`Portal.Catalog.LatestRun`).
    update :ingested do
      accept([:description, :latest_version, :last_run_at, :native_components])
    end

    # Separate from `:update` so a stale hex.pm metadata fetch cannot clobber a
    # freshly ingested `latest_version`.
    update :update_hex_meta do
      accept([:hex_links, :hex_owners, :hex_downloads_recent, :hex_downloads_all])
      change(set_attribute(:hex_meta_fetched_at, &DateTime.utc_now/0))
    end

    create :upsert do
      accept([:name, :description, :latest_version, :last_run_at, :native_components])
      upsert?(true)
      upsert_identity(:unique_name)
      upsert_fields([:description, :latest_version, :last_run_at, :native_components])
    end
  end

  identities do
    identity(:unique_name, [:name])
  end

  attributes do
    uuid_primary_key(:id)

    attribute :name, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :description, :string do
      public?(true)
    end

    # Highest version with a run; ingest only moves it up (`Portal.Catalog.LatestRun`).
    attribute :latest_version, :string do
      public?(true)
    end

    # Registry latest when a patch release earned no full run: a toolchain
    # build candidate (`Portal.Catalog.toolchain_backlog/3`), never shown.
    attribute :hex_latest_version, :string do
      public?(false)
    end

    attribute :last_run_at, :utc_datetime do
      public?(true)
    end

    attribute :native_components, :map do
      public?(true)
    end

    # Stored so page renders never call hex.pm. Values are filtered to absolute
    # http/https URLs by `Portal.HexPm.package_metadata/1`.
    attribute :hex_links, :map do
      public?(true)
    end

    # Usernames only: `Portal.HexPm.package_metadata/1` drops owner emails at the boundary.
    attribute :hex_owners, {:array, :string} do
      public?(true)
    end

    # `recent` is hex.pm's 90-day window, `all` lifetime. Nil means unknown and sorts last.
    attribute :hex_downloads_recent, :integer do
      public?(true)
    end

    attribute :hex_downloads_all, :integer do
      public?(true)
    end

    # Nil means never fetched: the backfill's work list, and "not looked yet" vs "no links".
    attribute :hex_meta_fetched_at, :utc_datetime do
      public?(true)
    end

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  relationships do
    has_many :runs, Portal.Catalog.Run do
      public?(true)
    end
  end
end
