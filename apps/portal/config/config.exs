import Config

config :ash, :validate_domain_resource_inclusion?, false

# Required from ash 3.33: the unit `min_length`/`max_length` and `string_length`
# count in. `:mixed` keeps the pre-3.33 behaviour, where Elixir counted
# graphemes and the SQL data layer counted codepoints -- a grapheme can be an
# unbounded number of codepoints, so `max_length` bounded nothing, which is the
# DoS the advisory is about. `:codepoints` is the fix and matches Postgres.
#
# No resource here sets a length constraint today, so this is inert for us; it
# is set to the correct value so it stays inert when one is added.
config :ash, :default_string_length_count, :codepoints

# The Build ingestion creates Catalog rows inside one Ecto transaction, so Ash
# can't dispatch after-action notifications until commit. That's expected here;
# silence the otherwise-noisy "missed notifications" warnings.
config :ash, :missed_notifications, :ignore

config :portal,
  ash_domains: [
    Portal.Accounts,
    Portal.ScanRequests,
    Portal.Catalog,
    Portal.Settings,
    Portal.Precompiled,
    Portal.Builders,
    Portal.Reports
  ],
  ecto_repos: [Portal.Repo],
  generators: [timestamp_type: :utc_datetime]

config :portal, Oban,
  repo: Portal.Repo,
  # Oban's Basic engine, except that an attempt that comes back after its
  # row was rescued (Lifeline below) and finished elsewhere cannot overwrite
  # it: `Portal.Oban.OwnedAckEngine`.
  engine: Portal.Oban.OwnedAckEngine,
  # Deliberately empty: `config/runtime.exs` owns the queue list so a deploy can
  # give each host its own set. Config deep-merges keyword lists, so anything
  # named here would survive the runtime override and run on every node.
  queues: [],
  plugins: [
    # The 60s default deletes a completed job before anyone can look at it. That
    # made the one measurement this pipeline actually needs impossible: how long
    # a build took. `catalog_runs` records only when a run landed, and
    # `started_at` is never written, so `attempted_at`/`completed_at` on the job
    # row is the sole source of per-build duration. At roughly ten builds an
    # hour, twelve hours of history is a few hundred rows. `max_age` is in
    # seconds, not milliseconds like Lifeline's `rescue_after` below.
    {Oban.Plugins.Pruner, max_age: 12 * 60 * 60},
    # Without this, a build node that dies mid-job leaves the job `executing`
    # and its scan request `queued` forever, with no error anywhere. That was a
    # remote possibility while everything ran on one host; with `builds` on a
    # separate box reached over a WAN link it is a question of when.
    #
    # Rescuing is purely time-based, so `rescue_after` has to sit well above the
    # slowest honest build or it would restart one that is still working. Warm
    # builds land in minutes and a cold cache costs tens.
    #
    # Two hours was wrong: it is exactly `Portal.Builder.total_timeout_ms/0`, so
    # a build running right up against its own wall clock could be rescued while
    # still executing — a second container and a second multi-gigabyte scratch
    # tree for work already in flight. Three hours clears the wall clock and
    # matches `Portal.Workers.Sweep`'s scratch retention, so the two agree on
    # when a build is definitely over.
    {Oban.Plugins.Lifeline, rescue_after: :timer.hours(3)},
    # Hourly at :23, off the :00 mark: every build node queues its own
    # `Portal.Workers.Sweep` on its own node queue (`Portal.NodeQueue`), so
    # each node's disks are swept. Not a Cron entry: Cron inserts only on the
    # leader, with one queue for every node, and the sweep then ran on
    # whichever builder fetched it. A node without a node queue (the web
    # host) starts nothing.
    # The 02:23 UTC tick also queues the node's nightly
    # `Portal.Workers.ArtifactGc`, ahead of the web host's at 04:26.
    {Portal.Oban.NodeSweep, minute: 23, gc_hour: 2},
    {Oban.Plugins.Cron,
     crontab: [
       # Daily, well off the hour and off the :23 sweep. Retention deletes
       # rows rather than files, so it carries `:maintenance` — the web host's
       # queue — while each build node sweeps its own disks. Once a day is
       # often enough: the budget is sized with a day of slack in it, and the
       # deletes take an exclusive lock on rows a page may be reading.
       {"41 3 * * *", Portal.Workers.LogRetention},
       # Hourly, off every other entry here. Carries `:intake` — the web host's
       # queue — because this is an HTTP call to hex.pm, not a compile, and a
       # registry-wide check has no business on the build box.
       #
       # The entry runs whether or not the check is enabled below; while
       # disabled the worker returns immediately. That is deliberate: it lets
       # the schedule be verified on production without sending hex.pm a single
       # request, so switching on is an environment variable rather than a
       # deploy.
       {"7 * * * *", Portal.Workers.UpdateCheck},
       # Every five minutes: a build cancelled in Oban Web otherwise leaves its
       # request `queued` in the admin queue until this notices. Two indexed
       # queries; carries `:maintenance`, the web host's queue.
       {"*/5 * * * *", Portal.Workers.RequestSync},
       # Every five minutes: take leases back from remote builders that went
       # silent (`Portal.Builders.Leases.reap/1`). Rows only, plus the upload
       # dirs of the leases it fails, which live on the web host; carries
       # `:maintenance`, the web host's queue, like `RequestSync`.
       {"*/5 * * * *", Portal.Workers.LeaseReaper},
       # Every 15 minutes: render and sign a precompiled batch. Only the web
       # host has the signing key and rsynced artifact files. Carries `:maintenance`.
       {"*/15 * * * *", Portal.Workers.PrecompiledBatch},
       # Hourly, off the 15-minute marks: sign a beta-stream batch; does nothing
       # while the beta is off (`Portal.Workers.PrecompiledBetaBatch`).
       {"37 * * * *", Portal.Workers.PrecompiledBetaBatch},
       # Every 15 minutes: fetch, check and store the signing key list from
       # its public URL (`Portal.Workers.SigningKeysFetch`; cancels without
       # one). Rows only; carries `:maintenance`, beside the batch it feeds.
       {"*/15 * * * *", Portal.Workers.SigningKeysFetch},
       # Daily at 04:08 UTC, a minute no other entry here uses: delete the
       # signed batches older than seven days, never the newest
       # (`Portal.Workers.BatchRetention`). Rows only; carries `:maintenance`,
       # the slot the batch above signs on, so it runs off the 15-minute
       # marks and stops after 1,000 rows or five minutes a night.
       {"8 4 * * *", Portal.Workers.BatchRetention},
       # Daily at 04:26 UTC, after every builder's 02:23 run: collect the web
       # host's artifact store (`Portal.Workers.ArtifactGc`). Carries `:remote`,
       # which only the web host runs, not `:maintenance`: a run takes up to
       # two hours and must not hold that single slot.
       {"26 4 * * *", Portal.Workers.ArtifactGc},
       # Every 15 minutes, at :02/:17/:32/:47, minutes no other entry here uses:
       # enqueue the pure-BEAM package versions still missing a build on each
       # configured toolchain (`Portal.Toolchains`), up to `max_per_run`. The
       # builders drain over a thousand builds an hour, more than one run's
       # worth, so an hourly run left them idle; each run skips itself (after
       # one cheap count query, before the backlog query or any Hex call)
       # whenever at least `sweep_skip_when_queued` ToolchainBuild jobs are
       # already available/scheduled/retryable on `:toolchain` (those on
       # `:toolchain_big` do not count), so the extra runs stay nearly
       # free once the queue is topped up. The sweep itself is a few queries and
       # carries `:maintenance`; the builds it queues run on the build host's
       # single-slot `:toolchain` queue.
       {"2,17,32,47 * * * *", Portal.Workers.ToolchainSweep},
       # Weekly, Monday 04:53: re-fetch every package's hex.pm metadata so the
       # download counts `/failing` ranks on do not go stale. Enqueues one
       # `PackageMeta` job per package, 1.5 s apart (~1 h for ~2,500), which
       # stays under hex.pm's unauthenticated rate limit. Carries `:intake`,
       # the web host's queue: HTTP calls to hex.pm, not compiles.
       {"53 4 * * 1", Portal.Workers.HexMetaRefresh},
       # Daily at 06:17 (on Mondays once the metadata refresh's jobs, about
       # an hour, have refreshed the download counts): read the modules of
       # every package with 1,000 or more recent downloads whose last or
       # latest stable release changed (`Portal.Catalog.ModuleIndex`, which
       # ingest's declared-absent refusal reads). Hourly only after the
       # recheck's cost and the not-complete window are fixed (otp-probe
       # report, final round, R6-2 and R6-3). Carries `:intake`, the web
       # host's queue: Hex tarball downloads, not compiles.
       {"17 6 * * *", Portal.Workers.ModuleIndexRefresh},
       # S10 round 5: the module index per release, with its failed ones again.
       {"37 6 * * *", Portal.Workers.ReleaseIndexRefresh},
       # Weekly, Tuesday 02:37: fetch the per-release download counts the
       # toolchain backlog orders a package's versions by. A day after the
       # metadata refresh, so it picks its packages by fresh recent counts
       # and stays out of that hour of hex.pm requests, and before the 03:17
       # sweep, which then builds in the new order. At most 1,000 requests,
       # 1.5 s apart. Carries `:intake`, the web host's queue.
       {"37 2 * * 2", Portal.Workers.ReleaseDownloadsRefresh},
       # Hourly, at a minute no other entry here uses: recompute the admin
       # page's precompiled coverage report, which asks the Hex registry
       # about every ranked package and so is stored rather than computed on
       # a page load. Carries `:intake`, the web host's queue.
       {"49 * * * *", Portal.Workers.CoverageRefresh},
       # Daily at 00:29 UTC, just after the report caps reset at midnight:
       # retry the miss-report lines a cap refused (or nothing decided),
       # most-reported first. Carries `:reports`, which runs only where
       # `:maintenance` does (the web host) and only in releases that have
       # this worker.
       {"29 0 * * *", Portal.Workers.ReportRequeueSweep},
       # Hourly at :13, a minute no other entry here uses: record the
       # toolchain requirement of new Hex releases of the systems published
       # native builds target, and queue a `system_abi` run for up to eight
       # releases without a library table. Rows and one Hex read per system;
       # carries `:maintenance`, the web host's queue. The runs it queues go
       # to the build nodes' `:system_abi` queue.
       {"13 * * * *", Portal.Workers.SystemAbiObserve},
       # Daily at 05:11 UTC, off every hourly and five-minute entry above:
       # queue a `Portal.Workers.Backfill` for every hex.pm package the
       # catalogue has never tested (`Portal.CatalogSeed`). Without this the
       # seed had no schedule at all and the gap between runs was whatever a
       # human remembered to do by hand (see
       # docs/superpowers/ops/factory/hex-all.md). Carries `:intake`, the web
       # host's queue: hex.pm lookups, not builds.
       {"11 5 * * *", Portal.Workers.CatalogSeedSweep},
       # Daily at 06:19 UTC, a minute no other entry here uses: queue a
       # rebuild of the toolchain builds and firmware targets of each
       # package's newest release that a newer dependency or system release
       # left behind (`Portal.Workers.ClosureDrift`), at most `max_per_run`
       # and `firmware_max_per_run` a day. Two
       # registry requests and the Hex reads of the closures it judges;
       # carries `:intake`, the web host's HTTP queue, as CoverageRefresh
       # does, off the single `:maintenance` slot.
       {"19 6 * * *", Portal.Workers.ClosureDrift},
       # Hourly at :43, a minute no other entry here uses: queue host-native
       # builds (B1) of the packages that download their NIF with
       # rustler_precompiled or cc_precompiler, on every toolchain and
       # triple, at most `max_per_run` a run (`Portal.Workers.HostNativeSweep`).
       # Off by default and while the `host_native_enabled` setting is off;
       # `NCC_HOST_NATIVE_SWEEP=1` turns it on. Rows only; carries `:maintenance`.
       {"43 * * * *", Portal.Workers.HostNativeSweep},
       # Hourly at :57, a minute no other entry here uses: fetch the upstream
       # archives of served exact-origin host-native builds that are due
       # again (daily for elixir_make, weekly for the others, hourly after a
       # failed attempt) and revoke an archive's builds on a second failed
       # check an hour or more after the first
       # (`Portal.Workers.HostNativeOriginCheck`). HTTP to third parties, so
       # `:intake`, the web host's queue.
       {"57 * * * *", Portal.Workers.HostNativeOriginCheck},
       # Every 20 minutes at :04/:24/:44, minutes no other entry here uses:
       # upload the published blobs the object store does not hold yet
       # (`Portal.Workers.ArtifactUpload`), 15 minutes a run under a writer
       # lock. Does nothing while `NCC_ARTIFACT_S3` is `off` or no endpoint is
       # set. Carries `:artifact_remote`, the web host's one-slot queue beside
       # `:maintenance`, so a long run holds no other job's slot.
       {"4,24,44 * * * *", Portal.Workers.ArtifactUpload},
       # Daily at 06:31 UTC, a minute no other entry here uses, after the
       # web host's 04:26 local GC: delete the objects nothing names from the
       # object store (`Portal.Workers.ArtifactBucketGc`), an hour a run under
       # the writer lock. Follows `NCC_ARTIFACT_GC`; does nothing while
       # `NCC_ARTIFACT_S3` is `off` or no endpoint is set. `:artifact_remote`.
       {"31 6 * * *", Portal.Workers.ArtifactBucketGc}
     ]}
  ]

