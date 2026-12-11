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

  defp rollback_path do
    path = Path.join(System.tmp_dir!(), "otpc-rb-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    path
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
                 apply: true,
                 rollback: rollback_path()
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

      assert {:ok, %{toolchain_builds: 0}} =
               Backfill.run(files, apply: true, rollback: rollback_path())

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
               Backfill.run(file!(%{@old => "28.5.0.10"}), apply: true, rollback: rollback_path())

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

  describe "fix round 1 (Fable review)" do
    defp hn!(package_id, digest, status, otp_full, run) do
      Repo.query!(
        """
        INSERT INTO catalog_host_native_builds
          (package_id, version, toolchain, triple, builder_version, status, otp, otp_full,
           image_digest, run_id, inserted_at, updated_at)
        VALUES ($1, $5, '1.20/29', 'x86_64-linux-gnu', 2, $3, '29', $4, $2, $5, now(), now())
        """,
        [Ecto.UUID.dump!(package_id), digest, status, otp_full, run]
      )
    end

    defp tmp_path(ext) do
      path = Path.join(System.tmp_dir!(), "otpc-#{System.unique_integer([:positive])}#{ext}")
      on_exit(fn -> File.rm(path) end)
      path
    end

    defp json_file!(map) do
      path = tmp_path(".json")
      File.write!(path, JSON.encode!(map))
      path
    end

    # M1: a failed or errored host-native row keeps the otp_full of the
    # build it replaced (the worker's own row write names neither), so it
    # does not say which image's release that is. Only the ingest writes a
    # pass or a skip, with every field of one run.
    test "host-native rows count only when the ingest wrote them: a pass or a skip" do
      tb = ingest_toolchain_build(name(), "0.1.0")
      hn!(tb.package_id, @old, "pass", "29.1.2", "1.0.1")
      hn!(tb.package_id, @other, "skipped", "29.1.3", "1.0.2")
      third = "sha256:" <> String.duplicate("c", 64)
      fourth = "sha256:" <> String.duplicate("d", 64)
      hn!(tb.package_id, third, "error", "29.1.2", "1.0.3")
      hn!(tb.package_id, fourth, "fail", "29.1.2", "1.0.4")

      recorded = Backfill.from_runs()
      assert recorded[@old] == "29.1.2" and recorded[@other] == "29.1.3"
      refute Map.has_key?(recorded, third)
      refute Map.has_key?(recorded, fourth)
    end

    # M1, L2: what the recorded rows add beyond the files, and every digest
    # they name with two releases, are printed; such a digest is a conflict,
    # so a file's value for it is not applied either.
    test "recorded digests beyond the files and recorded conflicts are printed and block" do
      tb = ingest_toolchain_build(name(), "0.1.0")
      hn!(tb.package_id, @other, "pass", "29.1.2", "1.0.1")
      hn!(tb.package_id, @other, "pass", "29.1.3", "1.0.2")
      extra = "sha256:" <> String.duplicate("e", 64)
      hn!(tb.package_id, extra, "pass", "29.1.2", "1.0.3")

      assert {:ok, %{^extra => "29.1.2"}, [@other]} = Backfill.recorded()

      row = toolchain(name(), @other)

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:ok, %{toolchain_builds: 0}} =
                   Backfill.run(json_file!(%{@other => "28.5.0.2"}),
                     apply: true,
                     rollback: tmp_path(".json")
                   )
        end)

      assert output =~ "conflict #{@other}"
      assert output =~ "recorded, not in the files: #{extra} 29.1.2"
      assert row("catalog_toolchain_builds", row.id) == {nil, false}
    end

    # L6: the plan counts exactly the rows the fill writes.
    test "a row without a run id is neither planned nor filled" do
      tb = toolchain(name(), @old)

      Repo.query!("UPDATE catalog_toolchain_builds SET run_id = NULL WHERE id = $1", [
        Ecto.UUID.dump!(tb.id)
      ])

      assert %{toolchain_builds: 0} = Backfill.plan(%{@old => "28.5.0.2"})
      assert {:ok, %{toolchain_builds: 0}} = Backfill.apply(%{@old => "28.5.0.2"})

      # An earlier build without a run id, stamped by another: neither.
      entry = %{
        "image_digest" => @old,
        "otp" => "28",
        "run_id" => nil,
        "otp_compiler_run_id" => "elsewhere",
        "deps_lock" => %{}
      }

      Repo.query!("UPDATE catalog_toolchain_builds SET earlier_builds = $2 WHERE id = $1", [
        Ecto.UUID.dump!(tb.id),
        [entry]
      ])

      assert %{earlier_builds: 0} = Backfill.plan(%{@old => "28.5.0.2"})
      assert {:ok, %{earlier_builds: 0}} = Backfill.apply(%{@old => "28.5.0.2"})
    end

    # L5: small batches, each its own transaction; a rerun goes on.
    test "fills in batches of the given size" do
      rows = for _ <- 1..3, do: toolchain(name(), @old)
      assert {:ok, %{toolchain_builds: 3}} = Backfill.apply(%{@old => "28.5.0.2"}, batch: 1)
      for tb <- rows, do: assert(row("catalog_toolchain_builds", tb.id) == {"28.5.0.2", true})
    end

    # M2: the earlier builds are read under the row lock the write needs.
    test "earlier builds are read FOR UPDATE" do
      assert Backfill.earlier_rows_sql() =~ ~r/FOR UPDATE OF t/
    end

    # L3: every write is recorded, and the record undoes exactly those.
    test "an applied run writes a rollback file that undoes only its own writes" do
      lock = fn v -> %{"certifi" => %{"version" => v, "checksum" => "c-#{v}"}} end
      n = name()
      old = ingest_toolchain_build(n, "0.4.0", deps_lock: lock.("2.18.0"))
      set_digest!("catalog_toolchain_builds", old.id, @old)
      tb = ingest_toolchain_build(n, "0.4.0", deps_lock: lock.("2.19.0"))
      set_digest!("catalog_toolchain_builds", tb.id, @old)
      other = toolchain(name(), @old)
      rollback = tmp_path(".json")

      ExUnit.CaptureIO.capture_io(fn ->
        assert {:ok, %{toolchain_builds: 2, earlier_builds: 1}} =
                 Backfill.run(json_file!(%{@old => "28.5.0.2"}), apply: true, rollback: rollback)
      end)

      ids =
        for line <- record_lines(rollback),
            line["digest"] == @old and line["kind"] == "toolchain_builds",
            [id, _run] <- line["rows"],
            do: id

      assert Enum.sort(ids) == Enum.sort([tb.id, other.id])

      # A rebuild since records its own value under a new run: kept.
      Repo.query!(
        "UPDATE catalog_toolchain_builds SET run_id = 'rebuilt', otp_compiler_run_id = 'rebuilt' WHERE id = $1",
        [Ecto.UUID.dump!(other.id)]
      )

      assert {:ok, %{toolchain_builds: 1, earlier_builds: 1}} = Backfill.rollback(rollback)
      assert row("catalog_toolchain_builds", tb.id) == {nil, false}
      assert row("catalog_toolchain_builds", other.id) == {"28.5.0.2", true}

      [entry] = Ash.get!(Portal.Catalog.ToolchainBuild, tb.id, domain: Catalog).earlier_builds
      assert entry["otp_compiler"] == nil and entry["otp_compiler_run_id"] == nil
    end

    test "an applied run without a rollback path refuses" do
      assert {:error, msg} = Backfill.run(json_file!(%{@old => "28.5.0.2"}), apply: true)
      assert msg =~ "rollback"
    end
  end

  defp record_lines(path) do
    path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  describe "fix round 2 (Fable re-review)" do
    defp rb_path do
      path = Path.join(System.tmp_dir!(), "otpc-rb2-#{System.unique_integer([:positive])}.jsonl")
      on_exit(fn -> File.rm(path) end)
      path
    end

    defp history!(map) do
      path = Path.join(System.tmp_dir!(), "otpc-h2-#{System.unique_integer([:positive])}.json")
      File.write!(path, JSON.encode!(map))
      on_exit(fn -> File.rm(path) end)
      path
    end

    # R1: every committed batch is in the record before the next one runs,
    # so a run that stops part-way leaves a record of what it wrote.
    test "the record holds every committed batch, also of a run that stops part-way" do
      a = for _ <- 1..2, do: toolchain(name(), @old)
      b = toolchain(name(), @other)

      # The second digest's write fails.
      Repo.query!("""
      CREATE FUNCTION otpc_fail() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.image_digest = '#{@other}' AND NEW.otp_compiler IS NOT NULL THEN
          RAISE EXCEPTION 'otpc test failure';
        END IF;
        RETURN NEW;
      END $$
      """)

      Repo.query!(
        "CREATE TRIGGER otpc_fail BEFORE UPDATE ON catalog_toolchain_builds FOR EACH ROW EXECUTE FUNCTION otpc_fail()"
      )

      rollback = rb_path()
      file = history!(%{@old => "28.5.0.2", @other => "28.5.0.2"})

      ExUnit.CaptureIO.capture_io(fn ->
        assert_raise Postgrex.Error, fn ->
          Backfill.run(file, apply: true, rollback: rollback, batch: 1)
        end
      end)

      lines = record_lines(rollback)
      written = for l <- lines, l["kind"] == "toolchain_builds", [id, _] <- l["rows"], do: id
      assert Enum.sort(written) == Enum.sort(Enum.map(a, & &1.id))
      assert Enum.count(lines, &(&1["kind"] == "toolchain_builds")) == 2
      assert row("catalog_toolchain_builds", b.id) == {nil, false}

      assert {:ok, %{toolchain_builds: 2}} = Backfill.rollback(rollback)
      for tb <- a, do: assert(row("catalog_toolchain_builds", tb.id) == {nil, false})
    end

    # CI run 48789596358: with a nested-loop plan the LIMIT subquery is
    # scanned again per row, and one batch wrote every row of the digest.
    test "a batch never writes more rows than batch:, whatever plan Postgres picks" do
      a = for _ <- 1..3, do: toolchain(name(), @old)

      for setting <-
            ~w(enable_hashjoin enable_mergejoin enable_material enable_indexscan enable_bitmapscan enable_sort enable_hashagg),
          do: Repo.query!("SET LOCAL #{setting} = off")

      rollback = rb_path()

      ExUnit.CaptureIO.capture_io(fn ->
        assert {:ok, %{toolchain_builds: 3}} =
                 Backfill.run(history!(%{@old => "28.5.0.2"}),
                   apply: true,
                   rollback: rollback,
                   batch: 1
                 )
      end)

      lines = Enum.filter(record_lines(rollback), &(&1["kind"] == "toolchain_builds"))
      assert Enum.map(lines, &length(&1["rows"])) == [1, 1, 1]

      assert Enum.sort(for l <- lines, [id, _] <- l["rows"], do: id) ==
               Enum.sort(Enum.map(a, & &1.id))
    end

    test "a rollback path that cannot be written refuses before any write" do
      tb = toolchain(name(), @old)

      path =
        Path.join([
          System.tmp_dir!(),
          "otpc-missing-#{System.unique_integer([:positive])}",
          "r.jsonl"
        ])

      assert {:error, msg} =
               Backfill.run(history!(%{@old => "28.5.0.2"}), apply: true, rollback: path)

      assert msg =~ "rollback"
      assert row("catalog_toolchain_builds", tb.id) == {nil, false}
    end

    # R3: a second apply never replaces the record of the first.
    test "a rollback path that already exists is refused" do
      tb = toolchain(name(), @old)
      path = rb_path()
      File.write!(path, "earlier record\n")

      assert {:error, msg} =
               Backfill.run(history!(%{@old => "28.5.0.2"}), apply: true, rollback: path)

      assert msg =~ "exists"
      assert File.read!(path) == "earlier record\n"
      assert row("catalog_toolchain_builds", tb.id) == {nil, false}
    end

    # R6
    test "a batch below 1 is refused" do
      for batch <- [0, -1, 1.5, "10"] do
        assert {:error, msg} = Backfill.apply(%{@old => "28.5.0.2"}, batch: batch)
        assert msg =~ "batch"

        assert {:error, _} =
                 Backfill.run(history!(%{@old => "28.5.0.2"}),
                   apply: true,
                   rollback: rb_path(),
                   batch: batch
                 )
      end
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
