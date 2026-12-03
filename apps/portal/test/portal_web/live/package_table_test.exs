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

  # A passing row that built nothing against a target -- the host, or an
  # assessment such as `pure_elixir` -- reads the same as the host, not
  # "Firmware builds": no firmware was built.
  test "a passing pure_elixir row reads Compiles on the build machine", %{conn: conn} do
    ingest!("tablepkg4", %{
      "host" => %{"status" => "pass"},
      "pure_elixir" => %{"status" => "pass"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/tablepkg4")

    assert has_element?(view, "#system-host", "Compiles on the build machine")
    assert has_element?(view, "#system-pure-elixir", "Compiles on the build machine")
    refute has_element?(view, "#system-pure-elixir", "Firmware builds")
  end

  # A `skipped` row (Nerves tooling, `Portal.Catalog.ToolingSkip`) reads
  # "Skipped", the word its status pill uses. "Not built" is the grid
  # legend's word for a board with no result in the run (the hollow square),
  # which a skipped row is not.
  test "a skipped nerves_tooling row reads Skipped", %{conn: conn} do
    {:ok, _run} = Portal.Catalog.ToolingSkip.record("nerves_system_rpi4", "2.1.2", nil)

    {:ok, view, _html} = live(conn, ~p"/packages/nerves_system_rpi4")

    assert has_element?(view, "#system-nerves-tooling .n-pkg-row__result", "Skipped")
    refute has_element?(view, "#system-nerves-tooling", "Not built")
    refute has_element?(view, "#system-nerves-tooling", "Firmware builds")
  end

  defp row_ids(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#package-results tbody tr")
    |> LazyHTML.attribute("id")
  end

  # Board order, as every target grid on the site has it (`BoardOrder`), not
  # alphabetical: host, then 32-bit ARM, 64-bit ARM, RISC-V, x86. A system
  # `BoardOrder` does not know (a retired board) comes last, by name.
  test "rows follow board order, with an unknown system last", %{conn: conn} do
    ingest!("orderpkg", %{
      "nerves_system_x86_64" => %{"status" => "pass"},
      "nerves_system_bbb" => %{"status" => "pass"},
      "nerves_system_rpi4" => %{"status" => "pass"},
      "nerves_system_grisp2" => %{"status" => "pass"},
      "nerves_system_mangopi_mq_pro" => %{"status" => "pass"},
      "host" => %{"status" => "pass"},
      "nerves_system_rpi" => %{"status" => "pass"},
      "nerves_system_rpi0_2" => %{"status" => "pass"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/orderpkg")

    assert row_ids(view) == [
             "system-host",
             "system-nerves-system-rpi",
             "system-nerves-system-bbb",
             "system-nerves-system-rpi0-2",
             "system-nerves-system-rpi4",
             "system-nerves-system-mangopi-mq-pro",
             "system-nerves-system-x86-64",
             "system-nerves-system-grisp2"
           ]
  end

  # An assessment row is the verdict itself, so it heads the table, above
  # the host build it was made from.
  test "an assessment row comes before host", %{conn: conn} do
    ingest!("orderpkg2", %{
      "host" => %{"status" => "pass"},
      "pure_elixir" => %{"status" => "pass"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/orderpkg2")

    assert row_ids(view) == ["system-pure-elixir", "system-host"]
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

  # The chips this page renders only ever send "all"/"failing"/"passing",
  # but `phx-click`/`phx-value-*` are plain client-sendable params: an
  # unrecognised value must not crash the LiveView.
  test "an unrecognised filter value leaves the view alive and the filter unchanged", %{
    conn: conn
  } do
    ingest!("tablepkg5", %{
      "host" => %{"status" => "pass"},
      "nerves_system_bbb" => %{"status" => "fail", "log_tail" => @missing_nif_log},
      "nerves_system_rpi4" => %{"status" => "pass"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/tablepkg5")

    render_click(view, "filter_rows", %{"filter" => "bogus"})

    assert Process.alive?(view.pid)
    assert has_element?(view, "#system-nerves-system-rpi4")
    assert has_element?(view, "#system-nerves-system-bbb")
  end
end