# How many bytes of stored per-system build logs the database may hold.
# Runtime-overridable in config/runtime.exs (NCC_LOG_BUDGET_MB).
#
# Nothing caps this database — it is a self-hosted container on a 244 GB disk
# with 155 GB free, not the 1 GB managed instance an earlier comment here
# claimed (see `Portal.Workers.LogRetention`). The budget exists because a bad
# week of failing builds across ~2500 packages could store tens of gigabytes of
# logs without anyone deciding to, which is a real risk at any disk size.
config :portal, Portal.Workers.LogRetention, budget_bytes: 2 * 1024 * 1024 * 1024

# Noticing when a tracked package publishes a new release, so results stop
# silently ageing into a snapshot of whatever was current at the last build.
#
# On. This polls somebody else's service on a schedule, so it shipped disabled
# until hex.pm had a say; they answered by telling us where to poll, which is
# what `repo.hex.pm` and the registry-v2 read are. Two CDN requests an hour.
#
# `NCC_UPDATE_CHECK=0` turns it off at runtime, without a deploy. That switch
# matters more now that the default is on: if this ever misbehaves against
# hex.pm, stopping it should not need a build.
#
# There is no window or watermark to configure: each run diffs the whole
# catalogue against the whole registry, so a package stays visible until it is
# actually rebuilt. See `Portal.Workers.UpdateCheck`.
config :portal, Portal.Workers.UpdateCheck, enabled: true

