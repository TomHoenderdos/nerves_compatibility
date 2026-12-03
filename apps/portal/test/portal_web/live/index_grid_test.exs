defmodule PortalWeb.IndexGridTest do
  use PortalWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Portal.Catalog.Ingestion
  alias Portal.Catalog.RegistryAssessment

  defp ingest(name, systems) do
    dir = Path.join(System.tmp_dir!(), "grid-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _run} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0", "description" => "about #{name}"},
          "finished_at" => "2026-12-01T10:00:00Z",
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

  test "the board grid shows a pass mark, a fail mark, a builds score and the issues verdict", %{
    conn: conn
  } do
    ingest("gridpkg", %{
      "nerves_system_rpi4" => %{"status" => "pass", "system_version" => "2.2.4"},
      "nerves_system_bbb" => %{"status" => "fail", "system_version" => "2.31.1"}
    })

    {:ok, view, _html} = live(conn, ~p"/packages")

    assert has_element?(
             view,
             ~s(#package-gridpkg .n-mk--pass[data-tip="rpi4 · arm64 · builds"])
           )

    assert has_element?(view, "#package-gridpkg .n-mk--fail")
    assert has_element?(view, "#package-gridpkg", "1/2")
    assert has_element?(view, "#package-gridpkg", "✕ issues")
  end

  test "a registry_deps package shows no native code and no board grid", %{conn: conn} do
    {:ok, _run} = RegistryAssessment.record("regpkg", "1.0.0", nil)

    {:ok, view, _html} = live(conn, ~p"/packages")

    assert has_element?(view, "#package-regpkg", "no native code")
    refute has_element?(view, "#package-regpkg .n-mk")
  end

  test "a long package name gets a title attribute so it never overlaps the next column", %{
    conn: conn
  } do
    name = String.duplicate("a", 57) <> "pkg"
    assert String.length(name) == 60

    ingest(name, %{"nerves_system_rpi4" => %{"status" => "pass", "system_version" => "2.2.4"}})

    {:ok, view, _html} = live(conn, ~p"/packages")

    assert has_element?(view, ~s(#package-#{name} a[title="#{name}"]))
  end
end
