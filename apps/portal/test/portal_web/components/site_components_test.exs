defmodule PortalWeb.SiteComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import PortalWeb.SiteComponents

  alias Portal.Catalog.BoardOrder

  describe "target_grid/1" do
    test "renders one mark per board with aria-label and tooltip, and a gap before each new group" do
      cells = BoardOrder.cells(%{"nerves_system_rpi4" => "pass", "nerves_system_bbb" => "fail"})
      html = render_component(&target_grid/1, cells: cells, bar_label: "2 of 2 boards build")

      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.query(doc, ".n-mk") |> Enum.count() == 14
      assert LazyHTML.query(doc, ".n-grid__gap") |> Enum.count() == 4

      rpi4 = Enum.find(cells, &(&1.name == "rpi4"))
      assert html =~ ~s(data-tip="#{rpi4.tip}")
    end

    # A screen reader hears the tooltip's words, not the status atom.
    test "each mark's aria-label says its status in words" do
      cells = BoardOrder.cells(%{"nerves_system_rpi4" => "pass", "nerves_system_bbb" => "fail"})
      html = render_component(&target_grid/1, cells: cells, bar_label: "1 of 2 boards build")

      assert html =~ ~s(aria-label="rpi4: builds")
      assert html =~ ~s(aria-label="bbb: fails")
      assert html =~ ~s(aria-label="rpi: not built in this run")
      refute html =~ ~s(: not_built")
    end

    test "the status bar carries the given aria-label and one segment per built board" do
      cells =
        BoardOrder.cells(%{
          "nerves_system_rpi4" => "pass",
          "nerves_system_bbb" => "fail",
          "nerves_system_rpi2" => "skipped",
          "host" => "pass"
        })

      html = render_component(&target_grid/1, cells: cells, bar_label: "2 of 3 boards build")

      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, ~s(.n-bar[aria-label="2 of 3 boards build"])) |> Enum.count() ==
               1

      built = Enum.count(cells, &(&1.status not in [:not_built, :unknown]))
      assert LazyHTML.query(doc, ".n-seg") |> Enum.count() == built
    end
  end

  describe "grid_header/1" do
    test "renders the five group labels with their widths" do
      html = render_component(&grid_header/1, %{})

      assert html =~ ~s(data-tip="host · mix compile on the build machine, no firmware")
      assert html =~ "width:18px"
      assert html =~ "width:144px"
      assert html =~ "width:81px"

      labels =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(".n-grid-header > *")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      assert labels == ["host", "arm32", "arm64", "rv", "x86"]
    end
  end

  describe "grid_legend/1" do
    test "carries the given id and both the square and bar explanations" do
      html = render_component(&grid_legend/1, id: "board-legend")

      assert html =~ ~s(id="board-legend")
      assert html =~ "builds"
      assert html =~ "not built"
      assert html =~ "Tap a package to see each board."
    end

    test "names the groups the way the grid header does" do
      html = render_component(&grid_legend/1, id: "board-legend")

      assert html =~ "One square per board: host, 7 × arm32, 4 × arm64, rv, x86."
      refute html =~ "riscv64"
      refute html =~ "x86_64"
    end
  end

  describe "status_pill/1" do
    test "renders the default glyph and word for each status" do
      assert render_component(&status_pill/1, status: :pass) =~ "✓ pass"
      assert render_component(&status_pill/1, status: :fail) =~ "✕ fail"
      assert render_component(&status_pill/1, status: :error) =~ "! error"
      assert render_component(&status_pill/1, status: :skipped) =~ "– skipped"
      assert render_component(&status_pill/1, status: :unknown) =~ "? not checked"
      assert render_component(&status_pill/1, status: :whatever) =~ "? not checked"
    end

    test "global attributes reach the pill, so a count label can say what it means" do
      html =
        render_component(&status_pill/1,
          status: :fail,
          label: "3/9",
          role: "img",
          "aria-label": "3 of 9 targets fail"
        )

      assert html =~ ~s(role="img")
      assert html =~ ~s(aria-label="3 of 9 targets fail")
      assert html =~ "✕ 3/9"
    end

    test "a label replaces the default word while the glyph still comes from status" do
      html = render_component(&status_pill/1, status: "unknown", label: "in queue")
      assert html =~ "?"
      assert html =~ "in queue"
      refute html =~ "not checked"

      html = render_component(&status_pill/1, status: "fail", label: "build failed")
      assert html =~ "✕"
      assert html =~ "build failed"
      refute html =~ ">fail<"
    end
  end

  describe "verdict_pill/1" do
    test "renders each verdict's glyph and word" do
      assert render_component(&verdict_pill/1, verdict: :compatible) =~ "✓ compatible"
      assert render_component(&verdict_pill/1, verdict: :issues) =~ "✕ issues"
      assert render_component(&verdict_pill/1, verdict: :assumed) =~ "✓ assumed"
      assert render_component(&verdict_pill/1, verdict: :not_checked) =~ "? not checked"
    end
  end

  describe "kind_tag/1" do
    test "a C NIF" do
      assert render_component(&kind_tag/1, native: %{"nif_language" => "c"}) =~ "C NIF"
    end

    test "a Rust NIF" do
      assert render_component(&kind_tag/1, native: %{"nif_language" => "rust"}) =~ "Rust NIF"
    end

    test "a Zig NIF" do
      assert render_component(&kind_tag/1, native: %{"nif_language" => "zig"}) =~ "Zig NIF"
    end

    test "a port when only port_languages is given" do
      assert render_component(&kind_tag/1, native: %{"port_languages" => ["c"]}) =~ "port"
    end

    test "pure Elixir for a pure_elixir or registry_deps basis" do
      assert render_component(&kind_tag/1, native: %{"compatibility_basis" => "pure_elixir"}) =~
               "pure Elixir"

      assert render_component(&kind_tag/1, native: %{"compatibility_basis" => "registry_deps"}) =~
               "pure Elixir"
    end

    test "native deps for any other firmware basis" do
      assert render_component(&kind_tag/1, native: %{"compatibility_basis" => "firmware"}) =~
               "native deps"
    end

    test "nothing for nil" do
      assert render_component(&kind_tag/1, native: nil) == ""
    end

    # The shapes the worker really writes: `port_languages` is always there,
    # an empty list when the package ships no port program
    # (`NccWorker.NativeLang`), beside the basis.
    test "an empty port_languages is not a port: the basis decides" do
      tag = fn basis ->
        render_component(&kind_tag/1,
          native: %{"port_languages" => [], "compatibility_basis" => basis}
        )
      end

      assert tag.("firmware") =~ "native deps"
      assert tag.("pure_elixir") =~ "pure Elixir"
      assert tag.("registry_deps") =~ "pure Elixir"
      refute tag.("firmware") =~ "port"
      refute tag.("pure_elixir") =~ "port"
    end

    test "a port beside a firmware basis" do
      assert render_component(&kind_tag/1,
               native: %{"port_languages" => ["c"], "compatibility_basis" => "firmware"}
             ) =~ ">port<"
    end

    test "a NIF beside an empty port_languages" do
      assert render_component(&kind_tag/1,
               native: %{
                 "nif_language" => "rust",
                 "port_languages" => [],
                 "compatibility_basis" => "firmware"
               }
             ) =~ "Rust NIF"
    end

    # Nerves tooling is never built; the "Native deps" filter (basis
    # `firmware`) does not list it, so its row carries no kind either.
    test "nothing for Nerves tooling" do
      assert render_component(&kind_tag/1, native: %{"compatibility_basis" => "nerves_tooling"}) ==
               ""
    end
  end

  describe "board_card/1" do
    test "renders the board name, its arch label, the pass rate and counts under the given id" do
      board = %{
        system_pkg: "nerves_system_x86_64",
        name: "x86_64",
        arch: "x86",
        pass: 1234,
        total: 2000,
        rate: 0.617
      }

      html = render_component(&board_card/1, id: "stats-board-nerves_system_x86_64", board: board)
      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, "#stats-board-nerves_system_x86_64.n-board") |> Enum.count() ==
               1

      assert doc |> LazyHTML.query(".n-board__name") |> LazyHTML.text() == "x86_64"
      assert doc |> LazyHTML.query(".n-board__arch") |> LazyHTML.text() == "x86"
      assert doc |> LazyHTML.query(".n-board__pct") |> LazyHTML.text() == "61.7%"
      assert html =~ "1,234 of 2,000 pass"
      assert html =~ ~s(aria-label="x86_64: 61.7% pass")
    end
  end

  describe "board_cards/1" do
    # The arch label is `BoardOrder.groups/0`'s short label, never the group
    # atom stringified ("riscv64", "x86_64" instead of "rv", "x86").
    test "pairs each board with its rate in board order, without host or unknown systems" do
      rate = fn pkg -> %{system_pkg: pkg, pass: 1, total: 2, rate: 0.5} end

      rates =
        Enum.map(
          ~w(nerves_system_x86_64 host nerves_system_bbb nerves_system_grisp2
             nerves_system_mangopi_mq_pro nerves_system_rpi),
          rate
        )

      cards = board_cards(rates)

      assert Enum.map(cards, & &1.system_pkg) == [
               "nerves_system_rpi",
               "nerves_system_bbb",
               "nerves_system_mangopi_mq_pro",
               "nerves_system_x86_64"
             ]

      assert Enum.map(cards, & &1.arch) == ["arm32", "arm32", "rv", "x86"]
      assert Enum.map(cards, & &1.name) == ["rpi", "bbb", "mangopi_mq_pro", "x86_64"]
    end
  end

  describe "last_run_label/1" do
    test "formats an ISO 8601 time, says n/a for none and passes anything else through" do
      assert last_run_label("2026-12-03T10:05:00Z") == "3 Dec 2026 · 10:05 UTC"
      assert last_run_label(nil) == "n/a"
      assert last_run_label("soon") == "soon"
    end
  end

  describe "log_hit?/2" do
    test "matches an exception, an error: line and a fwup line, and nothing else" do
      pattern = log_hit_pattern()

      assert log_hit?("** (Mix) Could not compile dependency :foo", pattern)
      assert log_hit?("lib/foo.ex:3: error: undefined function bar/0", pattern)
      assert log_hit?("fwup: file size assertion failed", pattern)

      refute log_hit?("==> foo", pattern)
      refute log_hit?("Compiling 3 files (.ex)", pattern)
      refute log_hit?("cannot execute binary file: Exec format error", pattern)
      refute log_hit?("", pattern)
    end
  end

  describe "mark_first_hit/1" do
    test "marks only the first line that names an error" do
      lines = ["==> foo", "error: one", "** (Mix) two", "fwup: three"]

      assert mark_first_hit(lines) == [
               {"==> foo", false},
               {"error: one", true},
               {"** (Mix) two", false},
               {"fwup: three", false}
             ]
    end

    test "marks nothing when no line names an error" do
      assert mark_first_hit(["Compiling 3 files (.ex)", ""]) == [
               {"Compiling 3 files (.ex)", false},
               {"", false}
             ]

      assert mark_first_hit([]) == []
    end
  end

  describe "cmd/1" do
    test "renders a readonly input with the exact value and a button carrying the hook" do
      html =
        render_component(&cmd/1,
          id: "install-cmd",
          value: "mix deps.get foo",
          label: "Copy install command"
        )

      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, ~s(input[readonly][value="mix deps.get foo"])) |> Enum.count() ==
               1

      assert LazyHTML.query(doc, ~s(button[phx-hook="PortalWeb.PackageLive.CopyToClipboard"]))
             |> Enum.count() == 1
    end

    test "accepts a different hook" do
      html =
        render_component(&cmd/1,
          id: "badge-cmd",
          value: "![nerves]()",
          label: "Copy badge",
          hook: "MyHook"
        )

      assert html =~ ~s(phx-hook="MyHook")
    end
  end
end