# B1 host-native builds: the hourly sweep that queues them is off by default
# (`NCC_HOST_NATIVE_SWEEP=1` turns it on), each architecture's queue taking
# builds until `max_per_run` wait there; the hourly origin re-check of served
# builds is on (`NCC_HOST_NATIVE_ORIGIN_CHECK=0` turns it off), at most
# `max_per_run` archives a run. Both do nothing while the `host_native_enabled`
# setting is off.
config :portal, Portal.Workers.HostNativeSweep, enabled: false, max_per_run: 20
config :portal, Portal.Workers.HostNativeOriginCheck, enabled: true, max_per_run: 50

# Rebuilding the toolchain builds a new dependency release left behind, at
# most `max_per_run` a run and one scheduled run a day; at most `scan_limit`
# builds are judged a run. `NCC_CLOSURE_DRIFT=0` and `NCC_CLOSURE_DRIFT_MAX`
# override it at runtime. The firmware phase rebuilds the drifted targets of
# at most `firmware_max_per_run` runs a day, 25 so the first days go gently
# while the operator watches them land (a container each, about 3
# minutes for the ~5 targets a typical rebuild names), reading the runs to
# judge `firmware_scan_limit` at a time, each with every target's lock.
# `NCC_FIRMWARE_DRIFT=0` and `NCC_FIRMWARE_DRIFT_MAX` override it. A run
# stops after `budget_ms` (an hour; it takes minutes), well before Lifeline
# would rescue it. See `Portal.Workers.ClosureDrift`.
config :portal, Portal.Workers.ClosureDrift,
  enabled: true,
  max_per_run: 500,
  scan_limit: 5_000,
  firmware: true,
  firmware_max_per_run: 25,
  firmware_scan_limit: 1_000,
  budget_ms: :timer.minutes(60)

