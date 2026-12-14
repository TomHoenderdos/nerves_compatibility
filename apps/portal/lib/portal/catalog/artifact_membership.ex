defmodule Portal.Catalog.ArtifactMembership do
  @moduledoc """
  Records that one build's file manifest includes one stored blob. The owner is
  a `SystemResult`, `ToolchainBuild`, `HostNativeBuild`, `DeterministicBuild` or
  `PinnedBuild`; the `one_owner` check constraint allows exactly one.

  `Portal.Catalog.Artifact` is the *registry* (one row per sha256: "these bytes
  are on disk"); this table is the *membership* (one row per build and sha256).
  They are separate because the relation is many-to-many: identical `.beam`
  files are common across targets, and one owner column per blob made every
  later build's manifest come back empty.

  A row means the sha is in that build's own file manifest, which is what the
  precompiled API publishes. Dependency blobs stay in the registry without a
  membership (their manifests are stripped at ingest). A blob without a
  membership is never served, so `Portal.ArtifactStore.Gc` removes it once
  nothing names it and it is past its minimum age.
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("catalog_artifact_memberships")
    repo(Portal.Repo)

    custom_indexes do
      index([:system_result_id])
      index([:toolchain_build_id])
      index([:host_native_build_id])
      index([:deterministic_build_id])
      index([:pinned_build_id])
      index([:sha256])
    end

    check_constraints do
      check_constraint(:toolchain_build_id, "one_owner",
        check:
          "num_nonnulls(system_result_id, toolchain_build_id, host_native_build_id, " <>
            "deterministic_build_id, pinned_build_id) = 1",
        message: "exactly one owner"
      )
    end

    # The default names are over Postgres's 63-character limit.
    identity_index_names(
      unique_toolchain_build_sha256: "catalog_artifact_memberships_toolchain_build_sha256_index",
      unique_host_native_build_sha256:
        "catalog_artifact_memberships_host_native_build_sha256_index",
      unique_deterministic_build_sha256:
        "catalog_artifact_memberships_deterministic_build_sha256_index",
      unique_pinned_build_sha256: "catalog_artifact_memberships_pinned_build_sha256_index"
    )
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([:sha256, :system_result_id])
    end

    # No upsert: `insert_new/3` inserts with `ON CONFLICT DO NOTHING`.
  end

  identities do
    # Full, not partial, unique indexes: an old release's bare `ON CONFLICT`
    # cannot match a partial index, and NULL owners never conflict anyway.
    identity(:unique_system_result_sha256, [:system_result_id, :sha256])

    identity(:unique_toolchain_build_sha256, [:toolchain_build_id, :sha256])

    identity(:unique_host_native_build_sha256, [:host_native_build_id, :sha256])

    identity(:unique_deterministic_build_sha256, [:deterministic_build_id, :sha256])

    identity(:unique_pinned_build_sha256, [:pinned_build_id, :sha256])
  end

  attributes do
    uuid_primary_key(:id)

    attribute :sha256, :string do
      allow_nil?(false)
      public?(true)
    end

    create_timestamp(:inserted_at)
  end

  relationships do
    belongs_to :system_result, Portal.Catalog.SystemResult do
      allow_nil?(true)
      public?(true)
    end

    belongs_to :toolchain_build, Portal.Catalog.ToolchainBuild do
      allow_nil?(true)
      public?(true)
    end

    belongs_to :host_native_build, Portal.Catalog.HostNativeBuild do
      allow_nil?(true)
      public?(true)
    end

    belongs_to :deterministic_build, Portal.Catalog.DeterministicBuild do
      allow_nil?(true)
      public?(true)
    end

    belongs_to :pinned_build, Portal.Catalog.PinnedBuild do
      allow_nil?(true)
      public?(true)
    end
  end

  @owners [
    :system_result_id,
    :toolchain_build_id,
    :host_native_build_id,
    :deterministic_build_id,
    :pinned_build_id
  ]

  # Two columns a row: far under Postgres's 65,535 bind parameters.
  @insert_chunk 5_000

  @doc """
  Inserts the memberships of `shas` that the build `owner_id`, in the owner
  column `owner`, does not hold yet, and returns `:ok`.

  A membership is the whole row, so one the table holds already is left as
  it is: the insert is `ON CONFLICT (<owner>, sha256) DO NOTHING`, which
  neither writes that row again nor locks it. An upsert here (`DO UPDATE SET
  sha256 = EXCLUDED.sha256`, the conflict key named alone) wrote every such
  row again and held its lock until the ingest transaction ended. A
  membership another transaction is inserting at the same time is waited on,
  as any insert of the same key is: when that one commits, this one does
  nothing; when it rolls back, this one inserts the row.

  Ash has no create that does nothing on conflict, so the insert is Ecto's;
  the id and `inserted_at` are the table's defaults. The shas are inserted
  once each, in order. A failed insert raises, as the ingest's other
  statements do.
  """
  @spec insert_new(atom(), Ecto.UUID.t(), [String.t()]) :: :ok
  def insert_new(owner, owner_id, shas) when owner in @owners do
    id = Ecto.UUID.dump!(owner_id)

    shas
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.chunk_every(@insert_chunk)
    |> Enum.each(fn chunk ->
      Portal.Repo.insert_all(
        "catalog_artifact_memberships",
        Enum.map(chunk, &%{:sha256 => &1, owner => id}),
        on_conflict: :nothing,
        conflict_target: [owner, :sha256]
      )
    end)
  end
end
