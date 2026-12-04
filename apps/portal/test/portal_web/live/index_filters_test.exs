defmodule PortalWeb.IndexFiltersTest do
  @moduledoc """
  The `/packages` verdict and kind filter chips: they patch `?verdict=` and
  `?kind=` while keeping the other params, narrow the stream, reset paging,
  and `load_more` keeps whichever filters are active. An unknown param value
  is treated as no filter rather than raising.
  """
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Portal.PackageListingFixtures

  alias Portal.Catalog.Ingestion

  @page_size 60

  defp ingest(name, run_id, systems, native) do
    dir = Path.join(System.tmp_dir!(), "index-filters-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0", "native_components" => native},
          "finished_at" => "2026-07-05T10:00:00Z",
          "systems" => systems
        },
        %{
          package: name,
          version: "1.0.0",
          run_id: run_id,
          image_digest: "sha256:x",
          files_dir: dir,
          log: "l"
        }
      )
  end

  defp seed do
    ingest("compat_c", "compat_c-1", %{"nerves_system_rpi4" => %{"status" => "pass"}}, %{
      "nif_language" => "c",
      "compatibility_basis" => "firmware"
    })

    ingest("issue_rust", "issue_rust-1", %{"nerves_system_rpi4" => %{"status" => "fail"}}, %{
      "nif_language" => "rust",
      "compatibility_basis" => "firmware"
    })

    ingest("assumed_pure", "assumed_pure-1", %{"host" => %{"status" => "pass"}}, %{
      "compatibility_basis" => "pure_elixir"
    })

    request_fixture("queued_req")
  end

  # The chips are links, where `aria-pressed` is not a supported state: the
  # active one in each group carries `aria-current="true"` instead.
  test "the verdict and kind groups render as chip groups, the active chip aria-current", %{
    conn: conn
  } do
    seed()

    {:ok, view, _html} = live(conn, ~p"/packages")

    assert has_element?(view, "div[role=group][aria-label=Verdict]")
    assert has_element?(view, "div[role=group][aria-label=Kind]")
    assert has_element?(view, ~s(div[aria-label=Verdict] a[aria-current="true"]), "All")
    assert has_element?(view, ~s(div[aria-label=Kind] a[aria-current="true"]), "Any kind")
    refute has_element?(view, ~s(a[href^="/packages?verdict=compatible"][aria-current]))
    refute has_element?(view, "a[aria-pressed]")
  end

  # `/` focuses the search field (a colocated hook on the form, ignored
  # while typing in a field or with Ctrl/Alt/Meta); the input names the
  # shortcut for assistive technology, the hint beside it for the eye.
  test "the search field carries the / shortcut hook and says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/packages")

    assert has_element?(view, ~s(form#package-search[phx-hook="PortalWeb.IndexLive.SlashFocus"]))
    assert has_element?(view, ~s(#package-search input#q[aria-keyshortcuts="/"]))
    assert has_element?(view, ~s(#package-search kbd[aria-hidden="true"]), "/")
  end

  test "clicking Compatible narrows the stream and patches the URL", %{conn: conn} do
    seed()

    {:ok, view, _html} = live(conn, ~p"/packages")

    html = view |> element(~s(a[href^="/packages?verdict=compatible"])) |> render_click()

    assert_patch(view, ~p"/packages?verdict=compatible")
    assert has_element?(view, ~s(a[href^="/packages?verdict=compatible"][aria-current="true"]))
    refute has_element?(view, ~s(div[aria-label=Verdict] a[href="/packages"][aria-current]))
    assert html =~ ~s(id="package-compat_c")
    refute html =~ ~s(id="package-issue_rust")
    refute html =~ ~s(id="package-assumed_pure")
    refute html =~ ~s(id="placeholder-queued_req")
  end

  test "clicking a kind chip narrows the stream and patches the URL", %{conn: conn} do
    seed()

    {:ok, view, _html} = live(conn, ~p"/packages")

    html = view |> element(~s(a[href^="/packages?kind=rust"])) |> render_click()

    assert_patch(view, ~p"/packages?kind=rust")
    assert html =~ ~s(id="package-issue_rust")
    refute html =~ ~s(id="package-compat_c")
  end

  test "verdict and kind filters combine in the URL and in the list", %{conn: conn} do
    seed()

    {:ok, _view, html} = live(conn, ~p"/packages?verdict=compatible&kind=c")

    assert html =~ ~s(id="package-compat_c")
    refute html =~ ~s(id="package-issue_rust")
    refute html =~ ~s(id="package-assumed_pure")
  end

  test "an unknown verdict value is treated as no filter", %{conn: conn} do
    seed()

    {:ok, _view, html} = live(conn, ~p"/packages?verdict=bogus")

    assert html =~ ~s(id="package-compat_c")
    assert html =~ ~s(id="package-issue_rust")
    assert html =~ ~s(id="package-assumed_pure")
    assert html =~ ~s(id="placeholder-queued_req")
  end

  test "an unknown kind value is treated as no filter", %{conn: conn} do
    seed()

    {:ok, _view, html} = live(conn, ~p"/packages?kind=cobol")

    assert html =~ ~s(id="package-compat_c")
    assert html =~ ~s(id="package-issue_rust")
  end

  test "search and a verdict filter combine", %{conn: conn} do
    seed()

    {:ok, view, _html} = live(conn, ~p"/packages?verdict=compatible")

    html = view |> form("#package-search", %{"q" => "compat"}) |> render_change()

    assert html =~ ~s(id="package-compat_c")
    refute html =~ ~s(id="package-issue_rust")
    assert_patch(view, ~p"/packages?q=compat&verdict=compatible")
  end

  test "load more keeps the active filter", %{conn: conn} do
    for i <- 1..(@page_size + 1) do
      ingest(
        "compatpkg#{String.pad_leading("#{i}", 3, "0")}",
        "run-#{i}",
        %{"nerves_system_rpi4" => %{"status" => "pass"}},
        %{"compatibility_basis" => "firmware"}
      )
    end

    ingest("failpkg", "failpkg-1", %{"nerves_system_rpi4" => %{"status" => "fail"}}, %{
      "compatibility_basis" => "firmware"
    })

    {:ok, view, html} = live(conn, ~p"/packages?verdict=compatible")

    refute html =~ ~s(id="package-failpkg")
    assert html =~ "Load more"

    html = view |> element("button", "Load more") |> render_click()

    assert html =~ ~s(id="package-compatpkg061")
    refute html =~ ~s(id="package-failpkg")
  end

  # The header no longer carries "Request a scan": /packages does, under the
  # page head's aside text, and again where a search finds nothing.
  describe "the request-scan link" do
    test "sits under the page head's aside text", %{conn: conn} do
      seed()

      {:ok, view, _html} = live(conn, ~p"/packages")

      assert has_element?(
               view,
               ~s(.n-packages__aside #packages-request-scan a.n-arrow[href="/request-scan"]),
               "Request a scan"
             )

      assert has_element?(view, "#packages-request-scan", "Missing a package?")
      refute has_element?(view, "#packages-empty")
    end

    test "comes back in the empty state when a search finds nothing", %{conn: conn} do
      seed()

      {:ok, view, _html} = live(conn, ~p"/packages")
      view |> form("#package-search", %{"q" => "zzz_nothing"}) |> render_change()

      assert has_element?(view, "#packages-empty", "No package matches “zzz_nothing”.")

      assert has_element?(
               view,
               ~s(#packages-empty a.n-btn[href="/request-scan"]),
               "Request a scan"
             )

      refute has_element?(view, "#packages-empty a", "Clear filters")
    end

    test "offers to clear the filters when they leave nothing", %{conn: conn} do
      seed()

      {:ok, view, _html} = live(conn, ~p"/packages?q=compat_c&verdict=issues")

      assert has_element?(view, "#packages-empty", "with these filters")
      assert has_element?(view, ~s(#packages-empty a[href="/request-scan"]))

      assert has_element?(
               view,
               ~s(#packages-empty a[data-phx-link="patch"][href="/packages?q=compat_c"]),
               "Clear filters"
             )
    end
  end
end
