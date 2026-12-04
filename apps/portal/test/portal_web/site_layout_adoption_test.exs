defmodule PortalWeb.SiteLayoutAdoptionTest do
  @moduledoc """
  Every page shares one root layout and one look: the public pages and
  the admin sections render on `Layouts.site` (`id="n-site"`, the
  nerves-look header), never the old `SiteNav` (`class="site-nav"`).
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

  # The root layout's head for the site look: the Nunito Sans preload and
  # the paper `theme-color` (the browser chrome around a light page). Admin
  # pages are on the same look, so they carry both too.
  test "every page preloads Nunito Sans and carries the paper theme-color, /admin included" do
    admin = Portal.Test.AccountsFixtures.admin_with_passkey_fixture()

    admin_conn = fn ->
      init_test_session(build_conn(), user_id: admin.id, login_method: :passkey)
    end

    pages =
      Enum.map(["/", "/packages", "/login", "/request-scan"], &{&1, build_conn()}) ++
        Enum.map(["/admin", "/admin/failures", "/admin/monitor"], &{&1, admin_conn.()})

    for {path, conn} <- pages do
      doc = conn |> get(path) |> html_response(200) |> LazyHTML.from_document()

      assert LazyHTML.query(doc, ~s(head meta[name="theme-color"][content="#f4efe4"]))
             |> Enum.count() == 1,
             "#{path} has no paper theme-color"

      assert LazyHTML.query(doc, ~s(head link[rel="preload"][href^="/fonts/nunito-sans"]))
             |> Enum.count() == 1,
             "#{path} does not preload Nunito Sans"
    end
  end

  test "/admin is on the site layout, with the admin rail" do
    admin = Portal.Test.AccountsFixtures.admin_with_passkey_fixture()

    conn =
      build_conn()
      |> init_test_session(user_id: admin.id, login_method: :passkey)

    html = conn |> get("/admin") |> html_response(200)

    refute html =~ ~s(class="site-nav")
    assert html =~ ~s(id="n-site")
    assert html =~ ~s(id="admin-tabs")
  end

  # The Oban Web embed: the admin shell around a frame of `/admin/oban`,
  # which keeps its own look. Its rail tab is current.
  test "/admin/monitor frames Oban Web inside the admin shell" do
    admin = Portal.Test.AccountsFixtures.admin_with_passkey_fixture()

    doc =
      build_conn()
      |> init_test_session(user_id: admin.id, login_method: :passkey)
      |> get("/admin/monitor")
      |> html_response(200)
      |> LazyHTML.from_document()

    assert LazyHTML.query(doc, "#n-site .n-adm #oban-dashboard iframe[src='/admin/oban']")
           |> Enum.count() == 1

    assert LazyHTML.query(doc, ~s(#oban-dashboard a[href="/admin/oban"][target="_blank"]))
           |> Enum.count() == 1

    assert LazyHTML.query(doc, ~s(#admin-tabs a.is-on[aria-current="page"][href="/admin/oban"]))
           |> Enum.count() == 1

    assert LazyHTML.query(doc, ".site-nav") |> Enum.count() == 0
  end

  test "/admin/monitor refuses a visitor and a non-admin as before" do
    assert build_conn() |> get("/admin/monitor") |> redirected_to() == "/login"

    {:ok, user} =
      Portal.Accounts.register_user("monitor_nonadmin", "correct horse battery staple")

    conn =
      build_conn()
      |> init_test_session(user_id: user.id)
      |> get("/admin/monitor")

    assert redirected_to(conn) == "/request-scan"
  end
end
