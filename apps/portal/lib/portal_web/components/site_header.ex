defmodule PortalWeb.SiteHeader do
  @moduledoc """
  The public-page header, in the nerves-project.org look (`.n-header`,
  `docs/DESIGN_SYSTEM.md` section 6). `PortalWeb.Layouts.site/1` renders this;
  no other layout does. Not imported into `PortalWeb.html_helpers/0` (that
  would be circular, since this module `use`s `PortalWeb, :html`).

  One row that never wraps: the logo, "Packages", the rest of the nav,
  GitHub and the account links, then "Request a scan". When the row no
  longer fits, the GitHub link first drops its word, then the burger
  (`#site-menu-toggle`) takes the rest of the nav and the account links into
  a card under the bar (`#site-menu`). "Packages" is not in that nav: it is
  its own link in the bar (`.n-header__pkgs`), so it shows at every width
  and the card never repeats it. The steps are container queries on the bar
  in `site.css`, with one width per account state, which `account_class/1`
  names: a signed-in row, and an admin's more, is wider than a signed-out
  one.
  """

  use PortalWeb, :html

  # {label, href, atoms that mark this link active}. "Failures" answers to
  # both `:clusters` and `:failing` until those pages merge (DESIGN_SYSTEM.md
  # open question 3).
  # "Packages" is not here: it stays in the bar at every width (`site_header/1`).
  @nav_links [
    {"Failures", "/failure_clusters", [:clusters, :failing]},
    {"Stats", "/stats", [:stats]},
    {"API", "/api/docs", [:api]},
    {"Precompiled", "/precompiled", [:precompiled]}
  ]

  attr :active, :atom, default: nil, doc: "the active nav item"
  attr :current_user, :any, default: nil, doc: "the signed-in user, if any"

  def site_header(assigns) do
    assigns =
      assigns
      |> assign(:nav_links, @nav_links)
      |> assign(:github_url, Application.fetch_env!(:portal, :repo_url))
      |> assign(:account_class, account_class(assigns.current_user))

    ~H"""
    <header id="site-header" class={["n-header", @account_class]}>
      <div class="n-wrap n-header__bar">
        <a class="n-logo" href="/" aria-label="Nerves compatibility, home">
          <img src={~p"/images/nerves-logo.svg"} alt="Nerves" width="140" height="30" />
          <span class="n-logo__prod">compatibility</span>
        </a>

        <%!-- Outside the menu, so it stays in the bar when the burger takes
             the rest of the nav. --%>
        <a
          class={["n-header__pkgs", @active == :packages && "is-on"]}
          href="/packages"
          aria-current={if @active == :packages, do: "page"}
        >
          Packages
        </a>

        <%!-- Before the menu, so the menu follows the button that opens it;
             CSS draws the button at the end of the row. --%>
        <button
          id="site-menu-toggle"
          type="button"
          class="n-header__burger"
          aria-label="Menu"
          aria-controls="site-menu"
          aria-expanded="false"
          phx-click={
            JS.toggle_class("is-open", to: "#site-header")
            |> JS.toggle_attribute({"aria-expanded", "true", "false"})
          }
        >
          <svg width="22" height="22" viewBox="0 0 22 22" aria-hidden="true">
            <path
              d="M3 6h16M3 11h16M3 16h16"
              stroke="currentColor"
              stroke-width="2"
              stroke-linecap="round"
            />
          </svg>
        </button>

        <div id="site-menu" class="n-header__menu">
          <nav id="site-nav" class="n-nav" aria-label="Main">
            <a
              :for={{label, href, atoms} <- @nav_links}
              href={href}
              class={@active in atoms && "is-on"}
              aria-current={if @active in atoms, do: "page"}
            >
              {label}
            </a>
          </nav>

          <div class="n-header__account">
            <a class="n-header__gh" href={@github_url} aria-label="GitHub">
              <svg width="18" height="18" viewBox="0 0 16 16" aria-hidden="true">
                <path
                  fill="currentColor"
                  d="M8 0a8 8 0 0 0-2.53 15.59c.4.07.55-.17.55-.38v-1.49c-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82a7.6 7.6 0 0 1 4 0c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48v2.2c0 .21.15.46.55.38A8 8 0 0 0 8 0z"
                />
              </svg>
              <span class="n-header__ghlabel">GitHub</span>
            </a>
            <%= if @current_user do %>
              <a
                class="n-header__signin"
                href="/settings"
                aria-current={if @active == :settings, do: "page"}
              >
                Settings
              </a>
              <form method="post" action="/logout">
                <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
                <button type="submit" class="n-header__signin">Log out</button>
              </form>
              <a :if={Portal.Accounts.admin?(@current_user)} class="n-header__signin" href="/admin">
                Admin
              </a>
            <% else %>
              <a class="n-header__signin" href="/login">Sign in</a>
            <% end %>
          </div>
        </div>

        <a class="n-btn n-btn--sm n-header__cta" href="/request-scan">Request a scan</a>
      </div>
    </header>
    """
  end

  # The account links set how wide the row is, so each state collapses at
  # its own bar width (`site.css`, "Site header"). Signed out has no class.
  defp account_class(nil), do: nil

  defp account_class(user) do
    if Portal.Accounts.admin?(user), do: "n-header--admin", else: "n-header--member"
  end
end
