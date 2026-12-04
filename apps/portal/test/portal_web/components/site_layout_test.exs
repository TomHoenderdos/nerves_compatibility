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

  # The header wraps instead of folding into a menu (DESIGN_SYSTEM.md
  # section 6), so the nav and the account links are always in the header,
  # once each, and there is no menu button to open.
  describe "the wrapping header" do
    test "has no menu button" do
      for user <- [nil, %Portal.Accounts.User{is_admin: true}] do
        html = render_site(%{active: nil, current_user: user})
        doc = LazyHTML.from_fragment(html)

        assert LazyHTML.query(doc, "#site-menu-toggle") |> Enum.count() == 0
        assert LazyHTML.query(doc, "#site-header button[aria-expanded]") |> Enum.count() == 0
        refute html =~ "is-open"
      end
    end

    test "shows the nav, GitHub and Sign in to a signed-out visitor" do
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: nil}))
      github = Application.fetch_env!(:portal, :repo_url)

      for href <- ~w(/packages /failure_clusters /stats /api/docs /precompiled) do
        assert LazyHTML.query(doc, ~s(#site-nav a[href="#{href}"])) |> Enum.count() == 1, href
      end

      assert LazyHTML.query(doc, ~s(#site-header a[href="/login"])) |> Enum.count() == 1

      gh = LazyHTML.query(doc, ~s(#site-header a[href="#{github}"]))
      assert Enum.count(gh) == 1
      assert LazyHTML.text(gh) =~ "GitHub"

      assert LazyHTML.query(doc, ~s(#site-header a[href="/request-scan"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-header a[href="/settings"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, ~s(#site-header form[action="/logout"])) |> Enum.count() == 0
    end

    test "shows the nav, Settings, Log out and Admin to a signed-in admin" do
      admin = %Portal.Accounts.User{is_admin: true}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: admin}))

      for href <- ~w(/packages /failure_clusters /stats /api/docs /precompiled) do
        assert LazyHTML.query(doc, ~s(#site-nav a[href="#{href}"])) |> Enum.count() == 1, href
      end

      assert LazyHTML.query(doc, ~s(#site-header a[href="/settings"])) |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-header form[action="/logout"] button[type="submit"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-header a[href="/admin"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-header a[href="/request-scan"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-header a[href="/login"])) |> Enum.count() == 0
    end

    test "leaves Admin out for a signed-in visitor who is not an admin" do
      user = %Portal.Accounts.User{is_admin: false}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

      assert LazyHTML.query(doc, ~s(#site-header a[href="/settings"])) |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-header form[action="/logout"] button[type="submit"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-header a[href="/admin"])) |> Enum.count() == 0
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
