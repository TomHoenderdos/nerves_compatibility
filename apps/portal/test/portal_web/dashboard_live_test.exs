defmodule PortalWeb.DashboardLiveTest do
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Portal.Catalog.Ingestion

  defp ingest_systems(name, systems, finished_at \\ "2026-07-04T10:00:00Z") do
    dir = Path.join(System.tmp_dir!(), "dash-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0"},
          "finished_at" => finished_at,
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

  test "renders the hero, latest results, board cards and failure causes sections", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#home-hero")
    assert has_element?(view, "#home-counts")
    assert has_element?(view, "#home-latest")
    assert has_element?(view, "#home-boards")
    assert has_element?(view, "#home-causes")
  end

  test "the hero search form submits to /packages with a q parameter", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#home-search[action='/packages']")
    assert has_element?(view, "#home-search input[name='q']")
  end

  describe "fresh off the bench" do
    test "a recently checked package shows its target grid", %{conn: conn} do
      ingest_systems("freshpkg", %{
        "host" => %{"status" => "pass"},
        "nerves_system_rpi0" => %{"status" => "pass"},
        "nerves_system_x86_64" => %{"status" => "fail"}
      })

      {:ok, view, html} = live(conn, ~p"/")

      assert html =~ "freshpkg"
      assert has_element?(view, "#home-latest .n-mk[data-tip]")
    end
  end

  describe "by target board cards" do
    test "every known board shows a card, except host", %{conn: conn} do
      ingest_systems("boardpkg", %{
        "host" => %{"status" => "pass"},
        "nerves_system_mangopi_mq_pro" => %{"status" => "pass"},
        "nerves_system_rpi0" => %{"status" => "fail"}
      })

      {:ok, view, html} = live(conn, ~p"/")

      refute has_element?(view, "#home-board-host")
      assert has_element?(view, "#home-board-nerves_system_mangopi_mq_pro")

      # The shared `nerves_system_` prefix is what pushed the longest board
      # name onto a second line in a narrow card. The card shows the bare
      # name; the full system package name stays reachable as the card's id.
      assert html =~ ~r/>\s*mangopi_mq_pro\s*</
    end

    # The arch label is `BoardOrder.groups/0`'s short group label ("rv",
    # "x86"), not the group atom stringified -- `:riscv64` and `:x86_64`
    # would otherwise print as "riscv64" and "x86_64" instead of the spec's
    # "rv" and "x86".
    test "the arch label is the spec's short group label", %{conn: conn} do
      ingest_systems("archpkg", %{
        "nerves_system_mangopi_mq_pro" => %{"status" => "pass"},
        "nerves_system_x86_64" => %{"status" => "pass"}
      })

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               "#home-board-nerves_system_mangopi_mq_pro .n-home-board__arch",
               "rv"
             )

      assert has_element?(
               view,
               "#home-board-nerves_system_x86_64 .n-home-board__arch",
               "x86"
             )
    end

    # `forced@admin@unknown` is the placeholder `NccWorker.Worker` writes when
    # a package is skipped administratively. `BoardOrder` does not know it, so
    # it never becomes a card -- same rule as every other grid on these pages.
    test "a system BoardOrder does not know never gets a card", %{conn: conn} do
      ingest_systems("unknownsys", %{"forced@admin@unknown" => %{"status" => "skipped"}})

      {:ok, _view, html} = live(conn, ~p"/")

      refute html =~ "forced@admin@unknown"
    end
  end

  describe "why builds fail" do
    test "a failure cluster shows its title and hint", %{conn: conn} do
      ingest_systems("failpkg", %{
        "nerves_system_rpi4" => %{"status" => "fail", "log_tail" => "Exec format error"}
      })

      {:ok, view, html} = live(conn, ~p"/")

      assert has_element?(view, "#home-causes")
      assert html =~ "NIF built for wrong architecture"
    end
  end
end
