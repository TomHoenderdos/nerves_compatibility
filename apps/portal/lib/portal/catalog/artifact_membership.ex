defmodule Portal.Catalog.ArtifactMembership do
  @moduledoc """
  Records that one build's file manifest includes one stored blob. The build
  is either a `Portal.Catalog.SystemResult` (one Nerves target of a run) or a
  `Portal.Catalog.ToolchainBuild` (one host toolchain) or a
  `Portal.Catalog.HostNativeBuild` (one glibc Linux triple) or a
  `Portal.Catalog.DeterministicBuild` (a toolchain build's deterministic
  sibling) or a `Portal.Catalog.PinnedBuild` (one closure from a project's
  lock): every row has exactly one of `system_result_id`,
  `toolchain_build_id`, `host_native_build_id`, `deterministic_build_id` and
  `pinned_build_id`,
  which the `one_owner` check constraint enforces.

  `Portal.Catalog.Artifact` is a *registry*: one row per distinct sha256, saying
  "these bytes are on disk". This table is the *membership*: one row per
  (system result, sha256) pair, saying "this system's build produced that file".
  The two are separate because the relationship is many-to-many, and collapsing
  them into one table is what broke the precompiled manifest API.

  ## Why this table exists

  `catalog_artifacts` carried `system_result_id` as a plain column under a
  `UNIQUE(sha256)` index, and its upsert listed only `[:byte_size, :disk_path]`
  in `upsert_fields` — so on conflict the first writer kept ownership forever.
  A `.beam` file is very often byte-identical across targets (same source, same
  compiler, no target-specific codegen), so the second system to build it found
  the sha already claimed and recorded nothing at all.

  `Portal.Catalog.file_manifest/2` then filtered each system's published
  manifest down to the shas holding a row *for that system result*, so the
  second system's manifest came back empty. Measured on production 2026-09-16:
  of 303,882 (system result, sha) pairs in stored ebin manifests, only 85,806
  (28%) had their own row — the other 218,076 had the blob safely on disk,
  attributed to a different system. `circuits_gpio` 2.1.2 published nine ebin
  files for mangopi and zero for both rpi4 and x86_64, despite all three
  building the identical nine files.

  No bytes were ever lost, only the relation, which is why the backfill in
  `20260916*_add_artifact_memberships.exs` can reconstruct it from the manifests
  already stored in `catalog_system_results.beam_scan`.

  ## Scope

  A row here means the sha appears in that system result's own
  `beam_scan.footprint.file_manifest` — the package's files, which is what the
  precompiled API publishes. Ingestion also stores blobs for the package's
  *dependencies*, and those stay in the registry without a membership row: their
  per-file manifests are deliberately stripped before persisting (see
  `Portal.Catalog.Ingestion.drop_file_manifests/1`), so there is nothing to
  publish them against and no way to reconstruct them for historical rows.

  A blob without a membership is never served, so `Portal.ArtifactStore.Gc`
  removes it, and its registry row, once nothing else names it and it has
  gone unused for its minimum age (2 days). The `sha256` index answers its
  per-batch "who references these" query.
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("catalog_artifact_memberships")
    repo(Portal.Repo)

    custom_indexes do
      # Manifest reads come in by system result; the blob-side lookup answers
      # "who else references this sha", which is what any future orphan sweep
      # of the artifact store needs before it can delete a file.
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

    # The default name, `catalog_artifact_memberships_unique_toolchain_build_sha256_index`,
    # is over Postgres's 63-character limit.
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

    # No upsert: a membership is inserted by `insert_new/3`, which leaves one
    # the table holds already alone.
  end

  identities do
    # Both are full, not partial, unique indexes. A release that predates
    # toolchain builds upserts with a bare `ON CONFLICT (system_result_id,
    # sha256)`, which Postgres refuses to match against a partial index, so
    # the system-result index has to stay exactly as it was while an old build
    # host is still running. Partial indexes are not needed anyway: NULLs are
    # distinct in a unique index, so a row whose owner column is NULL never
    # conflicts with another.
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
