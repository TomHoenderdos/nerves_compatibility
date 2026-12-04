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

    for href <- ~w(/packages /failure_clusters /stats /api/docs /precompiled /request-scan /login) do
      assert LazyHTML.query(doc, ~s(#site-header a[href="#{href}"])) |> Enum.count() >= 1, href
    end

    assert LazyHTML.query(doc, ~s(#site-header a[aria-current="page"][href="/packages"]))
           |> Enum.count() == 1

    refute html =~ "theme-toggle"
  end

  # The header is one row that folds into a menu when it no longer fits
  # (DESIGN_SYSTEM.md section 6). The burger and the steps are CSS, so these
  # tests pin the markup the CSS needs: the burger and what it controls, the
  # nav and the account links inside that menu, each once, "Packages" in
  # the bar outside it, and the class that picks the account state's widths.
  describe "the collapsing header" do
    test "keeps Packages in the bar, outside the menu, for every account state" do
      for user <- [
            nil,
            %Portal.Accounts.User{is_admin: false},
            %Portal.Accounts.User{is_admin: true}
          ] do
        doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

        bar = LazyHTML.query(doc, ~s(#site-header .n-header__bar > a.n-header__pkgs))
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

    test "has a burger that controls the menu" do
      for user <- [nil, %Portal.Accounts.User{is_admin: true}] do
        doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

        burger =
          LazyHTML.query(
            doc,
            ~s(#site-header button#site-menu-toggle[type="button"][aria-controls="site-menu"][aria-expanded="false"])
          )

        assert Enum.count(burger) == 1
        assert LazyHTML.attribute(burger, "aria-label") == ["Menu"]

        # It opens the menu by toggling `is-open` on the header and flips
        # `aria-expanded` with it.
        [click] = LazyHTML.attribute(burger, "phx-click")
        assert click =~ "is-open"
        assert click =~ "#site-header"
        assert click =~ "aria-expanded"

        assert LazyHTML.query(doc, "#site-header #site-menu") |> Enum.count() == 1
      end
    end

    test "the GitHub link has an accessible name" do
      for user <- [nil, %Portal.Accounts.User{is_admin: true}] do
        doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))
        github = Application.fetch_env!(:portal, :repo_url)

        gh = LazyHTML.query(doc, ~s(#site-menu a[href="#{github}"]))
        assert Enum.count(gh) == 1
        assert LazyHTML.attribute(gh, "aria-label") == ["GitHub"]
        assert LazyHTML.text(gh) =~ "GitHub"
        assert LazyHTML.query(gh, "svg[aria-hidden]") |> Enum.count() == 1
      end
    end

    test "puts the nav, GitHub and Sign in in the menu for a signed-out visitor" do
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: nil}))
      github = Application.fetch_env!(:portal, :repo_url)

      assert LazyHTML.query(doc, "#site-menu #site-nav a") |> Enum.count() == 4

      for href <- ~w(/failure_clusters /stats /api/docs /precompiled) do
        assert LazyHTML.query(doc, ~s(#site-menu #site-nav a[href="#{href}"])) |> Enum.count() ==
                 1,
               href

        assert LazyHTML.query(doc, ~s(#site-header a[href="#{href}"])) |> Enum.count() == 1, href
      end

      for href <- [github, "/login"] do
        assert LazyHTML.query(doc, ~s(#site-menu a[href="#{href}"])) |> Enum.count() == 1, href
        assert LazyHTML.query(doc, ~s(#site-header a[href="#{href}"])) |> Enum.count() == 1, href
      end

      assert LazyHTML.query(doc, ~s(#site-header a[href="/settings"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, ~s(#site-header form[action="/logout"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--member") |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--admin") |> Enum.count() == 0
    end

    test "puts the nav, Settings, Log out and Admin in the menu for a signed-in admin" do
      admin = %Portal.Accounts.User{is_admin: true}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: admin}))

      assert LazyHTML.query(doc, "#site-menu #site-nav a") |> Enum.count() == 4

      for href <- ~w(/failure_clusters /stats /api/docs /precompiled) do
        assert LazyHTML.query(doc, ~s(#site-menu #site-nav a[href="#{href}"])) |> Enum.count() ==
                 1,
               href
      end

      for href <- ~w(/settings /admin) do
        assert LazyHTML.query(doc, ~s(#site-menu a[href="#{href}"])) |> Enum.count() == 1, href
        assert LazyHTML.query(doc, ~s(#site-header a[href="#{href}"])) |> Enum.count() == 1, href
      end

      assert LazyHTML.query(doc, ~s(#site-menu form[action="/logout"] button[type="submit"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-header form[action="/logout"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-header a[href="/login"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--admin") |> Enum.count() == 1
    end

    test "leaves Admin out of the menu for a signed-in visitor who is not an admin" do
      user = %Portal.Accounts.User{is_admin: false}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

      assert LazyHTML.query(doc, ~s(#site-menu a[href="/settings"])) |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-menu form[action="/logout"] button[type="submit"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-header a[href="/admin"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, "#site-header.n-header--member") |> Enum.count() == 1
    end

    test "keeps Request a scan in the bar, outside the menu" do
      for user <- [nil, %Portal.Accounts.User{is_admin: true}] do
        doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

        assert LazyHTML.query(doc, ~s(#site-header a[href="/request-scan"])) |> Enum.count() == 1
        assert LazyHTML.query(doc, ~s(#site-menu a[href="/request-scan"])) |> Enum.count() == 0
      end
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
