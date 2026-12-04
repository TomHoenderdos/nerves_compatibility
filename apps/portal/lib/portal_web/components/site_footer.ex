defmodule PortalWeb.SiteFooter do
  @moduledoc """
  The public-page footer, in the nerves-project.org look (`.n-footer`,
  `docs/DESIGN_SYSTEM.md` section 6). `PortalWeb.Layouts.site/1` renders this;
  no other layout does.
  """

  use PortalWeb, :html

  def site_footer(assigns) do
    assigns = assign(assigns, :repo_url, Application.fetch_env!(:portal, :repo_url))

    ~H"""
    <footer class="n-footer">
      <div class="n-wrap">
        <div class="n-footer__top">
          <div class="n-footer__brand">
            <span class="n-logo">
              <img src={~p"/images/nerves-logo.svg"} alt="Nerves" width="140" height="30" />
              <span class="n-logo__prod">compatibility</span>
            </span>
            <p>
              Every Hex package, built into firmware for the boards Nerves supports.
              A Nerves community project.
            </p>
          </div>

          <div class="n-footer__cols">
            <div class="n-footer__col">
              <h2>Catalog</h2>
              <a href="/packages">Packages</a>
              <a href="/failure_clusters">Failures</a>
              <a href="/stats">Stats</a>
              <a href="/request-scan">Request a scan</a>
            </div>
            <div class="n-footer__col">
              <h2>Developers</h2>
              <a href="/api/docs">JSON API</a>
              <a href="/api/docs">Badges</a>
              <a href={"#{@repo_url}/blob/main/docs/INDEX_FORMAT.md"}>
                Catalog format
              </a>
              <a href="/precompiled">Precompiled ↗</a>
            </div>
            <div class="n-footer__col">
              <h2>Nerves</h2>
              <a href="https://nerves-project.org">nerves-project.org</a>
              <a href="https://hexdocs.pm/nerves">Docs</a>
              <a href="https://discord.gg/TRGeamPf6">Discord</a>
              <a href="https://github.com/nerves-project">GitHub</a>
            </div>
          </div>
        </div>

        <div class="n-footer__legal">
          <span>© 2026 The Nerves compatibility authors. Nerves and the Nerves logo are trademarks of the Nerves Project Authors.</span>
          <span class="n-footer__love">
            Elixir
            <svg
              width="18"
              height="16"
              viewBox="0 0 18 16"
              aria-hidden="true"
              style="vertical-align: -2px"
            >
              <path
                d="M9 15S1.5 10.4 1.5 5.2A3.7 3.7 0 0 1 9 3.4a3.7 3.7 0 0 1 7.5 1.8C16.5 10.4 9 15 9 15z"
                fill="#e4573d"
              />
            </svg>
            Embedded
          </span>
        </div>
      </div>
    </footer>
    """
  end
end
