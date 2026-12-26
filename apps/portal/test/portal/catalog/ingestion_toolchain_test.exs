defmodule Portal.Catalog.IngestionToolchainTest do
  use Portal.DataCase, async: false

  require Ash.Query

  alias Portal.ArtifactStore
  alias Portal.Catalog.{Artifact, ArtifactMembership, Ingestion, Package, Run, ToolchainBuild}
  alias Portal.Workers.Ingest

  @domain Portal.Catalog

  # Stands in for Portal.Builder in the worker test: replays the build the
  # test put in the process dictionary instead of reading a scratch dir. The
  # worker cleans up through Portal.Builder itself, on a path that is not there.
  defmodule StubBuilder do
    def load_run(_run_id) do
      case Process.get(:toolchain_stub_build) do
        nil -> {:error, :missing_result_json}
        build -> {:ok, build}
      end
    end
  end

  defp blob(content), do: {:crypto.hash(:sha256, content) |> Base.encode16(case: :lower), content}

  defp files_dir_with(blobs) do
    dir = Path.join(System.tmp_dir!(), "toolchain-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Enum.each(blobs, fn {sha, content} -> File.write!(Path.join(dir, sha), content) end)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp entry(path, {sha, content}),
    do: %{"path" => path, "sha256" => sha, "size" => byte_size(content), "mode" => 33_188}

  # The release as Hex serves it: an outer tar around contents.tar.gz with
  # the build's priv file, which the host checks the build against at ingest
  # (Portal.Catalog.ToolchainPriv). Put where Portal.Test.FakeHexDeps answers
  # from, for the ingest and the inline job alike; returns its outer checksum.
  defp hex_release!({_sha, priv}) do
    contents = in_memory_tar([{~c"priv/data.txt", priv}], [:compressed])

    outer =
      in_memory_tar([
        {~c"VERSION", "3"},
        {~c"CHECKSUM", String.duplicate("0", 64)},
        {~c"metadata.config", ~s({<<"name">>,<<"x">>}.\n)},
        {~c"contents.tar.gz", contents}
      ])

    checksum = :crypto.hash(:sha256, outer) |> Base.encode16(case: :lower)
    Process.put({Portal.Test.FakeHexDeps, :tarball}, {:ok, outer})
    Process.put({Portal.Test.FakeHexDeps, :outer_checksum}, {:ok, checksum})
    checksum
  end

  defp in_memory_tar(entries, options \\ []) do
    path = Path.join(System.tmp_dir!(), "hex-release-#{System.unique_integer([:positive])}.tar")
    on_exit(fn -> File.rm(path) end)
    :ok = :erl_tar.create(String.to_charlist(path), entries, options)
    File.read!(path)
  end

  defp pass_result(name, beam, priv) do
    checksum = hex_release!(priv)

    %{
      "run_id" => "ignored",
      "scope" => "toolchain",
      "finished_at" => "2026-10-24T10:00:00Z",
      "package" => %{"name" => name, "version" => "1.4.4", "description" => "JSON"},
      "systems" => %{},
      "deps_lock" => %{"decimal" => %{"version" => "2.1.1", "checksum" => "abc"}},
      "package_checksum" => checksum,
      "toolchain_build" => %{
        "status" => "pass",
        "reason" => nil,
        "elixir" => "1.19.1",
        "otp" => "28",
        "deps_lock" => %{"decimal" => %{"version" => "2.1.1", "checksum" => "abc"}},
        "package_checksum" => checksum,
        "compile_env" => [%{"app" => name, "path" => ["k"], "value" => "g2o"}],
        "file_manifest" => %{
          "ebin" => [entry("ebin/#{name}.beam", beam)],
          "priv" => [entry("priv/data.txt", priv)]
        }
      }
    }
  end

  defp skipped_result(name) do
    %{
      "scope" => "toolchain",
      "finished_at" => "2026-10-24T11:00:00Z",
      "package" => %{"name" => name, "version" => "1.4.4"},
      "systems" => %{},
      "toolchain_build" => %{
        "status" => "skipped",
        "reason" => "os-specific source",
        "elixir" => "1.19.1",
        "otp" => "28",
        "deps_lock" => %{},
        "package_checksum" => "outer",
        "compile_env" => [],
        "file_manifest" => nil
      }
    }
  end

  defp opts(name, files_dir, run_id \\ "tc-#{System.unique_integer([:positive])}") do
    %{
      package: name,
      version: "1.4.4",
      run_id: run_id,
      image_digest: "sha256:toolchain",
      files_dir: files_dir,
      output_dir: files_dir,
      toolchain: "1.19/28",
      builder_version: 1
    }
  end

  defp memberships(tb) do
    ArtifactMembership
    |> Ash.Query.filter(toolchain_build_id == ^tb.id)
    |> Ash.read!(domain: @domain)
  end

  defp existing_package!(name) do
    last_run_at = ~U[2026-10-01 09:00:00Z]

    Package
    |> Ash.Changeset.for_create(:upsert, %{
      name: name,
      description: "an existing package",
      latest_version: "1.4.3",
      last_run_at: last_run_at
    })
    |> Ash.create!(domain: @domain)
  end

  # Random as well as unique: blobs are named after the package, and the
  # artifact store outlives the test run, so a name reused by a later run would
  # find its "unstaged" blob already stored.
  defp unique_name,
    do:
      "tcpkg_#{System.unique_integer([:positive])}_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"

  test "a passing build stores one row, its files and their memberships, and no run" do
    name = unique_name()
    pkg = existing_package!(name)
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")
    runs_before = Ash.count!(Run, domain: @domain)

    assert {:ok, %ToolchainBuild{} = tb} =
             Ingestion.ingest_toolchain(
               pass_result(name, beam, priv),
               opts(name, files_dir_with([beam, priv]))
             )

    assert tb.package_id == pkg.id
    assert tb.status == :pass
    assert tb.version == "1.4.4"
    assert tb.toolchain == "1.19/28"
    assert tb.builder_version == 1
    assert tb.elixir == "1.19.1" and tb.otp == "28"
    assert tb.image_digest == "sha256:toolchain"
    assert tb.deps_lock == %{"decimal" => %{"version" => "2.1.1", "checksum" => "abc"}}
    assert {:ok, tb.package_checksum} == Process.get({Portal.Test.FakeHexDeps, :outer_checksum})
    assert tb.compile_env == [%{"app" => name, "path" => ["k"], "value" => "g2o"}]
    assert %{"ebin" => [_], "priv" => [_]} = tb.file_manifest
    assert tb.finished_at == ~U[2026-10-24 10:00:00.000000Z]

    shas = Enum.sort([elem(beam, 0), elem(priv, 0)])
    assert shas == tb |> memberships() |> Enum.map(& &1.sha256) |> Enum.sort()

    for sha <- shas do
      assert File.exists?(ArtifactStore.blob_path(sha))

      assert Artifact
             |> Ash.Query.filter(sha256 == ^sha)
             |> Ash.exists?(domain: @domain)
    end

    assert Ash.count!(Run, domain: @domain) == runs_before
    stored = Ash.get!(Package, pkg.id, domain: @domain)
    assert stored.last_run_at == pkg.last_run_at
    assert stored.description == "an existing package"
    assert stored.latest_version == "1.4.3"
  end

  # hpack_erl, whose application is hpack: the worker builds it as `hpack`
  # (`ebin/hpack.app`), names the Hex package in `package.name` and the
  # application in `package.app`, and archives the files from
  # `_build/host/lib/hpack`. The row is the Hex package's, with every file.
  test "a pass of a package whose application has another name stores every file" do
    name = unique_name()
    pkg = existing_package!(name)
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")
    app_file = blob("app-#{name}")

    result =
      pass_result(name, beam, priv)
      |> put_in(["package", "app"], name <> "_app")
      |> update_in(
        ["toolchain_build", "file_manifest", "ebin"],
        &(&1 ++ [entry("ebin/#{name}_app.app", app_file)])
      )

    assert {:ok, %ToolchainBuild{status: :pass} = tb} =
             Ingestion.ingest_toolchain(
               result,
               opts(name, files_dir_with([beam, priv, app_file]))
             )

    assert tb.package_id == pkg.id

    assert Enum.sort([elem(beam, 0), elem(priv, 0), elem(app_file, 0)]) ==
             tb |> memberships() |> Enum.map(& &1.sha256) |> Enum.sort()
  end

  # S4 phase 2: a relocated pass is stored with its files and its record,
  # marked with its run (`Portal.Catalog.RelocationMark`); the manifest
  # lists it under `relocated` only (`Portal.Precompiled.Relocated`).
  # As the worker writes a relocated pass: its files under
  # `relocated_file_manifest`, `file_manifest` nil.
  defp relocated_result(name, beam, priv, record, app \\ nil) do
    result = pass_result(name, beam, priv)
    app = app || reloc_app(name)

    manifest =
      Map.update!(
        result["toolchain_build"]["file_manifest"],
        "ebin",
        &(&1 ++ [entry("ebin/#{name}.app", app)])
      )

    result
    |> put_in(["toolchain_build", "relocation"], record)
    |> put_in(["toolchain_build", "relocated_file_manifest"], manifest)
    |> put_in(["toolchain_build", "file_manifest"], nil)
    |> put_in(["toolchain_build", "compile_observations"], %{
      "trace_stats" => %{"relocate" => "relocated"}
    })
  end

  defp record(name), do: Portal.Test.RelocationFixtures.record(name)

  # A real beam compiled from the package's dir under the worker's first
  # deps path, and its `.app`: what the ingest's source check reads.
  defp reloc_beam(name, deps \\ nil) do
    blob(
      if deps,
        do: Portal.Test.RelocationFixtures.beam(name, deps),
        else: Portal.Test.RelocationFixtures.beam(name)
    )
  end

  defp reloc_app(name), do: blob(Portal.Test.RelocationFixtures.app(name))

  test "a relocated pass is stored with its record, its files under relocated_file_manifest only" do
    name = unique_name()
    beam = reloc_beam(name)
    priv = blob("priv-#{name}")
    run_id = "tc-reloc-#{System.unique_integer([:positive])}"

    assert {:ok, %ToolchainBuild{} = tb} =
             Ingestion.ingest_toolchain(
               relocated_result(name, beam, priv, record(name)),
               opts(name, files_dir_with([beam, priv, reloc_app(name)]), run_id)
             )

    assert tb.status == :pass
    assert tb.relocation == record(name)
    assert tb.relocation_run_id == tb.run_id
    assert tb.file_manifest == nil
    assert %{"ebin" => [_, _], "priv" => [_]} = tb.relocated_file_manifest
    assert length(memberships(tb)) == 3
  end

  # A build slot followed by an app of the closure, the package's own or
  # one in its lock, and Mix's layout in it, is taken.
  test "a build path under an app of the build's closure is taken" do
    name = unique_name()
    beam = reloc_beam(name)
    priv = blob("priv-#{name}")

    for app <- [name, "decimal"] do
      record =
        put_in(record(name), ["files", Access.at(0), "occurrences", Access.at(0), "parts"], [
          "",
          "build",
          "/lib/#{app}/priv"
        ])

      assert {:ok, %ToolchainBuild{status: :pass}} =
               Ingestion.ingest_toolchain(
                 relocated_result(name, beam, priv, record),
                 opts(name, files_dir_with([beam, priv, reloc_app(name)]))
               )
    end
  end

  # The umbrella re-review's Q1: a dependent that passed because a
  # dependency was held carries the record with no file to rewrite, and is
  # stored as a relocated build: its files under relocated_file_manifest,
  # marked, so it is gated, counted and revoked as one.
  test "a dependent's pass with an empty record is stored as a relocated build" do
    name = unique_name()
    beam = reloc_beam(name)
    priv = blob("priv-#{name}")

    result =
      name
      |> relocated_result(beam, priv, Portal.Test.RelocationFixtures.dependent_record())
      |> put_in(["toolchain_build", "compile_observations"], %{
        "trace_stats" => %{"relocate" => "dependencies"}
      })

    assert {:ok, %ToolchainBuild{} = tb} =
             Ingestion.ingest_toolchain(
               result,
               opts(name, files_dir_with([beam, priv, reloc_app(name)]))
             )

    assert tb.status == :pass
    assert tb.relocation["files"] == []
    assert tb.relocation_run_id == tb.run_id
    assert tb.file_manifest == nil
    assert %{"ebin" => [_, _]} = tb.relocated_file_manifest
  end

  # The client re-review's R7: every client 0.9.0 refuses a beam that was
  # not compiled from its package's dir under the record's deps path, so
  # the host does not list one.
  test "a relocated pass whose beams were compiled elsewhere, or with no .app, stores a fail" do
    name = unique_name()
    priv = blob("priv-#{name}")
    elsewhere = reloc_beam(name, "/elsewhere/deps")
    other_app = reloc_beam("other_app")
    app = reloc_app(name)

    no_app =
      name
      |> relocated_result(reloc_beam(name), priv, record(name))
      |> update_in(
        ["toolchain_build", "relocated_file_manifest", "ebin"],
        &Enum.reject(&1, fn e -> String.ends_with?(e["path"], ".app") end)
      )

    for {result, blobs, why} <- [
          {relocated_result(name, elsewhere, priv, record(name)), [elsewhere, priv, app],
           "not compiled from"},
          {relocated_result(name, other_app, priv, record(name)), [other_app, priv, app],
           "not compiled from"},
          {no_app, [priv], ".app"}
        ] do
      assert {:ok, %ToolchainBuild{} = tb} =
               Ingestion.ingest_toolchain(result, opts(name, files_dir_with(blobs)))

      assert tb.status == :fail
      assert tb.reason =~ "relocation refused on the host: "
      assert tb.reason =~ why
      assert tb.relocated_file_manifest == nil
      assert tb.relocation == nil
      assert memberships(tb) == []
    end
  end

  # The umbrella review's B3: main cda77d24 (a release before S4) reads a
  # toolchain row's files from `file_manifest` alone, in its listing
  # (`toolchain_files/3` of nil is nil) and in its files route (this
  # predicate, copied from cda77d24's `in_own_manifest`). A relocated row
  # gives it nothing to serve.
  test "a release before S4 finds nothing to serve in a relocated row" do
    name = unique_name()
    beam = reloc_beam(name)
    priv = blob("priv-#{name}")

    {:ok, tb} =
      Ingestion.ingest_toolchain(
        relocated_result(name, beam, priv, record(name)),
        opts(name, files_dir_with([beam, priv, reloc_app(name)]))
      )

    assert tb.status == :pass

    main_served = """
    SELECT 1 FROM catalog_toolchain_builds t
    WHERE t.id = $1 AND t.status = 'pass' AND t.revoked_at IS NULL
      AND (t.file_manifest @> jsonb_build_object('ebin', jsonb_build_array(jsonb_build_object('sha256', $2::text)))
           OR t.file_manifest @> jsonb_build_object('priv', jsonb_build_array(jsonb_build_object('sha256', $2::text))))
    """

    for {sha, _} <- [beam, priv] do
      assert %{rows: []} = Portal.Repo.query!(main_served, [Ecto.UUID.dump!(tb.id), sha])
    end

    %{rows: [[manifest]]} =
      Portal.Repo.query!("SELECT file_manifest FROM catalog_toolchain_builds WHERE id = $1", [
        Ecto.UUID.dump!(tb.id)
      ])

    assert manifest == nil

    # Its earlier-build snapshot, as cda77d24's `EarlierBuilds.entry/1`
    # takes it, has no files either.
    assert tb |> Portal.Catalog.ToolchainBuild.EarlierBuilds.entry() |> Map.get("file_manifest") ==
             nil
  end

  test "a relocation record the host refuses stores a fail with no files" do
    name = unique_name()
    beam = reloc_beam(name)
    priv = blob("priv-#{name}")
    other = put_in(record(name), ["files", Access.at(0), "path"], "ebin/other.beam")
    unpinned = %{record(name) | "deps" => "/elsewhere/proj/deps"}

    occ = %{
      "chunk" => "LitT",
      "index" => 0,
      "term" => [],
      "kind" => "binary",
      "parts" => ["", "deps", String.duplicate("x", 3000)]
    }

    big = put_in(record(name), ["files", Access.at(0), "occurrences"], List.duplicate(occ, 100))

    tail =
      put_in(record(name), ["files", Access.at(0), "occurrences", Access.at(0), "parts"], [
        "",
        "build",
        "_x/lib/fx/priv"
      ])

    # The client re-review's R9: under `lib`, only an app of the build's
    # closure (its lock and its own `.app`), and Mix's layout in it.
    deeper =
      put_in(tail, ["files", Access.at(0), "occurrences", Access.at(0), "parts"], [
        "",
        "build",
        "/lib/x/lib/fx/priv"
      ])

    stranger =
      put_in(tail, ["files", Access.at(0), "occurrences", Access.at(0), "parts"], [
        "",
        "build",
        "/lib/not_in_closure/priv"
      ])

    for {bad, why} <- [
          {other, "not a file of the build"},
          {unpinned, "worker"},
          {big, "256 KiB"},
          {tail, "a build path followed by"},
          {deeper, "a build path followed by"},
          {stranger, "a build path followed by"}
        ] do
      assert {:ok, %ToolchainBuild{} = tb} =
               Ingestion.ingest_toolchain(
                 relocated_result(name, beam, priv, bad),
                 opts(name, files_dir_with([beam, priv, reloc_app(name)]))
               )

      assert tb.status == :fail
      assert tb.reason =~ "relocation refused on the host: "
      assert tb.reason =~ why
      assert tb.file_manifest == nil
      assert tb.relocated_file_manifest == nil
      assert tb.relocation == nil
      assert memberships(tb) == []
    end
  end

  test "a relocated pass in the old shape (its files in file_manifest) stores a fail" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    old =
      pass_result(name, beam, priv)
      |> put_in(["toolchain_build", "relocation"], record(name))

    assert {:ok, %ToolchainBuild{status: :fail, file_manifest: nil}} =
             Ingestion.ingest_toolchain(old, opts(name, files_dir_with([beam, priv])))
  end

  # Task I: a recorded compile_env value must be plain, small ETF; the
  # container writes result.json, so the portal re-checks it the same way
  # the worker already does before recording one.
  test "a compile_env with an unrecordable value stores nil for the whole list" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    compressed =
      List.duplicate(:ok, 2000)
      |> :erlang.term_to_binary(compressed: 9)
      |> Base.url_encode64(padding: false)

    result =
      name
      |> pass_result(beam, priv)
      |> update_in(["toolchain_build", "compile_env"], fn _ ->
        [%{"app" => name, "path" => ["k"], "value" => compressed}]
      end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, tb} =
                 Ingestion.ingest_toolchain(result, opts(name, files_dir_with([beam, priv])))

        assert tb.compile_env == nil
        send(self(), {:tb, tb})
      end)

    assert_received {:tb, _tb}
    assert log =~ "compile_env"
    refute log =~ compressed
  end

  test "a compile_env with every value recordable still stores as reported" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    assert {:ok, tb} =
             Ingestion.ingest_toolchain(
               pass_result(name, beam, priv),
               opts(name, files_dir_with([beam, priv]))
             )

    assert tb.compile_env == [%{"app" => name, "path" => ["k"], "value" => "g2o"}]
  end

  # Fix round 1: acceptability must not depend on whether the deciding VM
  # (here, the portal's own) happens to have a given atom loaded already.
  test "a compile_env value naming an atom absent from this VM's atom table still stores" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    # Hand-built ETF for {:ok, :zz_ingestion_absent_atom}.
    absent_atom =
      <<131, 104, 2, 119, 2, "ok", 119, 24, "zz_ingestion_absent_atom">>
      |> Base.url_encode64(padding: false)

    result =
      name
      |> pass_result(beam, priv)
      |> update_in(["toolchain_build", "compile_env"], fn _ ->
        [%{"app" => name, "path" => ["k"], "value" => absent_atom}]
      end)

    assert {:ok, tb} =
             Ingestion.ingest_toolchain(result, opts(name, files_dir_with([beam, priv])))

    assert tb.compile_env == [%{"app" => name, "path" => ["k"], "value" => absent_atom}]
  end

  test "re-ingesting the same build keeps one row and its memberships" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")
    result = pass_result(name, beam, priv)
    files_dir = files_dir_with([beam, priv])

    assert {:ok, first} = Ingestion.ingest_toolchain(result, opts(name, files_dir, "tc-a"))
    # The blobs have left files_dir by now, as on an Oban retry.
    assert {:ok, second} = Ingestion.ingest_toolchain(result, opts(name, files_dir, "tc-a"))

    assert first.id == second.id
    assert length(memberships(second)) == 2
    assert 1 == ToolchainBuild |> Ash.Query.filter(id == ^first.id) |> Ash.count!(domain: @domain)
  end

  # Its other fields come from the result's package, cast as the resource
  # casts them: a string is trimmed.
  test "a package seen first through a toolchain build gets a row with no last run" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    result =
      name
      |> pass_result(beam, priv)
      |> put_in(["package", "description"], " JSON\n")
      |> put_in(["package", "native_components"], %{"c" => ["c_src/x.c"]})

    assert {:ok, tb} =
             Ingestion.ingest_toolchain(result, opts(name, files_dir_with([beam, priv])))

    pkg = Ash.get!(Package, tb.package_id, domain: @domain)
    assert pkg.name == name
    assert pkg.last_run_at == nil
    assert pkg.description == "JSON"
    assert pkg.latest_version == "1.4.4"
    assert pkg.native_components == %{"c" => ["c_src/x.c"]}
  end

  test "a skipped build stores its reason and no memberships" do
    name = unique_name()

    assert {:ok, tb} =
             Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

    assert tb.status == :skipped
    assert tb.reason == "os-specific source"
    assert tb.file_manifest == nil
    assert memberships(tb) == []
  end

  test "a build stores the worker's judge revision; a bad or missing one is nil" do
    for {given, stored} <- [{1, 1}, {7, 7}, {nil, nil}, {"1", nil}, {0, nil}] do
      name = unique_name()

      result =
        name
        |> skipped_result()
        |> put_in(["toolchain_build", "judge_revision"], given)

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert tb.judge_revision == stored, inspect(given)
    end
  end

  test "each version a job names gets its own row" do
    name = unique_name()
    queued = Map.put(opts(name, files_dir_with([])), :version, "1.4.5")

    queued_result = put_in(skipped_result(name), ["package", "version"], "1.4.5")
    assert {:ok, tb} = Ingestion.ingest_toolchain(queued_result, queued)
    assert tb.version == "1.4.5"

    assert {:ok, fallback} =
             Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

    assert fallback.version == "1.4.4"
    refute fallback.id == tb.id
  end

  test "a failed host compile is stored as a fail verdict, not an error" do
    name = unique_name()

    result =
      skipped_result(name)
      |> put_in(["toolchain_build", "status"], "error")
      |> put_in(["toolchain_build", "reason"], "host compile failed")

    assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))

    assert tb.status == :fail
    assert tb.reason == "compile failed: host compile failed"
    assert memberships(tb) == []
  end

  # The worker's `compile_observations.compile_error` (`NccWorker.CompileError`)
  # is named in the stored reason, cleaned and bounded; the row keeps it.
  test "a failed host compile's reason names its compiler error" do
    name = unique_name()

    error =
      "** (RuntimeError) git_hooks: /work/proj/deps/git_hooks is not inside a git working tree."

    result =
      skipped_result(name)
      |> put_in(["toolchain_build", "status"], "error")
      |> put_in(
        ["toolchain_build", "reason"],
        "host compile failed: mix compile exited with code 1"
      )
      |> put_in(["toolchain_build", "compile_observations"], %{"compile_error" => error})

    assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))

    assert tb.status == :fail

    assert tb.reason ==
             "compile failed: host compile failed: mix compile exited with code 1 " <>
               "(** (RuntimeError) git_hooks: … is not inside a git working tree.)"

    assert tb.compile_observations == %{"compile_error" => error}
  end

  # A signal's exit code keeps the reason the killed-compile rule matches.
  test "a compile a signal ended is stored without its compiler error" do
    name = unique_name()

    result =
      skipped_result(name)
      |> put_in(["toolchain_build", "status"], "error")
      |> put_in(
        ["toolchain_build", "reason"],
        "host compile failed: mix compile exited with code 137"
      )
      |> put_in(["toolchain_build", "compile_observations"], %{"compile_error" => "error: x"})

    assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
    assert tb.reason == "compile failed: host compile failed: mix compile exited with code 137"
  end

  # Processes left running after the build are not a compile failure: the
  # worker's own reason is stored under its own label.
  test "a build the worker's process sweep failed is stored with the sweep's reason" do
    name = unique_name()

    result =
      skipped_result(name)
      |> put_in(["toolchain_build", "status"], "error")
      |> put_in(
        ["toolchain_build", "reason"],
        "processes survived the sweep and could not be stopped: 40 (sh)"
      )

    assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))

    assert tb.status == :fail
    assert tb.reason == "worker: processes survived the sweep and could not be stopped: 40 (sh)"
    assert memberships(tb) == []
  end

  # A portal build whose sweep could not run at all is no more trusted than
  # one with survivors, and is stored under the same label. It says nothing
  # about the package, though: the image or runtime it ran on did it, so it
  # is an error the backlog retries after a day, not a week-long verdict.
  test "a build whose process sweep could not run is stored with the sweep's reason" do
    name = unique_name()

    result =
      skipped_result(name)
      |> put_in(["toolchain_build", "status"], "error")
      |> put_in(["toolchain_build", "reason"], "process sweep could not run: not linux")

    assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))

    assert tb.status == :error
    assert tb.reason == "worker: process sweep could not run: not linux"
    assert memberships(tb) == []
  end

  defp could_not_judge(name, trace_stats) do
    skipped_result(name)
    |> put_in(["toolchain_build", "reason"], "portability could not be judged")
    |> put_in(["toolchain_build", "compile_observations"], %{"trace_stats" => trace_stats})
  end

  describe "a trace that could not judge" do
    # A traced compile that did not finish, or whose report was over its
    # read budget, says nothing about the package: an error, which the
    # backlog retries after a day.
    test "transiently is stored as an error" do
      name = unique_name()
      result = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert tb.status == :error
      assert tb.reason == "portability could not be judged"
      assert tb.compile_observations["trace_stats"]["transient"] == true
    end

    test "for a reason the package carries stays skipped" do
      name = unique_name()
      result = could_not_judge(name, %{"judge_compile" => "finished", "transient" => false})

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert {tb.status, tb.reason} == {:skipped, "portability could not be judged"}
    end

    test "from a worker that does not mark it stays skipped" do
      name = unique_name()
      result = could_not_judge(name, %{"judge_compile" => "not_finished"})

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert tb.status == :skipped
    end

    test "transiently, behind another skip reason, keeps that reason's skip" do
      name = unique_name()

      result =
        name
        |> could_not_judge(%{"judge_compile" => "not_finished", "transient" => true})
        |> put_in(["toolchain_build", "reason"], "os-specific source")

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert {tb.status, tb.reason} == {:skipped, "os-specific source"}
    end

    test "transiently never replaces a pass row; the row records the attempt" do
      name = unique_name()
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      {:ok, passed} =
        Ingestion.ingest_toolchain(
          pass_result(name, beam, priv),
          opts(name, files_dir_with([beam, priv]))
        )

      result = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})
      assert {:ok, kept} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))

      assert kept.id == passed.id
      assert kept.status == :pass
      assert kept.file_manifest == passed.file_manifest
      assert %DateTime{} = kept.attempted_at
      assert length(memberships(kept)) == 2
    end

    # S9 review S1: a transient from a failed declared fetch
    # (`trace_stats.declared_unknown`) is today's judge refusing a probe it
    # could not place. On main that refusal would replace the row at once,
    # so the served pass is withdrawn now, not kept for the retries; a
    # retry that passes serves again.
    test "transiently from a failed declared fetch withdraws a served pass; a pass serves again" do
      name = unique_name()
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")
      files = opts(name, files_dir_with([beam, priv]))

      {:ok, passed} = Ingestion.ingest_toolchain(pass_result(name, beam, priv), files)

      result =
        could_not_judge(name, %{
          "judge_compile" => "finished",
          "transient" => true,
          "declared_unknown" => ["plug_cowboy"]
        })

      assert {:ok, withdrawn} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert withdrawn.id == passed.id
      assert {withdrawn.status, withdrawn.transient_attempts} == {:error, 1}
      assert memberships(withdrawn) == []
      assert withdrawn.compile_observations["trace_stats"]["declared_unknown"] == ["plug_cowboy"]

      assert {:ok, again} =
               Ingestion.ingest_toolchain(
                 pass_result(name, beam, priv),
                 opts(name, files_dir_with([beam, priv]))
               )

      assert {again.status, length(memberships(again))} == {:pass, 2}
    end

    # The backlog reopens a row by its last activity, the attempt if there is
    # one (`Portal.Catalog.toolchain_backlog/3`): an attempt the new build
    # left behind would make the build look a week old the day it landed,
    # and a reopen rule would queue it again at every sweep (production,
    # 2026-11-19: two rows rebuilt 9 times each in 11 hours).
    test "a new build clears the attempt the kept row recorded" do
      name = unique_name()
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      {:ok, _passed} =
        Ingestion.ingest_toolchain(
          pass_result(name, beam, priv),
          opts(name, files_dir_with([beam, priv]))
        )

      result = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      assert {:ok, %{attempted_at: %DateTime{}}} =
               Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))

      assert {:ok, rebuilt} =
               Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

      assert {rebuilt.status, rebuilt.attempted_at} == {:skipped, nil}
    end

    test "counts transient results and gives up at the cap, as a skip" do
      name = unique_name()
      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      for n <- 1..4 do
        assert {:ok, tb} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
        assert {tb.status, tb.transient_attempts} == {:error, n}
      end

      assert {:ok, tb} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      assert tb.status == :skipped
      assert tb.reason == "portability could not be judged (transient 5 times)"
      assert tb.transient_attempts == 5
    end

    # The worker's reason is the bare one; the row names the cause, one of
    # the trace's own problems (`Compatibility.Portability.with_cause/2`),
    # so the next look at a could-not-judge starts with why.
    test "names its cause, the trace break before the lines it took away" do
      name = unique_name()

      result =
        name
        |> could_not_judge(%{"judge_compile" => "finished", "transient" => false})
        |> put_in(["toolchain_build", "compile_observations", "problems"], [
          "no end line",
          "stats missing or unjudged events",
          "trace collector died: killed"
        ])

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))

      assert {tb.status, tb.reason} ==
               {:skipped, "portability could not be judged (trace collector died: killed)"}

      assert length(tb.compile_observations["problems"]) == 3
    end

    test "transiently, names its cause and still counts, up to the cap" do
      name = unique_name()

      transient =
        name
        |> could_not_judge(%{"judge_compile" => "not_finished", "transient" => true})
        |> put_in(["toolchain_build", "compile_observations", "problems"], ["tracer: :timeout"])

      for n <- 1..4 do
        assert {:ok, tb} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))

        assert {tb.status, tb.reason, tb.transient_attempts} ==
                 {:error, "portability could not be judged (tracer: :timeout)", n}
      end

      assert {:ok, tb} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))

      assert {tb.status, tb.reason} ==
               {:skipped,
                "portability could not be judged (tracer: :timeout) (transient 5 times)"}
    end

    test "a verdict resets the count" do
      name = unique_name()
      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      assert {:ok, %{transient_attempts: 1}} =
               Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))

      assert {:ok, tb} =
               Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

      assert {tb.status, tb.transient_attempts} == {:skipped, 0}
    end

    test "a fail verdict resets the count" do
      name = unique_name()
      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      for _ <- 1..2 do
        assert {:ok, _} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      end

      failed =
        skipped_result(name)
        |> put_in(["toolchain_build", "status"], "error")
        |> put_in(["toolchain_build", "reason"], "undefined function foo/0")

      assert {:ok, tb} = Ingestion.ingest_toolchain(failed, opts(name, files_dir_with([])))
      assert {tb.status, tb.transient_attempts} == {:fail, 0}
    end

    test "a kept row counts its transient retries" do
      name = unique_name()
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      {:ok, passed} =
        Ingestion.ingest_toolchain(
          pass_result(name, beam, priv),
          opts(name, files_dir_with([beam, priv]))
        )

      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      assert {:ok, kept} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      assert {kept.id, kept.status, kept.transient_attempts} == {passed.id, :pass, 1}
      assert %DateTime{} = kept.attempted_at

      assert {:ok, kept} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      assert kept.transient_attempts == 2
    end

    # Reaching the cap on a kept pass row neither unpublishes nor downgrades
    # it: the cap only turns a row with no verdict into a skip.
    test "a kept pass row stays published at and past the cap" do
      name = unique_name()
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      {:ok, passed} =
        Ingestion.ingest_toolchain(
          pass_result(name, beam, priv),
          opts(name, files_dir_with([beam, priv]))
        )

      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      for _ <- 1..6 do
        assert {:ok, _} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      end

      kept = Ash.get!(ToolchainBuild, passed.id, domain: @domain)
      assert {kept.status, kept.reason, kept.transient_attempts} == {:pass, nil, 6}
      assert kept.file_manifest == passed.file_manifest
      assert kept.revoked_at == nil
      assert length(memberships(kept)) == 2
    end

    test "a pass after the cap publishes and resets the count" do
      name = unique_name()
      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      for _ <- 1..5 do
        assert {:ok, _} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      end

      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      assert {:ok, tb} =
               Ingestion.ingest_toolchain(
                 pass_result(name, beam, priv),
                 opts(name, files_dir_with([beam, priv]))
               )

      assert {tb.status, tb.reason, tb.transient_attempts} == {:pass, nil, 0}
      assert length(memberships(tb)) == 2
    end

    # An error that is not a transient could-not-judge is no verdict either:
    # it neither counts towards the cap nor resets the count.
    test "another error keeps the count" do
      name = unique_name()
      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      sweep_error =
        skipped_result(name)
        |> put_in(["toolchain_build", "status"], "error")
        |> put_in(["toolchain_build", "reason"], "process sweep could not run: not linux")

      for _ <- 1..2 do
        assert {:ok, _} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      end

      assert {:ok, tb} = Ingestion.ingest_toolchain(sweep_error, opts(name, files_dir_with([])))
      assert {tb.status, tb.transient_attempts} == {:error, 2}

      assert {:ok, tb} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      assert tb.transient_attempts == 3
    end

    test "a capped skip stays skipped, keeps counting and leaves the backlog" do
      name = unique_name()
      host_pass_run!(name)
      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      for _ <- 1..4 do
        assert {:ok, _} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      end

      # An error row from a day ago is retried ...
      assert in_backlog?(name)

      assert {:ok, %{status: :skipped}} =
               Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))

      # ... a capped skip is not, at this builder version.
      refute in_backlog?(name)

      assert {:ok, tb} = Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))
      assert tb.status == :skipped
      assert tb.reason == "portability could not be judged (transient 5 times)"
      assert tb.transient_attempts == 6
      assert %DateTime{} = tb.attempted_at
      refute in_backlog?(name)
    end

    # Two ingests of one identity, from different nodes' ingest queues or a
    # local and a remote build, must not both read the same count: each
    # waits for the other's transaction on the identity's lock.
    test "an ingest waits for another transaction holding the identity" do
      name = unique_name()
      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})
      parent = self()

      holder =
        Task.async(fn ->
          :ok = Ecto.Adapters.SQL.Sandbox.checkout(Portal.Repo)

          Portal.Repo.transaction(fn ->
            :ok = Ingestion.lock_toolchain_identity(opts(name, nil))
            send(parent, :locked)
            receive do: (:release -> :ok)
          end)

          Ecto.Adapters.SQL.Sandbox.checkin(Portal.Repo)
        end)

      ingest_opts = opts(name, files_dir_with([]))

      # Released whatever happens, so the holder never keeps its connection.
      ingest =
        try do
          assert_receive :locked, 5_000
          ingest = Task.async(fn -> Ingestion.ingest_toolchain(transient, ingest_opts) end)
          assert Task.yield(ingest, 300) == nil
          ingest
        after
          send(holder.pid, :release)
          Task.await(holder)
        end

      assert {:ok, %{status: :error, transient_attempts: 1}} = Task.await(ingest)
    end
  end

  defp host_pass_run!(name) do
    {:ok, _run} =
      Ingestion.ingest(
        %{
          "package" => %{
            "name" => name,
            "version" => "1.4.4",
            "native_components" => %{"nif_language" => nil, "port_languages" => []}
          },
          "finished_at" => "2026-10-20T10:00:00Z",
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          package: name,
          version: "1.4.4",
          run_id: "run-#{name}",
          image_digest: "sha256:x",
          files_dir: System.tmp_dir!()
        }
      )
  end

  defp in_backlog?(name) do
    "1.19/28"
    |> Portal.Catalog.toolchain_backlog(1, 1000)
    |> Enum.any?(&(&1.package == name))
  end

  test "a rebuild that no longer passes drops the previous build's memberships" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    {:ok, passed} =
      Ingestion.ingest_toolchain(
        pass_result(name, beam, priv),
        opts(name, files_dir_with([beam, priv]))
      )

    {:ok, skipped} =
      Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

    assert passed.id == skipped.id
    assert memberships(skipped) == []
  end

  test "a pass build whose files did not all stage is refused and keeps the previous row" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    {:ok, previous} =
      Ingestion.ingest_toolchain(
        pass_result(name, beam, priv),
        opts(name, files_dir_with([beam, priv]), "tc-first")
      )

    new_beam = blob("beam2-#{name}")
    new_priv = blob("priv2-#{name}")
    {missing_sha, _} = new_priv

    assert {:error, {:artifacts_unstaged, [^missing_sha]}} =
             Ingestion.ingest_toolchain(
               pass_result(name, new_beam, new_priv),
               opts(name, files_dir_with([new_beam]), "tc-second")
             )

    assert [row] =
             ToolchainBuild
             |> Ash.Query.filter(package_id == ^previous.package_id)
             |> Ash.read!(domain: @domain)

    assert row.id == previous.id
    assert row.run_id == "tc-first"

    assert Enum.sort([elem(beam, 0), elem(priv, 0)]) ==
             row |> memberships() |> Enum.map(& &1.sha256) |> Enum.sort()
  end

  test "a pass build that fails to stage writes no row" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")

    assert {:error, {:artifacts_unstaged, [_]}} =
             Ingestion.ingest_toolchain(
               pass_result(name, beam, priv),
               opts(name, files_dir_with([beam]))
             )

    refute ToolchainBuild
           |> Ash.Query.filter(package.name == ^name)
           |> Ash.exists?(domain: @domain)
  end

  test "a non-pass build that carries a manifest stores none and no memberships" do
    name = unique_name()
    beam = blob("beam-#{name}")
    priv = blob("priv-#{name}")
    manifest = get_in(pass_result(name, beam, priv), ["toolchain_build", "file_manifest"])
    result = put_in(skipped_result(name), ["toolchain_build", "file_manifest"], manifest)

    assert {:ok, tb} =
             Ingestion.ingest_toolchain(result, opts(name, files_dir_with([beam, priv])))

    assert tb.status == :skipped
    assert tb.file_manifest == nil
    assert memberships(tb) == []
  end

  describe "Portal.Workers.Ingest with kind toolchain" do
    setup do
      Application.put_env(:portal, :build_runner, StubBuilder)
      on_exit(fn -> Application.delete_env(:portal, :build_runner) end)
      :ok
    end

    test "ingests the toolchain build and touches no run or request" do
      name = unique_name()
      pkg = existing_package!(name)
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")
      files_dir = files_dir_with([beam, priv])

      Process.put(:toolchain_stub_build, %{
        exit_code: 0,
        result: pass_result(name, beam, priv),
        files_dir: files_dir,
        output_dir: files_dir,
        log: "runner log"
      })

      runs_before = Ash.count!(Run, domain: @domain)

      args = %{
        "run_id" => "tc-worker",
        "image_digest" => "sha256:toolchain",
        "kind" => "toolchain",
        "package" => name,
        "version" => "1.4.4",
        "toolchain" => "1.19/28",
        "builder_version" => 1
      }

      assert :ok = Ingest.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 5})

      assert [tb] =
               ToolchainBuild
               |> Ash.Query.filter(package_id == ^pkg.id)
               |> Ash.read!(domain: @domain)

      assert tb.run_id == "tc-worker"
      assert tb.version == "1.4.4"
      assert tb.toolchain == "1.19/28"
      assert length(memberships(tb)) == 2
      assert Ash.count!(Run, domain: @domain) == runs_before
      assert Ash.get!(Package, pkg.id, domain: @domain).last_run_at == pkg.last_run_at
    end

    test "cancels when the build output is gone" do
      Process.delete(:toolchain_stub_build)

      args = %{
        "run_id" => "tc-missing",
        "image_digest" => "sha256:toolchain",
        "kind" => "toolchain",
        "toolchain" => "1.19/28",
        "builder_version" => 1
      }

      assert {:cancel, _} = Ingest.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 5})
    end
  end

  describe "compile-time trace fields (P1)" do
    test "are stored as the worker reported them" do
      name = unique_name()
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      result =
        name
        |> pass_result(beam, priv)
        |> update_in(["toolchain_build"], fn build ->
          Map.merge(build, %{
            "portability_rule" => 1,
            "rule1_reason" => nil,
            "compile_observations" => %{"trace_stats" => %{"windows" => 3}, "taint" => %{}}
          })
        end)

      assert {:ok, tb} =
               Ingestion.ingest_toolchain(result, opts(name, files_dir_with([beam, priv])))

      assert tb.portability_rule == 1
      assert tb.rule1_reason == nil
      assert tb.compile_observations == %{"trace_stats" => %{"windows" => 3}, "taint" => %{}}
    end

    test "a skipped build keeps both reasons" do
      name = unique_name()

      result =
        name
        |> skipped_result()
        |> update_in(["toolchain_build"], fn build ->
          Map.merge(build, %{
            "reason" => "compile-time host read: os:type/0 in X.f/0 (lib/x.ex:2)",
            "portability_rule" => 1,
            "rule1_reason" => "calls System.cmd/2",
            "compile_observations" => %{"refusals" => []}
          })
        end)

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert tb.reason =~ "compile-time host read"
      assert tb.rule1_reason == "calls System.cmd/2"
    end

    test "builds from before the trace store nils, and oversized observations a marker" do
      name = unique_name()

      assert {:ok, tb} =
               Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

      assert {tb.portability_rule, tb.rule1_reason, tb.compile_observations} == {nil, nil, nil}

      big = %{
        "config_reads" =>
          for(i <- 1..20_000, do: %{"key" => "k#{i}", "pad" => String.duplicate("x", 20)})
      }

      other = unique_name()

      result =
        update_in(
          skipped_result(other),
          ["toolchain_build"],
          &Map.put(&1, "compile_observations", big)
        )

      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(other, files_dir_with([])))
      assert tb.compile_observations == %{"truncated" => true}
    end
  end

  describe "the R5 mark" do
    defp with_rule(result, rule, compile_env \\ nil) do
      update_in(result, ["toolchain_build"], fn build ->
        build
        |> Map.put("compile_env_rule", rule)
        |> then(&if(compile_env, do: Map.put(&1, "compile_env", compile_env), else: &1))
      end)
    end

    test "is stored with a valid compile_env" do
      name = unique_name()
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      result = name |> pass_result(beam, priv) |> with_rule(1)

      assert {:ok, tb} =
               Ingestion.ingest_toolchain(result, opts(name, files_dir_with([beam, priv])))

      assert tb.compile_env_rule == 1
      assert tb.transient_attempts == 0
    end

    test "is dropped when the compile_env is malformed or the rule is not a small integer" do
      name = unique_name()
      result = name |> skipped_result() |> with_rule(1, [%{"app" => 1}])
      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert {tb.compile_env, tb.compile_env_rule} == {nil, nil}

      other = unique_name()
      result = other |> skipped_result() |> with_rule("1")
      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(other, files_dir_with([])))
      assert tb.compile_env_rule == nil
    end

    test "is absent for builds that do not report it" do
      name = unique_name()

      assert {:ok, tb} =
               Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

      assert tb.compile_env_rule == nil
    end

    test "a null mark is stored as nil, never inferred" do
      name = unique_name()
      result = name |> skipped_result() |> with_rule(nil)
      assert {:ok, tb} = Ingestion.ingest_toolchain(result, opts(name, files_dir_with([])))
      assert tb.compile_env_rule == nil
      assert tb.revoked_reason == nil
    end

    test "the fixture passes it through" do
      tb =
        Portal.PrecompiledFixtures.ingest_toolchain_build(unique_name(), "1.0.0",
          compile_env_rule: 1
        )

      assert tb.compile_env_rule == 1

      assert Portal.PrecompiledFixtures.ingest_toolchain_build(unique_name(), "1.0.0").compile_env_rule ==
               nil
    end
  end

  describe "transient attempts and the revocation reason" do
    test "the cap and the reason are fixed values" do
      assert ToolchainBuild.transient_cap() == 5
      assert ToolchainBuild.withheld_revocation() == "withheld closure"
    end

    test ":retried_transient counts the attempt and stamps it" do
      tb = Portal.PrecompiledFixtures.ingest_toolchain_build(unique_name(), "1.0.0")
      assert tb.attempted_at == nil

      tb =
        tb
        |> Ash.Changeset.for_update(:retried_transient, %{transient_attempts: 2})
        |> Ash.update!(domain: @domain)

      assert tb.transient_attempts == 2
      assert %DateTime{} = tb.attempted_at
    end

    test "a rebuild resets the transient attempts" do
      name = unique_name()
      tb = Portal.PrecompiledFixtures.ingest_toolchain_build(name, "1.0.0")

      tb
      |> Ash.Changeset.for_update(:retried_transient, %{transient_attempts: 3})
      |> Ash.update!(domain: @domain)

      assert Portal.PrecompiledFixtures.ingest_toolchain_build(name, "1.0.0").transient_attempts ==
               0
    end

    test ":mark_withheld_revoked records the reason, :unrevoke_rebuilt clears it and the revocation" do
      tb =
        unique_name()
        |> Portal.PrecompiledFixtures.ingest_toolchain_build("1.0.0")
        |> Ash.Changeset.for_update(:revoke, %{})
        |> Ash.update!(domain: @domain)
        |> Ash.Changeset.for_update(:mark_withheld_revoked, %{})
        |> Ash.update!(domain: @domain)

      assert %DateTime{} = tb.revoked_at
      assert tb.revoked_reason == ToolchainBuild.withheld_revocation()

      tb =
        tb
        |> Ash.Changeset.for_update(:unrevoke_rebuilt, %{
          reason: ToolchainBuild.withheld_revocation()
        })
        |> Ash.update!(domain: @domain)

      assert {tb.revoked_at, tb.revoked_reason} == {nil, nil}
    end

    test ":mark_withheld_revoked leaves a row that is not revoked alone" do
      tb = Portal.PrecompiledFixtures.ingest_toolchain_build(unique_name(), "1.0.0")

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               tb
               |> Ash.Changeset.for_update(:mark_withheld_revoked, %{})
               |> Ash.update(domain: @domain)

      assert Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))
      assert Ash.get!(ToolchainBuild, tb.id, domain: @domain).revoked_reason == nil
    end

    test ":unrevoke_rebuilt leaves a row revoked for another reason revoked" do
      tb =
        unique_name()
        |> Portal.PrecompiledFixtures.ingest_toolchain_build("1.0.0")
        |> Ash.Changeset.for_update(:revoke, %{})
        |> Ash.update!(domain: @domain)

      assert {:error, %Ash.Error.Invalid{}} =
               tb
               |> Ash.Changeset.for_update(:unrevoke_rebuilt, %{
                 reason: ToolchainBuild.withheld_revocation()
               })
               |> Ash.update(domain: @domain)

      assert %DateTime{} = Ash.get!(ToolchainBuild, tb.id, domain: @domain).revoked_at
    end

    test "a rebuild keeps the revocation reason" do
      name = unique_name()

      name
      |> Portal.PrecompiledFixtures.ingest_toolchain_build("1.0.0")
      |> Ash.Changeset.for_update(:revoke, %{})
      |> Ash.update!(domain: @domain)
      |> Ash.Changeset.for_update(:mark_withheld_revoked, %{})
      |> Ash.update!(domain: @domain)

      tb = Portal.PrecompiledFixtures.ingest_toolchain_build(name, "1.0.0")
      assert %DateTime{} = tb.revoked_at
      assert tb.revoked_reason == "withheld closure"
    end
  end

  describe "the rebuild of a served pass" do
    defp served!(name) do
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")

      {:ok, passed} =
        Ingestion.ingest_toolchain(
          pass_result(name, beam, priv),
          opts(name, files_dir_with([beam, priv]), "tc-served")
        )

      passed
    end

    defp compile_failed(name) do
      skipped_result(name)
      |> put_in(["toolchain_build", "status"], "error")
      |> put_in(["toolchain_build", "reason"], "undefined function foo/0")
    end

    # Same version, same image: a pass that now fails to compile is the
    # environment's doing, so the served build stays and records the attempt.
    test "that fails keeps the served row and records the attempt" do
      name = unique_name()
      passed = served!(name)

      assert {:ok, kept} =
               Ingestion.ingest_toolchain(compile_failed(name), opts(name, files_dir_with([])))

      assert kept.id == passed.id
      assert {kept.status, kept.run_id} == {:pass, "tc-served"}
      assert kept.file_manifest == passed.file_manifest
      assert kept.finished_at == passed.finished_at
      assert %DateTime{} = kept.attempted_at
      assert length(memberships(kept)) == 2
    end

    test "that the trace refuses replaces the served row" do
      name = unique_name()
      passed = served!(name)

      refused =
        name
        |> skipped_result()
        |> put_in(
          ["toolchain_build", "reason"],
          "compile-time host read: os:type/0 in X.f/0 (lib/x.ex:2)"
        )

      assert {:ok, tb} = Ingestion.ingest_toolchain(refused, opts(name, files_dir_with([])))
      assert tb.id == passed.id
      assert tb.status == :skipped
      assert tb.reason =~ "compile-time host read"
      assert memberships(tb) == []
    end

    test "that the host refuses replaces the served row" do
      name = unique_name()
      passed = served!(name)
      beam = blob("beam-#{name}")
      priv = blob("priv-#{name}")
      other = blob("other-#{name}")

      misplaced =
        name
        |> pass_result(beam, priv)
        |> put_in(["toolchain_build", "file_manifest", "ebin"], [
          entry("ebin/#{name}.beam", beam),
          entry("lib/#{name}.ex", other)
        ])

      assert {{:ok, tb}, log} =
               ExUnit.CaptureLog.with_log(fn ->
                 Ingestion.ingest_toolchain(
                   misplaced,
                   opts(name, files_dir_with([beam, priv, other]))
                 )
               end)

      assert log =~ "publishing nothing"

      assert {tb.id, tb.status} == {passed.id, :fail}
      assert tb.reason =~ "manifest lists"
      assert memberships(tb) == []
    end

    test "that fails replaces a skipped row, as before" do
      name = unique_name()

      {:ok, skipped} =
        Ingestion.ingest_toolchain(skipped_result(name), opts(name, files_dir_with([])))

      assert {:ok, tb} =
               Ingestion.ingest_toolchain(compile_failed(name), opts(name, files_dir_with([])))

      assert {tb.id, tb.status} == {skipped.id, :fail}
    end
  end

  describe "a kept row's transient count" do
    # The cap counts transient results in a row: an error that is not one
    # breaks the run, so the kept row waits out the week again.
    test "is reset by a non-transient error, back to the weekly retry" do
      name = unique_name()
      host_pass_run!(name)
      served!(name)

      transient = could_not_judge(name, %{"judge_compile" => "not_finished", "transient" => true})

      assert {:ok, %{transient_attempts: 1}} =
               Ingestion.ingest_toolchain(transient, opts(name, files_dir_with([])))

      sweep_failed =
        skipped_result(name)
        |> put_in(["toolchain_build", "status"], "error")
        |> put_in(["toolchain_build", "reason"], "process sweep could not run: not linux")

      assert {:ok, kept} =
               Ingestion.ingest_toolchain(sweep_failed, opts(name, files_dir_with([])))

      assert {kept.status, kept.transient_attempts} == {:pass, 0}

      two_days_ago = DateTime.add(DateTime.utc_now(), -2, :day)

      kept
      |> Ecto.Changeset.change(
        attempted_at: two_days_ago,
        finished_at: DateTime.add(two_days_ago, -30, :day)
      )
      |> Portal.Repo.update!()

      refute in_backlog?(name)
    end
  end

  describe "a relocation source beam only the object store holds" do
    defp dependent_ingest(beam_object, deps \\ nil) do
      s = Portal.Test.ArtifactRemoteEnv.put(:upload)
      name = unique_name()
      {sha, bytes} = beam = reloc_beam(name, deps)
      priv = blob("priv-#{name}")
      Portal.Test.ArtifactRemoteEnv.put_blob(s, beam_object || bytes, sha)

      name
      |> relocated_result(beam, priv, Portal.Test.RelocationFixtures.dependent_record())
      |> put_in(["toolchain_build", "compile_observations"], %{
        "trace_stats" => %{"relocate" => "dependencies"}
      })
      |> Ingestion.ingest_toolchain(opts(name, files_dir_with([priv, reloc_app(name)])))
    end

    test "is read through the store" do
      assert {:ok, %ToolchainBuild{status: :fail} = tb} = dependent_ingest(nil, "/elsewhere/deps")
      assert tb.reason =~ "not compiled from"
    end

    test "over the ebin budget is refused, not retried" do
      over = :binary.copy(<<0>>, 256 * 1024 * 1024 + 1)
      assert {:ok, %ToolchainBuild{status: :fail} = tb} = dependent_ingest(over)
      assert tb.reason =~ "its ebin is too large to check"
    end
  end
end
