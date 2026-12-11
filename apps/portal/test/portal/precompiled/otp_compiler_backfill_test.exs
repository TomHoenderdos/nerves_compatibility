defmodule Portal.Precompiled.OtpCompilerBackfillTest do
  @moduledoc """
  Review H2: rows made before `otp_compiler` existed get it from their
  image, by digest (an image's OTP is a fact of its content), so the builds
  they serve keep reaching the clients on their side of the floor.
  """
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures

  alias Portal.Catalog
  alias Portal.PinnedFixtures
  alias Portal.Precompiled.OtpCompilerBackfill, as: Backfill

  @old "sha256:" <> String.duplicate("a", 64)
  @other "sha256:" <> String.duplicate("b", 64)

  defp builds(name) do
    case Catalog.precompiled_manifest(name) do
      nil -> []
      %{"versions" => versions} -> versions |> Map.values() |> Enum.flat_map(& &1["builds"])
    end
  end

  defp name, do: "bf_#{System.unique_integer([:positive])}"

  defp toolchain(name, digest, opts \\ []) do
    tb = ingest_toolchain_build(name, "0.3.0", opts)
    set_digest!("catalog_toolchain_builds", tb.id, digest)
    tb
  end

  defp set_digest!(table, id, digest),
    do:
      Repo.query!("UPDATE #{table} SET image_digest = $2 WHERE id = $1", [
        Ecto.UUID.dump!(id),
        digest
      ])

  defp row(table, id) do
    %{rows: [[otp_compiler, run_id, own_run]]} =
      Repo.query!(
        "SELECT otp_compiler, otp_compiler_run_id, run_id FROM #{table} WHERE id = $1",
        [Ecto.UUID.dump!(id)]
      )

    {otp_compiler, run_id == own_run and run_id != nil}
  end

  test "a mapping is digests to releases of two to six parts; anything else is refused" do
    assert {:ok, %{@old => "28.5.0.2"}} = Backfill.mapping(%{@old => "28.5.0.2"})

    for bad <- [
          %{"sha256:abc" => "28.5.0.2"},
          %{@old => "28"},
          %{@old => "28.x"},
          %{@old => 28},
          [1, 2]
        ] do
      assert {:error, _} = Backfill.mapping(bad), inspect(bad)
    end
  end

  test "the digests still unresolved are listed, with their row counts" do
    name = name()
    toolchain(name, @old)

    assert {@old, %{toolchain_builds: 1}} =
             Enum.find(Backfill.unresolved(), &match?({@old, _}, &1))
  end

  test "fills a toolchain row of the digest, stamped with its own run, and the manifest serves it" do
    name = name()
    tb = toolchain(name, @old)
    other = toolchain(name(), @other)

    assert %{toolchain_builds: 1} = Backfill.plan(%{@old => "28.5.0.2"})
    assert row("catalog_toolchain_builds", tb.id) == {nil, false}

    assert {:ok, %{toolchain_builds: 1}} = Backfill.apply(%{@old => "28.5.0.2"})
    assert row("catalog_toolchain_builds", tb.id) == {"28.5.0.2", true}
    assert row("catalog_toolchain_builds", other.id) == {nil, false}
    assert [%{"build" => %{"otp_compiler" => "28.5.0.2"}}] = builds(name)

    # Idempotent: nothing more to do, and a filled row is never overwritten.
    assert {:ok, %{toolchain_builds: 0}} = Backfill.apply(%{@old => "28.5.0.2"})
    assert {:ok, %{toolchain_builds: 0}} = Backfill.apply(%{@old => "28.5.0.3"})
    assert row("catalog_toolchain_builds", tb.id) == {"28.5.0.2", true}
  end

  test "never fills a release of another major than the row's" do
    name = name()
    tb = toolchain(name, @old)
    assert {:ok, %{toolchain_builds: 0}} = Backfill.apply(%{@old => "29.2"})
    assert row("catalog_toolchain_builds", tb.id) == {nil, false}
  end

  test "fills an earlier build by its own digest" do
    name = name()
    lock = fn v -> %{"certifi" => %{"version" => v, "checksum" => "c-#{v}"}} end
    old = ingest_toolchain_build(name, "0.4.0", deps_lock: lock.("2.18.0"))
    # The earlier build keeps the digest its row had when it was replaced.
    set_digest!("catalog_toolchain_builds", old.id, @old)
    tb = ingest_toolchain_build(name, "0.4.0", deps_lock: lock.("2.19.0"), otp_full: "28.5.0.10")
    assert [%{"otp_compiler" => nil, "image_digest" => @old}] = tb.earlier_builds

    assert {:ok, %{earlier_builds: 1}} = Backfill.apply(%{@old => "28.5.0.2"})

    [entry] = Ash.get!(Portal.Catalog.ToolchainBuild, tb.id, domain: Catalog).earlier_builds
    assert entry["otp_compiler"] == "28.5.0.2"
    assert entry["otp_compiler_run_id"] == entry["run_id"]
    # The row's own value stays its own.
    assert row("catalog_toolchain_builds", tb.id) == {"28.5.0.10", true}

    assert builds(name) |> Enum.map(& &1["build"]["otp_compiler"]) |> Enum.sort() ==
             ["28.5.0.10", "28.5.0.2"]

    assert {:ok, %{earlier_builds: 0}} = Backfill.apply(%{@old => "28.5.0.2"})
  end

  test "fills a pinned row and a run's toolchain map" do
    name = PinnedFixtures.unique()
    {:ok, pinned} = PinnedFixtures.ingest(name, PinnedFixtures.pins(name))
    set_digest!("catalog_pinned_builds", pinned.id, @old)

    run = keyed_run("bfrun_#{System.unique_integer([:positive])}")
    Repo.query!("UPDATE catalog_runs SET image_digest = $2 WHERE run_id = $1", [run, @old])

    assert {:ok, counts} = Backfill.apply(%{@old => "28.5.0.2"})
    assert counts.pinned_builds == 1
    assert row("catalog_pinned_builds", pinned.id) == {"28.5.0.2", true}

    # The fixture run is OTP 26: no release of 28 is written into it.
    assert counts.runs == 0

    Repo.query!(
      "UPDATE catalog_runs SET toolchain = jsonb_set(toolchain, '{erlang}', '\"28\"') WHERE run_id = $1",
      [run]
    )

    assert {:ok, %{runs: 1}} = Backfill.apply(%{@old => "28.5.0.2"})

    %{rows: [[otp_full]]} =
      Repo.query!("SELECT toolchain->>'otp_full' FROM catalog_runs WHERE run_id = $1", [run])

    assert otp_full == "28.5.0.2"
    assert {:ok, %{runs: 0}} = Backfill.apply(%{@old => "28.5.0.3"})
  end

  test "a run's own toolchain.otp_full names its digest's release" do
    run = keyed_run("bfrun_#{System.unique_integer([:positive])}", "26.2.5")
    Repo.query!("UPDATE catalog_runs SET image_digest = $2 WHERE run_id = $1", [run, @other])
    assert Backfill.from_runs()[@other] == "26.2.5"
  end

  describe "several sources (the image-history table, review of 2026-12-11)" do
    defp file!(map) do
      path = Path.join(System.tmp_dir!(), "otpc-#{System.unique_integer([:positive])}.json")
      File.write!(path, JSON.encode!(map))
      on_exit(fn -> File.rm(path) end)
      path
    end

    test "a history entry carries its evidence beside the release" do
      entry = %{"release" => "28.5.0.2", "evidence" => %{"base" => "hexpm/elixir:x"}}
      assert {:ok, %{@old => "28.5.0.2"}} = Backfill.mapping(%{@old => entry})
      assert {:error, _} = Backfill.mapping(%{@old => %{"evidence" => %{}}})
      assert {:error, _} = Backfill.mapping(%{@old => %{"release" => "28"}})
    end

    test "every file is read, and each fills its own digests" do
      name = name()
      a = toolchain(name, @old)
      b = toolchain(name(), @other)

      assert {:ok, %{toolchain_builds: 2}} =
               Backfill.run(
                 [file!(%{@old => "28.5.0.2"}), file!(%{@other => %{"release" => "28.5.0.3"}})],
                 apply: true
               )

      assert row("catalog_toolchain_builds", a.id) == {"28.5.0.2", true}
      assert row("catalog_toolchain_builds", b.id) == {"28.5.0.3", true}
    end

    # Two sources that name one digest with two releases prove neither: the
    # digest stays unknown, never the last file's.
    test "a digest two sources disagree on is left unknown" do
      name = name()
      tb = toolchain(name, @old)
      files = [file!(%{@old => "28.5.0.2"}), file!(%{@old => "28.5.0.10"})]
      assert {:ok, %{toolchain_builds: 0}} = Backfill.run(files, apply: true)
      assert row("catalog_toolchain_builds", tb.id) == {nil, false}
      assert {:ok, %{}, [@old]} = Backfill.merge([%{@old => "28.5.0.2"}, %{@old => "28.5.0.10"}])

      assert {:ok, %{@old => "28.5.0.2"}, []} =
               Backfill.merge([%{@old => "28.5.0.2"}, %{@old => "28.5.0.2"}])
    end

    test "a file that disagrees with what a build recorded loses to neither: unknown" do
      recorded = keyed_run("bfrun_#{System.unique_integer([:positive])}", "28.5.0.2")
      Repo.query!("UPDATE catalog_runs SET image_digest = $2 WHERE run_id = $1", [recorded, @old])
      name = name()
      tb = toolchain(name, @old)

      assert {:ok, %{toolchain_builds: 0}} =
               Backfill.run(file!(%{@old => "28.5.0.10"}), apply: true)

      assert row("catalog_toolchain_builds", tb.id) == {nil, false}
    end

    # A host-native build records its own VM's release (`otp_full`): the
    # image its digest names.
    test "a host-native build's otp_full names its digest's release" do
      tb = ingest_toolchain_build(name(), "0.1.0")

      Repo.query!(
        """
        INSERT INTO catalog_host_native_builds
          (package_id, version, toolchain, triple, builder_version, status, otp, otp_full,
           image_digest, run_id, inserted_at, updated_at)
        VALUES ($1, '1.0.0', '1.20/29', 'x86_64-linux-gnu', 2, 'pass', '29', '29.1.2', $2,
                'hn-run', now(), now())
        """,
        [Ecto.UUID.dump!(tb.package_id), @other]
      )

      assert Backfill.from_runs()[@other] == "29.1.2"
    end
  end

  defp keyed_run(name, otp_full \\ nil) do
    "../../support/fixtures/result.json"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
    |> put_in(["package", "name"], name)
    |> Map.put("run_id", "#{name}-run")
    |> then(&if(otp_full, do: put_in(&1, ["toolchain", "otp_full"], otp_full), else: &1))
    |> ingest_with_artifact()

    "#{name}-run"
  end
end
