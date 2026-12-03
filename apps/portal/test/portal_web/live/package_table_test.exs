defmodule PortalWeb.Live.PackageTableTest do
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Portal.Catalog.Ingestion

  defp ingest!(name, systems) do
    dir = Path.join(System.tmp_dir!(), "pkgtable-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0"},
          "finished_at" => "2026-11-01T10:00:00Z",
          "systems" => systems
        },
        %{
          package: name,
          version: "1.0.0",
          run_id: "#{name}-1",
          image_digest: "sha256:x",
          files_dir: dir
        }
      )
  end

  @missing_nif_log "** (RuntimeError) precompiled NIF is not available for this target"

  test "a failing row shows its failure title and a log link", %{conn: conn} do
    ingest!("tablepkg", %{
      "host" => %{"status" => "pass"},
      "nerves_system_bbb" => %{"status" => "fail", "log_tail" => @missing_nif_log}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/tablepkg")

    row = view |> element("#system-nerves-system-bbb") |> render()
    assert row =~ "Precompiled NIF missing for this target"
    assert row =~ "No prebuilt NIF for 32-bit ARM"
    assert has_element?(view, "#system-nerves-system-bbb a", "View log")
  end

  test "a passing row shows Firmware builds and no log link", %{conn: conn} do
    ingest!("tablepkg2", %{
      "host" => %{"status" => "pass"},
      "nerves_system_rpi4" => %{"status" => "pass"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/tablepkg2")

    assert has_element?(view, "#system-nerves-system-rpi4", "Firmware builds")
    refute has_element?(view, "#system-nerves-system-rpi4 a")
  end

  test "filtering to failing hides passing rows", %{conn: conn} do
    ingest!("tablepkg3", %{
      "host" => %{"status" => "pass"},
      "nerves_system_bbb" => %{"status" => "fail", "log_tail" => @missing_nif_log},
      "nerves_system_rpi4" => %{"status" => "pass"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/tablepkg3")

    assert has_element?(view, "#system-nerves-system-rpi4")
    assert has_element?(view, "#system-nerves-system-bbb")

    view
    |> element(~s(button[phx-click="filter_rows"][phx-value-filter="failing"]))
    |> render_click()

    refute has_element?(view, "#system-nerves-system-rpi4")
    assert has_element?(view, "#system-nerves-system-bbb")

    view
    |> element(~s(button[phx-click="filter_rows"][phx-value-filter="passing"]))
    |> render_click()

    assert has_element?(view, "#system-nerves-system-rpi4")
    refute has_element?(view, "#system-nerves-system-bbb")

    view
    |> element(~s(button[phx-click="filter_rows"][phx-value-filter="all"]))
    |> render_click()

    assert has_element?(view, "#system-nerves-system-rpi4")
    assert has_element?(view, "#system-nerves-system-bbb")
  end
end
