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

    assert LazyHTML.query(doc, ~s(#site-header button#site-menu-toggle)) |> Enum.count() == 1
    refute html =~ "theme-toggle"
  end

  # Below 1200px the header's right-hand links are hidden and the burger
  # opens `#site-nav` as a panel, so the account links and GitHub have to
  # be in that panel too, or a phone visitor cannot sign in or out.
  describe "the menu panel (#site-nav)" do
    test "carries Sign in and GitHub for a signed-out visitor" do
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: nil}))
      github = Application.fetch_env!(:portal, :repo_url)

      assert LazyHTML.query(doc, ~s(#site-nav a[href="/login"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-nav a[href="#{github}"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-nav a[href="/settings"])) |> Enum.count() == 0
      assert LazyHTML.query(doc, ~s(#site-nav form[action="/logout"])) |> Enum.count() == 0
    end

    test "carries Settings, Log out and Admin for a signed-in admin" do
      admin = %Portal.Accounts.User{is_admin: true}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: admin}))

      assert LazyHTML.query(doc, ~s(#site-nav a[href="/settings"])) |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-nav form[action="/logout"] button[type="submit"]))
             |> Enum.count() == 1

      assert LazyHTML.query(doc, ~s(#site-nav a[href="/admin"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-nav a[href="/login"])) |> Enum.count() == 0
    end

    test "leaves Admin out for a signed-in visitor who is not an admin" do
      user = %Portal.Accounts.User{is_admin: false}
      doc = LazyHTML.from_fragment(render_site(%{active: nil, current_user: user}))

      assert LazyHTML.query(doc, ~s(#site-nav a[href="/settings"])) |> Enum.count() == 1
      assert LazyHTML.query(doc, ~s(#site-nav a[href="/admin"])) |> Enum.count() == 0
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
