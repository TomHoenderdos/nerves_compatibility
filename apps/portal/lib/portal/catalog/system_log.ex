defmodule Portal.Catalog.SystemLog do
  @moduledoc """
  The full sanitized build log for one *failed* system result.

  A separate table so no dashboard, badge or JSON query on
  `catalog_system_results` can load a log body by accident: blob columns there
  once ran the node out of memory.

  One row per failed system result (unique index). Passing builds store
  nothing: they are most of the log bytes and almost none of the value.
  """

  use Ash.Resource, domain: Portal.Catalog, data_layer: AshPostgres.DataLayer

  postgres do
    table("catalog_system_logs")
    repo(Portal.Repo)
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([:body, :byte_size, :truncated, :system_result_id])
    end
  end

  identities do
    identity(:unique_system_result, [:system_result_id])
  end

  attributes do
    uuid_primary_key(:id)

    attribute :body, :string do
      allow_nil?(false)
      public?(true)
      # Stored verbatim: Ash would trim it and turn an empty log into nil.
      constraints(trim?: false, allow_empty?: true)
    end

    # Size before truncation, so the page can say what was dropped.
    attribute :byte_size, :integer do
      public?(true)
    end

    attribute :truncated, :boolean do
      allow_nil?(false)
      default(false)
      public?(true)
    end

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :system_result, Portal.Catalog.SystemResult do
      allow_nil?(false)
      public?(true)
    end
  end
end
