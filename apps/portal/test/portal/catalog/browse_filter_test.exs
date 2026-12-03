defmodule Portal.Catalog.BrowseFilterTest do
  @moduledoc """
  `Portal.Catalog.Browse.page/4`'s `verdict` and `kind` filters: each narrows
  the listing to one bucket, combined filters intersect, and a verdict or
  kind filter drops placeholders (they are none of compatible, issues, or
  assumed, and carry no kind) out of the result entirely.
  """
  use Portal.DataCase, async: false

  import Portal.PackageListingFixtures

  alias Portal.Catalog.Browse
  alias Portal.Catalog.Ingestion

  defp ingest(name, run_id, systems, native \\ nil) do
    dir = Path.join(System.tmp_dir!(), "browse-filter-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0", "native_components" => native},
          "finished_at" => "2026-07-05T10:00:00Z",
          "systems" => systems
        },
        %{
          package: name,
          version: "1.0.0",
          run_id: run_id,
          image_digest: "sha256:x",
          files_dir: dir,
          log: "l"
        }
      )
  end

  defp names({entries, _count}), do: entries |> Enum.map(& &1.name) |> Enum.sort()

  defp no_filter, do: %{verdict: nil, kind: nil}

  defp seed do
    ingest("compat_c", "compat_c-1", %{"nerves_system_rpi4" => %{"status" => "pass"}}, %{
      "nif_language" => "c",
      "compatibility_basis" => "firmware"
    })

    ingest("issue_rust", "issue_rust-1", %{"nerves_system_rpi4" => %{"status" => "fail"}}, %{
      "nif_language" => "rust",
      "compatibility_basis" => "firmware"
    })

    ingest("assumed_pure", "assumed_pure-1", %{"host" => %{"status" => "pass"}}, %{
      "compatibility_basis" => "pure_elixir"
    })

    ingest(
      "assumed_registry",
      "assumed_registry-1",
      %{"registry_deps" => %{"status" => "pass"}},
      %{"compatibility_basis" => "registry_deps"}
    )

    ingest("kind_zig", "kind_zig-1", %{"nerves_system_rpi4" => %{"status" => "pass"}}, %{
      "nif_language" => "zig",
      "compatibility_basis" => "firmware"
    })

    ingest("kind_deps", "kind_deps-1", %{"nerves_system_rpi4" => %{"status" => "pass"}}, %{
      "compatibility_basis" => "firmware"
    })

    ingest("not_checked", "not_checked-1", %{"nerves_system_rpi4" => %{"status" => "skipped"}})
    package_fixture("no_run")
    request_fixture("queued_req")
  end

  describe "verdict filter" do
    setup do
      seed()
      :ok
    end

    test "compatible narrows to packages whose latest run passed outright" do
      assert names(Browse.page("", 0, 60, %{verdict: :compatible, kind: nil})) ==
               ["compat_c", "kind_deps", "kind_zig"]
    end

    test "issues narrows to packages whose latest run failed or errored" do
      assert names(Browse.page("", 0, 60, %{verdict: :issues, kind: nil})) == ["issue_rust"]
    end

    test "assumed narrows to pure-Elixir and registry-assessed packages" do
      assert names(Browse.page("", 0, 60, %{verdict: :assumed, kind: nil})) ==
               ["assumed_pure", "assumed_registry"]
    end

    test "an active verdict filter drops placeholders entirely" do
      {entries, count} = Browse.page("", 0, 60, %{verdict: :compatible, kind: nil})

      refute Enum.any?(entries, & &1.placeholder?)
      assert count == 3
    end

    test "no filter still returns every catalog row and every placeholder" do
      # 8 catalog packages (7 ingested + "no_run") plus 1 placeholder ("queued_req").
      assert {_entries, 9} = Browse.page("", 0, 60, no_filter())
    end
  end

  describe "kind filter" do
    setup do
      seed()
      :ok
    end

    test "c narrows to packages whose NIF language is C" do
      assert names(Browse.page("", 0, 60, %{verdict: nil, kind: :c})) == ["compat_c"]
    end

    test "rust narrows to packages whose NIF language is Rust" do
      assert names(Browse.page("", 0, 60, %{verdict: nil, kind: :rust})) == ["issue_rust"]
    end

    test "zig narrows to packages whose NIF language is Zig" do
      assert names(Browse.page("", 0, 60, %{verdict: nil, kind: :zig})) == ["kind_zig"]
    end

    test "native_deps narrows to firmware packages with no NIF language" do
      assert names(Browse.page("", 0, 60, %{verdict: nil, kind: :native_deps})) == ["kind_deps"]
    end

    test "pure narrows to pure-Elixir and registry-assessed packages" do
      assert names(Browse.page("", 0, 60, %{verdict: nil, kind: :pure})) ==
               ["assumed_pure", "assumed_registry"]
    end

    test "an active kind filter drops placeholders entirely" do
      {entries, count} = Browse.page("", 0, 60, %{verdict: nil, kind: :c})

      refute Enum.any?(entries, & &1.placeholder?)
      assert count == 1
    end
  end

  describe "combined filters" do
    setup do
      seed()
      :ok
    end

    test "verdict and kind intersect" do
      assert names(Browse.page("", 0, 60, %{verdict: :compatible, kind: :c})) == ["compat_c"]
      assert names(Browse.page("", 0, 60, %{verdict: :issues, kind: :c})) == []
      assert names(Browse.page("", 0, 60, %{verdict: :compatible, kind: :rust})) == []
    end

    test "search narrows within the filtered set" do
      assert names(Browse.page("compat", 0, 60, %{verdict: :compatible, kind: nil})) ==
               ["compat_c"]

      assert names(Browse.page("zzz_absent", 0, 60, %{verdict: :compatible, kind: nil})) == []
    end
  end
end
