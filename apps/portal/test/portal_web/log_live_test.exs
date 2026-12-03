defmodule PortalWeb.LogLiveTest do
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Portal.Catalog.Ingestion

  defp seed(body) do
    files = Path.join(System.tmp_dir!(), "ll-f-#{System.unique_integer([:positive])}")
    out = Path.join(System.tmp_dir!(), "ll-o-#{System.unique_integer([:positive])}")
    File.mkdir_p!(files)
    File.mkdir_p!(Path.join(out, "logs"))
    File.write!(Path.join([out, "logs", "nerves_system_rpi4.log"]), body)

    on_exit(fn ->
      File.rm_rf(files)
      File.rm_rf(out)
    end)

    {:ok, _run} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => "logpkg", "version" => "1.0.0"},
          "finished_at" => "2026-09-10T10:00:00Z",
          "systems" => %{"nerves_system_rpi4" => %{"status" => "fail"}}
        },
        %{
          package: "logpkg",
          version: "1.0.0",
          run_id: "logpkg-1",
          image_digest: "sha256:x",
          files_dir: files,
          output_dir: out,
          log: "runner"
        }
      )

    :ok
  end

  test "renders the log body", %{conn: conn} do
    seed("alpha line\nbeta line\ngamma line\n")

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    assert has_element?(view, "#log-body", "alpha line")
    assert has_element?(view, "#log-body", "gamma line")
    assert has_element?(view, "#log-line-count")
  end

  test "the head names the system, the package version, a status pill and the run",
       %{conn: conn} do
    seed("x\n")

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    assert has_element?(view, "#log-head h1", "nerves_system_rpi4")
    assert has_element?(view, "#log-head", "logpkg 1.0.0")
    assert has_element?(view, "#log-head .n-pill--fail", "fail")
    assert has_element?(view, "#log-head", "run logpkg-1")
  end

  # The full log, so every line that names an error is marked, not only the
  # first; the reader filters it down from there.
  test "highlights every exception, error: and fwup: line, and keeps them through a filter",
       %{conn: conn} do
    seed("""
    Compiling 3 files (.ex)
    ** (Mix) Could not compile dependency :foo
    ok line
    lib/foo.ex:3: error: undefined function bar/0
    fwup: file size assertion failed
    """)

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    hits = fn ->
      view
      |> element("#log-body")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".n-log__ln[data-hit]")
      |> Enum.map(&LazyHTML.text/1)
    end

    assert hits.() == [
             "2** (Mix) Could not compile dependency :foo",
             "4lib/foo.ex:3: error: undefined function bar/0",
             "5fwup: file size assertion failed"
           ]

    assert has_element?(view, "#log-body .n-log__ln .n-log__no", "3")

    # Only marked lines carry an id, the first one the jump link's target.
    assert has_element?(view, ~s(a[href="#log-L2"]), "line 2")
    assert has_element?(view, "#log-L2[data-hit]")
    refute has_element?(view, "#log-L3")

    view |> element("#log-filter-form") |> render_change(%{"filter" => "fwup"})

    assert hits.() == ["5fwup: file size assertion failed"]
  end

  # The jump link follows the filter: it points at the first marked line
  # still shown, and goes away when none is, so it never targets a line the
  # filter took out.
  test "the jump link points at the first marked line the filter leaves", %{conn: conn} do
    seed("""
    Compiling 3 files (.ex)
    ** (Mix) Could not compile dependency :foo
    ok line
    fwup: file size assertion failed
    """)

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    assert has_element?(view, ~s(a[href="#log-L2"]))

    view |> element("#log-filter-form") |> render_change(%{"filter" => "fwup"})

    assert has_element?(view, ~s(a[href="#log-L4"]), "line 4")
    refute has_element?(view, ~s(a[href="#log-L2"]))

    view |> element("#log-filter-form") |> render_change(%{"filter" => "ok line"})

    refute has_element?(view, ~s(a[href^="#log-L"]))
  end

  # Over the first and last 400 KiB (`Portal.Catalog.LogSanitizer`) the log
  # is stored truncated; the notice gives the original size in MB.
  test "a truncated log says how big the original was", %{conn: conn} do
    line = String.duplicate("x", 999) <> "\n"
    seed(String.duplicate(line, 1_500))

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    assert has_element?(view, "#log-truncation-banner", "The original log was 1.5 MB.")
  end

  # Both directions on purpose. An uppercase query against lowercase text only
  # exercises `String.downcase(query)`; dropping the downcase on the *line* text
  # left the suite green. The second render_change is what covers it.
  test "the filter narrows the rendered lines, case-insensitively", %{conn: conn} do
    seed("alpha line\nBETA LINE\ngamma line\n")

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    view |> element("#log-filter-form") |> render_change(%{"filter" => "GAMMA"})

    assert has_element?(view, "#log-body", "gamma line")
    refute has_element?(view, "#log-body", "alpha line")

    view |> element("#log-filter-form") |> render_change(%{"filter" => "beta"})

    assert has_element?(view, "#log-body", "BETA LINE")
    refute has_element?(view, "#log-body", "gamma line")
  end

  # A newline-terminated log used to split into a trailing "" that was counted
  # and rendered as a blank numbered row: "3 of 4 lines" for three lines.
  test "does not count the trailing newline as a line", %{conn: conn} do
    seed("alpha line\nbeta line\ngamma line\n")

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    assert view |> element("#log-line-count") |> render() =~ "3 of 3 lines"
  end

  # `filter[a]=b` on the wire decodes to a map, and the filter key can be absent
  # entirely. Each crash remounts the view and re-materialises the whole log
  # body, so a crafted param was an unauthenticated way to make this process do
  # tens of megabytes of work on a loop.
  test "a non-binary filter param leaves the view alive", %{conn: conn} do
    seed("alpha line\nbeta line\n")

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    render_change(view, "filter", %{"filter" => %{"a" => "b"}})
    render_change(view, "filter", %{"filter" => ["x"]})
    render_change(view, "filter", %{"filter" => nil})
    render_change(view, "filter", %{})

    assert has_element?(view, "#log-body", "alpha line")

    # Still a working filter afterwards.
    view |> element("#log-filter-form") |> render_change(%{"filter" => "beta"})
    refute has_element?(view, "#log-body", "alpha line")
  end

  test "renders a script tag as text, never as markup", %{conn: conn} do
    seed("<script>alert(1)</script>\n")

    {:ok, _view, html} = live(conn, ~p"/packages/logpkg/log/nerves_system_rpi4")

    # A raw-HTML assertion on purpose: the whole point is what bytes reach the
    # browser, which has no DOM-id equivalent.
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<script>alert(1)</script>"
  end

  test "redirects to the package page when no log is stored", %{conn: conn} do
    seed("x\n")

    assert {:error, {:live_redirect, %{to: "/packages/logpkg"}}} =
             live(conn, ~p"/packages/logpkg/log/nerves_system_x86_64")
  end

  test "the package page links a failed system to its log", %{conn: conn} do
    seed("x\n")

    {:ok, view, _html} = live(conn, ~p"/packages/logpkg")

    assert has_element?(view, "#log-link-nerves-system-rpi4")
  end
end