# Rebuilding, as soon as the budget allows, the builds a release of a popular
# package left behind (`Portal.Workers.ReleaseFastPath`): offered by the hourly
# update check for a package the registry changed in the last `window_hours`
# whose newest release at least `min_dependents` packages' passing builds lock
# behind. At most `budget` of its rebuilds are incomplete at once across
# releases, 300, below the roughly 570 toolchain builds an hour, so priority 3
# keeps a share of every hour; a run queues at most `max_per_release`, and the
# rest carries over hourly for up to `carry_over_hours` after the job was
# queued (with `window_hours`, below the job's 72 h unique period).
# `NCC_RELEASE_FAST_PATH=0` switches it off and `NCC_RELEASE_FAST_PATH_BUDGET`
# sets the budget, after a restart.
config :portal, Portal.Workers.ReleaseFastPath,
  enabled: true,
  min_dependents: 10,
  window_hours: 3,
  budget: 300,
  max_per_release: 500,
  carry_over_hours: 48

# Registry-based native-code filter for bulk intake (`catalog_seed`,
# `backfill`). Off by default so a deploy changes nothing until
# `NCC_QUEUE_FILTER=1` is set. See `Portal.Workers.Backfill` and
# `Portal.NativeClosure`.
config :portal, :queue_filter, enabled: false

