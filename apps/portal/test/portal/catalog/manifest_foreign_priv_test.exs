defmodule Portal.Catalog.ManifestForeignPrivTest do
  use Portal.DataCase, async: false

  alias Portal.{Catalog, ManifestView}
  alias Portal.BatchHooks
  alias Portal.Precompiled.{Batches, Manifests}
  alias Portal.Test.ForeignPrivFixtures, as: F

  import Portal.Test.ForeignPrivFixtures, only: [assert_contract!: 1]

  import Portal.PrecompiledFixtures, only: [ingest_toolchain_build: 3, ingest_with_artifact: 1]

  defp on!, do: {:ok, _} = Portal.Settings.save(%{foreign_priv_enabled: true})
  defp off!, do: {:ok, _} = Portal.Settings.save(%{foreign_priv_enabled: false})

  defp manifest(name), do: Catalog.precompiled_manifest(name)

  defp foreign(version, filters \\ []),
    do: ManifestView.entries(version, Keyword.put(filters, :kind, :foreign))

  setup do
    {:ok, writer} = F.ingest!()
    # Recording its config reads (rule 1) keeps kino's build out of the
    # withheld list (`Portal.Precompiled.Withheld`), so 0b is what moves it.
    kino = ingest_toolchain_build("kino", "0.19.1", compile_env_rule: 1)
    plain = ingest_toolchain_build("jason", "1.4.4", compile_env_rule: 1)
    %{writer: writer, kino: kino, plain: plain}
  end

  # Fix round 1, ruling 6: a pinned closure's builder versions are one
  # entry, picked after the foreign tag and the setting have run.
  test "a pinned closure is listed once whatever tag each builder version has" do
    toolchains = Application.fetch_env!(:portal, Portal.Toolchains)
    on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, toolchains) end)
    on!()

    Application.put_env(:portal, Portal.Toolchains, Keyword.put(toolchains, :builder_version, 1))
    {:ok, v1} = F.ingest_pinned!(%{"finished_at" => "2026-11-20T10:00:00Z"})

    # Recorded before foreign priv: a regular build of the same closure.
    Portal.Repo.query!(
      "UPDATE catalog_pinned_builds SET foreign_priv = NULL, foreign_priv_run_id = NULL WHERE id = $1",
      [Ecto.UUID.dump!(v1.id)]
    )

    Application.put_env(:portal, Portal.Toolchains, Keyword.put(toolchains, :builder_version, 2))
    {:ok, v2} = F.ingest_pinned!(%{"finished_at" => "2026-12-12T10:00:00Z"})
    assert v2.builder_version == 2 and v2.foreign_priv != nil

    closures = fn ->
      version = get_in(manifest("kino_vega_lite") || %{}, ["versions", "0.1.13"])

      {length(ManifestView.entries(version, closure: true)),
       length(foreign(version, closure: true))}
    end

    # {regular closure entries, foreign closure entries}: the newer v2 only.
    assert closures.() == {0, 1}

    # With the setting off the v2 cannot be listed here: the v1 is.
    off!()
    assert closures.() == {1, 0}
  end

  test "setting on: the writer is listed only as a foreign entry" do
    on!()
    m = manifest("kino_vega_lite")
    assert_contract!(m)
    v = m["versions"]["0.1.13"]
    assert [entry] = v["builds"]
    assert foreign(v) == [entry]
    assert [_ | _] = entry["build"]["compile_inputs"]
    assert entry["target"] == "pure_elixir"
    assert entry["build"]["foreign_priv_rule"] == "kino_js_v1"

    assert Enum.map(entry["foreign_priv"], &Map.keys/1) |> Enum.uniq() == [
             ~w(app mode path sha256 size)
           ]

    PortalWeb.ApiSpecAssertions.assert_api_schema(m, "Manifest")
  end

  test "setting off: no foreign entry, and the writer's version is not listed" do
    off!()
    m = manifest("kino_vega_lite")
    assert m == nil or not Map.has_key?(m["versions"], "0.1.13")
  end

  test "setting off or on, a package without foreign builds renders the same bytes", %{plain: _} do
    off!()
    off_bytes = Jason.encode!(manifest("jason"))
    on!()
    assert Jason.encode!(manifest("jason")) == off_bytes
  end

  # Phase 0b (ruling 2, plan Ruling 1): kino out of every 0.7.x list at deploy.
  test "0b: kino's own builds are never regular, setting or not" do
    off!()
    off = manifest("kino")
    assert_contract!(off)

    assert off == nil or
             Enum.all?(off["versions"], fn {_v, v} -> ManifestView.entries(v, :all) == [] end)

    on!()
    m = manifest("kino")
    assert_contract!(m)
    assert [entry] = m["versions"]["0.19.1"]["builds"]
    assert foreign(m["versions"]["0.19.1"]) == [entry]
    assert entry["build"]["foreign_priv_target"] == "kino"
    refute Map.has_key?(entry, "foreign_priv")
    PortalWeb.ApiSpecAssertions.assert_api_schema(m, "Manifest")
  end

  test "a foreign blob that is not stored leaves the build out whole", %{writer: writer} do
    on!()
    [%{"sha256" => sha} | _] = writer.foreign_priv

    Portal.Repo.query!(
      "DELETE FROM catalog_artifact_memberships WHERE toolchain_build_id = $1 AND sha256 = $2",
      [Ecto.UUID.dump!(writer.id), sha]
    )

    m = manifest("kino_vega_lite")
    assert m == nil or not Map.has_key?(m["versions"], "0.1.13")
  end

  # An older release's rebuild replaces run_id and the verdict (an older
  # worker refuses every writer) and leaves the list: it counts for nothing.
  test "an old release's rebuild leaves a stale list that renders nothing", %{writer: writer} do
    on!()

    Portal.Repo.query!(
      "UPDATE catalog_toolchain_builds SET run_id = 'old-release-run', status = 'skipped' WHERE id = $1",
      [Ecto.UUID.dump!(writer.id)]
    )

    m = manifest("kino_vega_lite")
    assert_contract!(m)
    assert m == nil or not Map.has_key?(m["versions"], "0.1.13")
  end

  # Spec 4.3: a foreign build's sibling is a foreign entry with
  # `erl_compiler_options`, with its own archives.
  test "a foreign build's sibling is listed as a foreign sibling only" do
    {sibling, beams} = F.sibling()
    result = Map.put(F.writer_result(), "deterministic_build", sibling)
    {:ok, _row} = Catalog.Ingestion.ingest_toolchain(result, F.ingest_opts(F.files_dir!(beams)))
    {:ok, _} = Portal.Settings.save(%{deterministic_builds_enabled: true})

    off!()
    m = manifest("kino_vega_lite")
    assert m == nil or not Map.has_key?(m["versions"], "0.1.13")

    on!()
    m = manifest("kino_vega_lite")
    assert_contract!(m)
    PortalWeb.ApiSpecAssertions.assert_api_schema(m, "Manifest")
    v = m["versions"]["0.1.13"]
    assert ManifestView.entries(v, sibling: true) == []
    assert [entry] = foreign(v, sibling: true)
    assert [_writer, ^entry] = v["builds"]
    assert entry["build"]["erl_compiler_options"] == ["deterministic"]
    assert entry["build"]["foreign_priv_rule"] == "kino_js_v1"

    assert entry["foreign_priv"] |> Enum.map(& &1["sha256"]) |> Enum.sort() ==
             F.entries("otp29") |> Enum.map(& &1["sha256"]) |> Enum.sort()
  end

  # Spec 3.8 row 2: a rebuild against another lock keeps the build it
  # replaced as an earlier build, its foreign entries with it, rendered under
  # as a foreign entry like the row, and its archives still served.
  test "an earlier build keeps its foreign entries and is listed as foreign", %{
    writer: writer
  } do
    lock =
      Map.put(writer.deps_lock, "table", %{
        "version" => "0.1.2",
        "checksum" => String.duplicate("c", 64)
      })

    {:ok, rebuilt} = F.ingest!(%{"deps_lock" => lock})
    assert rebuilt.id == writer.id
    assert [%{"foreign_priv" => [_, _], "run_id" => run}] = rebuilt.earlier_builds
    assert run == writer.run_id

    on!()
    m = manifest("kino_vega_lite")
    assert_contract!(m)
    PortalWeb.ApiSpecAssertions.assert_api_schema(m, "Manifest")
    entries = foreign(m["versions"]["0.1.13"])
    assert length(entries) == 2
    assert Enum.all?(entries, &(length(&1["foreign_priv"]) == 2))
    assert entries |> Enum.map(& &1["build"]["deps"]) |> Enum.uniq() |> length() == 2

    for %{"sha256" => sha} <- writer.foreign_priv, do: assert(Catalog.published_sha256?(sha))
  end

  # A full run of kino whose one published file is on a `pure_elixir`
  # result that records its config reads (rule 1) and has no compile input
  # to check: a result `Withheld` serves and a plain build would list.
  defp kino_pure_run do
    result =
      [__DIR__, "..", "..", "support", "fixtures", "result.json"]
      |> Path.join()
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("deps_lock", %{"table" => %{"version" => "0.1.2", "checksum" => "abc"}})
      |> Map.put("package_checksum", "outer")
      |> Map.put("run_id", "kino-run-#{System.unique_integer([:positive])}")
      |> put_in(["package", "name"], "kino")
      |> put_in(["package", "version"], "0.19.1")

    pure =
      result["systems"]["nerves_system_rpi4"]
      |> Map.put("compile_env_rule", 1)
      |> Map.put("compile_env", [])
      |> Map.delete("compile_inputs")

    Map.update!(result, "systems", fn systems ->
      systems |> Map.delete("nerves_system_rpi4") |> Map.put("pure_elixir", pure)
    end)
  end

  # Phase 0b (plan ruling 1): kino's own run results are listed only as
  # foreign entries, and only while the setting is on; with it off kino has
  # no manifest at all, and the batch names none.
  @tag :tmp_dir
  test "kino's own builds are listed as foreign only, with the setting on",
       %{tmp_dir: dir} do
    ingest_with_artifact(kino_pure_run())
    BatchHooks.signing_key!(dir)

    {:ok, _} = Portal.Settings.save(%{foreign_priv_enabled: false})
    assert manifest("kino") == nil
    {:ok, batch} = Portal.BatchHooks.build_and_sign()
    refute Map.has_key?(Batches.manifests(batch), "kino")

    {:ok, _} = Portal.Settings.save(%{foreign_priv_enabled: true})
    {:ok, batch} = Portal.BatchHooks.build_and_sign()
    assert Map.has_key?(Batches.manifests(batch), "kino")
    assert_contract!(manifest("kino"))

    builds = foreign(get_in(manifest("kino"), ["versions", "0.19.1"]))
    assert Enum.any?(builds, &(&1["target"] == "pure_elixir")), inspect(builds)
  end

  describe "files route and fingerprints" do
    test "a foreign blob is served while the setting is on and the mark is the row's",
         %{writer: writer} do
      [%{"sha256" => sha} | _] = writer.foreign_priv
      off!()
      refute Catalog.published_sha256?(sha)
      on!()
      assert Catalog.published_sha256?(sha)
      assert "kino_vega_lite" in Catalog.packages_with_precompiled_files()

      Portal.Repo.query!(
        "UPDATE catalog_toolchain_builds SET run_id = 'old-release-run' WHERE id = $1",
        [Ecto.UUID.dump!(writer.id)]
      )

      refute Catalog.published_sha256?(sha)
    end

    test "a foreign blob of a revoked build is not served", %{writer: writer} do
      on!()
      [%{"sha256" => sha} | _] = writer.foreign_priv
      assert Catalog.published_sha256?(sha)

      Portal.Repo.query!(
        "UPDATE catalog_toolchain_builds SET revoked_at = now() WHERE id = $1",
        [Ecto.UUID.dump!(writer.id)]
      )

      refute Catalog.published_sha256?(sha)
    end

    # Spec 4.4, item 4: kino on the list never withholds a foreign build,
    # which records its config reads, but the writer's own name does, its
    # toolchain and pinned builds alike, in the manifest and the files route.
    test "the writer's own name on the withheld list withholds its foreign builds", %{
      writer: writer
    } do
      on!()
      {:ok, pinned} = F.ingest_pinned!()
      [%{"sha256" => sha} | _] = writer.foreign_priv
      [%{"sha256" => beam_sha} | _] = writer.file_manifest["ebin"]
      [%{"sha256" => pinned_sha} | _] = pinned.foreign_priv

      foreign = fn ->
        version = get_in(manifest("kino_vega_lite") || %{}, ["versions", "0.1.13"])
        {foreign(version), foreign(version, closure: true)}
      end

      assert {[_], [_]} = foreign.()
      assert Catalog.published_sha256?(sha)
      assert Catalog.published_sha256?(pinned_sha)

      old = Application.get_env(:portal, Portal.Precompiled.Withheld)
      on_exit(fn -> restore_withheld(old) end)

      Application.put_env(:portal, Portal.Precompiled.Withheld,
        packages: ["kino", "kino_vega_lite", "phoenix_live_view"]
      )

      assert foreign.() == {[], []}
      refute Catalog.published_sha256?(sha)
      refute Catalog.published_sha256?(beam_sha)
      refute Catalog.published_sha256?(pinned_sha)
      refute "kino_vega_lite" in Catalog.packages_with_precompiled_files()

      # Another package's name withholds nothing of the writer's.
      Application.put_env(:portal, Portal.Precompiled.Withheld,
        packages: ["kino", "phoenix_live_view"]
      )

      assert {[_], _} = foreign.()
      assert Catalog.published_sha256?(sha)
    end

    test "a sibling's foreign blob is served with the sibling only" do
      {sibling, beams} = F.sibling()
      result = Map.put(F.writer_result(), "deterministic_build", sibling)
      {:ok, _row} = Catalog.Ingestion.ingest_toolchain(result, F.ingest_opts(F.files_dir!(beams)))
      {:ok, _} = Portal.Settings.save(%{deterministic_builds_enabled: true})
      [%{"sha256" => sha} | _] = F.entries("otp29")

      off!()
      refute Catalog.published_sha256?(sha)
      on!()
      assert Catalog.published_sha256?(sha)
    end

    # A batch remembers a package's manifests only when its fingerprint read
    # before the renders equals the one read after: the setting turned on and
    # off again between the two must still read as a change (the settings
    # trigger counts it, `Portal.Catalog.precompiled_fingerprints/0`).
    test "the setting turned on and off again changes the fingerprints of kino and the writer only" do
      off!()
      before = Catalog.precompiled_fingerprints()
      on!()
      off!()
      now = Catalog.precompiled_fingerprints()
      changed = for {name, fp} <- now, before[name] != fp, do: name
      assert Enum.sort(changed) == ["kino", "kino_vega_lite"]
    end

    test "a toolchain or pinned row's foreign columns are in its fingerprint", %{writer: writer} do
      before = Catalog.precompiled_fingerprints()["kino_vega_lite"]

      Portal.Repo.query!(
        "UPDATE catalog_toolchain_builds SET foreign_priv_rule = 'kino_js_v0' WHERE id = $1",
        [Ecto.UUID.dump!(writer.id)]
      )

      changed = Catalog.precompiled_fingerprints()["kino_vega_lite"]
      refute changed == before

      Portal.Repo.query!(
        "UPDATE catalog_toolchain_builds SET foreign_priv_rule = 'kino_js_v1' WHERE id = $1",
        [Ecto.UUID.dump!(writer.id)]
      )

      # The pinned fixture's own package: its row, its foreign run mark.
      {:ok, pinned} = F.ingest_pinned!()
      pinned_before = Catalog.precompiled_fingerprints()["kino_vega_lite"]

      Portal.Repo.query!(
        "UPDATE catalog_pinned_builds SET foreign_priv_run_id = NULL WHERE id = $1",
        [Ecto.UUID.dump!(pinned.id)]
      )

      refute Catalog.precompiled_fingerprints()["kino_vega_lite"] == pinned_before
    end

    # Plan ruling 1 and spec 4.3: the setting decides whether the writer's
    # foreign builds and kino's own builds (0b) render. One turned on
    # after a batch's first fingerprint read and off again once its renders
    # read it must leave no manifest rendered while it was on.
    @tag :tmp_dir
    test "the setting turned on during a batch and off again leaves no stale manifest",
         %{tmp_dir: dir} do
      # Listed while the setting is off too, through a plain build.
      ingest_toolchain_build("kino_vega_lite", "0.1.12", compile_env_rule: 1)
      BatchHooks.signing_key!(dir)

      for name <- ["kino_vega_lite", "kino"] do
        on!()
        reads = BatchHooks.settings_reads(name)
        off!()

        hook = BatchHooks.flip_during_render(&on!/0, &off!/0, reads)
        {:ok, _b1} = Portal.BatchHooks.build_and_sign()
        assert BatchHooks.flipped?(hook), name

        {:ok, b2} = Portal.BatchHooks.build_and_sign()

        case {Batches.manifests(b2)[name], Manifests.render(name)} do
          {nil, :none} ->
            :ok

          {sha, {:ok, fresh}} when is_binary(sha) ->
            {:ok, bytes} = Manifests.read(sha)
            assert bytes == fresh, name
            refute bytes =~ "foreign_priv", name

          other ->
            flunk("#{name}: the batch and a fresh render differ: #{inspect(other)}")
        end
      end
    end

    test "flipping the setting changes the fingerprints of kino and the writer only" do
      off!()
      before = Catalog.precompiled_fingerprints()
      on!()
      now = Catalog.precompiled_fingerprints()
      changed = for {name, fp} <- now, before[name] != fp, do: name
      assert Enum.sort(changed) == ["kino", "kino_vega_lite"]
    end
  end

  defp restore_withheld(nil), do: Application.delete_env(:portal, Portal.Precompiled.Withheld)
  defp restore_withheld(old), do: Application.put_env(:portal, Portal.Precompiled.Withheld, old)
end
