defmodule PortalWeb.Live.PackageWhyTest do
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Portal.Catalog.Ingestion

  defp ingest!(name, systems, native_components \\ nil) do
    dir = Path.join(System.tmp_dir!(), "pkgwhy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _} =
      Ingestion.ingest(
        %{
          "package" => %{
            "name" => name,
            "version" => "1.0.0",
            "native_components" => native_components
          },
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

  defp why(view), do: view |> element("#why-it-fails") |> render() |> LazyHTML.from_fragment()

  defp texts(doc, selector),
    do: doc |> LazyHTML.query(selector) |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

  @arm_log ~s|** (RuntimeError) precompiled NIF is not available for this target: "arm-unknown-linux-gnueabihf".|
  @riscv_log ~s|** (RuntimeError) precompiled NIF is not available for this target: "riscv64gc-unknown-linux-gnu".|

  test "the missing-NIF card gives both missing triples as one copyable line", %{conn: conn} do
    ingest!(
      "whypkg",
      %{
        "host" => %{"status" => "pass"},
        "nerves_system_bbb" => %{"status" => "fail", "log_tail" => @arm_log},
        "nerves_system_mangopi_mq_pro" => %{"status" => "fail", "log_tail" => @riscv_log}
      },
      %{"nif_language" => "rust", "evidence" => ["mix.exs uses :rustler_precompiled"]}
    )

    {:ok, view, _html} = live(conn, ~p"/packages/whypkg")

    doc = why(view)
    card = LazyHTML.query(doc, "#why-precompiled-nif-missing-for-target")

    assert texts(doc, "h2") == ["1 cause on 2 boards"]
    assert texts(card, "h3") == ["Precompiled NIF missing for this target"]

    assert texts(card, "#why-precompiled-nif-missing-for-target-boards > *") == [
             "bbb",
             "mangopi_mq_pro"
           ]

    assert LazyHTML.text(card) =~ "For maintainers"

    assert card
           |> LazyHTML.query("#why-precompiled-nif-missing-for-target-triples-input")
           |> LazyHTML.attribute("value") == [
             ~s("arm-unknown-linux-gnueabihf", "riscv64gc-unknown-linux-gnu")
           ]

    assert texts(card, "#why-precompiled-nif-missing-for-target-evidence strong") == ["whypkg"]
    assert LazyHTML.text(card) =~ "mix.exs uses :rustler_precompiled"

    assert texts(card, "#why-precompiled-nif-missing-for-target-log-source") == [
             "nerves_system_bbb · last lines"
           ]

    assert card
           |> LazyHTML.query("#why-precompiled-nif-missing-for-target-log-link")
           |> LazyHTML.attribute("href") == ["/packages/whypkg/log/nerves_system_bbb"]
  end

  test "log and evidence text render escaped, never as markup", %{conn: conn} do
    # A missing-NIF log, so the card is the one that shows the evidence line.
    ingest!(
      "whyxss",
      %{
        "host" => %{"status" => "pass"},
        "nerves_system_rpi4" => %{
          "status" => "fail",
          "log_tail" => "building\n<script>alert(1)</script>\n" <> @arm_log
        }
      },
      %{"evidence" => ["<script>alert(2)</script>"]}
    )

    {:ok, view, _html} = live(conn, ~p"/packages/whyxss")

    assert has_element?(view, "#why-precompiled-nif-missing-for-target-evidence")

    html = view |> element("#why-it-fails") |> render()

    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert html =~ "&lt;script&gt;alert(2)&lt;/script&gt;"
    refute has_element?(view, "#why-it-fails script")
  end

  test "the evidence line shows on the missing-NIF card only", %{conn: conn} do
    ingest!(
      "whyevidence",
      %{
        "host" => %{"status" => "pass"},
        "nerves_system_bbb" => %{"status" => "fail", "log_tail" => @arm_log},
        "nerves_system_x86_64" => %{
          "status" => "fail",
          "log_tail" => "Compiling 3 files (.ex)\nexceeded the 3600s wall-clock limit"
        }
      },
      %{"evidence" => ["mix.exs uses :rustler_precompiled"]}
    )

    {:ok, view, _html} = live(conn, ~p"/packages/whyevidence")

    doc = why(view)

    assert doc |> LazyHTML.query("article") |> LazyHTML.attribute("id") == [
             "why-precompiled-nif-missing-for-target",
             "why-build-timeout"
           ]

    assert texts(doc, "#why-precompiled-nif-missing-for-target-evidence strong") == [
             "whyevidence"
           ]

    assert doc |> LazyHTML.query("#why-build-timeout-evidence") |> Enum.count() == 0
    refute doc |> LazyHTML.query("#why-build-timeout") |> LazyHTML.text() =~ "rustler"
  end

  test "a package with only passes has no Why it fails section", %{conn: conn} do
    ingest!("whypass", %{
      "host" => %{"status" => "pass"},
      "nerves_system_rpi4" => %{"status" => "pass"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/whypass")

    refute has_element?(view, "#why-it-fails")
  end

  test "causes and boards follow board order; the log is its last 14 lines, first error marked",
       %{conn: conn} do
    compile_log =
      Enum.map_join(1..20, "\n", fn
        15 -> "** (CompileError) lib/whyorder.ex:3: undefined function foo/0"
        17 -> "error: a later line"
        n -> "step-#{String.pad_leading("#{n}", 2, "0")}"
      end)

    ingest!("whyorder", %{
      "host" => %{"status" => "pass"},
      # Alphabetically rpi4 comes before trellis; on the board grid trellis
      # (32-bit ARM) comes first, and mangopi_mq_pro (RISC-V) after both.
      "nerves_system_rpi4" => %{"status" => "fail", "log_tail" => compile_log},
      "nerves_system_trellis" => %{"status" => "fail", "log_tail" => @arm_log},
      "nerves_system_mangopi_mq_pro" => %{"status" => "fail", "log_tail" => @riscv_log}
    })

    {:ok, view, _html} = live(conn, ~p"/packages/whyorder")

    doc = why(view)

    assert texts(doc, "h2") == ["2 causes on 3 boards"]

    assert doc |> LazyHTML.query("article") |> LazyHTML.attribute("id") == [
             "why-precompiled-nif-missing-for-target",
             "why-compilation-error"
           ]

    assert texts(doc, "#why-precompiled-nif-missing-for-target-boards > *") ==
             ["trellis", "mangopi_mq_pro"]

    lines = texts(doc, "#why-compilation-error-log code > *")
    assert length(lines) == 14
    assert hd(lines) == "step-07"
    assert List.last(lines) == "step-20"

    assert texts(doc, "#why-compilation-error-log code > [data-hit]") == [
             "** (CompileError) lib/whyorder.ex:3: undefined function foo/0"
           ]

    # Only the missing-NIF cause has a maintainer box.
    assert doc |> LazyHTML.query("#why-compilation-error-triples") |> Enum.count() == 0
  end

  test "no maintainer box when no triple parses, and odd evidence is left out", %{conn: conn} do
    ingest!(
      "whynotriple",
      %{
        "host" => %{"status" => "pass"},
        "nerves_system_rpi4" => %{"status" => "fail", "log_tail" => "no precompiled NIF found"}
      },
      %{"evidence" => "mix.exs uses :rustler_precompiled"}
    )

    {:ok, view, _html} = live(conn, ~p"/packages/whynotriple")

    doc = why(view)
    card = LazyHTML.query(doc, "#why-precompiled-nif-missing-for-target")

    assert Enum.count(card) == 1

    assert card
           |> LazyHTML.query("#why-precompiled-nif-missing-for-target-triples")
           |> Enum.count() == 0

    refute LazyHTML.text(card) =~ "For maintainers"

    assert card
           |> LazyHTML.query("#why-precompiled-nif-missing-for-target-evidence")
           |> Enum.count() == 0
  end
end