# The dashboard, stats and cluster pages fold every package, run and system
# result in Elixir -- 655ms warm on production, paid twice per page view because
# a LiveView mounts once for the static render and again on socket connect.
# 60s of staleness on a build-results page costs nothing; see
# `Portal.Catalog.Cache` for why this is a TTL and not invalidation on ingest.
config :portal, Portal.Catalog.Cache, ttl_ms: :timer.seconds(60)

# The toolchains packages are built on beyond the firmware run, each with the
# toolchain image that carries it (`make build-toolchains`, the Makefile's
# TOOLCHAIN_IMAGES; 1.20/29 is no longer the firmware image `ncc-worker:local`,
# whose OTP comes from its Nerves base). `images` is runtime-
# overridable from NCC_TOOLCHAINS in config/runtime.exs. `builder_version`
# names the build recipe, and a job carries the version it was queued
# under. A bump freezes every row of an older version: a job or a result of
# an older version is cancelled or not ingested, so nothing writes an older
# row again, and the backlog leaves an identity alone that has an older
# verdict (a pass, fail or skipped row) and no verdict at the current version
# (`Portal.Catalog.toolchain_backlog/3`).
# Version 2 is the first built on the OTP compiler fix of 2026-12-09
# (`Portal.Precompiled.OtpFloors`). From `fixed_compiler_from` on, a
# toolchain or pinned result whose compiler is not known to be on the fixed
# side of its major's floor is stored as an `error` with no files
# (`Portal.Catalog.Ingestion`), so a node still on an old image writes
# nothing that is served or counted done, and the bump need not wait for
# every node. Without the key that guard is off. `max_per_run` caps how
# many builds one toolchain sweep enqueues. `sweep_skip_when_queued` is the
# cron's top-up guard: an unforced run that finds at least this many
# ToolchainBuild jobs already available/scheduled/retryable on `:toolchain`
# skips its backlog query and every Hex call and logs one line instead; it
# defaults to `max_per_run` itself; here it is half of it, so a run (every 15
# minutes) refills the queue once half of the last one has drained, and the
# queue stays between 500 and 1000 deep for the ten-odd build slots. The admin
# "Run toolchain sweep now" button and `ToolchainSweep.enqueue/0` bypass this
# guard (they queue with `force: true`) and always run. `:toolchain_big` has
# its own bound, `sweep_hold_big_when_queued` (default a quarter of
# `sweep_skip_when_queued`, so 125 here): at that many waiting there, a run
# holds back the refreshes, old releases, reopens and world builds it would
# send there, so they do not take its cap; new builds still go there.
config :portal, Portal.Toolchains,
  images: [
    %{toolchain: "1.20/29", image: "ncc-worker:elixir-1.20-otp-29"},
    %{toolchain: "1.19/28", image: "ncc-worker:elixir-1.19-otp-28"}
  ],
  builder_version: 2,
  fixed_compiler_from: 2,
  max_per_run: 1000,
  sweep_skip_when_queued: 500,
  # Older Hex releases of popular pure packages the toolchain backlog also
  # builds (`Portal.Catalog.VersionBackfill`): the 100 most downloaded
  # packages get their last 10 releases, the 500 most downloaded their last 4.
  backfill_top_versions_packages: 100,
  backfill_top_versions: 10,
  backfill_packages: 500,
  backfill_versions: 4,
  # The most of a sweep's new default builds those older releases may take:
  # two thirds while the top packages' older releases are filled in.
  backfill_share: 2 / 3

