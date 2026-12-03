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

  # A verdict chip's count must equal what clicking it returns (an empty
  # search, no kind filter). `Portal.Catalog.package_status_counts/0`'s
  # rollup, which the chips once read, has no notion of "assumed" and so
  # counted "assumed_pure" (a pure-Elixir package with a passing `host` row)
  # under `pass` even though the `:compatible` filter itself excludes it.
  describe "verdict_counts/0" do
    setup do
      seed()
      :ok
    end

    test "every verdict's count equals the length of that filter's own unsearched page" do
      counts = Browse.verdict_counts()

      for verdict <- [:compatible, :issues, :assumed] do
        {entries, page_count} = Browse.page("", 0, 1000, %{verdict: verdict, kind: nil})

        assert length(entries) == page_count
        assert Map.fetch!(counts, verdict) == page_count
      end

      {all_entries, all_count} = Browse.page("", 0, 1000, %{verdict: nil, kind: nil})
      assert length(all_entries) == all_count
      assert counts.all == all_count
    end

    test "an assumed package with a passing host row counts as assumed, not compatible" do
      counts = Browse.verdict_counts()

      # compat_c, kind_deps, kind_zig -- not assumed_pure/assumed_registry,
      # which both pass their pseudo-system ("host"/"registry_deps") but are
      # pure-Elixir/registry-assessed.
      assert counts.compatible == 3
      assert counts.issues == 1
      assert counts.assumed == 2
    end
  end

  # Every shape a package's latest run takes, with the verdict
  # `Portal.Catalog.Verdict` gives it. The row (the card's `verdict`), the
  # verdict filter it appears under and that chip's count must all agree.
  @shapes %{
    "shape_all_pass" => :compatible,
    "shape_pass_fail" => :issues,
    "shape_partial" => :issues,
    "shape_all_skipped" => :not_checked,
    "shape_error" => :issues,
    "shape_pure" => :assumed,
    "shape_registry" => :assumed,
    "nerves_system_shape" => :not_checked,
    "shape_no_run" => :none
  }

  defp seed_shapes do
    firmware = %{"compatibility_basis" => "firmware"}

    ingest(
      "shape_all_pass",
      "shape_all_pass-1",
      %{
        "host" => %{"status" => "pass"},
        "nerves_system_rpi4" => %{"status" => "pass"},
        "nerves_system_bbb" => %{"status" => "pass"}
      },
      firmware
    )

    ingest(
      "shape_pass_fail",
      "shape_pass_fail-1",
      %{
        "nerves_system_rpi4" => %{"status" => "pass"},
        "nerves_system_bbb" => %{"status" => "fail"}
      },
      firmware
    )

    ingest(
      "shape_partial",
      "shape_partial-1",
      %{
        "nerves_system_rpi4" => %{"status" => "pass"},
        "nerves_system_bbb" => %{"status" => "skipped"}
      },
      firmware
    )

    ingest(
      "shape_all_skipped",
      "shape_all_skipped-1",
      %{"nerves_system_rpi4" => %{"status" => "skipped"}},
      firmware
    )

    ingest(
      "shape_error",
      "shape_error-1",
      %{"host" => %{"status" => "pass"}, "nerves_system_rpi4" => %{"status" => "error"}},
      firmware
    )

    ingest("shape_pure", "shape_pure-1", %{"pure_elixir" => %{"status" => "pass"}}, %{
      "compatibility_basis" => "pure_elixir",
      "port_languages" => []
    })

    {:ok, _} = Portal.Catalog.RegistryAssessment.record("shape_registry", "1.0.0", nil)
    {:ok, _} = Portal.Catalog.ToolingSkip.record("nerves_system_shape", "1.0.0", nil)
    package_fixture("shape_no_run")
    request_fixture("shape_placeholder")
  end

  defp all_cards do
    {cards, count} = Browse.page("", 0, 1000, no_filter())
    assert length(cards) == count
    cards
  end

  describe "one verdict per package" do
    setup do
      seed_shapes()
      :ok
    end

    test "each shape's row carries the verdict Portal.Catalog.Verdict gives it" do
      verdicts =
        for card <- all_cards(), not card.placeholder?, into: %{}, do: {card.name, card.verdict}

      assert verdicts == @shapes
    end

    test "each verdict filter lists exactly the rows that show that verdict" do
      cards = all_cards()

      for verdict <- [:compatible, :issues, :assumed] do
        expected =
          cards
          |> Enum.filter(&(not &1.placeholder? and &1.verdict == verdict))
          |> Enum.map(& &1.name)
          |> Enum.sort()

        assert names(Browse.page("", 0, 1000, %{verdict: verdict, kind: nil})) == expected,
               "the #{verdict} filter and the #{verdict} rows disagree"
      end
    end

    test "a row under no verdict chip is not checked, has no result, or is a placeholder" do
      filtered =
        for verdict <- [:compatible, :issues, :assumed],
            name <- names(Browse.page("", 0, 1000, %{verdict: verdict, kind: nil})),
            do: name

      unfiltered = Enum.reject(all_cards(), &(&1.name in filtered))

      assert Enum.sort(Enum.map(unfiltered, & &1.name)) ==
               ["nerves_system_shape", "shape_all_skipped", "shape_no_run", "shape_placeholder"]

      assert Enum.all?(unfiltered, &(&1.placeholder? or &1.verdict in [:not_checked, :none]))
    end

    test "each chip count equals its filter's length" do
      counts = Browse.verdict_counts()

      for verdict <- [:compatible, :issues, :assumed] do
        {entries, count} = Browse.page("", 0, 1000, %{verdict: verdict, kind: nil})
        assert length(entries) == count
        assert Map.fetch!(counts, verdict) == count, "the #{verdict} chip miscounts"
      end

      assert counts.all == length(all_cards())
      assert counts == %{all: 10, compatible: 1, issues: 3, assumed: 2}
    end
  end

  # With the cache on, as in production: the filter reads the same cached
  # buckets the chip counts do, so a build landing between two reads moves
  # neither until the entry refreshes. The filter used to run its own
  # whole-catalog aggregate per request while the counts were cached, so the
  # two disagreed for up to a TTL.
  describe "with the cache on" do
    setup do
      original = Application.get_env(:portal, Portal.Catalog.Cache, [])
      Application.put_env(:portal, Portal.Catalog.Cache, ttl_ms: 60_000)
      Portal.Catalog.Cache.flush()

      on_exit(fn ->
        Application.put_env(:portal, Portal.Catalog.Cache, original)
        Portal.Catalog.Cache.flush()
      end)

      seed()
      :ok
    end

    test "the compatible filter and its count move together" do
      assert Browse.verdict_counts().compatible == 3
      assert {_entries, 3} = Browse.page("", 0, 60, %{verdict: :compatible, kind: nil})

      ingest("late_compat", "late_compat-1", %{"nerves_system_rpi4" => %{"status" => "pass"}}, %{
        "compatibility_basis" => "firmware"
      })

      assert Browse.verdict_counts().compatible == 3
      assert {_entries, 3} = Browse.page("", 0, 60, %{verdict: :compatible, kind: nil})

      Portal.Catalog.Cache.flush()

      assert Browse.verdict_counts().compatible == 4
      assert {_entries, 4} = Browse.page("", 0, 60, %{verdict: :compatible, kind: nil})
    end
  end
end
