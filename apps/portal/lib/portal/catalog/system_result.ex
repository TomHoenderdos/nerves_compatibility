defmodule Portal.Catalog.SystemResult do
  @moduledoc """
  One row per (package × Nerves system × run). Replaces the entries of
  `latest_by_pkg_system.json`.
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

  # A reason naming a probe, a plugin or a rebar3 rule or hook is in the
  # package's own code (or a dependency's), whatever system it was built
  # for: it holds every firmware system of the version (review S10). The
  # 1b withhold's taint tag names none of them, and holds its system only.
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
      # Covers `Portal.Catalog.stats_json/0`'s GROUP BY, so counting every
      # result is an index-only scan rather than a pass over the blob-heavy
      # heap. It replaces an index on `(system_pkg, status)` that no query
      # filtered or grouped by. Partial, like the query: carried copies are
      # not counted.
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

    # What `Portal.Precompiled.ElfFacts.store_for/1` read from the result's
    # published priv files once their blobs were stored.
    update :store_elf_facts do
      accept([:native, :portable, :elf_needs])
    end

    # Withdraws this result's files from the precompiled API (spec section 7,
    # "One withheld rule"): its run, status and logs stay as they are. No
    # action undoes it; putting a result back is a deliberate SQL step.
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

    # The worker has always reported this and nobody stored it, which left the
    # only per-target cost signal on the floor: a run compiles the same
    # dependency tree once per system, so knowing which system is expensive is
    # the whole basis for deciding what to cache or drop.
    attribute :duration_sec, :float do
      public?(true)
    end

    # `duration_sec` alone cannot say whether a shared build cache is worth
    # building: it lumps the dependency compile (cacheable) together with the
    # rootfs and image assembly (not cacheable). Keys: deps_sec, firmware_sec,
    # scan_sec (release_sec on runs from before the determinism pass was
    # dropped). A failed system carries deps_sec only.
    attribute :phase_timings, :map do
      public?(true)
    end

    attribute :hex_version_tested, :string do
      public?(true)
    end

    attribute :beam_scan, :map do
      public?(true)
    end

    # The `.app` file's compile_env reads as the worker recorded them:
    # `[%{"app", "path", "value"}]`, value a base64url deterministic term of
    # `{:ok, v}` or `:error`. Nil for results from images before it was
    # recorded or when the worker could not read the .app file.
    attribute :compile_env, {:array, :map} do
      public?(true)
    end

    # The compile-time inputs a client checks itself
    # (`Compatibility.CompileInputs`); nil before they were recorded, or when
    # the build's list was malformed (then `compile_env` is nil too).
    attribute :compile_inputs, {:array, :map} do
      public?(true)
    end

    # 1 when `compile_env` also lists the trace's compile-time config reads
    # (a published `pure_elixir` result, R5); nil otherwise. Exempts the
    # result from the withheld list. Carried copies keep it.
    attribute :compile_env_rule, :integer do
      public?(true)
    end

    # The precompiled portability rule that decided a `pure_elixir` result's
    # publication (result.json `host_portability.portability_rule`, 1..9), so
    # the results one rule published can be found again; nil on every other
    # system and on results ingested before it was recorded. Carried copies
    # keep it.
    attribute :portability_rule, :integer do
      public?(true)
    end

    attribute :dependency_scans, :map do
      public?(true)
    end

    # The package's transitive dependency closure as *this system's* build
    # locked it, same shape as `Run.deps_lock`. A firmware run's per-target
    # optional-dependency pass can recompile a passing target with the
    # package's optional deps added and publish that target's files with
    # them; when it does, the target's lock differs from the run's and this
    # is where it is recorded. Nil on every system that kept the run's own
    # build (every system before the pass existed, and any target the pass
    # did not touch or could not keep).
    attribute :deps_lock, :map do
      public?(true)
    end

    # The other builds this target publishes beside its own, each
    # `%{"variant", "file_manifest", "compile_env", "deps_lock"}`; nil for
    # none. Today only "without": a firmware target that kept the package's
    # optional deps also publishes its first build, made without them, under
    # the run's lock (`NccWorker.OptionalDepsTargets`). Every other column
    # describes this row's own build, and every reader that counts rows
    # (stats, coverage, the latest status) counts the target once. Its
    # files' memberships are the row's (`Portal.Catalog.ArtifactMembership`),
    # so the blob endpoint serves them under the same gate as the row's own.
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

    # Set when the result's precompiled files were withdrawn; every
    # precompiled selector leaves it out (`Portal.Catalog`'s withheld clause
    # and `reject_withheld_results/4`, beside `Portal.Precompiled.Withheld`).
    # Carried copies keep it.
    attribute :unpublished_at, :utc_datetime_usec do
      public?(true)
    end

    # Which tool set `unpublished_at`: `rule2_revocation/0` for
    # `Portal.Precompiled.ToolchainRevocation`, `baked_build_path/0` for
    # `Portal.Precompiled.FirmwareBuildPathWithdrawal`,
    # `superseded_by_refusal/0` for `Portal.Precompiled.FirmwareRefusal`, nil
    # for every other way, so each tool lists and undoes only its own.
    # Carried copies keep it, and so does a later build of a firmware target
    # that a revocation holds (`rejudged_reasons/0`).
    attribute :unpublished_reason, :string do
      public?(true)
    end

    # The row's other holds (`Portal.Precompiled.Holds`): `unpublished_reason`
    # and `unpublished_at` are one, each entry here another, `%{"reason",
    # "at"}` (`at` ISO 8601 with microseconds). The row is served only when
    # it has none; a check constraint keeps `unpublished_at` set while any is
    # here. Carried copies keep them.
    attribute :other_holds, {:array, :map} do
      public?(true)
    end

    # A firmware target's baked build path verdict as the worker wrote it
    # (`NccWorker.FirmwareBuildRoot`'s outcome: `status` "pass" or "skipped",
    # `reason`, `observations`, and per judged variant `variants`). Only a
    # passing target of a run whose worker judged it has one; nil reads as
    # unjudged. A refusal here withdraws older runs' builds of the same
    # version and target (`Portal.Precompiled.FirmwareRefusal`). Carried
    # copies keep it.
    attribute :build_root, :map do
      public?(true)
    end

    # A `pure_elixir` result's declared-absent probe record, from its run's
    # `host_portability` trace (otp-probe round 6, R5-6), for
    # `Portal.Catalog.ModuleIndex.recheck/1`.
    attribute :declared_absent, {:array, :map} do
      public?(true)
    end

    # The rebar3 plugin releases a firmware target's build ran
    # (`NccWorker.FirmwarePlugins`), each `%{"name", "version", "sha256",
    # "owners"}`, stored whole or not at all (`max_plugin_releases/0`); `[]`
    # when it ran none, nil when unrecorded (a host result, a target that did
    # not pass, an older worker, a malformed record). A record only: nothing
    # reads it to serve or withhold. Carried copies keep it.
    attribute :rebar3_plugins, {:array, :map} do
      public?(true)
    end

    # A firmware target's judge verdict as the worker wrote it
    # (`NccWorker.FirmwareInputs`: `status` "pass", "skipped" or "unjudged",
    # `reason`, `classes`). Only a passing target that published files when
    # the judge ran has one; nil reads as unjudged. A "skipped" one withdraws
    # older runs' builds of the same version and target
    # (`Portal.Precompiled.FirmwareRefusal`). Carried copies keep it.
    attribute :firmware_judge, :map do
      public?(true)
    end

    # The toolchain the build's lock resolved for this system
    # (result.json `toolchain`, `%{"package", "version"}`) and the system
    # release's full OTP version (`otp_full`, e.g. "29.1.2"). Only on a
    # passing target build from an image that reports them; nil otherwise.
    attribute(:toolchain_pkg, :string, public?: true)
    attribute(:toolchain_version, :string, public?: true)
    attribute(:otp_full, :string, public?: true)

    # Read from the published priv files after ingest
    # (`Portal.Precompiled.ElfFacts`): whether any is ELF, whether every ELF
    # file reads as a loadable object whose needs are known, and those needs,
    # soname => sorted symbol versions. Nil when not computed: a host result,
    # a target without priv files, a blob that could not be read, or a
    # result ingested before they were recorded.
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

    # Set when a partial run (argus-only or a subset of targets) did not
    # rebuild this system and ingestion copied the result from an earlier
    # run. Points at the run that actually built it, so a chain of partial
    # runs does not lose where a result came from.
    belongs_to :carried_from_run, Portal.Catalog.Run do
      attribute_type(:uuid)
      allow_nil?(true)
      public?(true)
    end

    # Which stored blobs this system's manifest publishes. Points at the join
    # table, not at `Portal.Catalog.Artifact`: a blob is shared by every system
    # that produced those exact bytes, so the artifact registry has no owner
    # column to hang a `has_many` on.
    has_many :artifact_memberships, Portal.Catalog.ArtifactMembership do
      public?(true)
    end

    # Failures only, and never selected by the dashboard/badge/JSON queries —
    # those name their columns explicitly. Load it deliberately or not at all.
    has_one :system_log, Portal.Catalog.SystemLog do
      public?(true)
    end
  end
end
