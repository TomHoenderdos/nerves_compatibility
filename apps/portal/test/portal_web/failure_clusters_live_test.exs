defmodule PortalWeb.FailureClustersLiveTest do
  use PortalWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Portal.Catalog.Ingestion

  defp ingest(name, systems) do
    dir = Path.join(System.tmp_dir!(), "fc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0"},
          "finished_at" => "2026-07-06T10:00:00Z",
          "systems" => systems
        },
        %{
          package: name,
          version: "1.0.0",
          run_id: "#{name}-1",
          image_digest: "sha256:x",
          files_dir: dir,
          log: "l"
        }
      )
  end

  defp failing(log_tail), do: %{"status" => "fail", "log_tail" => log_tail}

  test "empty state with no failures", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/failure_clusters")
    assert html =~ "Failure clusters"
    assert html =~ "No failure clusters"
    assert has_element?(view, "#failures-switch a.is-on[href='/failure_clusters']")
    assert has_element?(view, "#failures-switch a[href='/failing']")
  end

  test "renders a cluster card with affected package and sample log", %{conn: conn} do
    ingest("fcpkg", %{
      "nerves_system_rpi4" => failing("cannot execute binary file: Exec format error")
    })

    {:ok, _v, html} = live(conn, ~p"/failure_clusters")
    assert html =~ "NIF built for wrong architecture"
    assert html =~ "fcpkg"
    assert html =~ "Exec format error"
  end

  # One tag per package however many of its boards failed, sorted by name.
  # The sample's lines carry no numbers: a log tail is not numbered from the
  # start of its log.
  test "a cluster card counts its failures and links each package once as a tag",
       %{conn: conn} do
    for name <- ["fcb", "fca"] do
      ingest(name, %{
        "nerves_system_rpi4" => failing("cannot execute binary file: Exec format error"),
        "nerves_system_bbb" => failing("cannot execute binary file: Exec format error")
      })
    end

    {:ok, view, html} = live(conn, ~p"/failure_clusters")

    assert has_element?(view, "#cluster-1 h2", "NIF built for wrong architecture")
    assert has_element?(view, "#cluster-1", "4 failures · 2 packages")
    assert has_element?(view, "#cluster-1 summary", "Show 2 affected packages")

    hrefs =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#cluster-1 details a.n-tag")
      |> LazyHTML.attribute("href")

    assert hrefs == ["/packages/fca", "/packages/fcb"]

    assert has_element?(view, "#cluster-1 .n-log .n-log__ln", "Exec format error")
    refute has_element?(view, "#cluster-1 .n-log .n-log__no")
    assert has_element?(view, "#cluster-1 .n-log__head", "last 1 line")
    refute has_element?(view, "#cluster-1 .n-log__head", "last 1 lines")
  end

  # A sample is an excerpt, so only its first error line is marked, as on the
  # package page.
  test "the sample log marks only its first error line", %{conn: conn} do
    ingest("fchit", %{
      "nerves_system_rpi4" =>
        failing("==> fchit\nExec format error\n** (Mix) Could not compile\nerror: second\n")
    })

    {:ok, view, _html} = live(conn, ~p"/failure_clusters")

    assert has_element?(
             view,
             "#cluster-1 .n-log .n-log__ln[data-hit]",
             "** (Mix) Could not compile"
           )

    refute has_element?(view, "#cluster-1 .n-log .n-log__ln[data-hit]", "error: second")
    refute has_element?(view, "#cluster-1 .n-log .n-log__ln[data-hit]", "Exec format error")
    assert has_element?(view, "#cluster-1 .n-log .n-log__ln", "error: second")
  end

  test "a log line holding a script tag renders as text", %{conn: conn} do
    ingest("fcxss", %{
      "nerves_system_rpi4" => failing("Exec format error\n<script>alert(1)</script>\n")
    })

    {:ok, _view, html} = live(conn, ~p"/failure_clusters")

    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<script>alert(1)</script>"
  end
end
