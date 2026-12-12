defmodule Portal.Catalog.FrozenRowsEnqueuersTest do
  # Review F3: after a `builder_version` bump the enqueuers that rebuild a
  # current build (closure drift, the release fast path, the module-index
  # requeue) act on current-version rows only. A frozen v1 row is never
  # queued again by them and never written: its rebuild is the slow rebuild
  # path's (`Portal.Workers.ToolchainSweep`).
  #
  # Not async: swaps the `Portal.Toolchains` and worker application env.
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  require Ash.Query

  alias Portal.Catalog
  alias Portal.Catalog.{ModuleIndex, Package, PinnedBuild, ToolchainBuild}
  alias Portal.Workers.{ClosureDrift, ReleaseFastPath}
  alias Portal.Workers.PinnedBuild, as: PinnedJob
  alias Portal.Workers.ToolchainBuild, as: BuildJob

  @toolchain "1.19/28"
  @built ~U[2026-11-10 00:00:00Z]
  @released ~U[2026-11-12 00:00:00Z]
  @not_complete "Elixir.Money via Code.ensure_loaded?/1 (module index not complete)"

  defmodule StubRegistry do
    def snapshot(_opts), do: Process.get(:hex_answer, {:ok, []})
  end

  setup do
    toolchains = Application.fetch_env!(:portal, Portal.Toolchains)
    fast_path = Application.get_env(:portal, ReleaseFastPath, [])

    Application.put_env(
      :portal,
      Portal.Toolchains,
      Keyword.merge(toolchains,
        builder_version: 2,
        fixed_compiler_from: 2,
        images: [%{toolchain: @toolchain, image: "ncc-worker:elixir-1.19-otp-28"}]
      )
    )

    Application.put_env(:portal, ReleaseFastPath, enabled: true, min_dependents: 2)
    Application.put_env(:portal, :hex_registry_source, StubRegistry)

    on_exit(fn ->
      Application.put_env(:portal, Portal.Toolchains, toolchains)
      Application.put_env(:portal, ReleaseFastPath, fast_path)
      Application.delete_env(:portal, :hex_registry_source)
    end)

    :ok
  end

  describe "closure drift" do
    test "a drifted v1 pass is neither queued nor written" do
      v1 = reload(row!("drift_v1", "0.4.0", 1, :pass, deps_lock: certifi("2.18.0")))
      certifi_world(["drift_v1"])

      assert {:ok, %{candidates: 0, enqueued: 0}} = ClosureDrift.run()
      assert all_enqueued(worker: BuildJob) == []
      assert reload(v1) == v1
    end

    test "a drifted v2 pass is queued at v2 (control)" do
      row!("drift_v2", "0.4.0", 2, :pass, deps_lock: certifi("2.18.0"))
      certifi_world(["drift_v2"])

      assert {:ok, %{enqueued: 1}} = ClosureDrift.run()
      assert [%{args: %{"package" => "drift_v2", "builder_version" => 2}}] = jobs()
    end
  end

  describe "release fast path" do
    test "v1 builds that lock an older release are no dependents to offer" do
      for name <- ~w(fp_a fp_b), do: row!(name, "0.4.0", 1, :pass, deps_lock: popular("1.0.0"))

      assert ReleaseFastPath.offer([popular_entry()], now: ~U[2026-11-21 12:00:00Z]) == 0
      assert all_enqueued(worker: ReleaseFastPath) == []
    end

    test "v2 builds that lock an older release are offered (control)" do
      for name <- ~w(fp_c fp_d), do: row!(name, "0.4.0", 2, :pass, deps_lock: popular("1.0.0"))

      assert ReleaseFastPath.offer([popular_entry()], now: ~U[2026-11-21 12:00:00Z]) == 1
    end

    test "a job rebuilds no v1 dependent and writes none" do
      v1 = reload(row!("fp_v1", "0.4.0", 1, :pass, deps_lock: certifi("2.18.0")))
      v2 = reload(row!("fp_v2", "0.4.0", 2, :pass, deps_lock: certifi("2.18.0")))
      certifi_world(["fp_v1", "fp_v2"])

      assert {:ok, %{enqueued: 1}} =
               perform_job(ReleaseFastPath, %{"package" => "certifi", "version" => "2.19.0"})

      assert [%{args: %{"package" => "fp_v2", "builder_version" => 2}}] = jobs()
      assert reload(v1) == v1
      assert reload(v2).earlier_builds != v2.earlier_builds
    end
  end

  describe "module-index requeue" do
    test "a v1 row refused only for an incomplete index is not queued again" do
      v1 = reload(row!("mi_v1", "1.0.0", 1, :skipped, reason: @not_complete))
      pinned = "mi_pin_v1" |> pinned!(1, :skipped, @not_complete) |> reload_pinned()

      assert ModuleIndex.requeue_not_complete() == 0
      assert jobs() == []
      assert reload(v1) == v1
      assert reload_pinned(pinned) == pinned
    end

    test "a v2 row refused only for an incomplete index is queued again (control)" do
      row!("mi_v2", "1.0.0", 2, :skipped, reason: @not_complete)
      pinned!("mi_pin_v2", 2, :skipped, @not_complete)

      assert ModuleIndex.requeue_not_complete() == 2

      assert jobs() |> Enum.map(&{&1.args["package"], &1.args["builder_version"]}) |> Enum.sort() ==
               [{"mi_pin_v2", 2}, {"mi_v2", 2}]
    end
  end

  defp jobs, do: all_enqueued(worker: BuildJob) ++ all_enqueued(worker: PinnedJob)

  defp reload(row), do: Ash.get!(ToolchainBuild, row.id, domain: Catalog)
  defp reload_pinned(row), do: Ash.get!(PinnedBuild, row.id, domain: Catalog)

  defp certifi(version), do: %{"certifi" => %{"version" => version, "checksum" => "c"}}
  defp popular(version), do: %{"popular" => %{"version" => version, "checksum" => "p"}}

  defp popular_entry do
    %{
      name: "popular",
      latest_version: "1.1.0",
      updated_at: ~U[2026-11-21 11:30:00Z],
      versions: ["1.0.0", "1.1.0"],
      retired: []
    }
  end

  # Each of `names` 0.4.0 on Hex locks `certifi ~> 2.18`; certifi 2.19.0 is out.
  defp certifi_world(names) do
    entry = fn name, versions ->
      %{
        name: name,
        latest_version: List.last(versions),
        updated_at: @released,
        versions: versions,
        retired: []
      }
    end

    Process.put(
      :hex_answer,
      {:ok, [entry.("certifi", ["2.18.0", "2.19.0"]) | Enum.map(names, &entry.(&1, ["0.4.0"]))]}
    )

    release = fn version, deps ->
      %{
        version: version,
        retired?: false,
        outer_checksum: nil,
        deps:
          for(
            {pkg, req} <- deps,
            do: %{package: pkg, requirement: req, optional: false, repository: "hexpm"}
          )
      }
    end

    Process.put(
      {Portal.Test.FakeHexDeps, :releases},
      names
      |> Map.new(&{&1, [release.("0.4.0", [{"certifi", "~> 2.18"}])]})
      |> Map.put("certifi", [release.("2.18.0", []), release.("2.19.0", [])])
    )
  end

  defp row!(name, version, builder_version, status, opts) do
    ToolchainBuild
    |> Ash.Changeset.for_create(:create, %{
      package_id: package!(name).id,
      version: version,
      toolchain: @toolchain,
      builder_version: builder_version,
      variant: :with,
      config_variant: "default",
      status: status,
      reason: Keyword.get(opts, :reason),
      file_manifest: if(status == :pass, do: %{"ebin" => [], "priv" => []}),
      deps_lock: Keyword.get(opts, :deps_lock, %{}),
      optional_deps: %{"added" => []},
      compile_env_rule: 1,
      compile_env: [],
      portability_rule: 2,
      judge_revision: 30,
      transient_attempts: 0,
      run_id: "tc-#{name}-#{version}-#{builder_version}",
      finished_at: @built
    })
    |> Ash.create!(domain: Catalog)
  end

  defp pinned!(name, builder_version, status, reason) do
    pins = %{"hash" => "hash-#{name}", "deps" => []}

    PinnedBuild
    |> Ash.Changeset.for_create(:upsert, %{
      package_id: package!(name).id,
      version: "1.0.0",
      pin_hash: pins["hash"],
      target: "pure_elixir",
      system_version: "",
      toolchain: @toolchain,
      builder_version: builder_version,
      config_variant: "default",
      pins: pins,
      status: status,
      reason: reason,
      finished_at: @built
    })
    |> Ash.create!(domain: Catalog)
  end

  defp package!(name) do
    case Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog) do
      nil ->
        Package
        |> Ash.Changeset.for_create(:create, %{name: name})
        |> Ash.create!(domain: Catalog)

      package ->
        package
    end
  end
end
