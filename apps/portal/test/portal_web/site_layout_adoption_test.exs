defmodule PortalWeb.SiteLayoutAdoptionTest do
  @moduledoc """
  The public pages and the admin pages share one root layout but look
  different: every public page renders on `Layouts.site` (`id="n-site"`,
  the nerves-look header), never the admin `SiteNav`
  (`class="site-nav"`); `/admin` keeps the opposite, and with it daisyUI
  and dark mode.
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

  # The root layout's public-only head: the Nunito Sans preload (admin
  # pages never use the font, so preloading it there only costs bytes and
  # a console warning) and the paper `theme-color` (the browser chrome
  # around a light page).
  test "public pages preload Nunito Sans and carry the paper theme-color; /admin neither" do
    for path <- ["/", "/packages", "/login", "/request-scan"] do
      doc = build_conn() |> get(path) |> html_response(200) |> LazyHTML.from_document()

      assert LazyHTML.query(doc, ~s(head meta[name="theme-color"][content="#f4efe4"]))
             |> Enum.count() == 1,
             "#{path} has no paper theme-color"

      assert LazyHTML.query(doc, ~s(head link[rel="preload"][href^="/fonts/nunito-sans"]))
             |> Enum.count() == 1,
             "#{path} does not preload Nunito Sans"
    end

    admin = Portal.Test.AccountsFixtures.admin_with_passkey_fixture()

    doc =
      build_conn()
      |> init_test_session(user_id: admin.id, login_method: :passkey)
      |> get("/admin")
      |> html_response(200)
      |> LazyHTML.from_document()

    assert LazyHTML.query(doc, ~s(meta[name="theme-color"])) |> Enum.count() == 0
    assert LazyHTML.query(doc, ~s(link[rel="preload"])) |> Enum.count() == 0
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
