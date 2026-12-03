defmodule PortalWeb.StatsLiveTest do
  use PortalWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Portal.Catalog.Ingestion

  defp ingest(name, systems) do
    dir = Path.join(System.tmp_dir!(), "st-#{System.unique_integer([:positive])}")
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

  test "stats renders the counts, the board cards and the per-system rows", %{conn: conn} do
    ingest("statpkg", %{"nerves_system_rpi4" => %{"status" => "pass"}})

    {:ok, view, html} = live(conn, ~p"/stats")
    assert has_element?(view, "#stats-counts")
    assert has_element?(view, "#stats-boards #stats-board-nerves_system_rpi4")
    assert has_element?(view, "#stats-systems tr[data-system='nerves_system_rpi4']")
    assert html =~ "arm64"
    assert html =~ "packages checked"
  end

  # Board order, not alphabetical: sorted by name, bbb, mangopi_mq_pro and
  # rpi0_2 would come before rpi, rpi4 and trellis.
  test "rows and board cards follow board order, with the short group labels", %{conn: conn} do
    expected =
      ~w(nerves_system_rpi nerves_system_bbb nerves_system_trellis nerves_system_rpi0_2
         nerves_system_rpi4 nerves_system_mangopi_mq_pro nerves_system_x86_64)

    ingest(
      "orderpkg",
      expected
      |> Enum.reverse()
      |> Map.new(&{&1, %{"status" => "pass", "system_version" => "1.0.0"}})
    )

    {:ok, _view, html} = live(conn, ~p"/stats")
    doc = LazyHTML.from_document(html)

    rows = doc |> LazyHTML.query("#stats-systems tbody tr") |> LazyHTML.attribute("data-system")
    assert rows == expected

    assert Enum.find_index(rows, &(&1 == "nerves_system_rpi")) <
             Enum.find_index(rows, &(&1 == "nerves_system_rpi4"))

    arch =
      doc
      |> LazyHTML.query(~s(#stats-systems tbody td[data-col="arch"]))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert arch == ~w(arm32 arm32 arm32 arm64 arm64 rv x86)

    cards = doc |> LazyHTML.query("#stats-boards .n-board") |> LazyHTML.attribute("id")
    assert cards == Enum.map(expected, &"stats-board-#{&1}")
  end

  # Three versions, so neither text order (ascending or descending) passes
  # for the version order.
  test "each system version is its own row, newest first", %{conn: conn} do
    for version <- ["1.9.0", "1.2.0", "1.10.0"] do
      ingest("pkg#{String.replace(version, ".", "")}", %{
        "nerves_system_rpi4" => %{"status" => "pass", "system_version" => version}
      })
    end

    {:ok, _view, html} = live(conn, ~p"/stats")
    doc = LazyHTML.from_document(html)

    versions =
      doc
      |> LazyHTML.query(~s(#stats-systems tbody tr[data-system="nerves_system_rpi4"]))
      |> LazyHTML.attribute("data-version")

    assert versions == ["1.10.0", "1.9.0", "1.2.0"]
  end

  # The worker skips the other targets once the host and rpi4 both fail. Those
  # skips are counted, so a target's Total stays comparable with rpi4's.
  test "skipped targets have their own column and count in the total", %{conn: conn} do
    ingest("skippkg", %{
      "host" => %{"status" => "fail"},
      "nerves_system_rpi4" => %{"status" => "fail"},
      "nerves_system_bbb" => %{
        "status" => "skipped",
        "error" => "host and nerves_system_rpi4 failed to compile"
      }
    })

    {:ok, view, html} = live(conn, ~p"/stats")
    assert html =~ "Skipped"

    bbb = view |> element("tr", "nerves_system_bbb") |> render()
    assert bbb =~ ~r/<td[^>]*>\s*1\s*<\/td>\s*<td[^>]*>\s*0\s*<\/td>/
    assert bbb =~ ~r/data-col="skipped"[^>]*>\s*1\s*</
  end

  test "assessments are not listed as systems", %{conn: conn} do
    {:ok, _} = Portal.Catalog.RegistryAssessment.record("tiny_pure", "1.2.0", nil)

    {:ok, _v, html} = live(conn, ~p"/stats")
    refute html =~ "registry_deps"
  end
end
