defmodule PortalWeb.AnalyticsTagTest do
  # Not async: it sets application env the root layout reads.
  use PortalWeb.ConnCase, async: false

  setup do
    previous = Application.get_env(:portal, :umami_website_id)
    on_exit(fn -> Application.put_env(:portal, :umami_website_id, previous) end)
  end

  defp analytics_tag(conn) do
    case Regex.run(~r{<script[^>]*analytics\.tomhoenderdos\.nl[^>]*>}s, html_response(conn, 200)) do
      [tag] -> tag
      nil -> nil
    end
  end

  # `async` keeps the tracker from delaying DOMContentLoaded, and still lets it
  # read its website id from `document.currentScript`. The attributes it needs
  # (Rocket Loader opt-out, performance metrics, site id) must survive.
  test "the Umami tag loads async, not deferred", %{conn: conn} do
    Application.put_env(:portal, :umami_website_id, "site-id-123")

    tag = analytics_tag(get(conn, "/"))

    assert tag =~ ~r/\sasync[\s>=]/
    refute tag =~ ~r/\sdefer[\s>=]/
    assert tag =~ ~s(data-cfasync="false")
    assert tag =~ ~s(data-performance="true")
    assert tag =~ ~s(data-website-id="site-id-123")
  end

  test "no tag without a website id", %{conn: conn} do
    Application.delete_env(:portal, :umami_website_id)

    assert analytics_tag(get(conn, "/")) == nil
  end

  test "the request-scan button reports scan-request-start", %{conn: conn} do
    html = conn |> get(~p"/request-scan") |> html_response(200)

    assert html =~
             ~r/<button[^>]*data-verification-submit[^>]*data-umami-event="scan-request-start"/s
  end

  describe "/precompiled, which has no layout" do
    test "renders the same tag and lets its policy load and report to it", %{conn: conn} do
      Application.put_env(:portal, :umami_website_id, "site-id-123")
      host = PortalWeb.Layouts.umami_script_host()

      conn = get(conn, ~p"/precompiled")

      assert analytics_tag(conn) =~ ~s(data-website-id="site-id-123")
      assert [policy] = get_resp_header(conn, "content-security-policy")
      assert policy =~ "default-src 'none'"
      assert policy =~ "script-src #{host}"
      assert policy =~ "connect-src #{host}"
    end

    test "keeps its load-nothing policy without a website id", %{conn: conn} do
      Application.delete_env(:portal, :umami_website_id)

      conn = get(conn, ~p"/precompiled")

      assert analytics_tag(conn) == nil
      assert [policy] = get_resp_header(conn, "content-security-policy")
      refute policy =~ "script-src"
      refute policy =~ "connect-src"
    end
  end
end
