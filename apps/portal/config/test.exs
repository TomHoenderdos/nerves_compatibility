import Config

config :portal, Portal.Repo,
  username: System.get_env("PORTAL_PG_USER", "postgres"),
  password: System.get_env("PORTAL_PG_PASSWORD", "postgres"),
  hostname: System.get_env("PORTAL_PG_HOST", "localhost"),
  database: "portal_test#{System.get_env("MIX_TEST_PARTITION")}",
  port: String.to_integer(System.get_env("PORTAL_PG_PORT", "5432")),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# Disable Oban queues + plugins during tests; jobs run inline via `Oban.Testing`.
config :portal, Oban, testing: :manual

# Tests must see their own writes, and a shared ETS table would leak derived
# aggregates between them. 0 bypasses the cache entirely.
config :portal, Portal.Catalog.Cache, ttl_ms: 0

# Suites sign in and submit forms far faster than any person, all from one
# address. The rate limit tests turn it back on themselves.
config :portal, Portal.RateLimiter, enabled: false

# Every checkout and test partition gets its own tmp root, so suites running
# side by side from several worktrees never share (and remove) each other's
# scratch dirs and stored artifacts.
test_tmp =
  Path.join(
    System.tmp_dir!(),
    "ncc-test-#{:erlang.phash2(Path.expand("../../..", __DIR__))}#{System.get_env("MIX_TEST_PARTITION")}"
  )

# Isolate Builder scratch + artifact store under tmp during tests.
config :portal, Portal.Builder,
  docker_image: "ncc-worker:local",
  scratch_root: Path.join(test_tmp, "scratch"),
  nerves_cache: Path.join(test_tmp, "nerves-cache"),
  hex_cache: Path.join(test_tmp, "hex-cache"),
  # No egress status helper here, nor in the integration test.
  egress_check: false,
  # Every build container needs one (`Portal.Builder.check_memory_limit/0`).
  memory: "8g",
  # What `Portal.Builder.hex_cache_mode/1` would read off a current worker
  # image, without asking docker; the integration test asks for real.
  hex_cache_image_label: "seeded",
  # Likewise the relocate label (`Portal.Builder.gate_relocation/1`).
  relocate_image_label: "1"

config :portal, :artifact_store, path: Path.join(test_tmp, "artifacts")

config :portal, :precompiled_signing, key_paths: []
# Loopback fakes serve the list over plain http; production fetches https only.
config :portal, Portal.Precompiled.SigningKeys, url: nil, allow_http: true

# No KMS key or local key unless a test configures one; retries without waiting.
config :portal, Portal.Precompiled.Signer,
  env: :test,
  kms_keys: nil,
  local_key_path: nil,
  backoff_ms: [0, 0, 0],
  timeout_ms: 1_000

# The suite describes format 3, the format client 1.0 reads; production
# writes 2 until that client is published (`config.exs`). The format-2
# tests set it themselves (`Portal.Precompiled.ManifestDocumentFormat2Test`).
config :portal, Portal.Precompiled.Manifests, format: 3

# Never the real priv/precompiled/roots_next; beta tests set their own.
config :portal, Portal.Precompiled.Roots,
  next_dir: Path.join(System.tmp_dir!(), "portal-test-no-roots-next")

# Controller tests drive the whole sign-in flow without hex.pm or github.com.
config :portal, :identity_providers, %{
  hex: Portal.Test.FakeProvider,
  github: Portal.Test.FakeProvider
}

# Anonymous intake asks hex.pm whether each name exists; tests script it.
config :portal, :hex_package_lookup, Portal.Test.FakeHexLookup

# The admin coverage report reads optional dependencies from repo.hex.pm.
config :portal, :hex_deps, Portal.Test.FakeHexDeps

# The coverage metrics read the Hex registry; tests script it.
config :portal, :coverage_registry_source, Portal.Test.FakeHexRegistry

# The precompiled guides come from Hex; tests start a store over their own
# answers, and the application's never fetches at boot.
config :portal, :precompiled_docs_source, Portal.Test.FakePrecompiledDocsSource
config :portal, Portal.PrecompiledDocs, fetch_at_boot: false

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :portal, PortalWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "5xw4EhV2dY7qQuovEyJb+WxGCvtoQr0x+8LmUawav5Xmv0o8LJFp5FVM0WYBNoy7",
  server: false

# Never listens in test; Phoenix.ConnTest dispatches through it directly.
config :portal, PortalWeb.BuilderEndpoint,
  secret_key_base: "5xw4EhV2dY7qQuovEyJb+WxGCvtoQr0x+8LmUawav5Xmv0o8LJFp5FVM0WYBNoy7",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :portal, Portal.Builders.Images, path: Path.join(test_tmp, "images.json")

# Tests that need a CA point this at their own tmp dir.
config :portal, Portal.Builders.CA, key_path: nil

config :portal, Portal.Builders.Upload, root: Path.join(test_tmp, "uploads")

# The suite runs at `builder_version` 1, the version its fixtures and its
# hand-built rows, results and jobs are written at, with the compiler-floor
# guard off (`fixed_compiler_from` far above every version a test ingests):
# a few tests ingest a later version as a newer build of the same identity,
# with no recorded compiler. The shipped version 2 and its guard are tested
# with their values set explicitly: the freeze
# (`builder_version_freeze_test.exs`), the guard
# (`compiler_floor_guard_test.exs`) and the backlog filter
# (`toolchain_backlog_older_version_test.exs`), and `toolchains_test.exs`
# reads the shipped values from config.exs itself.
config :portal, Portal.Toolchains, builder_version: 1, fixed_compiler_from: 1_000
