defmodule PortalWeb.PrecompiledDocsControllerTest do
  # The pages read the store registered as `Portal.PrecompiledDocs`, and each
  # test puts its own there in place of the application's: not async.
  use PortalWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Portal.PrecompiledDocs
  alias Portal.PrecompiledDocs.Source
  alias Portal.Test.FakePrecompiledDocsSource, as: Fake

  @fixtures Path.expand("../../fixtures/precompiled_docs/0.10.6", __DIR__)
  @github Application.compile_env!(:portal, :precompiled_client_url)

  setup do
    :ok = Supervisor.terminate_child(Portal.Supervisor, PrecompiledDocs)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(Portal.Supervisor, PrecompiledDocs) end)
  end

  defp serve(answers, opts \\ []) do
    agent = start_supervised!(%{id: Fake, start: {Fake, :start_link, [answers]}})

    start_supervised!(
      {PrecompiledDocs, [source: Fake, source_opts: [agent: agent], fetch_at_boot: false] ++ opts}
    )

    agent
  end

  defp fixture("readme"), do: File.read!(Path.join(@fixtures, "README.md"))
  defp fixture("changelog"), do: File.read!(Path.join(@fixtures, "CHANGELOG.md"))
  defp fixture(slug), do: File.read!(Path.join([@fixtures, "guides", slug <> ".md"]))

  defp release(slugs \\ Source.slugs()), do: Map.new(slugs, &{&1, fixture(&1)})

  @small %{
    "readme" => "# Precompiled\n\nInstall signed builds.\n",
    "setup" => "# Setup\n\n## Main\n\nAdd it.\n",
    "nerves" => "# Nerves\n\nFirmware.\n"
  }

  defp hrefs(html, selector) do
    html |> LazyHTML.from_document() |> LazyHTML.query(selector) |> LazyHTML.attribute("href")
  end

  defp texts(html, selector) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  describe "GET /precompiled/docs" do
    test "shows the README with the version, the guide list and the links out", %{conn: conn} do
      serve(files: {:ok, release()})

      conn = get(conn, ~p"/precompiled/docs")
      html = html_response(conn, 200)

      assert get_resp_header(conn, "cache-control") == ["public, max-age=300"]
      assert get_resp_header(conn, "set-cookie") == []
      assert texts(html, "h1") == ["Precompiled"]
      assert texts(html, ".doc-group") == ["Overview"]
      assert "v0.10.6" in texts(html, "#pc-docs-nav .version")

      nav = texts(html, "#pc-docs-nav a")

      for title <-
            ~w(Overview Setup Nerves Configuration Trust Troubleshooting Changelog) ++
              ["On a device", "What matches", "Known limitations"] do
        assert title in nav
      end

      assert hrefs(html, ~s(a[aria-current="page"])) |> Enum.uniq() == ["/precompiled/docs"]
      assert html =~ ~s(href="https://hexdocs.pm/precompiled/0.10.6/api-reference.html")
      assert html =~ ~s(href="#{@github}/blob/v0.10.6/README.md")
      assert html =~ "From the precompiled 0.10.6 Hex package"
      assert html =~ ~s(<details class="doc-menu">)
    end

    test "a guide has its group, its table of contents and the guides around it",
         %{conn: conn} do
      serve(files: {:ok, release()})

      html = conn |> get(~p"/precompiled/docs/matching") |> html_response(200)
      toc = hrefs(html, "#pc-docs-toc a")

      assert texts(html, "h1") == ["What matches"]
      assert texts(html, ".doc-group") == ["Reference"]
      assert toc != []

      for "#" <> id <- toc do
        assert html =~ ~s(<h2 id="#{id}">)
      end

      assert hrefs(html, ~s(a[aria-current="page"])) |> Enum.uniq() == [
               "/precompiled/docs/matching"
             ]

      assert hrefs(html, ~s(a[rel="prev"])) == ["/precompiled/docs/configuration"]
      assert hrefs(html, ~s(a[rel="next"])) == ["/precompiled/docs/trust"]
      assert html =~ ~s(href="#{@github}/blob/v0.10.6/guides/matching.md")
    end

    test "the first and last pages have one neighbour each", %{conn: conn} do
      serve(files: {:ok, @small |> Map.put("changelog", "# Changelog\n")})

      readme = conn |> get(~p"/precompiled/docs") |> html_response(200)
      changelog = conn |> get(~p"/precompiled/docs/changelog") |> html_response(200)

      assert hrefs(readme, ~s(a[rel="prev"])) == []
      assert hrefs(readme, ~s(a[rel="next"])) == ["/precompiled/docs/setup"]
      assert hrefs(changelog, ~s(a[rel="prev"])) == ["/precompiled/docs/nerves"]
      assert hrefs(changelog, ~s(a[rel="next"])) == []
    end

    test "an unknown guide is 404 at once, without asking the store or Hex", %{conn: conn} do
      agent = serve(latest: {:error, :econnrefused}, latest_delay: 1_000)

      {micros, conn} = :timer.tc(fn -> get(conn, "/precompiled/docs/nope") end)

      assert html_response(conn, 404) =~ "No such guide"
      assert micros < 500_000
      # Returns at once only when no check runs; one would have counted a call.
      :sys.get_state(PrecompiledDocs)
      assert Fake.calls(agent) == %{latest_version: 0, fetch: 0}
    end

    test "an unknown guide and a guide the release lacks are 404; the lacking one is not listed",
         %{conn: conn} do
      serve(files: {:ok, @small})

      assert conn |> get("/precompiled/docs/nope") |> html_response(404)
      assert conn |> get("/precompiled/docs/device") |> html_response(404)
      assert conn |> get("/precompiled/docs/..%2Fmix.exs") |> html_response(404)

      html = conn |> get(~p"/precompiled/docs") |> html_response(200)
      refute html =~ ~s(href="/precompiled/docs/device")
      assert html =~ ~s(href="/precompiled/docs/nerves")
    end

    test "answers 503 with a link to HexDocs while Hex is unreachable, then serves the docs",
         %{conn: conn} do
      agent = serve([latest: {:error, :econnrefused}], retry_interval: 0)

      capture_log(fn ->
        for path <- ["/precompiled/docs", "/precompiled/docs/setup"] do
          html = conn |> get(path) |> html_response(503)

          assert html =~ ~s(href="https://hexdocs.pm/precompiled")
          assert html =~ "Read the guides on HexDocs ↗"
          refute html =~ "<script"
        end
      end)

      Fake.set(agent, latest: {:ok, "0.10.6"}, files: {:ok, @small})

      html = conn |> get(~p"/precompiled/docs/setup") |> html_response(200)
      assert texts(html, "h1") == ["Setup"]
    end

    test "has the same content security policy as /precompiled, with and without Umami",
         %{conn: conn} do
      serve(files: {:ok, @small})
      previous = Application.get_env(:portal, :umami_website_id)
      on_exit(fn -> Application.put_env(:portal, :umami_website_id, previous) end)

      for site_id <- [nil, "site-id-123"] do
        Application.put_env(:portal, :umami_website_id, site_id)

        home = get(conn, ~p"/precompiled")
        docs = get(conn, ~p"/precompiled/docs/setup")

        assert [policy] = get_resp_header(docs, "content-security-policy")
        assert get_resp_header(home, "content-security-policy") == [policy]
        assert policy =~ "default-src 'none'"
        assert policy =~ "script-src" == (site_id != nil)
      end
    end

    test "a hostile guide renders as inert text", %{conn: conn} do
      hostile = """
      # Setup

      <script>alert(1)</script>

      [click](javascript:alert(1)) [data](DATA:text/html,x) [vb]( vbscript:x)

      <img src=x onerror=alert(1)>

      ```elixir
      </code><script>alert(2)</script>
      ```
      """

      serve(files: {:ok, Map.put(@small, "setup", hostile)})

      html = conn |> get(~p"/precompiled/docs/setup") |> html_response(200)

      assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      refute html =~ ~r/<script/i
      refute html =~ ~r/<[a-z][^>]*\son[a-z]+\s*=/i

      for href <- hrefs(html, "a") do
        refute href =~ ~r/\A\s*(javascript|data|vbscript)\s*:/i
      end
    end

    test "a page that could not be rendered links to it on HexDocs, the others serve",
         %{conn: conn} do
      files = %{@small | "nerves" => ~s(<a f=">"), "readme" => ~s(<a f=">")}

      capture_log(fn -> serve(files: {:ok, files}) && PrecompiledDocs.current() end)

      nerves = conn |> get(~p"/precompiled/docs/nerves") |> html_response(200)
      assert nerves =~ "This guide could not be shown here."
      assert nerves =~ ~s(href="https://hexdocs.pm/precompiled/0.10.6/nerves.html")
      assert nerves =~ "Read it on HexDocs ↗"

      readme = conn |> get(~p"/precompiled/docs") |> html_response(200)
      assert readme =~ ~s(href="https://hexdocs.pm/precompiled/0.10.6/readme.html")
      assert texts(readme, "h1") == ["Overview"]

      setup = conn |> get(~p"/precompiled/docs/setup") |> html_response(200)
      assert texts(setup, "h1") == ["Setup"]
      refute setup =~ "could not be shown"
      assert setup =~ ~s(href="/precompiled/docs/nerves")
    end

    test "/precompiled/docs/readme moves permanently to /precompiled/docs", %{conn: conn} do
      conn = get(conn, "/precompiled/docs/readme")

      assert redirected_to(conn, 301) == "/precompiled/docs"
    end

    test "every page names its own path as canonical, whatever the request's spelling",
         %{conn: conn} do
      serve(files: {:ok, @small})
      base = PortalWeb.Endpoint.url()

      for {path, canonical} <- [
            {"/precompiled/docs", "/precompiled/docs"},
            {"/precompiled/docs/", "/precompiled/docs"},
            {"/precompiled/docs/setup", "/precompiled/docs/setup"},
            {"/precompiled/docs/setup/", "/precompiled/docs/setup"},
            {"/precompiled/docs//setup", "/precompiled/docs/setup"}
          ] do
        html = conn |> get(path) |> html_response(200)

        assert hrefs(html, ~s(link[rel="canonical"])) == [base <> canonical], path
      end
    end

    test "the header marks Docs as the current section, in the row and in its menu",
         %{conn: conn} do
      serve(files: {:ok, @small})

      for path <- ["/precompiled/docs", "/precompiled/docs/setup"] do
        html = conn |> get(path) |> html_response(200)

        assert hrefs(html, ~s(header .header-nav a[aria-current="true"])) == [
                 "/precompiled/docs"
               ]

        assert hrefs(html, ~s(header .header-docs[aria-current="true"])) == ["/precompiled/docs"]
        assert hrefs(html, ~s(header #pc-menu a[aria-current])) == []
        assert hrefs(html, ~s(header a.on)) == ["/precompiled/docs", "/precompiled/docs"]
        assert length(hrefs(html, "header #pc-menu nav a")) == 4
        refute html =~ "<script"
      end
    end

    test "layout ids carry the pc- prefix, so the guide's own heading ids cannot clash",
         %{conn: conn} do
      serve(files: {:ok, @small})

      html = conn |> get(~p"/precompiled/docs/setup") |> html_response(200)
      document = LazyHTML.from_document(html)
      ids = document |> LazyHTML.query("[id]") |> LazyHTML.attribute("id")
      heading_ids = document |> LazyHTML.query("h2[id], h3[id]") |> LazyHTML.attribute("id")

      assert heading_ids == ["main"]
      assert Enum.uniq(ids) == ids
      assert Enum.all?(ids -- heading_ids, &String.starts_with?(&1, "pc-"))
    end
  end

  describe "GET /precompiled" do
    test "links Docs and every Get started button to the guides here", %{conn: conn} do
      html = conn |> get(~p"/precompiled") |> html_response(200)

      # The header row and its menu each have a copy.
      assert hrefs(html, ~s(header a[data-umami-event="precompiled-docs"])) ==
               ["/precompiled/docs", "/precompiled/docs"]

      # The menu, the header row and the hero.
      assert hrefs(html, ~s(a[data-umami-event="precompiled-get-started"])) ==
               List.duplicate("/precompiled/docs/setup", 3)
    end
  end
end
