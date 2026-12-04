defmodule PortalWeb.SiteHeader do
  @moduledoc """
  The public-page header, in the nerves-project.org look (`.n-header`,
  `docs/DESIGN_SYSTEM.md` section 6). `PortalWeb.Layouts.site/1` renders this;
  no other layout does. Not imported into `PortalWeb.html_helpers/0` (that
  would be circular, since this module `use`s `PortalWeb, :html`).

  One row that never wraps: the logo, then the main nav (Packages, Failures,
  Stats, Precompiled), then GitHub and the account links. "Request a scan"
  is not here: `/packages` and the footer link it. When the row no longer
  fits it folds in five steps, each a container query on the bar in
  `site.css`:

    1. Failures and Stats leave the bar and the burger (`#site-menu-toggle`)
       appears; its card (`#site-menu`) holds them.
    2. The GitHub link drops its word.
    3. GitHub leaves the bar.
    4. The account links (Sign in, or Settings, Log out and Admin) leave
       the bar.
    5. Precompiled leaves the bar; the bar keeps the logo, Packages and the
       burger.

  The card holds its own copy of every link that can leave the bar, each
  hidden until the step that takes the bar's copy away, so at any width a
  link shows in one place only. A bar copy carries `n-bar__stepN` and its
  card copy `n-menu__stepN`, N being the step that moves it. "Packages"
  never leaves the bar and has no copy. The account links set how long the
  row is, so each account state folds at its own bar widths;
  `account_class/1` names the state.
  """

  use PortalWeb, :html

  # {label, href, atoms that mark this link active, the step that moves it
  # from the bar into the card}. "Failures" answers to both `:clusters` and
  # `:failing` until those pages merge (DESIGN_SYSTEM.md open question 3).
  # "Packages" is not here: it stays in the bar at every width.
  @nav_links [
    {"Failures", "/failure_clusters", [:clusters, :failing], 1},
    {"Stats", "/stats", [:stats], 1},
    {"Precompiled ↗", "/precompiled", [:precompiled], 5}
  ]

  attr :active, :atom, default: nil, doc: "the active nav item"
  attr :current_user, :any, default: nil, doc: "the signed-in user, if any"

  def site_header(assigns) do
    assigns =
      assigns
      |> assign(:nav_links, @nav_links)
      |> assign(:account_class, account_class(assigns.current_user))

    ~H"""
    <header id="site-header" class={["n-header", @account_class]}>
      <div class="n-wrap n-header__bar">
        <a class="n-logo" href="/" aria-label="Nerves compatibility, home">
          <img src={~p"/images/nerves-logo.svg"} alt="Nerves" width="140" height="30" />
          <span class="n-logo__prod">compatibility</span>
        </a>

        <nav id="site-nav" class="n-nav" aria-label="Main">
          <a
            class={["n-header__pkgs", @active == :packages && "is-on"]}
            href="/packages"
            aria-current={if @active == :packages, do: "page"}
          >
            Packages
          </a>
          <a
            :for={{label, href, atoms, step} <- @nav_links}
            href={href}
            class={["n-bar__step#{step}", @active in atoms && "is-on"]}
            aria-current={if @active in atoms, do: "page"}
          >
            {label}
          </a>
        </nav>

        <%!-- GitHub leaves at step 3, the whole group (the account links)
             at step 4. --%>
        <div class="n-header__account n-bar__step4">
          <.github_link class="n-bar__step3" />
          <.account_links active={@active} current_user={@current_user} />
        </div>

        <%!-- Before the card, so the card follows the button that opens it. --%>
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

        <%!-- The card: a copy of each link that can leave the bar, shown
             only from the step that hides the bar's copy (`site.css`). --%>
        <nav id="site-menu" class="n-header__menu" aria-label="Menu">
          <a
            :for={{label, href, atoms, step} <- @nav_links}
            href={href}
            class={["n-menu__step#{step}", @active in atoms && "is-on"]}
            aria-current={if @active in atoms, do: "page"}
          >
            {label}
          </a>
          <div class="n-menu__account">
            <.github_link class="n-menu__step3" />
            <div class="n-menu__step4">
              <.account_links active={@active} current_user={@current_user} />
            </div>
          </div>
        </nav>
      </div>
    </header>
    """
  end

  # The GitHub link, once in the bar and once in the card; `class` names
  # the step.
  attr :class, :string, required: true

  defp github_link(assigns) do
    assigns = assign(assigns, :github_url, Application.fetch_env!(:portal, :repo_url))

    ~H"""
    <a class={["n-header__gh", @class]} href={@github_url} aria-label="GitHub">
      <svg width="18" height="18" viewBox="0 0 16 16" aria-hidden="true">
        <path
          fill="currentColor"
          d="M8 0a8 8 0 0 0-2.53 15.59c.4.07.55-.17.55-.38v-1.49c-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82a7.6 7.6 0 0 1 4 0c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48v2.2c0 .21.15.46.55.38A8 8 0 0 0 8 0z"
        />
      </svg>
      <span class="n-header__ghlabel">GitHub</span>
    </a>
    """
  end

  # Sign in, or Settings / Log out / Admin: once in the bar and once in the
  # card.
  attr :active, :atom, required: true
  attr :current_user, :any, required: true

  defp account_links(assigns) do
    ~H"""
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
      <a
        :if={Portal.Accounts.admin?(@current_user)}
        class={["n-header__signin", @active == :admin && "is-on"]}
        href="/admin"
        aria-current={if @active == :admin, do: "page"}
      >
        Admin
      </a>
    <% else %>
      <a class="n-header__signin" href="/login">Sign in</a>
    <% end %>
    """
  end

  # The account links set how wide the row is, so each state folds at its
  # own bar widths (`site.css`, "Site header"). Signed out has no class.
  defp account_class(nil), do: nil

  defp account_class(user) do
    if Portal.Accounts.admin?(user), do: "n-header--admin", else: "n-header--member"
  end
end
