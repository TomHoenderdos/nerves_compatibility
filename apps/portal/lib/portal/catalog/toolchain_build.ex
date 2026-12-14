defmodule Portal.Catalog.ToolchainBuild do
  @moduledoc """
  One build of a pure-BEAM package version for one toolchain (Elixir minor /
  OTP major, e.g. `"1.19/28"`), for `Mix.install` users rather than Nerves targets.

  It is not a `Portal.Catalog.Run`: package pages, stats, badges and ingestion's
  carry read the newest run, and a host-only build must never become a package's
  "latest run". Its blobs are `Portal.Catalog.Artifact`s, linked by
  `Portal.Catalog.ArtifactMembership` rows this build owns.

  ## Variants

  A client takes a build only when its lock agrees with the build's on optional
  dependencies, so a version is built per `variant`: `:with` adds every optional
  dependency a fresh lock would, `:without` leaves them out (wanted only when a
  `:with` build kept one, `Portal.Catalog.toolchain_backlog/3`). `:with` is the default.
  A world variant, `:world_<name>` (`Compatibility.Worlds`), adds optional
  dependencies of the world at any depth; it is served only as a `closure_only`
  manifest entry and built only while `world_variants_enabled` is on.

  A row of a variant this release does not know (`variants/0`) is never read,
  served, counted or rebuilt: the primary read filters it out in SQL before Ash
  casts the atom, and every raw SQL reader uses `variants_sql/0`.

  ## Config variants

  A version is also built per `config_variant`: `"default"` writes no config, a
  `Compatibility.ConfigVariants` name has the worker write that overlay first.

  The identity is `(package_id, version, toolchain, builder_version, variant,
  config_variant)`: a rebuild replaces the row (`:upsert`), and a new
  `builder_version` keeps older builds side by side. A passing rebuild with
  another dependency lock keeps the replaced build in `earlier_builds`
  (`Portal.Catalog.ToolchainBuild.EarlierBuilds`), so older locks keep their hit.
  """

  # The primary read filters by variant on purpose (moduledoc, "Variants").
  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer,
    primary_read_warning?: false

  @mutable [
    :status,
    :reason,
    :elixir,
    :otp,
    :otp_compiler,
    :otp_compiler_run_id,
    :image_digest,
    :run_id,
    :deps_lock,
    :package_checksum,
    :declared,
    :compile_env,
    :compile_inputs,
    :foreign_priv,
    :foreign_priv_rule,
    :relocation,
    :relocated_file_manifest,
    :file_manifest,
    :optional_deps,
    :finished_at,
    :attempted_at,
    :portability_rule,
    :rule1_reason,
    :judge_revision,
    :manager,
    :compile_observations,
    :compile_env_rule,
    :transient_attempts,
    :defined_modules
  ]

  @transient_cap 5
  @withheld_revocation "withheld closure"
  @probe_revocation "compile-time probe revoked (own)"
  @probe_revocation_cutover ~U[2026-11-21 13:01:33.162146Z]
  # The reasons a passing rebuild that proves the cause gone un-revokes.
  @rebuilt_revocations [@withheld_revocation, @probe_revocation]
  @optional_deps_variants [:with, :without]
  @world_variants Compatibility.Worlds.variants()
  @variants @optional_deps_variants ++ @world_variants

  @doc """
  The optional-deps variants this release knows, the only ones it creates,
  reads or builds (see "Variants" in the moduledoc): `:with`, `:without`
  and one `:world_<name>` per `Compatibility.Worlds` world.
  """
  @spec variants() :: [atom()]
  def variants, do: @variants

  @doc "The `:with` and `:without` variants, the ones a manifest serves as other than `closure_only`."
  @spec optional_deps_variants() :: [atom()]
  def optional_deps_variants, do: @optional_deps_variants

  @doc "The world variants (`Compatibility.Worlds.variants/0`)."
  @spec world_variants() :: [atom()]
  def world_variants, do: @world_variants

  @doc "Whether `variant`, an atom or its text, is a world variant."
  @spec world?(term()) :: boolean()
  def world?(variant), do: match?({:ok, _}, Compatibility.Worlds.world(variant))

  @doc """
  The known variant a job or a SQL row names as text, `{:ok, atom}`, or
  `:error` for any other value: a name this release does not know is never
  read as one it does.
  """
  @spec parse_variant(term()) :: {:ok, atom()} | :error
  def parse_variant(name) when is_binary(name) do
    case Enum.find(@variants, &(Atom.to_string(&1) == name)) do
      nil -> :error
      variant -> {:ok, variant}
    end
  end

  def parse_variant(_name), do: :error

  @doc "`optional_deps_variants/0` as a SQL list, `('with', 'without')`."
  @spec optional_deps_variants_sql() :: String.t()
  def optional_deps_variants_sql,
    do: "(" <> Enum.map_join(@optional_deps_variants, ", ", &"'#{&1}'") <> ")"

  @doc """
  `variants/0` as a SQL list, `('with', 'without', 'world_phx')`, for the raw SQL readers
  of the table: `t.variant IN \#{variants_sql()}`.
  """
  @spec variants_sql() :: String.t()
  def variants_sql, do: "(" <> Enum.map_join(@variants, ", ", &"'#{&1}'") <> ")"

  @doc """
  How many transient "could not be judged" builds in a row an identity gets
  at one builder version before it is left skipped (`Portal.Catalog.Ingestion`,
  `Portal.Catalog.toolchain_backlog/3`).
  """
  @spec transient_cap() :: pos_integer()
  def transient_cap, do: @transient_cap

  @doc """
  The `revoked_reason` of a build revoked because its closure has a withheld
  package (`Portal.Catalog.mark_withheld_revoked/2`).
  """
  @spec withheld_revocation() :: String.t()
  def withheld_revocation, do: @withheld_revocation

  @doc """
  The `revoked_reason` of a pass revoked on 2026-11-21 (F330) for a
  compile-time probe a worker before probe inputs judged without recording
  it: the build's own probe of an OTP application, of a module or
  application outside its closure, or of whether a module is loaded, or a
  closure dependency's probe of an OTP application. A rebuild by a worker
  that records probe inputs (`probe_inputs` in its observations) judges each
  such probe afresh: a compile input the client checks (`probe` in
  `compile_inputs`), a probe allowed because its answer is the same
  everywhere (a module of the `mix.exs` base list, an earlier ensure-load in
  the same process, a reviewed or guarded site), or a refusal.

  The text belongs to that one revocation (`probe_revocation_cutover/0`). A
  new revocation, of what a judge that records probe inputs passed, must use
  another text: one with this text after the cutover is never undone by a
  rebuild, but its reason would read as this revocation's.

  A row has one reason, and the rebuild proves only the probe cause gone.
  So every lever that revokes toolchain builds for another cause
  (`Portal.Precompiled.ToolchainRevocation`,
  `Portal.Precompiled.ForeignPrivRevocation`,
  `Portal.Precompiled.RelocationRevocation`,
  `Portal.Catalog.ModuleIndex.recheck/1`) also takes a row revoked with this
  text at or before the cutover that it matches, and restamps it: the
  lever's reason, the same `revoked_at`. The row then no longer carries this
  text, so no rebuild un-revokes it. `:mark_withheld_revoked` never takes
  such a row: its rebuild un-revokes by recorded config reads alone.

  The rule holds for every revocation act, a code lever or an ops snippet:
  one that selects only unrevoked rows (`revoked_at IS NULL`) skips a row
  with this text, and a report-driven rebuild
  (`Portal.Reports.Requeue`) that passes then un-revokes it, against the
  act. So an act also takes the rows revoked with this text at or before
  the cutover that it matches, and gives them its own reason with
  `revoked_at` kept.
  """
  @spec probe_revocation() :: String.t()
  def probe_revocation, do: @probe_revocation

  @doc """
  When the probe revocation (`probe_revocation/0`) ran, 2026-11-21
  13:01:33.162146 UTC, its `revoked_at` on every row it took. A rebuild by a
  worker that records probe inputs is proof against a judgment made before
  probe inputs existed, so only a row revoked with the reason at or before
  this time is un-revoked by it (`Portal.Catalog.Ingestion`). A row revoked
  later with the same text stays revoked whatever its rebuild: it was taken
  for what a judge that records probe inputs passed.
  """
  @spec probe_revocation_cutover() :: DateTime.t()
  def probe_revocation_cutover, do: @probe_revocation_cutover

  postgres do
    table("catalog_toolchain_builds")
    repo(Portal.Repo)

    custom_indexes do
      index([:package_id, :version])
      index([:toolchain, :status])
    end
  end

  actions do
    # Leaves out a row of a variant this release does not know.
    read :read do
      primary?(true)
      filter(expr(variant in ^@variants))
      # Streams and stream-strategy bulk actions need it.
      pagination(keyset?: true, offset?: true, required?: false)
    end

    create :create do
      accept([
        :package_id,
        :version,
        :toolchain,
        :builder_version,
        :variant,
        :config_variant
        | @mutable
      ])

      validate({Portal.Catalog.ToolchainBuild.KnownConfigVariant, []})
      change(Portal.Catalog.ToolchainBuild.MarkRun)
      change(Portal.Catalog.ForeignPrivMark)
      change(Portal.Catalog.RelocationMark)
    end

    create :upsert do
      accept([
        :package_id,
        :version,
        :toolchain,
        :builder_version,
        :variant,
        :config_variant
        | @mutable
      ])

      validate({Portal.Catalog.ToolchainBuild.KnownConfigVariant, []})
      change(Portal.Catalog.ToolchainBuild.MarkRun)
      change(Portal.Catalog.ForeignPrivMark)
      change(Portal.Catalog.RelocationMark)
      upsert?(true)
      upsert_identity(:unique_config_identity)
      # A rebuild fully replaces the outcome; a nil field must not survive.
      # `revoked_at` is absent on purpose: a rebuild does not un-revoke.
      upsert_fields([:compile_env_run_id, :foreign_priv_run_id, :relocation_run_id | @mutable])
    end

    update :revoke do
      change(set_attribute(:revoked_at, &DateTime.utc_now/0))
    end

    # Written under the identity's ingest lock (ingest, `Portal.Workers.ClosureDrift`).
    update :record_earlier_builds do
      accept([:earlier_builds])
    end

    # A failed rebuild keeps the row and records the attempt, so the identity
    # waits out its interval again; a real failure resets the transient count.
    update :retried do
      change(set_attribute(:attempted_at, &DateTime.utc_now/0))
      change(set_attribute(:transient_attempts, 0))
    end

    # A transient "could not be judged" rebuild: counts towards
    # `transient_cap/0` and is retried after a day rather than a week.
    update :retried_transient do
      accept([:transient_attempts])
      change(set_attribute(:attempted_at, &DateTime.utc_now/0))
    end

    # Only a revoked row: the reason never stands on a published row. The
    # earlier builds go, so the un-revoking rebuild cannot bring them back.
    update :mark_withheld_revoked do
      change(set_attribute(:revoked_reason, @withheld_revocation))
      change(set_attribute(:earlier_builds, nil))
      change(filter(expr(not is_nil(revoked_at))))
    end

    # Only a row revoked with exactly the given reason is un-revoked: one
    # reason's proof never takes another's revocation off.
    update :unrevoke_rebuilt do
      argument :reason, :string do
        allow_nil?(false)
        constraints(trim?: false)
      end

      validate(one_of(:reason, @rebuilt_revocations))
      change(filter(expr(revoked_reason == ^arg(:reason))))

      change(
        filter(
          expr(revoked_reason != ^@probe_revocation or revoked_at <= ^@probe_revocation_cutover)
        )
      )

      change(set_attribute(:revoked_at, nil))
      change(set_attribute(:revoked_reason, nil))
    end

    # Metadata only; a report the build itself wrote meanwhile is kept.
    update :record_optional_deps do
      accept([:optional_deps])
      change(filter(expr(is_nil(optional_deps))))
    end
  end

  identities do
    identity(:unique_config_identity, [
      :package_id,
      :version,
      :toolchain,
      :builder_version,
      :variant,
      :config_variant
    ])
  end

  attributes do
    uuid_primary_key(:id)

    attribute :version, :string do
      allow_nil?(false)
      public?(true)
    end

    # `"<elixir minor>/<otp major>"`, e.g. `"1.19/28"`.
    attribute :toolchain, :string do
      allow_nil?(false)
      public?(true)
    end

    # Bumped when the build procedure changes, so new builds do not overwrite old ones.
    attribute :builder_version, :integer do
      allow_nil?(false)
      public?(true)
    end

    attribute :variant, :atom do
      allow_nil?(false)
      public?(true)
      default(:with)
      constraints(one_of: @variants)
    end

    attribute :config_variant, :string do
      allow_nil?(false)
      public?(true)
      default("default")
    end

    attribute :status, :atom do
      allow_nil?(false)
      public?(true)
      constraints(one_of: [:pass, :skipped, :error, :fail])
    end

    attribute :reason, :string do
      public?(true)
    end

    attribute :elixir, :string do
      public?(true)
    end

    attribute :otp, :string do
      public?(true)
    end

    # Compared with the OTP compiler floors (`Portal.Precompiled.OtpFloors`).
    attribute :otp_compiler, :string do
      public?(true)
    end

    # `otp_compiler` is published only while this is the row's own `run_id`.
    attribute :otp_compiler_run_id, :string do
      public?(true)
    end

    attribute :image_digest, :string do
      public?(true)
    end

    attribute :run_id, :string do
      public?(true)
    end

    attribute :deps_lock, :map do
      public?(true)
    end

    attribute :package_checksum, :string do
      public?(true)
    end

    attribute :declared, {:array, :map} do
      public?(true)
    end

    attribute :compile_env, {:array, :map} do
      public?(true)
    end

    # A malformed list is stored as nil, and `compile_env` with it.
    attribute :compile_inputs, {:array, :map} do
      public?(true)
    end

    # Modules defined outside the ebin; with the ebin, the exact module list served.
    attribute :defined_modules, {:array, :string} do
      public?(true)
    end

    # Counts only while `foreign_priv_run_id` is the row's `run_id`
    # (`Portal.Precompiled.ForeignPriv.counted/1`).
    attribute :foreign_priv, {:array, :map} do
      public?(true)
    end

    attribute :foreign_priv_rule, :string do
      public?(true)
    end

    attribute :foreign_priv_run_id, :string do
      public?(true)
    end

    # Counts only while `relocation_run_id` is the row's `run_id`
    # (`Portal.Precompiled.Relocated.counted/1`).
    attribute :relocation, :map do
      public?(true)
    end

    attribute :relocation_run_id, :string do
      public?(true)
    end

    # Kept apart from `file_manifest` so a release that cannot relocate serves none of it.
    attribute :relocated_file_manifest, :map do
      public?(true)
    end

    attribute :file_manifest, :map do
      public?(true)
    end

    attribute :optional_deps, :map do
      public?(true)
    end

    # 1: `BuildSelection.portable?/4` and the compile-time trace's refusals.
    attribute :portability_rule, :integer do
      public?(true)
    end

    attribute :rule1_reason, :string do
      public?(true)
    end

    # The backlog reopens a `skipped` row below the newest revision once.
    attribute :judge_revision, :integer do
      public?(true)
    end

    # A client compares it with its own `Mix.Dep.manager`.
    attribute :manager, :string do
      public?(true)
    end

    # The container's word, bounded at ingest; nothing re-judges it.
    attribute :compile_observations, :map do
      public?(true)
    end

    # 1 when `compile_env` lists the closure's traced config reads; such a
    # build is exempt from the withheld list (`Portal.Precompiled.Withheld`).
    attribute :compile_env_rule, :integer do
      public?(true)
    end

    # The mark counts only while this is the row's own `run_id`: an older
    # release's rebuild replaces `run_id` but leaves the mark columns.
    attribute :compile_env_run_id, :string do
      public?(true)
    end

    attribute :transient_attempts, :integer do
      allow_nil?(false)
      default(0)
      public?(true)
    end

    attribute :revoked_reason, :string do
      public?(true)
    end

    # Never written by an upsert, so a release that does not know it leaves it.
    attribute :earlier_builds, {:array, :map} do
      public?(true)
    end

    attribute :finished_at, :utc_datetime_usec do
      public?(true)
    end

    attribute :attempted_at, :utc_datetime_usec do
      public?(true)
    end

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

    has_many :artifact_memberships, Portal.Catalog.ArtifactMembership do
      public?(true)
    end
  end
end
