defmodule Portal.Precompiled.ToolchainRevocationTest do
  # Not async: swaps the `Portal.Toolchains` application env and ingests into
  # the shared catalog.
  use Portal.DataCase, async: false

  require Ash.Query

  import Portal.PrecompiledFixtures

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, Package, SystemResult, ToolchainBuild}
  alias Portal.Precompiled.{Batches, PureElixirWithdrawal, ToolchainRevocation}

  @pure %{"nif_language" => nil, "port_languages" => [], "compatibility_basis" => "pure_elixir"}
  @day 86_400
  @env [%{"app" => "demo", "key" => "mode", "value" => "x"}]
  @cmd "calls System.cmd/2"
  @fixture Path.join([__DIR__, "..", "..", "support", "fixtures", "result.json"])

  setup do
    previous = Application.fetch_env!(:portal, Portal.Toolchains)

    Application.put_env(
      :portal,
      Portal.Toolchains,
      Keyword.merge(previous,
        builder_version: 1,
        images: [%{toolchain: "1.19/28", image: "ncc-worker:elixir-1.19-otp-28"}]
      )
    )

    on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, previous) end)
    :ok
  end

  defp run!(name, version) do
    {:ok, _run} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => version, "native_components" => @pure},
          "finished_at" => "2026-10-20T10:00:00Z",
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          run_id: "run-#{name}-#{version}-#{System.unique_integer([:positive])}",
          image_digest: "sha256:x",
          files_dir: System.tmp_dir!(),
          package: name,
          version: version
        }
      )

    :ok
  end

  # `marked: true` gives the row the R5 mark: rule 1 next to a `compile_env`.
  defp row!(name, version, status, opts) do
    package = Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog)
    marked? = Keyword.get(opts, :marked, false)

    ToolchainBuild
    |> Ash.Changeset.for_create(:create, %{
      package_id: package.id,
      version: version,
      toolchain: Keyword.get(opts, :toolchain, "1.19/28"),
      builder_version: Keyword.get(opts, :builder_version, 1),
      variant: Keyword.get(opts, :variant, :with),
      config_variant: Keyword.get(opts, :config_variant, "default"),
      status: status,
      reason: Keyword.get(opts, :reason),
      deps_lock: %{},
      compile_env_rule: if(marked?, do: 1),
      compile_env: if(marked?, do: @env),
      portability_rule: Keyword.get(opts, :rule),
      rule1_reason: Keyword.get(opts, :rule1_reason),
      judge_revision: Keyword.get(opts, :judge_revision),
      run_id: "tc-#{name}-#{version}-#{System.unique_integer([:positive])}",
      finished_at: Keyword.get(opts, :finished_at, ago(30 * @day))
    })
    |> Ash.create!(domain: Catalog)
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp seed! do
    run!("phoenix", "1.8.16")
    added = row!("phoenix", "1.8.16", :pass, rule: 2, rule1_reason: @cmd, marked: true)
    run!("jason", "1.4.5")
    plain = row!("jason", "1.4.5", :pass, rule: 2, marked: true)
    run!("old", "1.0.0")
    rule1 = row!("old", "1.0.0", :pass, rule1_reason: @cmd, marked: true)
    %{added: added, plain: plain, rule1: rule1}
  end

  defp reload(%ToolchainBuild{} = row), do: Ash.get!(ToolchainBuild, row.id, domain: Catalog)
  defp reload(%SystemResult{} = row), do: Ash.get!(SystemResult, row.id, domain: Catalog)

  # Whether jason's manifest lists a `pure_elixir` build of `version`.
  defp pure_elixir_listed?(version) do
    builds = get_in(Catalog.precompiled_manifest("jason") || %{}, ["versions", version, "builds"])
    Enum.any?(builds || [], &(&1["target"] == "pure_elixir"))
  end

  defp backlog_names,
    do: Enum.map(Catalog.toolchain_backlog("1.19/28", 1, 100), & &1.package)

  describe "toolchain builds" do
    test "a dry run lists only builds rule 2 added and writes nothing" do
      %{added: added} = seed!()
      added_id = added.id

      assert {:dry_run,
              [
                %{
                  kind: :toolchain_build,
                  package: "phoenix",
                  version: "1.8.16",
                  toolchain: "1.19/28",
                  variant: "with",
                  config_variant: "default",
                  rule1_reason: @cmd,
                  id: ^added_id
                }
              ]} = ToolchainRevocation.revoke(all: true)

      assert {:dry_run, [_]} = ToolchainRevocation.revoke()
      assert reload(added).revoked_at == nil
      assert ToolchainRevocation.revocations() == []
    end

    # Every builder version by default: a bump freezes the older rows, which
    # stay served, so the lever must still reach them.
    test "only a pass and an unrevoked row are revoked, at any builder version" do
      run!("phoenix", "1.8.16")
      old = row!("phoenix", "1.8.16", :pass, rule: 2, rule1_reason: @cmd, builder_version: 0)
      row!("phoenix", "1.8.16", :skipped, rule: 2, rule1_reason: @cmd, variant: :without)
      old_id = old.id

      assert {:dry_run, [%{id: ^old_id, builder_version: 0}]} =
               ToolchainRevocation.revoke(all: true)

      assert {:dry_run, []} = ToolchainRevocation.revoke(all: true, builder_version: 1)
    end

    test "acting needs a filter; it revokes, unserves and is undone by its timestamp" do
      %{plain: plain, rule1: rule1} = seed!()
      # A served rule-2 addition: its file is in the artifact store.
      added = ingest_toolchain_build("served", "1.0.0", portability_rule: 2, rule1_reason: @cmd)

      assert "served" in Catalog.packages_with_precompiled_files()
      assert {:error, :filter_required} = ToolchainRevocation.revoke(dry_run: false)

      assert {:revoked, 1, [%{package: "served", id: added_id}], at} =
               ToolchainRevocation.revoke(dry_run: false, package: "served", version: "1.0.0")

      assert added_id == added.id
      assert %{revoked_at: %DateTime{}, revoked_reason: "rule 2 revoked"} = reload(added)
      assert reload(plain).revoked_at == nil
      assert reload(rule1).revoked_at == nil
      refute "served" in Catalog.packages_with_precompiled_files()
      assert [{^at, 1}] = ToolchainRevocation.revocations()

      assert {:ok, 1} = ToolchainRevocation.undo(at)
      assert %{revoked_at: nil, revoked_reason: nil} = reload(added)
      assert "served" in Catalog.packages_with_precompiled_files()
      assert ToolchainRevocation.revocations() == []
    end

    test "a version needs its package" do
      assert_raise ArgumentError, fn -> ToolchainRevocation.revoke(version: "1.0.0") end
      assert_raise ArgumentError, fn -> ToolchainRevocation.revoke(all: true, limit: 0) end
    end

    test "a revoked row is not rebuilt by the backlog" do
      run!("phoenix", "1.8.16")
      # Unmarked and a month old: a pass the backlog refreshes.
      row!("phoenix", "1.8.16", :pass, rule: 2, rule1_reason: @cmd)
      assert "phoenix" in backlog_names()

      {:revoked, 1, _, _} =
        ToolchainRevocation.revoke(dry_run: false, rule1_prefix: "calls System.cmd/")

      refute "phoenix" in backlog_names()
    end

    test "rule1_prefix narrows by what rule 1 said" do
      seed!()
      run!("shell", "1.0.0")
      row!("shell", "1.0.0", :pass, rule: 2, rule1_reason: "calls os:cmd/1", marked: true)

      assert {:dry_run, [%{package: "shell"}]} =
               ToolchainRevocation.revoke(rule1_prefix: "calls os:cmd/")

      assert {:revoked, 1, [%{package: "phoenix"}], _} =
               ToolchainRevocation.revoke(dry_run: false, rule1_prefix: "calls System.cmd/")
    end

    test "limit caps one call, and the rows returned are exactly the ones revoked" do
      ids =
        for i <- 1..3 do
          run!("p#{i}", "1.0.0")
          row!("p#{i}", "1.0.0", :pass, rule: 2, rule1_reason: "calls os:cmd/1", marked: true).id
        end

      assert {:revoked, 2, rows, _} =
               ToolchainRevocation.revoke(dry_run: false, all: true, limit: 2)

      revoked =
        for id <- ids,
            not is_nil(Ash.get!(ToolchainBuild, id, domain: Catalog).revoked_at),
            do: id

      assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort(revoked)
      assert Enum.map(rows, & &1.package) == ["p1", "p2"]

      assert {:dry_run, [%{package: "p3", id: left}]} = ToolchainRevocation.revoke(all: true)
      assert [left] == ids -- revoked
    end

    test "acting again revokes nothing more" do
      seed!()
      assert {:revoked, 1, _, at} = ToolchainRevocation.revoke(dry_run: false, all: true)
      assert {:revoked, 0, [], _} = ToolchainRevocation.revoke(dry_run: false, all: true)
      assert {:dry_run, []} = ToolchainRevocation.revoke(all: true)
      assert [{^at, 1}] = ToolchainRevocation.revocations()
    end

    test "Catalog delegates to the tool" do
      seed!()
      assert {:dry_run, [%{package: "phoenix"}]} = Catalog.revoke_toolchain_builds(all: true)
    end
  end

  describe "the signed batch" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      Portal.PrecompiledTrust.signing_key!(dir)
      :ok
    end

    test "a revocation drops the build from the next batch, an undo puts it back" do
      ingest_toolchain_build("phoenix", "1.8.16", portability_rule: 2, rule1_reason: @cmd)
      before = Catalog.precompiled_fingerprints()["phoenix"]
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert Map.has_key?(Batches.manifests(b1), "phoenix")

      {:revoked, 1, _, at} = ToolchainRevocation.revoke(dry_run: false, package: "phoenix")

      assert Catalog.precompiled_fingerprints()["phoenix"] != before
      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      refute Map.has_key?(Batches.manifests(b2), "phoenix")

      {:ok, 1} = ToolchainRevocation.undo(at)
      {:ok, b3} = Portal.BatchHooks.build_and_sign()
      assert Map.has_key?(Batches.manifests(b3), "phoenix")
    end
  end

  describe "pure_elixir system results" do
    # The fixture's jason 1.4.1 run, its publishing rpi4 result also
    # published as the run's pure_elixir result, judged by `rule`.
    defp pure_elixir_run!(rule, overrides \\ %{}) do
      result =
        @fixture
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("deps_lock", %{})
        |> Map.put("package_checksum", "outer")
        |> put_in(["systems", "nerves_system_rpi4", "compile_env"], [])

      result
      |> put_in(["systems", "pure_elixir"], result["systems"]["nerves_system_rpi4"])
      |> Map.put("host_portability", %{
        "status" => "pass",
        "reason" => nil,
        "portability_rule" => rule,
        "compile_observations" => %{}
      })
      |> Map.merge(overrides)
      |> ingest_with_artifact()
    end

    # The full run's toolchain build: 1.20/29, the default config, `:with`.
    defp full_run_build!(rule1_reason, opts \\ []) do
      row!(
        "jason",
        "1.4.1",
        Keyword.get(opts, :status, :pass),
        opts ++ [toolchain: "1.20/29", rule: 2, rule1_reason: rule1_reason, marked: true]
      )
    end

    test "a judge_revision call leaves them alone" do
      pure_elixir_run!(2)
      build = full_run_build!(@cmd, judge_revision: 1)
      build_id = build.id

      assert {:dry_run, [%{kind: :toolchain_build, id: ^build_id}]} =
               ToolchainRevocation.revoke(judge_revision: 1)
    end

    defp results(system_pkg) do
      SystemResult
      |> Ash.Query.filter(system_pkg == ^system_pkg)
      |> Ash.read!(domain: Catalog)
    end

    test "are revoked when the full run's toolchain build says rule 1 refused it" do
      pure_elixir_run!(2)
      full_run_build!(@cmd, status: :skipped, reason: "closure dependency observed the host: x")
      [result] = results("pure_elixir")
      result_id = result.id
      assert "jason" in Catalog.packages_with_precompiled_files()

      assert {:dry_run,
              [
                %{
                  kind: :system_result,
                  package: "jason",
                  version: "1.4.1",
                  toolchain: nil,
                  rule1_reason: @cmd,
                  id: ^result_id
                }
              ]} = ToolchainRevocation.revoke(all: true)

      assert pure_elixir_listed?("1.4.1")
      before = Catalog.precompiled_fingerprints()["jason"]

      assert {:revoked, 1, [%{kind: :system_result, id: ^result_id}], at} =
               ToolchainRevocation.revoke(dry_run: false, rule1_prefix: "calls System.cmd/")

      assert %{unpublished_at: %DateTime{}} = reload(result)
      assert Enum.all?(results("nerves_system_rpi4"), &is_nil(&1.unpublished_at))
      assert Catalog.precompiled_fingerprints()["jason"] != before
      refute pure_elixir_listed?("1.4.1")
      assert [{^at, 1}] = ToolchainRevocation.revocations()
      assert {:revoked, 0, [], _} = ToolchainRevocation.revoke(dry_run: false, all: true)

      assert {:ok, 1} = ToolchainRevocation.undo(at)
      assert %{unpublished_at: nil} = reload(result)
    end

    test "one call revokes the build and the result it vouches for" do
      pure_elixir_run!(2)
      build = full_run_build!(@cmd)

      assert {:revoked, 2, rows, at} =
               ToolchainRevocation.revoke(dry_run: false, package: "jason", version: "1.4.1")

      assert Enum.sort(Enum.map(rows, & &1.kind)) == [:system_result, :toolchain_build]
      assert reload(build).revoked_at == at
      assert [{^at, 2}] = ToolchainRevocation.revocations()
      assert {:ok, 2} = ToolchainRevocation.undo(at)
    end

    test "are left alone when rule 1 passed or no build says what it said" do
      # Rule 1 passed the full run's build: no reason.
      pure_elixir_run!(2)
      full_run_build!(nil)
      assert {:dry_run, []} = ToolchainRevocation.revoke(all: true)

      # No toolchain build of the full run's identity says what rule 1 said.
      for opts <- [
            [toolchain: "1.19/28"],
            [variant: :without],
            [config_variant: "phx_dev"]
          ] do
        Repo.query!("DELETE FROM catalog_toolchain_builds")
        # Skipped, so the build itself is not a candidate either.
        full_run_build!(
          @cmd,
          opts ++ [status: :skipped, reason: "closure dependency observed the host: x"]
        )

        assert {:dry_run, []} = ToolchainRevocation.revoke(all: true), inspect(opts)
      end
    end

    test "a result rule 1 published is left alone" do
      pure_elixir_run!(nil)
      full_run_build!(@cmd)
      assert {:dry_run, [%{kind: :toolchain_build}]} = ToolchainRevocation.revoke(all: true)
    end

    test "a revoked result carries the reason, and only this tool's undo puts it back" do
      pure_elixir_run!(2)
      full_run_build!(@cmd, status: :skipped, reason: "closure dependency observed the host: x")
      [result] = results("pure_elixir")

      {:revoked, 1, _, at} = ToolchainRevocation.revoke(dry_run: false, all: true)
      assert %{unpublished_at: %DateTime{}, unpublished_reason: "rule 2 revoked"} = reload(result)

      # The other tool neither lists nor restores it.
      assert PureElixirWithdrawal.withdrawals() == []
      assert {:restored, 0} = PureElixirWithdrawal.undo(at)
      assert %{unpublished_reason: "rule 2 revoked"} = reload(result)
      assert {:ok, 1} = ToolchainRevocation.undo(at)
      assert %{unpublished_at: nil, unpublished_reason: nil} = reload(result)
    end

    test "a withdrawal by another tool at the same instant is not listed or undone" do
      pure_elixir_run!(2)
      full_run_build!(@cmd, status: :skipped, reason: "closure dependency observed the host: x")
      [result] = results("pure_elixir")
      {:revoked, 1, _, at} = ToolchainRevocation.revoke(dry_run: false, all: true)

      # The same row as if `PureElixirWithdrawal` had taken it: no reason.
      Repo.query!("UPDATE catalog_system_results SET unpublished_reason = NULL WHERE id = $1", [
        Ecto.UUID.dump!(result.id)
      ])

      assert ToolchainRevocation.revocations() == []
      assert {:ok, 0} = ToolchainRevocation.undo(at)
      assert %{unpublished_at: %DateTime{}} = reload(result)
    end

    test "a carried copy and a later rule-2 result of the version stay revoked" do
      pure_elixir_run!(2)
      full_run_build!(@cmd, status: :skipped, reason: "closure dependency observed the host: x")
      {:revoked, 1, _, at} = ToolchainRevocation.revoke(dry_run: false, all: true)

      # A partial run carries the revoked result.
      ingest_with_artifact(%{
        "run_id" => "fixture-jason-partial",
        "package" => %{"name" => "jason", "version" => "1.4.1"},
        "finished_at" => "2026-11-09T10:00:00Z",
        "scope" => "targets",
        "systems" => %{"nerves_system_x86_64" => %{"status" => "fail"}}
      })

      # A new full run that rule 2 published again.
      pure_elixir_run!(2, %{
        "run_id" => "fixture-jason-again",
        "finished_at" => "2026-11-10T10:00:00Z"
      })

      # Another version is not held back.
      pure_elixir_run!(2, %{
        "run_id" => "fixture-jason-other",
        "package" => %{"name" => "jason", "version" => "1.4.2"}
      })

      {held, other} =
        "pure_elixir"
        |> results()
        |> Ash.load!(:run, domain: Catalog)
        |> Enum.split_with(&(&1.run.version_tested == "1.4.1"))

      held = Enum.reject(held, &is_nil(&1.unpublished_at))
      assert length(results("pure_elixir")) == 4
      assert length(held) == 3
      assert Enum.all?(held, &(&1.unpublished_reason == "rule 2 revoked"))
      assert Enum.all?(held, &(&1.unpublished_at == at))
      assert [%{unpublished_at: nil}] = other
      refute pure_elixir_listed?("1.4.1")
      assert pure_elixir_listed?("1.4.2")
      assert [{^at, 3}] = ToolchainRevocation.revocations()

      assert {:ok, 3} = ToolchainRevocation.undo(at)
      assert Enum.all?(results("pure_elixir"), &is_nil(&1.unpublished_at))
    end

    test "a later result rule 1 published is not held back" do
      pure_elixir_run!(2)
      full_run_build!(@cmd, status: :skipped, reason: "closure dependency observed the host: x")
      {:revoked, 1, _, _} = ToolchainRevocation.revoke(dry_run: false, all: true)

      pure_elixir_run!(nil, %{
        "run_id" => "fixture-jason-rule1",
        "finished_at" => "2026-11-10T10:00:00Z"
      })

      assert [_] = Enum.filter(results("pure_elixir"), &is_nil(&1.unpublished_at))
    end
  end

  describe "everything: true" do
    test "lists every rule-2 publication, rule 1's verdict or not, and acts only when told" do
      %{added: added, plain: plain, rule1: rule1} = seed!()
      # A rule-2 result with no 1.20/29 build at all.
      pure_elixir_run!(2)
      [result] = results("pure_elixir")
      ids = Enum.sort([added.id, plain.id, result.id])

      assert {:dry_run, rows} = ToolchainRevocation.revoke(everything: true)
      assert Enum.sort(Enum.map(rows, & &1.id)) == ids
      assert reload(plain).revoked_at == nil

      assert {:revoked, 3, rows, at} =
               ToolchainRevocation.revoke(dry_run: false, everything: true)

      assert Enum.sort(Enum.map(rows, & &1.id)) == ids
      assert %{revoked_reason: "rule 2 revoked"} = reload(plain)
      assert %{unpublished_reason: "rule 2 revoked"} = reload(result)
      assert reload(rule1).revoked_at == nil
      assert [{^at, 3}] = ToolchainRevocation.revocations()
      assert {:revoked, 0, [], _} = ToolchainRevocation.revoke(dry_run: false, everything: true)
    end

    test "leaves rule 1's publications alone" do
      %{rule1: rule1} = seed!()
      pure_elixir_run!(nil)
      [result] = results("pure_elixir")
      assert {:dry_run, rows} = ToolchainRevocation.revoke(everything: true)
      ids = Enum.map(rows, & &1.id)
      refute rule1.id in ids
      refute result.id in ids
    end

    test "is not capped unless given a limit, and returns exactly what changed" do
      ids =
        for i <- 1..60 do
          run!("q#{i}", "1.0.0")
          row!("q#{i}", "1.0.0", :pass, rule: 2, marked: true).id
        end

      assert {:dry_run, rows} = ToolchainRevocation.revoke(everything: true, limit: 7)
      assert length(rows) == 7

      assert {:revoked, 7, rows, _} =
               ToolchainRevocation.revoke(dry_run: false, everything: true, limit: 7)

      changed = Enum.filter(ids, &Ash.get!(ToolchainBuild, &1, domain: Catalog).revoked_at)
      assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort(changed)

      assert {:revoked, 53, _, _} = ToolchainRevocation.revoke(dry_run: false, everything: true)
    end
  end

  describe "builder_version:" do
    defp bump!(version) do
      env = Application.fetch_env!(:portal, Portal.Toolchains)
      Application.put_env(:portal, Portal.Toolchains, Keyword.put(env, :builder_version, version))
    end

    test "after a bump, everything: true takes a served older row; the new version alone does not" do
      run!("phoenix", "1.8.16")
      old = row!("phoenix", "1.8.16", :pass, rule: 2, rule1_reason: @cmd, marked: true)
      old_id = old.id
      bump!(2)

      assert {:dry_run, [%{id: ^old_id, builder_version: 1}]} =
               ToolchainRevocation.revoke(everything: true)

      assert {:dry_run, []} = ToolchainRevocation.revoke(everything: true, builder_version: 2)

      assert {:revoked, 0, [], _} =
               ToolchainRevocation.revoke(dry_run: false, everything: true, builder_version: 2)

      assert reload(old).revoked_at == nil

      assert {:revoked, 1, [%{id: ^old_id}], at} =
               ToolchainRevocation.revoke(dry_run: false, everything: true)

      assert %{revoked_reason: "rule 2 revoked"} = reload(old)
      assert {:ok, 1} = ToolchainRevocation.undo(at)
      assert %{revoked_at: nil, revoked_reason: nil} = reload(old)
    end

    test "takes one version, a list or :all, and refuses anything else" do
      run!("phoenix", "1.8.16")
      v1 = row!("phoenix", "1.8.16", :pass, rule: 2, rule1_reason: @cmd)
      v2 = row!("phoenix", "1.8.16", :pass, rule: 2, rule1_reason: @cmd, builder_version: 2)
      bump!(3)

      ids = fn opts ->
        {:dry_run, rows} = ToolchainRevocation.revoke([all: true] ++ opts)
        rows |> Enum.map(& &1.id) |> Enum.sort()
      end

      assert ids.([]) == Enum.sort([v1.id, v2.id])
      assert ids.(builder_version: :all) == Enum.sort([v1.id, v2.id])
      assert ids.(builder_version: 1) == [v1.id]
      assert ids.(builder_version: [2]) == [v2.id]
      assert ids.(builder_version: [1, 2]) == Enum.sort([v1.id, v2.id])
      assert ids.(builder_version: 3) == []

      for bad <- [0, -1, "1", [], [1, "x"], nil, 1.0] do
        assert_raise ArgumentError, ~r/builder_version/, fn ->
          ToolchainRevocation.revoke(all: true, builder_version: bad)
        end
      end
    end

    test "a full run's result is judged by its toolchain build at any builder version" do
      pure_elixir_run!(2)
      build = full_run_build!(@cmd)
      [result] = results("pure_elixir")
      bump!(2)

      assert {:dry_run, rows} = ToolchainRevocation.revoke(all: true)
      assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort([build.id, result.id])
      assert %{rule1_reason: @cmd} = Enum.find(rows, &(&1.kind == :system_result))

      assert {:dry_run, []} = ToolchainRevocation.revoke(all: true, builder_version: 2)
    end
  end

  describe "judge_revision:" do
    test "lists rule-2 passes judged at or after the revision, rule 1's verdict or not" do
      run!("old", "1.0.0")
      row!("old", "1.0.0", :pass, rule: 2, marked: true)
      run!("one", "1.0.0")
      one = row!("one", "1.0.0", :pass, rule: 2, marked: true, judge_revision: 1)
      run!("two", "1.0.0")

      two =
        row!("two", "1.0.0", :pass, rule: 2, rule1_reason: @cmd, marked: true, judge_revision: 2)

      run!("skip", "1.0.0")
      row!("skip", "1.0.0", :skipped, rule: 2, judge_revision: 2)

      assert {:dry_run, rows} = ToolchainRevocation.revoke(judge_revision: 1)
      assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort([one.id, two.id])
      assert {:dry_run, [%{id: id}]} = ToolchainRevocation.revoke(judge_revision: 2)
      assert id == two.id
    end

    test "is a filter of its own for acting, and undo puts the rows back" do
      run!("one", "1.0.0")
      one = row!("one", "1.0.0", :pass, rule: 2, marked: true, judge_revision: 1)

      assert {:revoked, 1, [%{id: id}], at} =
               ToolchainRevocation.revoke(dry_run: false, judge_revision: 1)

      assert id == one.id
      assert reload(one).revoked_reason == "rule 2 revoked"
      assert {:ok, 1} = ToolchainRevocation.undo(at)
    end

    test "must be a positive integer" do
      assert_raise ArgumentError, fn -> ToolchainRevocation.revoke(judge_revision: 0) end
      assert_raise ArgumentError, fn -> ToolchainRevocation.revoke(judge_revision: "1") end
    end
  end

  # S18 re-review N1: a toolchain row has one reason. A row the probe
  # revocation took first, which a recorded rebuild un-revokes, carries this
  # lever's reason instead once the lever matches it, so the rebuild leaves
  # it revoked.
  describe "a row the probe revocation took" do
    test "is restamped, counted apart, kept at its time, and stays revoked after a recorded rebuild" do
      cutover = ToolchainBuild.probe_revocation_cutover()
      masked = ingest_toolchain_build("masked", "1.0.0", portability_rule: 2, rule1_reason: @cmd)
      unmatched = ingest_toolchain_build("unmatched", "1.0.0", portability_rule: 2)
      fresh = ingest_toolchain_build("fresh", "1.0.0", portability_rule: 2, rule1_reason: @cmd)
      probe_revoke!(masked.id)
      probe_revoke!(unmatched.id)

      assert {:dry_run, rows} = ToolchainRevocation.revoke(all: true)

      assert rows |> Enum.map(&{&1.package, &1.restamp}) |> Enum.sort() ==
               [{"fresh", false}, {"masked", true}]

      assert reload(masked).revoked_reason == ToolchainBuild.probe_revocation()

      assert {:revoked, 2, acted, at} = ToolchainRevocation.revoke(all: true, dry_run: false)
      assert Enum.count(acted, & &1.restamp) == 1

      assert {reload(masked).revoked_at, reload(masked).revoked_reason} ==
               {cutover, "rule 2 revoked"}

      assert {reload(fresh).revoked_at, reload(fresh).revoked_reason} == {at, "rule 2 revoked"}
      assert reload(unmatched).revoked_reason == ToolchainBuild.probe_revocation()
      assert {:dry_run, []} = ToolchainRevocation.revoke(all: true)

      probe_inputs_rebuild!("masked", "1.0.0", portability_rule: 2, rule1_reason: @cmd)
      assert %DateTime{} = reload(masked).revoked_at
      assert reload(masked).revoked_reason == "rule 2 revoked"

      # The same rebuild of an F330 row the lever does not match serves it.
      probe_inputs_rebuild!("unmatched", "1.0.0", portability_rule: 2)
      assert reload(unmatched).revoked_at == nil

      # An undo puts back the act's fresh revocation and never a restamp.
      assert {:ok, 1} = ToolchainRevocation.undo(at)
      assert reload(fresh).revoked_at == nil
      assert {:ok, 0} = ToolchainRevocation.undo(cutover)
      assert reload(masked).revoked_reason == "rule 2 revoked"
    end
  end
end
