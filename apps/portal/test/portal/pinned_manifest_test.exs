defmodule Portal.PinnedManifestTest do
  # Pinned builds are served only as `closure_only` entries, under the lock
  # they were built with, and every lever that withdraws a build,
  # the files route and the batch fingerprint cover them.
  use Portal.DataCase, async: false

  import Portal.PinnedFixtures
  import Portal.PrecompiledFixtures, only: [plugin_registry: 0, plugin_registry: 1]

  alias Portal.{Catalog, ManifestView}
  alias Portal.Precompiled.{DeterministicRevocation, ToolchainRevocation}

  @b String.duplicate("b", 64)

  defp version(name) do
    case Catalog.precompiled_manifest(name) do
      %{"versions" => %{"1.0.0" => version}} -> version
      other -> other
    end
  end

  # Every entry of `version` is a closure-only build that is not a sibling:
  # those entries.
  defp closure!(version) do
    entries = ManifestView.entries(version, closure: true)
    assert entries == ManifestView.entries(version, :all)
    entries
  end

  defp ingested(opts \\ []) do
    name = unique()
    pins = pins(name)
    {:ok, row} = ingest(name, pins, opts)
    %{name: name, pins: pins, row: row, sha: sha("beam-" <> name)}
  end

  defp dep(name, version),
    do: %{"name" => name, "hex" => name, "version" => version, "checksum" => @b}

  test "a pinned build is listed closure-only, with the lock it was built with" do
    %{name: name, row: row} = ingested()

    assert [entry] = closure!(version(name))
    assert entry["target"] == "pure_elixir"
    assert entry["build"]["deps"] == row.deps_lock
    assert entry["build"]["variant"] == "pinned"
    assert entry["build"]["run_id"] == row.run_id
    refute Map.has_key?(entry, :closure_only)
    assert entry["closure_only"] == true
    assert name in Catalog.packages_with_precompiled_files()
  end

  test "a skipped or withheld pinned build is not served" do
    name = unique()
    {:ok, _} = ingest(name, pins(name), lock: %{})
    assert version(name) == nil

    withheld = unique()
    lv = pins(withheld, [dep("phoenix_live_view", "1.0.0")])
    {:ok, row} = ingest(withheld, lv, compile_env_rule: nil)
    assert version(withheld) == nil
    refute Catalog.published_sha256?(sha("beam-" <> withheld))
    assert row.status == :pass
  end

  # Review S5 S1: a pinned build that ran a rebar3 plugin is withheld while
  # Hex has a release of it nobody reviewed, and served again once it is.
  test "a pinned build that ran a watched plugin is withheld, and served again once reviewed" do
    plugins = %{
      "rebar3_plugins" => [%{"owner" => "dep", "name" => "rebar3_hex", "version" => "7.5.0"}]
    }

    %{name: name, sha: sha} = ingested(observations: plugins)
    reviewed = Compatibility.RebarPlugins.pins()["rebar3_hex"] |> Map.keys()

    # A watch never written withholds it too (review S5 R4).
    assert version(name) == nil

    Portal.Precompiled.PluginWatch.refresh(plugin_registry())

    assert [_] = closure!(version(name))

    watch = &Portal.Precompiled.PluginWatch.refresh(plugin_registry([{"rebar3_hex", &1}]))

    watch.(reviewed ++ ["9.0.0"])
    assert version(name) == nil
    refute Catalog.published_sha256?(sha)
    refute name in Catalog.packages_with_precompiled_files()

    watch.(reviewed)
    assert [_] = closure!(version(name))
    assert Catalog.published_sha256?(sha)
  end

  # Review S5 S1: a pinned host build with no plugin record whose compile
  # fetched a plugin is rebuilt by no requeue: the sweep marks it.
  test "a pinned build with the plugin mark and no record is withheld by the sweep" do
    mark = %{"os_type_reads" => [%{"module" => "pubkey_os_cacerts", "function" => "on_load"}]}
    %{name: name, sha: sha} = ingested(observations: mark)
    %{name: plain} = ingested(observations: %{"os_type_reads" => []})
    Portal.Precompiled.PluginWatch.refresh(plugin_registry())

    # Marked by its own ingest (review S5 final N1), before any sweep.
    assert version(name) == nil
    assert [_] = closure!(version(plain))

    # From before os_type_reads, with a release in its lock that runs
    # rebar3_hex (mimerl 1.0.0, `PluginWatch.Declared`).
    old = unique()
    mimerl = [%{"name" => "mimerl", "hex" => "mimerl", "version" => "1.0.0", "checksum" => @b}]
    {:ok, _row} = ingest(old, pins(old, mimerl), observations: %{"problems" => []})
    assert version(old) == nil

    # Ones an older release ingested are marked by the sweep.
    Portal.Repo.query!("DELETE FROM rebar3_plugin_runs WHERE package = '*'", [])
    assert [_] = closure!(version(name))
    assert [_] = closure!(version(old))

    assert :ok = Portal.Precompiled.PluginWatch.mark_unrecorded()
    assert version(name) == nil
    refute Catalog.published_sha256?(sha)
    assert version(old) == nil
    assert [_] = closure!(version(plain))
  end

  test "rule-2 revocation reaches a pinned build, the files route and the fingerprint follow" do
    %{name: name, sha: sha} = ingested()
    before = Catalog.precompiled_fingerprints()[name]
    assert before =~ "|pinned:"
    assert Catalog.published_sha256?(sha)

    assert {:dry_run, [%{kind: :pinned_build, variant: "pinned"}]} =
             ToolchainRevocation.revoke(package: name, everything: true)

    assert {:revoked, 1, [%{kind: :pinned_build}], at} =
             ToolchainRevocation.revoke(dry_run: false, package: name, everything: true)

    refute Catalog.published_sha256?(sha)
    assert version(name) == nil
    assert Catalog.precompiled_fingerprints()[name] != before
    assert {^at, 1} = List.last(ToolchainRevocation.revocations())

    assert {:ok, 1} = ToolchainRevocation.undo(at)
    assert Catalog.published_sha256?(sha)
  end

  # A bump freezes the older pinned rows, which stay served: the lever still
  # reaches them unless the call names only the new version.
  test "rule-2 revocation reaches a pinned build of an older builder version" do
    %{name: name, row: row} = ingested()
    previous = Application.fetch_env!(:portal, Portal.Toolchains)
    on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, previous) end)

    Application.put_env(
      :portal,
      Portal.Toolchains,
      Keyword.put(previous, :builder_version, row.builder_version + 1)
    )

    assert {:dry_run, []} =
             ToolchainRevocation.revoke(
               package: name,
               everything: true,
               builder_version: row.builder_version + 1
             )

    assert {:revoked, 1, [%{kind: :pinned_build, id: id}], _at} =
             ToolchainRevocation.revoke(dry_run: false, package: name, everything: true)

    assert id == row.id
  end

  test "revoke_run/1 revokes a pinned build by its run id" do
    %{name: name, row: row, sha: sha} = ingested()
    before = Catalog.precompiled_fingerprints()[name]

    assert {:ok, %Catalog.PinnedBuild{revoked_reason: "run revoked"}} =
             Catalog.revoke_run(row.run_id)

    refute Catalog.published_sha256?(sha)
    assert version(name) == nil
    assert Catalog.precompiled_fingerprints()[name] != before
  end

  test "a package without pinned builds keeps the fingerprint it had" do
    %{name: name} = ingested()
    other = unique()

    {:ok, _tb} =
      Portal.Catalog.Ingestion.ingest_toolchain(
        result(other, pins(other)) |> Map.put("requested_optional_deps", "include"),
        other
        |> opts(pins(other), files(["beam-" <> other]))
        |> Map.drop([:pins, :pin_hash, :target])
      )

    fingerprints = Catalog.precompiled_fingerprints()
    assert fingerprints[name] =~ "|pinned:"
    refute fingerprints[other] =~ "|pinned:"
  end

  # The publishing gate (`@served_pinned_clause`) reads the builder's row,
  # so the batch fingerprint must carry that row's state, as a run's does
  # (`Portal.Catalog.PublishingGateTest`), or a batch keeps serving a build
  # whose builder stopped publishing.
  test "the fingerprint follows the publishing flag of a pinned build's builder" do
    builder =
      Portal.Builders.Builder
      |> Ash.Changeset.for_create(:enrol, %{
        name: unique(),
        fingerprint: "fp-" <> unique(),
        cert_pem: "p",
        cert_expires_at: DateTime.utc_now(),
        enrolled_at: DateTime.utc_now()
      })
      |> Ash.create!(domain: Portal.Builders)

    {:ok, builder} = Portal.Builders.set_publishing(builder, true)
    name = unique()
    pins = pins(name)

    {:ok, _row} =
      Catalog.Ingestion.ingest_pinned(
        result(name, pins),
        name |> opts(pins, files(["beam-" <> name])) |> Map.put(:builder_id, builder.id)
      )

    assert [_] = closure!(version(name))
    before = Catalog.precompiled_fingerprints()[name]

    {:ok, _} = Portal.Builders.set_publishing(builder, false)
    assert version(name) == nil
    assert Catalog.precompiled_fingerprints()[name] != before
  end

  test "at most 8 closures of one version are listed" do
    name = unique()

    for i <- 1..9 do
      pins = pins(name, [dep("decimal", "2.3.#{i}")])
      {:ok, _} = ingest(name, pins, beams: ["beam-#{name}-#{i}"])
    end

    assert listed = closure!(version(name))
    assert length(listed) == 8
    assert listed |> Enum.map(& &1["build"]["deps"]) |> Enum.uniq() |> length() == 8
  end

  # A bump freezes the older pinned builds, which pre-fix clients still take:
  # builds of the new version, on the fixed compiler, must not push them out
  # of the listing. The cap counts each side of the OTP compiler floor apart.
  describe "the cap per compiler side" do
    defp set_config(kv) do
      previous = Application.fetch_env!(:portal, Portal.Toolchains)
      on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, previous) end)
      Application.put_env(:portal, Portal.Toolchains, Keyword.merge(previous, kv))
    end

    defp ingest_at!(name, pins, beam, otp_full, finished_at) do
      result =
        name
        |> result(pins, beams: [beam], otp_full: otp_full)
        |> Map.put("finished_at", finished_at)

      {:ok, row} = Portal.Catalog.Ingestion.ingest_pinned(result, opts(name, pins, files([beam])))
      row
    end

    defp decimals(name, compiler) do
      name
      |> version()
      |> closure!()
      |> Enum.filter(&(&1["build"]["otp_compiler"] == compiler))
      |> Enum.map(&get_in(&1, ["build", "deps", "decimal", "version"]))
      |> Enum.sort()
    end

    defp only_v2?(entry, name),
      do: Enum.any?(entry["ebin"] || [], &(&1["sha256"] == sha("v2-#{name}")))

    defp listed_by_compiler(name) do
      name |> version() |> closure!() |> Enum.frequencies_by(& &1["build"]["otp_compiler"])
    end

    test "8 newer builds on the fixed side leave 8 older pre-fix builds listed" do
      name = unique()
      sets = for i <- 1..8, do: pins(name, [dep("decimal", "2.3.#{i}")])

      set_config(builder_version: 1, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(sets) do
        row = ingest_at!(name, pins, "v1-#{name}-#{i}", "28.5.0.2", "2026-11-19T10:00:00Z")
        assert row.status == :pass and row.builder_version == 1
      end

      assert listed_by_compiler(name) == %{"28.5.0.2" => 8}

      set_config(builder_version: 2, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(sets) do
        row = ingest_at!(name, pins, "v2-#{name}-#{i}", "28.5.0.10", "2026-12-12T10:00:00Z")
        assert row.status == :pass and row.builder_version == 2
      end

      assert listed_by_compiler(name) == %{"28.5.0.2" => 8, "28.5.0.10" => 8}
    end

    test "each side keeps its own cap of 8, newest first" do
      name = unique()
      set_config(builder_version: 1, fixed_compiler_from: 2)

      for i <- 1..9 do
        pins = pins(name, [dep("decimal", "2.3.#{i}")])
        ingest_at!(name, pins, "v1-#{name}-#{i}", "28.5.0.2", "2026-11-#{10 + i}T10:00:00Z")
      end

      set_config(builder_version: 2, fixed_compiler_from: 2)

      for i <- 1..9 do
        pins = pins(name, [dep("decimal", "2.4.#{i}")])
        ingest_at!(name, pins, "v2-#{name}-#{i}", "28.5.0.10", "2026-12-#{10 + i}T10:00:00Z")
      end

      listed = name |> version() |> closure!()

      assert Enum.frequencies_by(listed, & &1["build"]["otp_compiler"]) ==
               %{"28.5.0.2" => 8, "28.5.0.10" => 8}

      decimals = listed |> Enum.map(&get_in(&1, ["build", "deps", "decimal", "version"]))
      refute "2.3.1" in decimals
      refute "2.4.1" in decimals
    end

    # A compiler another run recorded (a backfill of an older build) says
    # nothing of this build: it is on the unknown side.
    test "a compiler recorded by another run counts as unknown" do
      build = fn i, compiler, recorded_by ->
        %Portal.Catalog.PinnedBuild{
          version: "1.0.0",
          target: "pure_elixir",
          system_version: nil,
          otp: "28",
          otp_compiler: compiler,
          otp_compiler_run_id: recorded_by,
          run_id: "run-#{i}",
          finished_at: DateTime.add(~U[2026-12-01 00:00:00Z], i, :day)
        }
      end

      own = for i <- 1..8, do: build.(i, "28.5.0.10", "run-#{i}")
      foreign = for i <- 9..16, do: build.(i, "28.5.0.10", "run-other")

      kept = Portal.Pins.Served.cap(own ++ foreign)
      assert length(kept) == 16

      assert Enum.sort(Enum.map(kept, & &1.run_id)) ==
               Enum.sort(Enum.map(own ++ foreign, & &1.run_id))
    end

    # A build with no compiler recorded by its own run is on the unknown
    # side, apart from both: it never takes a place of a known side.
    test "builds with no recorded compiler are capped on a side of their own" do
      name = unique()

      for i <- 1..9 do
        {:ok, _} =
          ingest(name, pins(name, [dep("decimal", "2.3.#{i}")]), beams: ["u-#{name}-#{i}"])
      end

      set_config(builder_version: 2, fixed_compiler_from: 2)

      for i <- 1..3 do
        pins = pins(name, [dep("decimal", "2.4.#{i}")])
        ingest_at!(name, pins, "v2-#{name}-#{i}", "28.5.0.10", "2026-12-12T10:00:00Z")
      end

      assert listed_by_compiler(name) == %{nil => 8, "28.5.0.10" => 3}
    end

    # Review N1: a v1 and a v2 build of one closure on the same side are one
    # manifest entry, so they must take one place of the cap, not two.
    test "two builder versions of one closure on one side take one place" do
      name = unique()
      sets = for i <- 1..8, do: pins(name, [dep("decimal", "2.3.#{i}")])

      set_config(builder_version: 1, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(sets) do
        ingest_at!(name, pins, "v1-#{name}-#{i}", "28.5.0.10", "2026-12-10T10:00:00Z")
      end

      set_config(builder_version: 2, fixed_compiler_from: 2)

      for {pins, i} <- sets |> Enum.with_index() |> Enum.drop(4) do
        ingest_at!(name, pins, "v2-#{name}-#{i}", "28.5.0.10", "2026-12-12T10:00:00Z")
      end

      listed = name |> version() |> closure!()
      assert length(listed) == 8
      assert listed |> Enum.map(& &1["build"]["deps"]) |> Enum.uniq() |> length() == 8
    end

    test "an older builder version alone on its side stays listed" do
      name = unique()
      pins = pins(name, [dep("decimal", "2.3.1")])

      set_config(builder_version: 1, fixed_compiler_from: 2)
      ingest_at!(name, pins, "v1-#{name}", "28.5.0.2", "2026-12-10T10:00:00Z")
      set_config(builder_version: 2, fixed_compiler_from: 2)
      ingest_at!(name, pins, "v2-#{name}", "28.5.0.10", "2026-12-12T10:00:00Z")

      assert listed_by_compiler(name) == %{"28.5.0.2" => 1, "28.5.0.10" => 1}
    end

    # Fix round 1, ruling 5 (review Fable F1): a closure ranks by its first
    # build, so a rebuild takes its v1 row's place, never a newer one.
    test "rebuilds of frozen closures leave the newer demand builds listed" do
      name = unique()
      old = for i <- 1..8, do: pins(name, [dep("decimal", "2.3.#{i}")])
      live = for i <- 1..8, do: pins(name, [dep("decimal", "2.4.#{i}")])

      set_config(builder_version: 1, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(old),
          do: ingest_at!(name, pins, "v1-#{name}-#{i}", "28.5.0.2", "2026-11-19T10:00:00Z")

      set_config(builder_version: 2, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(live),
          do: ingest_at!(name, pins, "v2-#{name}-#{i}", "28.5.0.10", "2026-12-12T10:00:00Z")

      for {pins, i} <- Enum.with_index(old),
          do: ingest_at!(name, pins, "rb-#{name}-#{i}", "28.5.0.10", "2026-12-13T10:00:00Z")

      assert decimals(name, "28.5.0.10") == Enum.map(1..8, &"2.4.#{&1}")
      assert decimals(name, "28.5.0.2") == Enum.map(1..8, &"2.3.#{&1}")
    end

    # Fix round 2 (Fable R1): the rank time is the closure's first build over
    # every row, so retiring the v1 twins does not let their rebuilds rank new.
    test "revoking the v1 twins of rebuilt closures leaves the demand builds listed" do
      name = unique()
      old = for i <- 1..8, do: pins(name, [dep("decimal", "2.3.#{i}")])
      live = for i <- 1..8, do: pins(name, [dep("decimal", "2.4.#{i}")])

      set_config(builder_version: 1, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(old),
          do: ingest_at!(name, pins, "v1-#{name}-#{i}", "28.5.0.2", "2026-11-19T10:00:00Z")

      set_config(builder_version: 2, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(live),
          do: ingest_at!(name, pins, "v2-#{name}-#{i}", "28.5.0.10", "2026-12-12T10:00:00Z")

      for {pins, i} <- Enum.with_index(old),
          do: ingest_at!(name, pins, "rb-#{name}-#{i}", "28.5.0.10", "2026-12-13T10:00:00Z")

      assert {:revoked, 8, _rows, _at} =
               ToolchainRevocation.revoke(
                 dry_run: false,
                 everything: true,
                 builder_version: 1,
                 package: name
               )

      assert decimals(name, "28.5.0.2") == []
      assert decimals(name, "28.5.0.10") == Enum.map(1..8, &"2.4.#{&1}")
    end

    # An older `error` is no verdict: the feed builds its set again on
    # demand, and that build ranks at its own time.
    test "an older error gives a demand build no early rank" do
      name = unique()
      errored = pins(name, [dep("decimal", "2.5.0")])
      others = for i <- 1..8, do: pins(name, [dep("decimal", "2.4.#{i}")])

      set_config(builder_version: 1, fixed_compiler_from: 2)

      package =
        Portal.Catalog.Package
        |> Ash.Changeset.for_create(:create, %{name: name})
        |> Ash.create!(domain: Catalog)

      Portal.Catalog.PinnedBuild
      |> Ash.Changeset.for_create(:upsert, %{
        package_id: package.id,
        version: "1.0.0",
        pin_hash: errored["hash"],
        target: "pure_elixir",
        system_version: "",
        toolchain: "1.20/28",
        builder_version: 1,
        config_variant: "default",
        pins: errored,
        status: :error,
        finished_at: ~U[2026-11-01 10:00:00Z]
      })
      |> Ash.create!(domain: Catalog)

      set_config(builder_version: 2, fixed_compiler_from: 2)

      for {pins, i} <- Enum.with_index(others),
          do: ingest_at!(name, pins, "o-#{name}-#{i}", "28.5.0.10", "2026-12-0#{i + 1}T10:00:00Z")

      ingest_at!(name, errored, "e-#{name}", "28.5.0.10", "2026-12-12T10:00:00Z")

      assert "2.5.0" in decimals(name, "28.5.0.10")
      refute "2.4.1" in decimals(name, "28.5.0.10")
    end

    # Ruling 6 (Fable F2, Opus L4): one entry per closure and side is picked
    # among the builds this host can list.
    test "a v2 rebuild whose files this host lacks leaves its v1 twin listed" do
      name = unique()
      pins = pins(name, [dep("decimal", "2.3.1")])

      set_config(builder_version: 1, fixed_compiler_from: 2)
      ingest_at!(name, pins, "v1-#{name}", "28.5.0.10", "2026-12-10T10:00:00Z")
      set_config(builder_version: 2, fixed_compiler_from: 2)
      ingest_at!(name, pins, "v2-#{name}", "28.5.0.10", "2026-12-12T10:00:00Z")

      assert [only] = name |> version() |> closure!()
      assert only_v2?(only, name)

      File.rm!(Portal.ArtifactStore.blob_path(sha("v2-#{name}")))

      assert [v1] = name |> version() |> closure!()
      refute only_v2?(v1, name)
    end

    # Fix round 2 (Fable R5): only toolchain-path pinned entries are deduped
    # across tags; firmware run variants and firmware pinned builds pass.
    test "the cross-tag pick touches only pure_elixir pinned entries" do
      entry = fn target, variant, run, day ->
        build = %{
          "elixir" => "1.20.0",
          "otp" => "28",
          "otp_compiler" => "28.5.0.10",
          "deps" => %{"decimal" => %{"version" => "2.3.1"}},
          "run_id" => run,
          "variant" => variant
        }

        {"1.0.0", DateTime.add(~U[2026-12-01 00:00:00Z], day, :day),
         %{"target" => target, "build" => build, closure_only: true}}
      end

      pure_v1 = entry.("pure_elixir", "pinned", "v1", 1)
      pure_v2 = entry.("pure_elixir", "pinned", "v2", 2)
      fw_run = entry.("nerves_system_rpi4", nil, "run", 1)
      fw_pinned = entry.("nerves_system_rpi4", "pinned", "fw", 2)
      fw_pinned_old = entry.("nerves_system_rpi4", "pinned", "fw-old", 1)

      list = [
        {:closure, pure_v1},
        {{:foreign, :closure}, pure_v2},
        {:closure, fw_run},
        {{:foreign, :closure}, fw_pinned},
        {:closure, fw_pinned_old}
      ]

      assert Catalog.one_pinned_per_closure(list) == List.delete_at(list, 0)
    end

    test "cap/1 counts the builder versions of one closure on one side as one place" do
      build = fn closure, builder_version, toolchain, compiler, day ->
        %Portal.Catalog.PinnedBuild{
          version: "1.0.0",
          target: "pure_elixir",
          system_version: "",
          toolchain: toolchain,
          pin_hash: "c#{closure}",
          builder_version: builder_version,
          otp: "28",
          otp_compiler: compiler,
          otp_compiler_run_id: "run-#{closure}-#{builder_version}-#{toolchain}",
          run_id: "run-#{closure}-#{builder_version}-#{toolchain}",
          finished_at: DateTime.add(~U[2026-12-01 00:00:00Z], day, :day)
        }
      end

      # Nine closures, each built at v1 and again at v2 on the same side:
      # eight places, both rows of each kept closure.
      twins =
        for c <- 1..9, bv <- [1, 2], do: build.(c, bv, "1.19/28", "28.5.0.10", c + 10 * bv)

      kept = Portal.Pins.Served.cap(twins)
      assert kept |> Enum.map(& &1.pin_hash) |> Enum.uniq() |> length() == 8
      assert length(kept) == 16
      # Ranked by first build: the closure first built earliest is the one out.
      refute "c1" in Enum.map(kept, & &1.pin_hash)

      # Another toolchain is another closure, with a place of its own.
      eight = for c <- 1..8, do: build.(c, 1, "1.19/28", "28.5.0.10", c)
      kept = Portal.Pins.Served.cap([build.(8, 1, "1.20/28", "28.5.0.10", 0) | eight])
      assert Enum.sort(kept) == Enum.sort(eight)
    end
  end

  test "a pinned build's sibling is served as a closure-only sibling and revocable" do
    {:ok, _} = Portal.Settings.save(%{deterministic_builds_enabled: true})
    name = unique()
    pins = pins(name)
    {normal, sibling} = beam_pair(name)

    sibling_build =
      result(name, pins)["toolchain_build"]
      |> Map.merge(%{
        "erl_compiler_options" => ["deterministic"],
        "file_manifest" => %{"ebin" => [entry("ebin/m0.beam", sibling)], "priv" => []}
      })

    result = result(name, pins, beams: [normal], sibling: sibling_build)

    {:ok, _row} =
      Catalog.Ingestion.ingest_pinned(result, opts(name, pins, files([normal, sibling])))

    version = version(name)
    assert [pinned, entry] = version["builds"]
    assert ManifestView.entries(version, closure: true) == [pinned]
    assert ManifestView.entries(version, closure: true, sibling: true) == [entry]
    assert entry["build"]["erl_compiler_options"] == ["deterministic"]
    assert Catalog.published_sha256?(sha(sibling))

    assert {:revoked, 1, [%{variant: "pinned"}], _at} =
             DeterministicRevocation.revoke(dry_run: false, package: name)

    refute Catalog.published_sha256?(sha(sibling))
    assert Catalog.published_sha256?(sha(normal))
  end

  # Phase 2: a pinned firmware build (`Portal.Pins.FirmwareBuild`).
  describe "a pinned firmware build" do
    defp ingested_firmware(opts \\ []) do
      name = unique()
      pins = pins(name)
      {:ok, row} = ingest_firmware(name, pins, opts)
      %{name: name, pins: pins, row: row, sha: sha("beam-" <> name)}
    end

    # Review focus 4: only as an entry a client takes only when it compares
    # the env closure.
    test "is listed closure-only, at its target and release" do
      %{name: name, row: row, sha: sha} = ingested_firmware()

      assert [entry] = closure!(version(name))
      assert entry["target"] == "nerves_system_rpi4"
      assert entry["build"]["system_version"] == "2.1.2"
      assert entry["build"]["mix_target"] == "rpi4"
      assert entry["build"]["deps"] == row.deps_lock
      assert entry["build"]["variant"] == "pinned"
      assert entry["build"]["elixir"] == "1.20.5" and entry["build"]["otp"] == "29"
      assert entry["build"]["run_id"] == row.run_id
      assert entry["build"]["compile_env"] == []
      assert [%{"path" => "ebin/m0.beam", "sha256" => ^sha}] = entry["ebin"]
      refute Map.has_key?(entry, :closure_only)

      assert Catalog.published_sha256?(sha)
      assert name in Catalog.packages_with_precompiled_files()
      assert Catalog.precompiled_fingerprints()[name] =~ "|pinned:"
    end

    # Review focus 1: the client takes a build that says `native: false`, or
    # native and portable, on another release of the system; a pinned build
    # is served at its own release only.
    test "never carries native false or portable" do
      %{name: name, row: row} = ingested_firmware()
      assert row.native == false and row.portable == true

      assert [%{"build" => build}] = closure!(version(name))

      for key <- ["native", "portable", "elf"],
          do: refute(Map.has_key?(build, key), key)

      assert build["otp_full"] == "29.0.6"

      assert build["toolchain"] == %{
               "package" => "nerves_toolchain_aarch64_nerves_linux_gnu",
               "version" => "15.3.1"
             }

      Portal.Repo.query!(
        "UPDATE catalog_pinned_builds SET native = true, portable = true, elf_needs = $2 " <>
          "WHERE id = $1",
        [Ecto.UUID.dump!(row.id), %{"libc.so.6" => ["GLIBC_2.17"]}]
      )

      assert [%{"build" => build}] = closure!(version(name))
      assert build["native"] == true
      assert build["elf"] == %{"needs" => %{"libc.so.6" => ["GLIBC_2.17"]}}
      refute Map.has_key?(build, "portable")
    end

    # Stream S11: a judge pass whose inputs were recorded traced the build at
    # moved Nerves roots and bound its beams to the published ones, so the
    # system's paths and release reach none of them, and every read is one
    # a client compares. Its ABI facts are then a system result's.
    test "a judge pass with recorded inputs carries native false and portable" do
      pass = %{"status" => "pass", "reason" => nil, "classes" => []}
      %{name: name, row: row} = ingested_firmware(judge: pass)
      assert row.native == false and row.portable == true and row.compile_inputs == []

      assert [%{"build" => build}] = closure!(version(name))
      assert build["native"] == false
      assert build["portable"] == true
      assert build["otp_full"] == "29.0.6"

      for {judge, inputs} <- [
            {%{"status" => "unjudged", "reason" => "run budget exhausted", "classes" => []}, []},
            {pass, nil}
          ] do
        %{name: name} = ingested_firmware(judge: judge, firmware: %{"compile_inputs" => inputs})
        assert [%{"build" => build}] = closure!(version(name))

        for key <- ["native", "portable", "elf"],
            do: refute(Map.has_key?(build, key), "#{key} #{inspect(judge)}")
      end
    end

    test "a skipped one is not served" do
      %{name: name, sha: sha} = ingested_firmware(system_version: "2.2.0")
      assert version(name) == nil
      refute Catalog.published_sha256?(sha)
    end

    test "revoke_run/1 reaches it" do
      %{name: name, row: row, sha: sha} = ingested_firmware()

      assert {:ok, %Catalog.PinnedBuild{revoked_reason: "run revoked"}} =
               Catalog.revoke_run(row.run_id)

      assert version(name) == nil
      refute Catalog.published_sha256?(sha)
    end

    # The 8-closure cap counts per release: two releases of one target are
    # each their own key.
    test "two releases of one target are listed side by side" do
      name = unique()
      pins = pins(name)
      {:ok, _} = ingest_firmware(name, pins)

      {:ok, _} =
        ingest_firmware(name, pins,
          system_version: "2.2.0",
          beams: ["beam-#{name}-2"],
          job: [system_version: "2.2.0"]
        )

      assert listed = closure!(version(name))

      assert listed |> Enum.map(& &1["build"]["system_version"]) |> Enum.sort() == [
               "2.1.2",
               "2.2.0"
             ]
    end
  end
end
