defmodule PortalWeb.Router do
  use PortalWeb, :router

  import Oban.Web.Router

  # Sobelow cannot see the policy `PortalWeb.Plugs.ContentSecurityPolicy` sets.
  # sobelow_skip ["Config.CSP"]
  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {PortalWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug PortalWeb.Plugs.ContentSecurityPolicy
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # `/api/openapi.json` only: `RenderSpec` reads the spec `PutApiSpec` names.
  pipeline :api_spec do
    plug :accepts, ["json"]
    plug OpenApiSpex.Plug.PutApiSpec, module: PortalWeb.ApiSpec
  end

  # Rate limits before the body is read. Routes set `log: false`, so the contact
  # is never logged. Global buckets are spent only on a new report (201), so
  # junk cannot lock real reporters out; DELETE never meets a global budget.
  pipeline :precompiled_reports do
    plug :accepts, ["json"]
    plug PortalWeb.Plugs.RateLimit, bucket: :precompiled_report
    plug PortalWeb.Plugs.RateLimit, bucket: :precompiled_report_global, by: :global, peek: true

    plug PortalWeb.Plugs.RateLimit,
      bucket: :precompiled_report_global_day,
      by: :global,
      peek: true

    plug PortalWeb.Plugs.ReportBody
  end

  # The beta stream's routes; the plug answers 404 while it is off.
  pipeline :precompiled_beta do
    plug PortalWeb.Plugs.PrecompiledStream, stream: :beta
  end

  pipeline :precompiled_report_retract do
    plug :accepts, ["json"]
    plug PortalWeb.Plugs.RateLimit, bucket: :precompiled_report
  end

  # No session; the policy allows only self-hosted fonts and inline styles.
  # One literal string: Sobelow reads a concatenated policy as missing.
  pipeline :precompiled_home do
    plug :accepts, ["html"]

    plug :put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    }
  end

  # `fetch` endpoints: session and CSRF like `:browser`, but answering JSON,
  # which `:browser`'s `accepts ["html"]` would 406.
  # sobelow_skip ["Config.CSP"]
  pipeline :browser_json do
    plug :accepts, ["json"]
    plug :fetch_session
    # Live flash, so the next page under `:browser` reads it back.
    plug :fetch_live_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug PortalWeb.Plugs.ContentSecurityPolicy
  end

  pipeline :admin do
    plug :browser
    plug PortalWeb.Plugs.RequireAdmin
  end

  pipeline :authenticated do
    plug :browser
    plug PortalWeb.Plugs.RequireLogin
  end

  # `:browser_json` for signed-in callers. `RequireLogin` needs the fetched flash.
  # sobelow_skip ["Config.CSP"]
  pipeline :authenticated_json do
    plug :accepts, ["json"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug PortalWeb.Plugs.ContentSecurityPolicy

    plug PortalWeb.Plugs.RequireLogin
  end

  scope "/", PortalWeb do
    pipe_through :browser

    live_session :public, on_mount: [{PortalWeb.UserAuth, :assign_current_user}] do
      live "/", DashboardLive, :index
      live "/packages", IndexLive, :index
      live "/packages/:name", PackageLive, :show
      live "/packages/:name/log/:system", LogLive, :show
      live "/failure_clusters", FailureClustersLive, :index
      live "/failing", TopFailingLive, :index
      # /warnings stays unrouted until WarningsLive has real warnings to show.
      live "/stats", StatsLive, :index
    end

    get "/badge/:name", CatalogApiController, :badge
    get "/requests/:id", RequestRedirectController, :show
    get "/request-scan", PageController, :request_scan
    get "/admin", PageController, :admin
    get "/admin/failures", PageController, :admin_failures
    get "/admin/argus", PageController, :admin_argus
    get "/admin/monitor", PageController, :oban_embed
    post "/admin/maintenance/revoke-run", PageController, :admin_revoke_run
    post "/admin/maintenance/toolchain-sweep", PageController, :admin_toolchain_sweep
    post "/admin/maintenance/repair-file-modes", PageController, :admin_repair_file_modes
    post "/admin/maintenance/system-abi-backfill", PageController, :admin_system_abi_backfill
    post "/admin/argus", PageController, :admin_argus_settings
    get "/register", PageController, :register
    post "/register", PageController, :create_account
    get "/login", PageController, :login
    post "/login", PageController, :create_session
    get "/login/totp", MfaController, :totp_challenge
    post "/login/totp", MfaController, :totp_verify
    post "/logout", PageController, :logout
    get "/auth/hex/start", PageController, :request_scan
    post "/auth/hex/start", PageController, :hex_start
    get "/auth/hex/complete", PageController, :request_scan
    post "/auth/hex/complete", PageController, :hex_complete
    post "/auth/github/start", PageController, :github_start
    get "/auth/github/complete", PageController, :request_scan
    post "/auth/github/complete", PageController, :github_complete
    post "/requests/anonymous", PageController, :anonymous_request

    post "/auth/:provider/login", ProviderAuthController, :start_login
    post "/auth/:provider/login/complete", ProviderAuthController, :complete_login
    get "/auth/choose-username", ProviderAuthController, :choose_username
    post "/auth/choose-username", ProviderAuthController, :create_with_username
  end

  scope "/", PortalWeb do
    pipe_through :browser_json

    post "/auth/passkey/challenge", PasskeyController, :login_challenge
    post "/auth/passkey/verify", PasskeyController, :login_verify
  end

  # No pipeline: `:browser` would 406 a crawler asking for `application/xml`.
  scope "/", PortalWeb do
    get "/sitemap.xml", SitemapController, :index
    get "/robots.txt", SitemapController, :robots
  end

  # No pipeline: deploys probe it with no session, cookie or `accept` header.
  scope "/", PortalWeb do
    get "/health", HealthController, :show
  end

  scope "/", PortalWeb do
    pipe_through :authenticated

    get "/settings", PageController, :settings
    post "/settings", PageController, :update_settings
    post "/settings/password/set", PageController, :set_password

    post "/settings/providers/:provider/link", ProviderAuthController, :start_link
    post "/settings/providers/:provider/link/complete", ProviderAuthController, :complete_link
    post "/settings/providers/:provider/confirm", ProviderAuthController, :start_confirm

    post "/settings/providers/:provider/confirm/complete",
         ProviderAuthController,
         :complete_confirm

    post "/settings/providers/:provider/unlink", ProviderAuthController, :unlink

    # POST for removals: plain forms, no `data-method` JavaScript.
    get "/settings/security", SecurityController, :show
    post "/settings/security/reauth", SecurityController, :reauth
    post "/settings/security/passkeys/:id/delete", SecurityController, :delete_passkey
    post "/settings/security/totp/start", SecurityController, :start_totp
    post "/settings/security/totp/confirm", SecurityController, :confirm_totp
    post "/settings/security/totp/delete", SecurityController, :delete_totp
    post "/settings/security/recovery-codes", SecurityController, :regenerate_recovery_codes
    post "/settings/security/sign-out-everywhere", SecurityController, :sign_out_everywhere
  end

  scope "/", PortalWeb do
    pipe_through :authenticated_json

    post "/settings/security/reauth/passkey/challenge", SecurityController, :reauth_challenge
    post "/settings/security/reauth/passkey", SecurityController, :reauth_passkey
    post "/settings/security/passkeys/challenge", SecurityController, :registration_challenge
    post "/settings/security/passkeys", SecurityController, :create_passkey
  end

  scope "/admin" do
    pipe_through [:admin]

    # `:on_mount` too: the pipeline guards only the first request, while a
    # reconnect's session token lives up to 14 days.
    oban_dashboard("/oban",
      resolver: PortalWeb.ObanResolver,
      csp_nonce_assign_key: :csp_nonce,
      on_mount: [{PortalWeb.Plugs.RequireAdmin, :require_admin_passkey}]
    )

    get "/argus/export.ndjson", PortalWeb.ArgusExportController, :export

    live_session :admin,
      on_mount: [
        {PortalWeb.UserAuth, :assign_current_user},
        {PortalWeb.Plugs.RequireAdmin, :require_admin_passkey}
      ] do
      live "/argus/findings", PortalWeb.Admin.ArgusFindingsLive, :index
      live "/users", PortalWeb.Admin.UsersLive, :index
      live "/queue", PortalWeb.Admin.QueueLive, :index
      live "/builders", PortalWeb.Admin.BuildersLive, :index
      live "/memory", PortalWeb.Admin.MemoryLive, :index
      live "/not-precompiled", PortalWeb.Admin.NotPrecompiledLive, :index
      live "/reports", PortalWeb.Admin.ReportsLive, :index
      live "/maintenance", PortalWeb.Admin.MaintenanceLive, :index
    end
  end

  scope "/api" do
    pipe_through :api_spec

    get "/openapi.json", OpenApiSpex.Plug.RenderSpec, []
  end

  scope "/api", PortalWeb do
    pipe_through :browser

    get "/docs", ApiDocsController, :index
  end

  # Every route here has an `operation` spec too (`PortalWeb.ApiSpecTest`).
  scope "/api", PortalWeb do
    pipe_through :precompiled_reports

    post "/precompiled/reports", PrecompiledReportController, :create, log: false
  end

  scope "/api", PortalWeb do
    pipe_through :precompiled_report_retract

    delete "/precompiled/reports/:id", PrecompiledReportController, :delete, log: false
  end

  scope "/api/precompiled/beta", PortalWeb do
    pipe_through [:precompiled_beta, :precompiled_reports]

    post "/reports", PrecompiledReportController, :create, log: false
  end

  scope "/api/precompiled/beta", PortalWeb do
    pipe_through [:precompiled_beta, :precompiled_report_retract]

    delete "/reports/:id", PrecompiledReportController, :delete, log: false
  end

  scope "/api/precompiled/beta", PortalWeb do
    pipe_through [:precompiled_beta, :api]

    get "/manifests/by-sha/:sha", CatalogApiController, :precompiled_manifest_by_sha
    get "/systems/by-sha/:sha", CatalogApiController, :precompiled_systems_by_sha
    get "/release-index/by-sha/:sha", CatalogApiController, :precompiled_release_doc_by_sha
    get "/manifests/:package", CatalogApiController, :precompiled_manifest
    get "/files/:sha256", CatalogApiController, :precompiled_file
    get "/root.json", CatalogApiController, :precompiled_root
    get "/roots/:version", CatalogApiController, :precompiled_root_version
    get "/keys/signing.json", CatalogApiController, :precompiled_signing_keys
    get "/batch.json", CatalogApiController, :precompiled_batch
    get "/batches/:sequence", CatalogApiController, :precompiled_batch_history
  end

  scope "/", PortalWeb do
    pipe_through :precompiled_home

    get "/precompiled", PrecompiledHomeController, :index
    get "/precompiled/docs", PrecompiledDocsController, :index
    get "/precompiled/docs/:guide", PrecompiledDocsController, :show
  end

  # No pipeline, so no `accepts` plug turns a client away before the controller.
  scope "/api", PortalWeb do
    get "/precompiled", PrecompiledHomeController, :api_root
  end

  # Every route here needs an `operation` spec (`PortalWeb.ApiSpecTest`).
  scope "/api", PortalWeb do
    pipe_through :api

    get "/packages/hex", PageController, :hex_package_search
    get "/precompiled/manifests/by-sha/:sha", CatalogApiController, :precompiled_manifest_by_sha

    get "/precompiled/systems/by-sha/:sha", CatalogApiController, :precompiled_systems_by_sha

    get "/precompiled/release-index/by-sha/:sha",
        CatalogApiController,
        :precompiled_release_doc_by_sha

    get "/precompiled/manifests/:package", CatalogApiController, :precompiled_manifest
    get "/precompiled/files/:sha256", CatalogApiController, :precompiled_file
    get "/precompiled/root.json", CatalogApiController, :precompiled_root
    get "/precompiled/roots/:version", CatalogApiController, :precompiled_root_version
    get "/precompiled/keys/signing.json", CatalogApiController, :precompiled_signing_keys
    get "/precompiled/batch.json", CatalogApiController, :precompiled_batch
    get "/precompiled/batches/:sequence", CatalogApiController, :precompiled_batch_history

    # Schema-v2 catalog JSON API (docs/INDEX_FORMAT.md).
    get "/packages", CatalogApiController, :packages
    get "/packages/:name", CatalogApiController, :package
    get "/stats", CatalogApiController, :stats
    get "/failing", CatalogApiController, :failing
  end
end
