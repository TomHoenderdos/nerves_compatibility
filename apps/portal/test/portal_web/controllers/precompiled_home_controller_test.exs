defmodule PortalWeb.PrecompiledHomeControllerTest do
  use PortalWeb.ConnCase, async: true

  alias Portal.Precompiled.Batch
  alias PortalWeb.PrecompiledHomeController

  @browser_accept "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"

  defp insert_batch(manifests_v2) do
    now = DateTime.utc_now()

    Batch
    |> Ash.Changeset.for_create(:create, %{
      sequence: 1,
      issued_at: now,
      expires_at: DateTime.add(now, 1, :day),
      payload: JSON.encode!(%{"manifests" => %{}, "manifests_v2" => manifests_v2}),
      signatures: [],
      manifest_count: 0
    })
    |> Ash.create!(domain: Portal.Precompiled)
  end

  describe "GET /precompiled" do
    test "is a cacheable page that sets no cookie and loads nothing", %{conn: conn} do
      conn = get(conn, ~p"/precompiled")

      assert html_response(conn, 200) =~ "Skip compiling your"
      assert get_resp_header(conn, "cache-control") == ["public, max-age=300"]
      assert get_resp_header(conn, "set-cookie") == []

      assert [policy] = get_resp_header(conn, "content-security-policy")
      assert policy =~ "default-src 'none'"
      assert policy =~ "font-src 'self'"
      refute policy =~ "script-src"
      refute html_response(conn, 200) =~ "<script"
    end

    test "renders the Nerves look with the precompiled mark", %{conn: conn} do
      html = conn |> get(~p"/precompiled") |> html_response(200)

      assert html =~ "Saira Semi Condensed"
      assert html =~ "M333.2 3L482.2 3"
    end

    test "shows the package count of the newest batch", %{conn: conn} do
      insert_batch(%{"jason" => String.duplicate("a", 64), "req" => String.duplicate("b", 64)})

      html = conn |> get(~p"/precompiled") |> html_response(200)

      assert html =~ ~r/stat-value">2</
      assert html =~ "packages with builds"
    end

    test "leaves the package count out before the first batch", %{conn: conn} do
      refute conn |> get(~p"/precompiled") |> html_response(200) =~ "packages with builds"
    end

    test "lists the toolchains the portal builds with", %{conn: conn} do
      html = conn |> get(~p"/precompiled") |> html_response(200)

      for %{toolchain: toolchain} <- Portal.Toolchains.images() do
        [elixir, otp] = String.split(toolchain, "/")
        assert html =~ "Elixir #{elixir} · OTP #{otp}"
      end
    end

    test "thanks the Nerves Project and links the configured sponsor page", %{conn: conn} do
      html = conn |> get(~p"/precompiled") |> html_response(200)
      sponsor_url = Application.fetch_env!(:portal, :sponsor_url)

      assert html =~ ~s(href="https://nerves-project.org")
      assert html =~ "Sponsored by"
      assert html =~ ~s(href="#{sponsor_url}")
    end

    test "leaves the sponsor ask out when no sponsor page is configured", %{conn: conn} do
      previous = Application.get_env(:portal, :sponsor_url)
      on_exit(fn -> Application.put_env(:portal, :sponsor_url, previous) end)
      Application.put_env(:portal, :sponsor_url, nil)

      html = conn |> get(~p"/precompiled") |> html_response(200)

      assert html =~ "Sponsored by"
      refute html =~ "Sponsor on GitHub"
      refute html =~ ">Sponsor</a>"
    end

    test "every link that leaves the page reports an Umami event and where it sits",
         %{conn: conn} do
      html = conn |> get(~p"/precompiled") |> html_response(200)
      outbound = for [tag] <- Regex.scan(~r/<a\s[^>]*href="https?:[^>]*>/, html), do: tag

      assert outbound != []

      for tag <- outbound do
        assert tag =~ ~r/data-umami-event="[a-z-]+"/, "no Umami event on #{tag}"
        assert tag =~ ~r/data-umami-event-position="[a-z]+"/, "no position on #{tag}"
      end

      for event <- ~w(precompiled-get-started precompiled-github discord-join sponsor-click) do
        assert html =~ ~s(data-umami-event="#{event}")
      end
    end
  end

  describe "GET /api/precompiled" do
    test "sends a browser to /precompiled, uncached", %{conn: conn} do
      for path <- ["/api/precompiled", "/api/precompiled/"] do
        resp = conn |> put_req_header("accept", @browser_accept) |> get(path)

        assert redirected_to(resp, 302) == url(~p"/precompiled")
        assert get_resp_header(resp, "cache-control") == ["no-store"]
        assert get_resp_header(resp, "vary") == ["accept"]
      end
    end

    test "answers any other client 404 without a redirect", %{conn: conn} do
      for accept <- [nil, "*/*", "application/json"] do
        conn = if accept, do: put_req_header(conn, "accept", accept), else: conn
        resp = get(conn, "/api/precompiled")

        assert resp.status == 404
        assert get_resp_header(resp, "location") == []
        assert get_resp_header(resp, "cache-control") == ["no-store"]
      end
    end
  end

  test "package_count/1 counts format-2 manifests and is nil without a batch" do
    assert PrecompiledHomeController.package_count(nil) == nil
    assert PrecompiledHomeController.package_count(insert_batch(%{"a" => "x"})) == 1
  end
end
