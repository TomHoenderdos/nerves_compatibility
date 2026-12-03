defmodule Portal.Catalog.RecentResultsTest do
  use Portal.DataCase, async: false

  import Portal.PackageListingFixtures

  alias Portal.Catalog
  alias Portal.Catalog.Ingestion

  defp ingest(name, run_id, finished_at, systems, native \\ nil) do
    dir = Path.join(System.tmp_dir!(), "rr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, run} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => "1.0.0", "native_components" => native},
          "finished_at" => finished_at,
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

    run
  end

  test "orders the newest finished run first" do
    ingest("older", "older-1", "2026-07-01T10:00:00Z", %{
      "nerves_system_rpi0" => %{"status" => "pass"}
    })

    ingest("newer", "newer-1", "2026-07-02T10:00:00Z", %{
      "nerves_system_rpi0" => %{"status" => "pass"}
    })

    assert Enum.map(Catalog.recent_results(2), & &1.package) == ["newer", "older"]
  end

  test "stops at the given limit" do
    ingest("one", "one-1", "2026-07-01T10:00:00Z", %{"host" => %{"status" => "pass"}})
    ingest("two", "two-1", "2026-07-02T10:00:00Z", %{"host" => %{"status" => "pass"}})
    ingest("three", "three-1", "2026-07-03T10:00:00Z", %{"host" => %{"status" => "pass"}})

    assert Enum.map(Catalog.recent_results(1), & &1.package) == ["three"]
  end

  test "returns package, version and finished_at alongside the statuses" do
    ingest("named", "named-1", "2026-07-01T10:00:00Z", %{
      "nerves_system_rpi0" => %{"status" => "pass"}
    })

    assert [entry] = Catalog.recent_results(5)
    assert entry.package == "named"
    assert entry.version == "1.0.0"

    {:ok, expected, 0} = DateTime.from_iso8601("2026-07-01T10:00:00Z")
    assert entry.finished_at == %{expected | microsecond: {0, 6}}
  end

  # `BoardOrder.cells/1` takes a map keyed by `system_pkg` alone (or with an
  # `@version` suffix); `recent_results/1` always builds the bare form, so a
  # home-page row feeds straight into it without a version to strip.
  test "statuses are keyed by system_pkg alone, with no @version suffix" do
    ingest("plain", "plain-1", "2026-07-01T10:00:00Z", %{
      "nerves_system_rpi0" => %{"status" => "fail"},
      "host" => %{"status" => "pass"}
    })

    assert [entry] = Catalog.recent_results(5)

    assert entry.statuses == %{
             "nerves_system_rpi0" => "fail",
             "host" => "pass"
           }

    refute Enum.any?(Map.keys(entry.statuses), &String.contains?(&1, "@"))
  end

  # A partial (`scope: "targets"`) run only re-runs some systems; the rest
  # carry forward from the previous run (`carried_from_run_id`). The home
  # page's grid should show the same statuses the package page would for
  # this run, carried rows included -- the same rule `latest_system_results/1`
  # follows.
  test "carried-forward systems from a partial run are included" do
    ingest("carried", "carried-1", "2026-07-01T10:00:00Z", %{
      "host" => %{"status" => "pass"},
      "nerves_system_rpi4" => %{"status" => "pass"},
      "nerves_system_bbb" => %{"status" => "fail", "log_tail" => "boom"}
    })

    dir = Path.join(System.tmp_dir!(), "rr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _second} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => "carried", "version" => "1.0.0"},
          "finished_at" => "2026-07-02T10:00:00Z",
          "scope" => "targets",
          "systems" => %{"nerves_system_rpi4" => %{"status" => "pass"}}
        },
        %{
          package: "carried",
          version: "1.0.0",
          run_id: "carried-2",
          image_digest: "sha256:x",
          files_dir: dir,
          log: "l"
        }
      )

    assert [entry] = Catalog.recent_results(5)
    assert entry.package == "carried"

    assert entry.statuses == %{
             "host" => "pass",
             "nerves_system_rpi4" => "pass",
             "nerves_system_bbb" => "fail"
           }
  end

  # The home row renders an assessment (`pure_elixir`, `registry_deps`) or
  # Nerves tooling differently from a firmware build, and its verdict needs
  # the basis (`Portal.Catalog.Verdict`).
  test "carries the package's compatibility basis, nil when it has none" do
    ingest(
      "assessed",
      "assessed-1",
      "2026-07-02T10:00:00Z",
      %{"pure_elixir" => %{"status" => "pass"}},
      %{"compatibility_basis" => "pure_elixir", "port_languages" => []}
    )

    ingest("legacy", "legacy-1", "2026-07-01T10:00:00Z", %{"host" => %{"status" => "pass"}})

    assert [%{package: "assessed", basis: "pure_elixir"}, %{package: "legacy", basis: nil}] =
             Catalog.recent_results(5)
  end

  test "a package with no run is left out" do
    package_fixture("norun")

    ingest("hasrun", "hasrun-1", "2026-07-01T10:00:00Z", %{"host" => %{"status" => "pass"}})

    assert Enum.map(Catalog.recent_results(5), & &1.package) == ["hasrun"]
  end

  # `LatestRun` still picks an unfinished run as a package's "latest" (so
  # status counts see it), but it has no `finished_at` to order by, so a
  # recency list excludes it -- same as `recent_runs/2`.
  test "a package whose latest run has not finished is left out" do
    ingest("done", "done-1", "2026-07-01T10:00:00Z", %{"host" => %{"status" => "pass"}})
    ingest("open", "open-done", "2026-07-02T10:00:00Z", %{"host" => %{"status" => "pass"}})
    ingest("open", "open-open", nil, %{"host" => %{"status" => "fail"}})

    assert Enum.map(Catalog.recent_results(5), & &1.package) == ["done"]
  end

  test "an empty catalog returns no entries" do
    assert Catalog.recent_results(5) == []
  end
end
