defmodule PortalWeb.SiteLayoutTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  defp render_site(assigns) do
    rendered_to_string(~H"""
    <PortalWeb.Layouts.site flash={%{}} active={@active} current_user={@current_user}>
      <p id="slot">content</p>
    </PortalWeb.Layouts.site>
    """)
  end

  # `LazyHTML.filter/2` only tests the root nodes of a parsed fragment; a
  # descendant selector needs `query/2` (the convention already used
  # elsewhere in this suite, e.g. `security_controller_test.exs`).

  test "wraps public pages in a light-only scope" do
    html = render_site(%{active: :packages, current_user: nil})
    doc = LazyHTML.from_fragment(html)
    assert LazyHTML.query(doc, ~s(#n-site.n-site[data-theme="light"] #slot)) |> Enum.count() == 1
  end

  test "header links keep today's routes and mark the active one" do
    html = render_site(%{active: :packages, current_user: nil})
    doc = LazyHTML.from_fragment(html)

    for href <- ~w(/packages /failure_clusters /stats /precompiled /login) do
      assert LazyHTML.query(doc, ~s(#site-header a[href="#{href}"])) |> Enum.count() >= 1, href
    end

    assert LazyHTML.query(doc, ~s(#site-header a[aria-current="page"][href="/packages"]))
           |> Enum.count() == 1

    refute html =~ "theme-toggle"
  end

  # The API docs and the scan form left the header: the footer links both,
  # and /packages carries the scan form's call to action.
  test "has no API link and no Request a scan button" do
    for user <- [
          nil,
          %Portal.Accounts.User{is_admin: false},
          %Portal.Accounts.User{is_admin: true}
        ] do
      doc = LazyHTML.from_fragment(render_site(%{active: :api, current_user: user}))

      assert LazyHTML.query(doc, ~s(#site-header a[href^="/api"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, ~s(#site-header a[href="/request-scan"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header .n-header__cta") |> Enum.count() == 0
      refute LazyHTML.text(LazyHTML.query(doc, "#site-header")) =~ "API"

      assert LazyHTML.query(doc, ~s(footer a[href="/api/docs"])) |> Enum.count() >= 1
      assert LazyHTML.query(doc, ~s(footer a[href="/request-scan"])) |> Enum.count() == 1
    end
  end

  # The header is one row that folds in three steps when it no longer fits
  # (DESIGN_SYSTEM.md section 6). The steps are CSS, so these tests pin the
  # markup the CSS needs: in the bar, Packages and the main nav with the
  # step each link leaves at (`.n-nav__step1`, `.n-nav__step3`), then the
  # account links (`.n-header__account`, step 3); the burger; and the card
  # (`#site-menu`) with one copy of every link that can leave the bar, each
  # tagged with the step that shows it there.
  describe "the folding header" do
    test "keeps Packages in the bar, with no copy in the card, for every account state" do
      for user <- [
            nil,
            %Portal.Accounts.User{is_admin: false},
            %Portal.Accounts.User{is_admin: true}
          ] do
        doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

        bar = LazyHTML.query(doc, ~s(#site-header .n-header__bar > #site-nav > a.n-header__pkgs))
        assert Enum.count(bar) == 1
        assert LazyHTML.attribute(bar, "href") == ["/packages"]
        assert LazyHTML.text(bar) =~ "Packages"

        assert LazyHTML.query(doc, ~s(#site-header a[href="/packages"])) |> Enum.count() == 1
        assert LazyHTML.query(doc, ~s(#site-menu a[href="/packages"])) |> Enum.count() == 0
      end
    end

    test "marks the bar's Packages link as the current page on /packages" do
      doc = LazyHTML.from_fragment(render_site(%{active: :packages, current_user: nil}))

      on = LazyHTML.query(doc, ~s(#site-header a.n-header__pkgs.is-on[aria-current="page"]))
      assert Enum.count(on) == 1
      assert LazyHTML.query(doc, ~s(#site-menu a[aria-current])) |> Enum.count() == 0

      doc = LazyHTML.from_fragment(render_site(%{active: :stats, current_user: nil}))

      assert LazyHTML.query(doc, "#site-header a.n-header__pkgs[aria-current]") |> Enum.count() ==
               0

      assert LazyHTML.query(doc, "#site-header a.n-header__pkgs.is-on") |> Enum.count() == 0
    end

    test "has a burger that controls the card" do
      for user <- [nil, %Portal.Accounts.User{is_admin: true}] do
        doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

        burger =
          LazyHTML.query(
            doc,
            ~s(#site-header button#site-menu-toggle[type="button"][aria-controls="site-menu"][aria-expanded="false"])
          )

        assert Enum.count(burger) == 1
        assert LazyHTML.attribute(burger, "aria-label") == ["Menu"]

        # It opens the card by toggling `is-open` on the header and flips
        # `aria-expanded` with it.
        [click] = LazyHTML.attribute(burger, "phx-click")
        assert click =~ "is-open"
        assert click =~ "#site-header"
        assert click =~ "aria-expanded"

        assert LazyHTML.query(doc, "#site-header nav#site-menu.n-header__menu") |> Enum.count() ==
                 1
      end
    end

    test "puts Failures and Stats at step 1 and Precompiled at step 3, in the bar and the card" do
      doc = LazyHTML.from_fragment(render_site(%{active: :stats, current_user: nil}))

      bar = LazyHTML.query(doc, ~s(#site-header .n-header__bar > nav#site-nav[aria-label="Main"]))
      assert Enum.count(bar) == 1
      assert LazyHTML.query(bar, "a") |> Enum.count() == 4

      assert LazyHTML.query(doc, "#site-menu > a") |> Enum.count() == 3

      for {href, step} <- [{"/failure_clusters", 1}, {"/stats", 1}, {"/precompiled", 3}] do
        assert LazyHTML.query(doc, ~s(#site-nav a.n-nav__step#{step}[href="#{href}"]))
               |> Enum.count() == 1,
               href

        assert LazyHTML.query(doc, ~s(#site-menu > a.n-menu__step#{step}[href="#{href}"]))
               |> Enum.count() == 1,
               href

        assert LazyHTML.query(doc, ~s(#site-header a[href="#{href}"])) |> Enum.count() == 2, href
      end

      # The active link is marked in both copies; only one shows at a time.
      assert LazyHTML.query(doc, ~s(#site-nav a.is-on[aria-current="page"][href="/stats"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-menu a.is-on[aria-current="page"][href="/stats"]))
             |> Enum.count() == 1
    end

    test "the GitHub link has an accessible name, in the bar and in the card" do
      for user <- [nil, %Portal.Accounts.User{is_admin: true}] do
        doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))
        github = Application.fetch_env!(:portal, :repo_url)

        for scope <- [".n-header__bar > .n-header__account", "#site-menu > .n-menu__account"] do
          gh = LazyHTML.query(doc, ~s(#{scope} a.n-header__gh[href="#{github}"]))
          assert Enum.count(gh) == 1, scope
          assert LazyHTML.attribute(gh, "aria-label") == ["GitHub"]
          assert LazyHTML.query(gh, ".n-header__ghlabel") |> LazyHTML.text() == "GitHub"
          assert LazyHTML.query(gh, "svg[aria-hidden]") |> Enum.count() == 1
        end
      end
    end

    test "puts GitHub and Sign in in the bar and the card for a signed-out visitor" do
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: nil}))
      github = Application.fetch_env!(:portal, :repo_url)

      for scope <- [".n-header__bar > .n-header__account", "#site-menu > .n-menu__account"],
          href <- [github, "/login"] do
        assert LazyHTML.query(doc, ~s(#{scope} a[href="#{href}"])) |> Enum.count() == 1,
               "#{scope} #{href}"
      end

      assert LazyHTML.query(doc, ~s(#site-header a[href="/settings"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, ~s(#site-header form[action="/logout"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--member") |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--admin") |> Enum.count() == 0
    end

    test "puts Settings, Log out and Admin in the bar and the card for a signed-in admin" do
      admin = %Portal.Accounts.User{is_admin: true}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: admin}))

      for scope <- [".n-header__bar > .n-header__account", "#site-menu > .n-menu__account"] do
        for href <- ~w(/settings /admin) do
          assert LazyHTML.query(doc, ~s(#{scope} a.n-header__signin[href="#{href}"]))
                 |> Enum.count() == 1,
                 "#{scope} #{href}"
        end

        assert LazyHTML.query(doc, ~s(#{scope} form[action="/logout"] button[type="submit"]))
               |> Enum.count() == 1,
               scope
      end

      assert LazyHTML.query(doc, ~s(#site-header a[href="/login"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--admin") |> Enum.count() == 1
    end

    test "leaves Admin out for a signed-in visitor who is not an admin" do
      user = %Portal.Accounts.User{is_admin: false}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

      for scope <- [".n-header__bar > .n-header__account", "#site-menu > .n-menu__account"] do
        assert LazyHTML.query(doc, ~s(#{scope} a[href="/settings"])) |> Enum.count() == 1, scope

        assert LazyHTML.query(doc, ~s(#{scope} form[action="/logout"] button[type="submit"]))
               |> Enum.count() == 1,
               scope
      end

      assert LazyHTML.query(doc, ~s(#site-header a[href="/admin"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--member") |> Enum.count() == 1
    end
  end

  test "admin link only for admins" do
    refute render_site(%{active: nil, current_user: nil}) =~ ~s(href="/admin")
  end

  test "admin link shows for an admin user" do
    admin = %Portal.Accounts.User{is_admin: true}
    assert render_site(%{active: nil, current_user: admin}) =~ ~s(href="/admin")
  end

  test "footer carries the Nerves trademark line and the real logo" do
    html = render_site(%{active: nil, current_user: nil})
    assert html =~ "Nerves and the Nerves logo are trademarks of the Nerves Project Authors"
    assert html =~ ~s(src="/images/nerves-logo.svg")
  end
end
