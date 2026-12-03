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
