defmodule PortalWeb.Live.PackageRowDetailsTest do
  @moduledoc """
  The package page's result rows and filter chips, beyond what they say:
  the chips' toggle state, the phone copy of a failing row's log link, and
  which ink a failing row's Result title takes.
  """
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Portal.Catalog.Ingestion

  defp ingest!(name, systems) do
    dir = Path.join(System.tmp_dir!(), "pkgrows-#{System.unique_integer([:positive])}")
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

  @log "** (RuntimeError) precompiled NIF is not available for this target"

  defp seed!(name) do
    ingest!(name, %{
      "host" => %{"status" => "pass"},
      "nerves_system_bbb" => %{"status" => "fail", "log_tail" => @log},
      "nerves_system_rpi4" => %{"status" => "error", "log_tail" => @log},
      "nerves_system_rpi5" => %{"status" => "pass"}
    })
  end

  # A toggle button keeps `aria-pressed` while it is off ("false"), or a
  # screen reader stops announcing it as a toggle.
  test "every filter chip says whether it is pressed", %{conn: conn} do
    seed!("rowchips")

    {:ok, view, _html} = live(conn, ~p"/packages/rowchips")

    chip = fn filter, pressed ->
      ~s(button[phx-value-filter="#{filter}"][aria-pressed="#{pressed}"])
    end

    assert has_element?(view, chip.("all", true))
    assert has_element?(view, chip.("failing", false))
    assert has_element?(view, chip.("passing", false))

    view |> element(~s(button[phx-value-filter="failing"])) |> render_click()

    assert has_element?(view, chip.("all", false))
    assert has_element?(view, chip.("failing", true))
    assert has_element?(view, chip.("passing", false))
  end

  # Below 720px the Result and Log columns are hidden; the copy of the log
  # link under the target name is what a phone keeps.
  test "a failing row carries a second log link under its target name", %{conn: conn} do
    seed!("rowphone")

    {:ok, view, _html} = live(conn, ~p"/packages/rowphone")

    for {row, pkg} <- [
          {"nerves-system-bbb", "nerves_system_bbb"},
          {"nerves-system-rpi4", "nerves_system_rpi4"}
        ] do
      assert has_element?(
               view,
               ~s(#system-#{row} td:first-child a#log-link-sm-#{row}[href="/packages/rowphone/log/#{pkg}"])
             )
    end

    refute has_element?(view, "#log-link-sm-nerves-system-rpi5")
    refute has_element?(view, "#system-nerves-system-rpi5 a")
  end

  # An error is our build's fault, not the package's: amber, not red.
  test "an error row's Result title takes the error ink, a fail row's the fail ink", %{
    conn: conn
  } do
    seed!("rowink")

    {:ok, view, _html} = live(conn, ~p"/packages/rowink")

    assert has_element?(view, "#system-nerves-system-rpi4 .n-pkg-row__title--error")
    assert has_element?(view, "#system-nerves-system-bbb .n-pkg-row__title")
    refute has_element?(view, "#system-nerves-system-bbb .n-pkg-row__title--error")
  end
end
