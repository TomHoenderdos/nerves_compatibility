defmodule PortalWeb.CatalogLiveTest do
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  require Ash.Query

  alias Portal.Catalog.Ingestion

  @fixture Path.join([__DIR__, "..", "support", "fixtures", "result.json"])

  defp ingest_fixture(transform \\ &Function.identity/1) do
    dir = Path.join(System.tmp_dir!(), "catalog-live-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    result = @fixture |> File.read!() |> Jason.decode!() |> transform.()

    {:ok, _run} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: "catalog-live-jason-1.4.1",
        image_digest: "sha256:live",
        files_dir: dir,
        scan_request_id: nil,
        log: "live log"
      })

    :ok
  end

  test "index live lists packages from the catalog and filters by search", %{conn: conn} do
    ingest_fixture()

    {:ok, view, html} = live(conn, "/packages")

    assert html =~ "Nerves Compatibility"
    assert html =~ "jason"
    assert has_element?(view, "#package-jason")

    filtered = render_change(view, :search, %{"q" => "zzz"})
    refute filtered =~ "package-jason"
  end

  test "package live renders latest run and system results", %{conn: conn} do
    ingest_fixture()

    {:ok, view, html} = live(conn, "/packages/jason")

    assert html =~ "jason"
    assert html =~ "1.4.1"
    assert has_element?(view, "#system-nerves-system-rpi4")
    assert html =~ "nerves_system_rpi4"
    assert html =~ "pass"
    assert has_element?(view, "#system-nerves-system-rpi4", "Firmware builds")
  end

  test "pure Elixir assessment is distinguished from tested firmware", %{conn: conn} do
    ingest_fixture(fn result ->
      result
      |> put_in(["package", "native_components"], %{"compatibility_basis" => "pure_elixir"})
      |> Map.put("systems", %{
        "host" => result["systems"]["host"],
        "pure_elixir" => %{"status" => "pass", "duration_sec" => 0.0}
      })
    end)

    {:ok, view, _html} = live(conn, "/packages/jason")
    assert has_element?(view, "#compatibility-assumption", "No firmware targets were built")
    assert has_element?(view, "#system-pure-elixir td:nth-child(2) span", "pass")
    refute has_element?(view, "#system-nerves-system-rpi4")

    %{packages: %{"jason" => package}} = Portal.Catalog.latest_by_pkg_json("jason")
    assert package.native_components["compatibility_basis"] == "pure_elixir"
    assert Enum.all?(Map.values(package.systems), &(&1.system_pkg in ["host", "pure_elixir"]))
    assert Portal.Catalog.precompiled_manifest("jason") == nil
    assert conn |> get("/badge/jason.svg") |> response(200) =~ ~s(aria-label="nerves: compatible")
    refute has_element?(view, "#compatibility-verdict")
  end

  test "registry assessment says nothing was compiled", %{conn: conn} do
    {:ok, _run} = Portal.Catalog.RegistryAssessment.record("tiny_pure", "1.2.0", nil)

    {:ok, view, html} = live(conn, "/packages/tiny_pure")

    assert has_element?(view, "#compatibility-assumption", "Nothing was compiled")
    assert has_element?(view, "#system-registry-deps", "Pure Elixir (dependency check)")
    assert has_element?(view, "#system-registry-deps td:nth-child(2) span", "pass")
    refute has_element?(view, "#system-registry-deps", "host")
    assert html =~ "no native code in its dependency closure on hex.pm"

    assert conn |> get("/badge/tiny_pure.svg") |> response(200) =~
             ~s(aria-label="nerves: compatible")
  end

  describe "the compatibility verdict" do
    test "a partial pass says it may still work", %{conn: conn} do
      ingest_fixture()

      {:ok, view, _html} = live(conn, "/packages/jason")

      assert has_element?(
               view,
               "#compatibility-verdict",
               "did not compile cleanly for all tested hardware"
             )

      assert has_element?(view, "#compatibility-verdict", "It may still work with Nerves")

      assert has_element?(
               view,
               "#compatibility-explainer",
               "What does Nerves compatibility mean?"
             )
    end

    test "a clean run says it compiles for all tested hardware", %{conn: conn} do
      ingest_fixture(fn result ->
        Map.update!(result, "systems", fn systems ->
          Map.new(systems, fn {name, sys} -> {name, Map.put(sys, "status", "pass")} end)
        end)
      end)

      {:ok, view, _html} = live(conn, "/packages/jason")

      assert has_element?(
               view,
               "#compatibility-verdict",
               "compiles cleanly for all tested hardware using Nerves"
             )

      assert conn |> get("/badge/jason.svg") |> response(200) =~
               ~s(aria-label="nerves: compatible")
    end

    test "Nerves tooling says it is not checked", %{conn: conn} do
      {:ok, _run} = Portal.Catalog.ToolingSkip.record("nerves_system_rpi4", "2.1.2", nil)

      {:ok, view, html} = live(conn, "/packages/nerves_system_rpi4")

      assert has_element?(view, "#compatibility-verdict", "part of the Nerves tooling")
      assert has_element?(view, "#system-nerves-tooling", "Nerves tooling")
      assert has_element?(view, "#system-nerves-tooling td:nth-child(2) span", "skipped")
      assert html =~ "not checked for Nerves compatibility"

      body = conn |> get("/badge/nerves_system_rpi4.svg") |> response(200)
      assert body =~ ~s(aria-label="nerves: not checked")
      assert body =~ "#9ca3af"
    end
  end

  describe "upstream links" do
    setup do
      ingest_fixture()
      :ok
    end

    test "the page links to the package on Hex and HexDocs", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/packages/jason")

      assert has_element?(view, ~s(a[href="https://hex.pm/packages/jason"]))
      assert has_element?(view, ~s(a[href="https://hexdocs.pm/jason"]))
    end

    # `target="_blank"` without `rel="noopener"` hands the opened tab a live
    # `window.opener` handle back to this one. Both links are external, so this
    # is asserted rather than assumed.
    test "every link that opens a new tab severs the opener handle", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/packages/jason")

      blank_tags = Regex.scan(~r/<a[^>]*target="_blank"[^>]*>/, html) |> List.flatten()

      assert blank_tags != []

      assert Enum.all?(blank_tags, &(&1 =~ "noopener")),
             "missing rel=noopener: #{inspect(blank_tags)}"
    end
  end

  describe "the badge embed" do
    setup do
      ingest_fixture()
      :ok
    end

    # A README on github.com resolves a relative path against github.com, so a
    # snippet is only usable if every URL in it is absolute. This is the whole
    # point of the feature and the easiest thing to regress by switching to a
    # `~p` sigil, which yields a path.
    test "both snippets carry absolute URLs", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/packages/jason")

      base = PortalWeb.Endpoint.url()

      assert html =~
               escaped(
                 "[![Nerves compatibility](#{base}/badge/jason.svg)](#{base}/packages/jason)"
               )

      assert html =~
               escaped(
                 ~S|<a href="| <>
                   "#{base}/packages/jason" <>
                   ~S|"><img src="| <>
                   "#{base}/badge/jason.svg" <> ~S|" alt="Nerves compatibility"></a>|
               )
    end

    test "the badge shown on the page is the one the snippets embed", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/packages/jason")

      src = "#{PortalWeb.Endpoint.url()}/badge/jason.svg"

      assert has_element?(view, ~s(img[src="#{src}"]))
    end

    # Without the hook the button is inert, and the only sign of that in the
    # rendered page is the missing attribute.
    #
    # The template writes `phx-hook=".CopyToClipboard"`. The leading dot means
    # colocated, and the compiler expands it to the defining module's name --
    # which is also the key `phoenix-colocated/portal` registers the hook under
    # on the JS side. Asserting the expanded form is what ties the two halves
    # together: a hook that stops being colocated stops matching here.
    test "each snippet has a wired copy button", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/packages/jason")

      hook = "PortalWeb.PackageLive.CopyToClipboard"

      for id <- ~w(copy-markdown copy-html) do
        assert has_element?(view, ~s(button##{id}-copy[phx-hook="#{hook}"]))
      end
    end

    # The clipboard hook needs a secure context and a granted permission. When
    # it cannot run, the snippet still has to be selectable text on the page
    # rather than something only the button could have produced.
    test "a snippet is readable without the button", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/packages/jason")

      assert has_element?(view, ~s(input[readonly][value^="[!["]))
    end
  end

  describe "hex.pm metadata on the package page" do
    setup do
      ingest_fixture()
      :ok
    end

    defp set_hex_meta(name, attrs) do
      package =
        Portal.Catalog.Package
        |> Ash.Query.filter(name == ^name)
        |> Ash.read_one!(domain: Portal.Catalog)

      {:ok, _} =
        package
        |> Ash.Changeset.for_update(:update_hex_meta, attrs)
        |> Ash.update(domain: Portal.Catalog)

      :ok
    end

    test "a github.com link in the package's hex metadata becomes a GitHub link", %{conn: conn} do
      set_hex_meta("jason", %{
        hex_links: %{"GitHub" => "https://github.com/michalmuskala/jason"}
      })

      {:ok, view, _html} = live(conn, "/packages/jason")

      assert has_element?(view, ~s(a[href="https://github.com/michalmuskala/jason"]))
    end

    # The label a package author puts on their repo link is free-form --
    # "GitHub", "Github", "Source", "Repo" and "repository" all occur upstream
    # -- so the host is what decides, not the label.
    test "the link is found by its host, not by its label", %{conn: conn} do
      set_hex_meta("jason", %{hex_links: %{"Source" => "https://github.com/foo/bar"}})

      {:ok, view, _html} = live(conn, "/packages/jason")

      assert has_element?(view, ~s(a[href="https://github.com/foo/bar"]))
    end

    # Packages routinely declare several github.com links -- the repository, a
    # changelog, an issues page -- and the labels give no reliable ordering
    # ("Changelog" sorts before "GitHub"). The repository root is the one a
    # reader wants, and its path is the shallowest.
    test "the repository root wins over deeper github.com links", %{conn: conn} do
      set_hex_meta("jason", %{
        hex_links: %{
          "Changelog" => "https://github.com/foo/bar/blob/main/CHANGELOG.md",
          "GitHub" => "https://github.com/foo/bar",
          "Issues" => "https://github.com/foo/bar/issues"
        }
      })

      {:ok, view, _html} = live(conn, "/packages/jason")

      assert has_element?(view, ~s(a[href="https://github.com/foo/bar"]))
      refute has_element?(view, ~s(a[href*="CHANGELOG"]))
    end

    # `#main` scopes out the site header's and footer's own links to the
    # project's GitHub repo (`PortalWeb.SiteHeader`, `PortalWeb.SiteFooter`),
    # which render on every page regardless of this package's metadata.
    test "a package whose links point elsewhere gets no GitHub link", %{conn: conn} do
      set_hex_meta("jason", %{hex_links: %{"Source" => "https://gitlab.com/foo/bar"}})

      {:ok, view, _html} = live(conn, "/packages/jason")

      refute has_element?(view, ~s(#main a[href*="github.com"]))
      assert has_element?(view, ~s(a[href="https://hex.pm/packages/jason"]))
    end

    # Every package in the catalog starts here, before the backfill reaches it.
    # The page has to render without the metadata, not fall over waiting for it.
    test "a package nobody has fetched yet renders without a GitHub link", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/packages/jason")

      refute has_element?(view, ~s(#main a[href*="github.com"]))
      assert has_element?(view, ~s(a[href="https://hex.pm/packages/jason"]))
    end

    test "owners are listed and link to their hex.pm profiles", %{conn: conn} do
      set_hex_meta("jason", %{hex_owners: ["michalmuskala", "ericmj"]})

      {:ok, view, html} = live(conn, "/packages/jason")

      assert html =~ "Maintained on Hex by"
      assert has_element?(view, ~s(a[href="https://hex.pm/users/michalmuskala"]), "michalmuskala")
      assert has_element?(view, ~s(a[href="https://hex.pm/users/ericmj"]), "ericmj")
    end

    # An empty list means both "not fetched yet" and "hex.pm listed nobody", and
    # neither deserves a line announcing that the package is unmaintained.
    test "no owners means no maintainers line at all", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/packages/jason")

      refute html =~ "Maintained on Hex by"
    end
  end

  # HEEx escapes attribute values, so a snippet containing quotes and angle
  # brackets does not appear verbatim in the response body.
  defp escaped(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
