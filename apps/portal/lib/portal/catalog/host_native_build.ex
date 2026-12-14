defmodule Portal.Catalog.HostNativeBuild do
  @moduledoc """
  One host-native build: a NIF package version built on one toolchain image
  for one glibc Linux triple (`Compatibility.HostTriple`). A client installs it
  only when it opted in (`host_native: true`), and the portal publishes it only
  while `host_native_enabled` is on (`Portal.HostNative`).

  Its own table, never `Portal.Catalog.ToolchainBuild`'s: every reader of that
  table serves rows to any OS and architecture.

  Identity is `(package_id, version, toolchain, triple, builder_version)`.
  `elf_needs` is the portal's own reading of the published ELF files, never the
  worker's; `origins` is re-verified at ingest. Only a row with both
  `system_architecture` and `selection` (the upstream archive the NIF downloader
  picked) is served. `Portal.Workers.HostNativeOriginCheck` refetches the
  archive; a second failed check at least an hour after the first revokes the
  row.
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  @mutable [
    :status,
    :reason,
    :elixir,
    :otp,
    :otp_full,
    :nif_version,
    :system_architecture,
    :selection,
    :libc,
    :glibc,
    :image_digest,
    :run_id,
    :deps_lock,
    :package_checksum,
    :declared,
    :compile_env,
    :compile_env_rule,
    :compile_inputs,
    :file_manifest,
    :native_files,
    :origins,
    :elf_needs,
    :optional_deps,
    :judge_revision,
    :manager,
    :compile_observations,
    :finished_at
  ]

  postgres do
    table("catalog_host_native_builds")
    repo(Portal.Repo)

    custom_indexes do
      index([:package_id, :version])
    end
  end

  actions do
    defaults([:read])

    create :upsert do
      accept([:package_id, :version, :toolchain, :triple, :builder_version | @mutable])
      upsert?(true)
      upsert_identity(:unique_identity)
      # `revoked_at` is not upserted, so a rebuild never un-revokes.
      upsert_fields(@mutable)
    end

    update :revoke do
      change(set_attribute(:revoked_at, &DateTime.utc_now/0))
    end
  end

  identities do
    identity(:unique_identity, [:package_id, :version, :toolchain, :triple, :builder_version])
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:version, :string, allow_nil?: false, public?: true)
    attribute(:toolchain, :string, allow_nil?: false, public?: true)
    attribute(:triple, :string, allow_nil?: false, public?: true)
    attribute(:builder_version, :integer, allow_nil?: false, public?: true)

    attribute :status, :atom do
      allow_nil?(false)
      constraints(one_of: [:pass, :skipped, :error, :fail])
      public?(true)
    end

    attribute(:reason, :string, public?: true)
    attribute(:elixir, :string, public?: true)
    attribute(:otp, :string, public?: true)
    attribute(:otp_full, :string, public?: true)
    attribute(:nif_version, :string, public?: true)
    attribute(:system_architecture, :string, public?: true)
    attribute(:selection, :map, public?: true)
    attribute(:libc, :string, public?: true)
    attribute(:glibc, :string, public?: true)
    attribute(:image_digest, :string, public?: true)
    attribute(:run_id, :string, public?: true)
    attribute(:deps_lock, :map, public?: true)
    attribute(:package_checksum, :string, public?: true)
    attribute(:declared, {:array, :map}, public?: true)
    attribute(:compile_env, {:array, :map}, public?: true)
    attribute(:compile_env_rule, :integer, public?: true)
    attribute(:compile_inputs, {:array, :map}, public?: true)
    attribute(:file_manifest, :map, public?: true)
    attribute(:native_files, {:array, :map}, public?: true)
    attribute(:origins, {:array, :map}, public?: true)
    attribute(:elf_needs, :map, public?: true)
    attribute(:optional_deps, :map, public?: true)
    attribute(:judge_revision, :integer, public?: true)
    attribute(:manager, :string, public?: true)
    attribute(:compile_observations, :map, public?: true)
    attribute(:finished_at, :utc_datetime_usec, public?: true)
    attribute(:revoked_at, :utc_datetime_usec, public?: true)
    attribute(:origin_checked_at, :utc_datetime_usec, public?: true)
    attribute(:origin_attempted_at, :utc_datetime_usec, public?: true)
    attribute(:origin_outcome, :string, public?: true)
    attribute(:origin_failed_at, :utc_datetime_usec, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :package, Portal.Catalog.Package do
      allow_nil?(false)
      public?(true)
    end

    has_many :artifact_memberships, Portal.Catalog.ArtifactMembership do
      public?(true)
    end
  end
end