# Host-side Docker invocation for worker builds.
# Runtime-overridable in config/runtime.exs.
config :portal, Portal.Builder,
  docker_image: "ncc-worker:local",
  scratch_root: Path.expand("~/.ncc-scratch"),
  nerves_cache: Path.expand("~/.ncc-nerves-cache"),
  hex_cache: Path.expand("~/.ncc-hex-cache"),
  # Refuse to start a build with less than this free on the scratch filesystem.
  # One scratch tree is ~3.5G and the build host runs `builds:3`, so 25G is
  # roughly two builds of headroom above the worst case. This is a refusal, not
  # a reservation — `Portal.Workers.Sweep` is what maintains the headroom.
  min_free_disk_gb: 25,
  # A toolchain build's own floor, never above the one above: its scratch
  # tree peaks at a few hundred MB (`Portal.Builder.min_free_bytes/1`).
  min_free_disk_gb_toolchain: 5,
  # How long a scratch dir may sit before `Sweep` treats it as orphaned: the 2h
  # docker wall clock plus an hour for the ingest handoff.
  scratch_max_age_ms: :timer.hours(3),
  # Upper bound on `hex_cache/packages`. A build can depend on anything on Hex,
  # and the cache is read-write inside the container, so without a bound one
  # package can fill the disk. 20 GiB is five times the 3.6 GiB the main
  # builder held on 2026-10-21; `Portal.Workers.Sweep` evicts oldest-modified
  # tarballs past it.
  hex_cache_max_bytes: 20 * 1024 * 1024 * 1024,
  # Refuse to build on a host whose egress filter is not loaded
  # (`Portal.Builder.check_egress/0`). `NCC_EGRESS_CHECK=0` turns it off.
  egress_check: true,
  # The builders' reviewed filter: `Portal.Builder.egress_listing_sha256/1` of
  # what the status helper on the build hosts lists. Each ruleset has two
  # renderings: nft 1.1.6's, and that of a builder with nft 1.0.9, which
  # spells the DNS rule's protocol set `{ tcp, udp }` rather than `{ 6, 17 }`
  # (every listing is a fixture under test/fixtures/egress).
  # A listing with any other hash refuses builds; the refusal logs the hash.
  # Change only together with that ruleset. Not overridable from the
  # environment.
  egress_table_hashes: [
    # The current ruleset, which also drops the reserved and special ranges
    # 192.0.0.0/24, 198.18.0.0/15, ::/128, 100::/64 and 2001:db8::/32.
    # nft 1.1.6
    "b8b00920ff71db7fe5af16cf7fdc9320faa60a7b717a854058ee96e0a0d5972a",
    # nft 1.0.9
    "d8910d1bcc775b0fe9f307c699b5f748415f848691ed22f565940c144b0082b4"
  ],
  # The ruleset before the current one, accepted so that a build host keeps
  # building until its own configuration lists the current ruleset (the host
  # configuration changes separately from a release), but every check that
  # finds it logs a warning naming the hash. Empty until the next ruleset
  # change, when the new previous ruleset's hashes go here and every build
  # host lists the one after it.
  egress_table_hashes_superseded: []

# Where the "Open an issue" link in the UI points.
#
# This deployment is a fork of fhunleth/nerves_compatibility, and the template
# it inherited hardcoded the upstream repo. Every bug report a visitor filed
# therefore landed on the upstream maintainer's tracker instead of this one.
# It lives in config so a fork of *this* repo does not repeat the mistake, and
# `PortalWeb.IssueLinkTest` fails if a template hardcodes a repo URL again.
config :portal, :issues_url, "https://github.com/TomHoenderdos/nerves_compatibility/issues/new"

