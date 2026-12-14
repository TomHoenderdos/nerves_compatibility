defmodule Portal.Catalog.Run do
  @moduledoc """
  One scan execution for a (package, version, image_digest). Envelope of
  the legacy `result.json`.
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("catalog_runs")
    repo(Portal.Repo)

    custom_indexes do
      index([:scan_request_id])
      index([:finished_at])
      index([:builder_id])

      # Serves `Portal.Catalog.LatestRun` and carry sources; also replaces the
      # plain `package_id` index, of which it is a strict prefix.
      index([:package_id, {:desc, :finished_at}, {:desc, :inserted_at}],
        name: "catalog_runs_package_latest_index"
      )
    end
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([
        :run_id,
        :package_id,
        :version_tested,
        :image_digest,
        :overall_status,
        :footprint,
        :toolchain,
        :argus,
        :deps_lock,
        :package_checksum,
        :declared,
        :log,
        :started_at,
        :finished_at,
        :scan_request_id,
        :builder_id,
        :arch
      ])
    end

    update :update do
      accept([
        :overall_status,
        :footprint,
        :toolchain,
        :log,
        :started_at,
        :finished_at,
        :scan_request_id
      ])
    end

    update :revoke do
      change(set_attribute(:revoked_at, &DateTime.utc_now/0))
    end
  end

  identities do
    identity(:unique_run_id, [:run_id])
  end

  attributes do
    uuid_primary_key(:id)

    attribute :run_id, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :version_tested, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :image_digest, :string do
      public?(true)
    end

    # A version is built once on whichever architecture got it
    # (`Portal.Workers.RemoteBuild` dedups), so this records which.
    attribute :arch, :string do
      public?(true)
    end

    attribute :overall_status, :atom do
      public?(true)
      constraints(one_of: [:pass, :fail, :error, :skipped, :unknown])
    end

    attribute :footprint, :map do
      public?(true)
    end

    # A stored `.beam` is only reusable against a matching OTP major, so
    # consumers must know what it was built with.
    attribute :toolchain, :map do
      public?(true)
    end

    # Advisory only: never read by any status.
    attribute :argus, :map do
      public?(true)
    end

    # Dependencies' macros expand into the package's BEAMs, so a client reuses
    # a build only when its own lock matches this closure.
    attribute :deps_lock, :map do
      public?(true)
    end

    # A client compares this with its own lock entry before using the files.
    attribute :package_checksum, :string do
      public?(true)
    end

    # Published as the manifest's `build.declared` for a client's ranking.
    attribute :declared, {:array, :map} do
      public?(true)
    end

    attribute :log, :string do
      public?(true)
    end

    attribute :started_at, :utc_datetime_usec do
      public?(true)
    end

    attribute :finished_at, :utc_datetime_usec do
      public?(true)
    end

    # Manifests and batches skip revoked runs; clients see it with the next batch.
    attribute :revoked_at, :utc_datetime_usec do
      public?(true)
    end

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :package, Portal.Catalog.Package do
      allow_nil?(false)
      public?(true)
    end

    belongs_to :scan_request, Portal.ScanRequests.ScanRequest do
      allow_nil?(true)
      public?(true)
      attribute_type(:uuid)
      define_attribute?(true)
    end

    belongs_to :builder, Portal.Builders.Builder do
      allow_nil?(true)
      public?(true)
      attribute_type(:uuid)
      define_attribute?(true)
    end

    has_many :system_results, Portal.Catalog.SystemResult do
      public?(true)
    end
  end
end
