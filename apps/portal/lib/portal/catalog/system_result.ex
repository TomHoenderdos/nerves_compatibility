defmodule Portal.Catalog.SystemResult do
  @moduledoc """
  One row per (package × Nerves system × run).
  """

  use Ash.Resource,
    domain: Portal.Catalog,
    data_layer: AshPostgres.DataLayer

  @rule2_revocation "rule 2 revoked"
  @baked_build_path "baked build path"
  @superseded_by_refusal "newer build path refusal"
  @judge_refusal "firmware judge refusal"
  @refusal_released "firmware judge refusal released"

  @doc """
  The `unpublished_reason` of a `pure_elixir` result
  `Portal.Precompiled.ToolchainRevocation` revoked, and of a later rule-2
  result of the same version ingest holds back for it.
  """
  @spec rule2_revocation() :: String.t()
  def rule2_revocation, do: @rule2_revocation

  @doc """
  The `unpublished_reason` of a firmware result
  `Portal.Precompiled.FirmwareBuildPathWithdrawal` withdrew: its beams hold
  the builder's build tree.
  """
  @spec baked_build_path() :: String.t()
  def baked_build_path, do: @baked_build_path

  @doc """
  The `unpublished_reason` of a firmware result
  `Portal.Precompiled.FirmwareRefusal` withdrew for a baked build path: a
  newer run of the same version refused or could not judge that target's
  build by R2 (`build_root`). A firmware judge refusal withdraws with
  `judge_refusal/0` instead.
  """
  @spec superseded_by_refusal() :: String.t()
  def superseded_by_refusal, do: @superseded_by_refusal

  @doc """
  The `unpublished_reason` (and hold reason) of a firmware build the
  firmware judge's refusal of its target keeps out
  (`Portal.Precompiled.FirmwareRefusal`, `Portal.Precompiled.Holds`): a
  result whose `firmware_judge` is "skipped" withdraws the target's builds
  built before it and every build of the target that is no judge pass, and
  holds every later one that is no judge pass. Its timestamp is the refusing
  result's `inserted_at`.
  """
  @spec judge_refusal() :: String.t()
  def judge_refusal, do: @judge_refusal

  @doc """
  The `unpublished_reason`s of a firmware result that do not hold the
  target's later builds (`Portal.Catalog.Ingestion`): the worker judges
  every new firmware build by the baked build path rule itself
  (`NccWorker.FirmwareBuildRoot`), and a newer refusal withdraws older
  builds itself (`Portal.Precompiled.FirmwareRefusal`), and a released
  refusal (`refusal_released/0`) holds nothing. Every other reason
  is a judge's revocation that no firmware build runs again, so it holds:
  a compile-time probe, a rebar3 plugin or hook, a closure's toolchain
  refusal. A withdrawal with no reason holds nothing either.
  """
  @spec rejudged_reasons() :: [String.t()]
  def rejudged_reasons, do: [@baked_build_path, @superseded_by_refusal, @refusal_released]

  @doc """
  The `revoked_reason` of a refusing firmware build whose refusal an
  operator released, because the judge was wrong for it and a fixed worker
  judges every new build again (stream S12: nerves_pack's `.app`-only
  taint, `s12-nerves-pack-release.exs`). A revoked refusal holds nothing,
  and this reason does not either (`rejudged_reasons/0`): any other
  revocation reason would hold every new build of the target.

  Nothing checks its use, so it is only for a refusal whose classes are
  `["taint"]` alone and that `NccWorker.FirmwareAppOnly` now exempts (the
  target publishes its `.app` alone). Never for a `"probe"` or
  `"plugins_hooks"` refusal, or any other: once revoked with it, nothing
  holds that refusal's target any more.
  """
  @spec refusal_released() :: String.t()
  def refusal_released, do: @refusal_released

  # A probe, plugin or rebar3 hook lives in the package's code whatever the system,
  # so it holds every firmware system of the version; a taint tag holds its own only.
  @version_wide ~r/probe|plugin|rebar3|hook/i

  @doc """
  The pattern (`~*` in SQL) of a hold reason that holds every firmware
  system of its package version, not only its own (review S10).
  """
  @spec version_wide_pattern() :: String.t()
  def version_wide_pattern, do: Regex.source(@version_wide)

  @doc "Whether a hold `reason` holds every firmware system of its version."
  @spec version_wide?(String.t()) :: boolean()
  def version_wide?(reason) when is_binary(reason), do: Regex.match?(@version_wide, reason)

  @doc """
  The most rebar3 plugin releases a firmware result's `rebar3_plugins`
  holds; a longer record is not stored, never cut (stream S5's bound on a
  toolchain build's record).
  """
  @spec max_plugin_releases() :: pos_integer()
  def max_plugin_releases, do: 64

  postgres do
    table("catalog_system_results")
    repo(Portal.Repo)

    references do
      reference(:carried_from_run, on_delete: :nilify)
    end

    custom_indexes do
      index([:run_id])
      # Index-only scan for `Portal.Catalog.stats_json/0` instead of the blob-heavy heap;
      # partial because carried copies are not counted.
      index([:system_pkg, :system_version, :status],
        name: "catalog_system_results_stats_index",
        where: "carried_from_run_id IS NULL"
      )
    end
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([
        :run_id,
        :system_pkg,
        :system_version,
        :status,
        :firmware_size_bytes,
        :duration_sec,
        :phase_timings,
        :hex_version_tested,
        :beam_scan,
        :compile_env,
        :compile_inputs,
        :dependency_scans,
        :log_path,
        :log_tail,
        :failure_category,
        :carried_from_run_id,
        :deps_lock,
        :compile_env_rule,
        :portability_rule,
        :unpublished_at,
        :unpublished_reason,
        :toolchain_pkg,
        :toolchain_version,
        :otp_full,
        :published_variants,
        :build_root,
        :declared_absent,
        :rebar3_plugins,
        :firmware_judge,
        :other_holds
      ])
    end

    update :update do
      accept([
        :status,
        :firmware_size_bytes,
        :duration_sec,
        :hex_version_tested,
        :beam_scan,
        :dependency_scans,
        :log_path,
        :failure_category
      ])
    end

    update :store_elf_facts do
      accept([:native, :portable, :elf_needs])
    end

    # Withdraws only the precompiled files; run, status and logs stay. No action
    # undoes it: putting a result back is a deliberate SQL step.
    update :withdraw_publication do
      change(set_attribute(:unpublished_at, &DateTime.utc_now/0))
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute :system_pkg, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :system_version, :string do
      public?(true)
    end

    # Mirrors Compatibility.Types.status/0
    attribute :status, :atom do
      allow_nil?(false)
      public?(true)
      constraints(one_of: [:pass, :fail, :error, :skipped, :unknown])
    end

    attribute :firmware_size_bytes, :integer do
      public?(true)
    end

    # The per-target cost signal for deciding what to cache or drop.
    attribute :duration_sec, :float do
      public?(true)
    end

    # Splits the cacheable dependency compile from image assembly. Keys: deps_sec,
    # firmware_sec, scan_sec (release_sec on old runs); a failure has deps_sec only.
    attribute :phase_timings, :map do
      public?(true)
    end

    attribute :hex_version_tested, :string do
      public?(true)
    end

    attribute :beam_scan, :map do
      public?(true)
    end

    # `[%{"app", "path", "value"}]`, value a base64url deterministic term of
    # `{:ok, v}` or `:error`; nil when unrecorded.
    attribute :compile_env, {:array, :map} do
      public?(true)
    end

    # Checked by the client itself (`Compatibility.CompileInputs`).
    attribute :compile_inputs, {:array, :map} do
      public?(true)
    end

    # 1 when `compile_env` also lists the trace's config reads; exempts the
    # result from the withheld list.
    attribute :compile_env_rule, :integer do
      public?(true)
    end

    # Rule that published a `pure_elixir` result, so one rule's results can be found again.
    attribute :portability_rule, :integer do
      public?(true)
    end

    attribute :dependency_scans, :map do
      public?(true)
    end

    # Set only when the optional-deps pass republished this target with a lock
    # that differs from `Run.deps_lock`; nil when the target kept the run's build.
    attribute :deps_lock, :map do
      public?(true)
    end

    # Extra builds the target publishes (today only "without" optional deps).
    # Readers that count rows count the target once; the files share the row's gate.
    attribute :published_variants, {:array, :map} do
      public?(true)
    end

    attribute :log_path, :string do
      public?(true)
    end

    attribute :log_tail, :string do
      public?(true)
    end

    attribute :failure_category, :string do
      public?(true)
    end

    # Every precompiled selector leaves a withdrawn result out. Carried copies keep it.
    attribute :unpublished_at, :utc_datetime_usec do
      public?(true)
    end

    # Which tool set `unpublished_at`, so each tool lists and undoes only its own.
    attribute :unpublished_reason, :string do
      public?(true)
    end

    # Further holds beyond `unpublished_*` (`Portal.Precompiled.Holds`). Served only
    # with none; a check constraint keeps `unpublished_at` set while any is here.
    attribute :other_holds, {:array, :map} do
      public?(true)
    end

    # Nil reads as unjudged. A refusal withdraws older builds of the same version
    # and target (`Portal.Precompiled.FirmwareRefusal`).
    attribute :build_root, :map do
      public?(true)
    end

    attribute :declared_absent, {:array, :map} do
      public?(true)
    end

    # Stored whole or not at all; a record only, nothing serves or withholds by it.
    attribute :rebar3_plugins, {:array, :map} do
      public?(true)
    end

    # Nil reads as unjudged. "skipped" withdraws older builds of the same version
    # and target (`Portal.Precompiled.FirmwareRefusal`).
    attribute :firmware_judge, :map do
      public?(true)
    end

    attribute(:toolchain_pkg, :string, public?: true)
    attribute(:toolchain_version, :string, public?: true)
    attribute(:otp_full, :string, public?: true)

    # Computed after ingest by `Portal.Precompiled.ElfFacts`; nil when not computed.
    attribute(:native, :boolean, public?: true)
    attribute(:portable, :boolean, public?: true)
    attribute(:elf_needs, :map, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :run, Portal.Catalog.Run do
      allow_nil?(false)
      public?(true)
    end

    # The run that actually built a copied result, so chains of partial runs keep it.
    belongs_to :carried_from_run, Portal.Catalog.Run do
      attribute_type(:uuid)
      allow_nil?(true)
      public?(true)
    end

    # The join table: a blob is shared by every system with the same bytes.
    has_many :artifact_memberships, Portal.Catalog.ArtifactMembership do
      public?(true)
    end

    # Failures only. Load it deliberately or not at all.
    has_one :system_log, Portal.Catalog.SystemLog do
      public?(true)
    end
  end
end
