defmodule PortalWeb.SiteLayoutAdoptionTest do
  @moduledoc """
  Task 2 of the nerves-look restyle: every public page renders on
  `Layouts.site` (`id="n-site"`, the new header), never the admin
  `SiteNav` (`class="site-nav"`); `/admin` keeps the opposite.
  """
  use PortalWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  @live_paths ["/", "/packages", "/stats", "/failure_clusters", "/failing"]
  @controller_paths ["/request-scan", "/login", "/register", "/api/docs"]

  test "every public page is on the site layout, not the admin nav" do
    for path <- @live_paths do
      {:ok, _view, html} = live(build_conn(), path)
      assert html =~ ~s(id="n-site"), "#{path} is not on Layouts.site"
      refute html =~ ~s(class="site-nav"), "#{path} still renders the admin SiteNav"
    end

    for path <- @controller_paths do
      html = build_conn() |> get(path) |> html_response(200)
      assert html =~ ~s(id="n-site"), "#{path} is not on Layouts.site"
      refute html =~ ~s(class="site-nav"), "#{path} still renders the admin SiteNav"
    end
  end

  test "/admin keeps the admin SiteNav and app layout" do
    admin = Portal.Test.AccountsFixtures.admin_with_passkey_fixture()

    conn =
      build_conn()
      |> init_test_session(user_id: admin.id, login_method: :passkey)

    html = conn |> get("/admin") |> html_response(200)

    assert html =~ "site-nav"
    refute html =~ ~s(id="n-site")
  end
end