# This repository's own source, linked from the site header and footer. In
# config for the same reason as the tracker above: `PortalWeb.IssueLinkTest`
# fails a template that hardcodes a repo URL again.
config :portal, :repo_url, "https://github.com/TomHoenderdos/nerves_compatibility"

# The `precompiled` client's source, linked from `/precompiled`. In config for
# the same reason as the tracker above.
config :portal, :precompiled_client_url, "https://github.com/TomHoenderdos/elixir_precompiled"

# Where `/precompiled` asks visitors to sponsor the client's development; nil
# leaves the ask out. In config so a fork does not ask on this maintainer's
# behalf.
config :portal, :sponsor_url, "https://github.com/sponsors/TomHoenderdos"

# Content-addressed artifact blob store (firmware, precompiled BEAM, etc).
# The Build worker moves the worker's files_dir outputs here.
config :portal, :artifact_store, path: Path.expand("~/.ncc-artifacts")

# Precompiled batch signing: the online Ed25519 batch key(s). Root documents come from priv/precompiled/roots.
config :portal, :precompiled_signing, key_paths: []

# The precompiled manifest format, 2 or 3 (`Portal.Precompiled.Manifests.format/0`).
# 2 until client 1.0 (format 3 only) is published: client 0.10.6, the newest
# on Hex, reads format 2 only. Set 3 to switch; the next batch renders every
# package again. `config/test.exs` sets 3.
config :portal, Portal.Precompiled.Manifests, format: 2

# Admin data tables render through Cinder; this makes PortalWeb.CinderTheme
# their default, so every one renders as the admin kit's ledger table
# without passing `theme:` at each call site.
config :cinder, default_theme: PortalWeb.CinderTheme

config :portal, PortalWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  # HTTP/1.1 only. Requests arrive through Apache's mod_proxy_http, which
  # never speaks HTTP/2 to us, so this costs nothing -- and it keeps Bandit's
  # HTTP/2 stack (EEF-CVE-2026-105659 until Bandit 1.13) unreachable whatever
  # the proxy turns into. Config merges keyword lists, so each environment's
  # `http:` adds its port and IP to this.
  http: [http_2_options: [enabled: false]],
  render_errors: [
    formats: [html: PortalWeb.ErrorHTML, json: PortalWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Portal.PubSub,
  live_view: [signing_salt: "h07XGKsu"]

# The remote builders' mTLS listener. Off unless runtime.exs turns it on (a
# CA key and PHX_SERVER); `Portal.Builders.Listener` fills in `https:`.
config :portal, PortalWeb.BuilderEndpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  server: false,
  render_errors: [formats: [json: PortalWeb.ErrorJSON], layout: false],
  pubsub_server: Portal.PubSub

config :esbuild,
  version: "0.25.4",
  portal: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__),
    # deps_path/0, not "../deps": in an umbrella the deps are fetched to the
    # umbrella root, and apps/portal/deps only exists on machines that still
    # have a stale pre-umbrella copy of it.
    env: %{"NODE_PATH" => [Mix.Project.deps_path(), Mix.Project.build_path()]}
  ]

config :tailwind,
  version: "4.1.7",
  portal: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

config :logger, :default_formatter, format: "$time $metadata[$level] $message\n"

config :phoenix, :json_library, Jason

# WebAuthn relying party. Explicit, never derived from request: Host
# header is attacker-supplied, and portal learns scheme from
# X-Forwarded-Proto behind Apache, so derived origin fails closed the moment
# the header is misconfigured. `config/runtime.exs` overrides both in prod.
# localhost is a secure context without TLS, so this makes dev work.
config :portal, Portal.Accounts.WebAuthn,
  rp_id: "localhost",
  origin: "http://localhost:4001"

# Registry digests and agent releases CI published (ops/images-sync.sh), at
# NCC_IMAGES_JSON in prod; unset keeps remote building off.
config :portal, Portal.Builders.Images, path: nil

# The remote-builder CA key (NCC_BUILDER_CA_KEY in prod); unset disables enrolment.
config :portal, Portal.Builders.CA, key_path: nil

# Remote builders' uploads wait here for ingest (NCC_UPLOAD_ROOT in prod).
config :portal, Portal.Builders.Upload, root: Path.expand("~/.ncc-uploads")

import_config "#{config_env()}.exs"
