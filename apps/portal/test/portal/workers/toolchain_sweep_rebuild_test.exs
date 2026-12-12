defmodule Portal.Workers.ToolchainSweepRebuildTest do
  # The rebuild step of the toolchain sweep (OTP slow-rebuild design, T7;
  # fix round 1): at most `rebuild_per_sweep` builds a `builder_version`
  # bump froze wait at once, queued again at priority 3.
  #
  # Not async: swaps the `Portal.Toolchains` application env.
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  import Ecto.Query
  import ExUnit.CaptureLog

  require Ash.Query

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, Package, PinnedBuild, ToolchainBuild}
  alias Portal.Repo
  alias Portal.Workers.{ClosureDrift, ToolchainSweep}
  alias Portal.Workers.PinnedBuild, as: PinnedJob
  alias Portal.Workers.ToolchainBuild, as: BuildJob

  @pure %{"nif_language" => nil, "port_languages" => [], "compatibility_basis" => "pure_elixir"}
  @day 86_400
  @toolchain "1.19/28"
  @image "ncc-worker:elixir-1.19-otp-28"
  @jason %{"jason" => %{"version" => "1.4.4", "checksum" => "j"}}

  setup do
    previous = Application.fetch_env!(:portal, Portal.Toolchains)
    on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, previous) end)
    on_exit(fn -> Application.delete_env(:portal, Portal.Toolchains.MemoryRouting) end)
    put_toolchains(previous, [])
    %{previous: previous}
  end

  defp put_toolchains(previous, overrides) do
    Application.put_env(
      :portal,
      Portal.Toolchains,
      previous
      |> Keyword.merge(
        builder_version: 2,
        images: [%{toolchain: @toolchain, image: @image}],
        backfill_top_versions_packages: 0,
        backfill_packages: 0
      )
      |> Keyword.drop([:config_variants, :worlds, :world_top_packages, :world_share])
      |> Keyword.merge(overrides)
    )
  end

  defp pace!(n), do: {:ok, _} = Portal.Settings.save(%{rebuild_per_sweep: n})

  defp rebuild_jobs do
    (all_enqueued(worker: BuildJob) ++ all_enqueued(worker: PinnedJob))
    |> Enum.filter(&(&1.args["reason"] == "builder_rebuild"))
  end

  # `n` frozen v1 passes, the first the most downloaded.
  defp frozen!(n, prefix) do
    for i <- 1..n do
      name = "#{prefix}#{i}"
      row!(name, "1.0.0", 1, :pass)
      downloads!(name, 1_000_000 - i)
      name
    end
  end

  describe "rebuild/1" do
    test "a pace of 0 queues nothing and runs no query" do
      frozen!(2, "zero")
      handler = "rebuild-zero-#{System.unique_integer([:positive])}"
      me = self()

      :telemetry.attach(
        handler,
        [:portal, :repo, :query],
        fn _event, _measure, meta, _ -> send(me, {:query, meta.query}) end,
        nil
      )

      try do
        assert ToolchainSweep.rebuild(0) == 0
      after
        :telemetry.detach(handler)
      end

      refute_received {:query, _}
      assert rebuild_jobs() == []
    end

    test "queues the first n at priority 3 with the reason; a second run queues none" do
      names = frozen!(10, "pace")

      assert ToolchainSweep.rebuild(5) == 5
      jobs = rebuild_jobs()
      assert length(jobs) == 5
      assert Enum.sort(Enum.map(jobs, & &1.args["package"])) == Enum.sort(Enum.take(names, 5))

      for job <- jobs do
        assert job.priority == 3
        assert job.queue == "toolchain"

        assert %{
                 "version" => "1.0.0",
                 "toolchain" => @toolchain,
                 "image" => @image,
                 "builder_version" => 2,
                 "variant" => "with",
                 "config_variant" => "default",
                 "reason" => "builder_rebuild"
               } = job.args
      end

      assert ToolchainSweep.rebuild(5) == 0
      assert length(rebuild_jobs()) == 5
    end

    test "a pinned build is queued as a PinnedBuild job of its pins" do
      pinned = pinned!("pinned1", "1.0.0", 1, :pass)

      assert ToolchainSweep.rebuild(5) == 1

      assert [job] = all_enqueued(worker: PinnedJob)
      assert job.priority == 3
      assert job.queue == "toolchain"

      assert job.args == %{
               "package" => "pinned1",
               "version" => "1.0.0",
               "toolchain" => @toolchain,
               "image" => @image,
               "builder_version" => 2,
               "target" => "pure_elixir",
               "pin_hash" => pinned.pin_hash,
               "pins" => pinned.pins,
               "reason" => "builder_rebuild"
             }
    end

    test "the toolchains and the pinned builds take turns", %{previous: previous} do
      put_toolchains(previous,
        images: [
          %{toolchain: @toolchain, image: @image},
          %{toolchain: "1.20/29", image: "ncc-worker:elixir-1.20-otp-29"}
        ]
      )

      for i <- 1..3 do
        row!("rr#{i}", "1.0.0", 1, :pass)
        row!("rr#{i}", "1.0.0", 1, :pass, toolchain: "1.20/29")
        pinned!("rrpin#{i}", "1.0.0", 1, :pass)
      end

      assert ToolchainSweep.rebuild(3) == 3

      assert rebuild_jobs() |> Enum.map(&{&1.worker, &1.args["toolchain"]}) |> Enum.sort() == [
               {"Portal.Workers.PinnedBuild", @toolchain},
               {"Portal.Workers.ToolchainBuild", @toolchain},
               {"Portal.Workers.ToolchainBuild", "1.20/29"}
             ]
    end

    test "logs what it queued and what was already queued" do
      frozen!(3, "logged")
      ToolchainSweep.rebuild(2)

      log = info_log(fn -> ToolchainSweep.rebuild(3) end)
      assert log =~ "rebuilds: enqueued 1, already queued 2"
    end

    # Ruling 2 (Opus L1): whatever the order does, at most n wait.
    test "queues at most n less the rebuild jobs already waiting on both queues" do
      frozen!(10, "budget")
      waiting!(2, :toolchain, reason: "builder_rebuild")

      %{package: "waitpin", version: "1.0.0", toolchain: @toolchain, reason: "builder_rebuild"}
      |> PinnedJob.new(queue: :toolchain_big)
      |> Oban.insert!()

      assert ToolchainSweep.rebuild(5) == 2
      assert ToolchainSweep.rebuild(5) == 0

      # Other jobs and finished rebuilds take no place.
      waiting!(3, :toolchain)

      Repo.update_all(where(Oban.Job, [j], j.args["package"] == "waitpin"),
        set: [state: "completed"]
      )

      assert ToolchainSweep.rebuild(5) == 1
    end

    # Ruling 3 (Opus L2, owner Q2): every served candidate of every list
    # before any unserved one.
    test "served candidates of every list come before unserved ones" do
      frozen!(2, "served")
      row!("unserved", "1.0.0", 1, :fail)
      downloads!("unserved", 2_000_000)
      pinned!("unservedpin", "1.0.0", 1, :fail)

      assert ToolchainSweep.rebuild(2) == 2

      assert rebuild_jobs() |> Enum.map(& &1.args["package"]) |> Enum.sort() ==
               ~w(served1 served2)

      assert ToolchainSweep.rebuild(4) == 2

      assert rebuild_jobs() |> Enum.map(& &1.args["package"]) |> Enum.sort() ==
               ~w(served1 served2 unserved unservedpin)
    end

    # Ruling 7 (Fable F4 b): a job cancelled without a row does not come back
    # at the top every run.
    test "an identity whose rebuild was cancelled in the last day is passed over" do
      [first, second, third] = frozen!(3, "cancelled")
      pinned!("cancelledpin", "1.0.0", 1, :pass)
      ToolchainSweep.rebuild(4)
      cancel!(first, DateTime.utc_now())
      cancel!(second, ago(2 * @day))
      cancel!("cancelledpin", DateTime.utc_now())

      log = info_log(fn -> assert ToolchainSweep.rebuild(4) == 1 end)
      assert log =~ "cancelled in the last day 2"

      assert rebuild_jobs()
             |> Enum.filter(&(&1.state == "available"))
             |> Enum.map(& &1.args["package"])
             |> Enum.sort() == Enum.sort([second, third])
    end

    # Ruling 9 (Fable F6): the pin feed's registry check.
    test "a pinned set the registry no longer vouches for is not queued" do
      pinned!("goodpin", "1.0.0", 1, :pass)
      pinned!("retiredpin", "1.0.0", 1, :pass)
      pinned!("changedpin", "1.0.0", 1, :pass)
      hex_release!("retiredpin", "1.0.0", "pc-retiredpin", "security")
      hex_release!("changedpin", "1.0.0", "other")

      log = info_log(fn -> assert ToolchainSweep.rebuild(5) == 1 end)
      assert [%{args: %{"package" => "goodpin"}}] = rebuild_jobs()
      assert log =~ "refused by the registry 2"
    end

    # Fix round 2 (Fable R2): one unreachable registry stops the pinned part;
    # no request per remaining candidate.
    test "an unreachable registry stops the pinned part at its first answer" do
      # Turns: regdown1, a pinned set, regdown2 (after the failure), ...
      frozen!(2, "regdown")
      for i <- 1..3, do: pinned!("regdownpin#{i}", "1.0.0", 1, :pass)
      Application.put_env(:portal, :hex_deps, __MODULE__.DownHex)
      on_exit(fn -> Application.put_env(:portal, :hex_deps, Portal.Test.FakeHexDeps) end)

      log = info_log(fn -> assert ToolchainSweep.rebuild(5) == 2 end)

      assert rebuild_jobs() |> Enum.map(& &1.args["package"]) |> Enum.sort() ==
               ~w(regdown1 regdown2)

      assert_received {:hex_call, _}
      refute_received {:hex_call, _}
      assert log =~ "registry unreachable, pinned rebuilds stopped"
    end

    test "the insert loop stops at the time bound" do
      for i <- 1..5, do: pinned!("slowpin#{i}", "1.0.0", 1, :pass)
      Application.put_env(:portal, :hex_deps, __MODULE__.SlowHex)
      Application.put_env(:portal, ToolchainSweep, rebuild_timeout_ms: 250)

      on_exit(fn ->
        Application.put_env(:portal, :hex_deps, Portal.Test.FakeHexDeps)
        Application.delete_env(:portal, ToolchainSweep)
      end)

      started = System.monotonic_time(:millisecond)
      log = info_log(fn -> assert ToolchainSweep.rebuild(5) in 1..3 end)
      assert System.monotonic_time(:millisecond) - started < 1_500
      assert log =~ "stopped at the time bound"
    end

    # Fix round 2 (Opus N-b): two steps at once on two nodes must not let 2n
    # wait; the second one skips.
    test "a rebuild step skips while another holds the rebuild lock" do
      frozen!(2, "locked")
      parent = self()

      holder =
        Task.async(fn ->
          :ok = Ecto.Adapters.SQL.Sandbox.checkout(Portal.Repo)

          Portal.Repo.transaction(fn ->
            Portal.Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
              ToolchainSweep.rebuild_lock_key()
            ])

            send(parent, :locked)
            receive do: (:release -> :ok)
          end)

          Ecto.Adapters.SQL.Sandbox.checkin(Portal.Repo)
        end)

      try do
        assert_receive :locked, 5_000
        log = info_log(fn -> assert ToolchainSweep.rebuild(5) == 0 end)
        assert log =~ "another rebuild step is running"
        assert rebuild_jobs() == []
      after
        send(holder.pid, :release)
        Task.await(holder)
      end

      assert ToolchainSweep.rebuild(5) == 2
    end

    # Fix round 3: no registry request while the step holds a connection in a
    # transaction (the lock, the count, the inserts).
    test "registry requests happen outside any transaction" do
      for i <- 1..3, do: pinned!("outsidepin#{i}", "1.0.0", 1, :pass)
      Application.put_env(:portal, :hex_deps, __MODULE__.TxCheckingHex)
      on_exit(fn -> Application.put_env(:portal, :hex_deps, Portal.Test.FakeHexDeps) end)

      assert ToolchainSweep.rebuild(5) == 3
      assert_received {:hex_in_transaction, false}
      refute_received {:hex_in_transaction, true}
    end

    test "a full budget asks the registry nothing" do
      pinned!("fullpin", "1.0.0", 1, :pass)
      waiting!(2, :toolchain, reason: "builder_rebuild")
      Application.put_env(:portal, :hex_deps, __MODULE__.TxCheckingHex)
      on_exit(fn -> Application.put_env(:portal, :hex_deps, Portal.Test.FakeHexDeps) end)

      assert ToolchainSweep.rebuild(2) == 0
      refute_received {:hex_in_transaction, _}
    end

    # Fix round 3: the budget is counted again under the lock, so rebuilds
    # another node queued while this one prepared take their places.
    test "the waiting rebuilds are counted again under the lock" do
      for i <- 1..3, do: pinned!("recountpin#{i}", "1.0.0", 1, :pass)
      Application.put_env(:portal, :hex_deps, __MODULE__.OtherNodeHex)
      on_exit(fn -> Application.put_env(:portal, :hex_deps, Portal.Test.FakeHexDeps) end)

      assert ToolchainSweep.rebuild(3) == 1
    end

    # Ruling 8 (Fable F5): the rebuild is best effort.
    test "an exception in the step is logged and queues nothing" do
      pinned!("raisingpin", "1.0.0", 1, :pass)
      Application.put_env(:portal, :hex_deps, __MODULE__.RaisingHex)
      on_exit(fn -> Application.put_env(:portal, :hex_deps, Portal.Test.FakeHexDeps) end)

      log = capture_log(fn -> assert ToolchainSweep.rebuild(5) == 0 end)
      assert log =~ "rebuild step failed"
      assert rebuild_jobs() == []
    end

    test "a backlog query is cut off at the rebuild timeout" do
      frozen!(2, "slow")
      Application.put_env(:portal, ToolchainSweep, rebuild_timeout_ms: 200)
      on_exit(fn -> Application.delete_env(:portal, ToolchainSweep) end)
      parent = self()

      holder =
        Task.async(fn ->
          :ok = Ecto.Adapters.SQL.Sandbox.checkout(Portal.Repo)

          Portal.Repo.transaction(fn ->
            # A table only the rebuild query reads; this test wrote none of it.
            Portal.Repo.query!("LOCK TABLE catalog_release_downloads IN ACCESS EXCLUSIVE MODE")
            send(parent, :locked)
            receive do: (:release -> :ok)
          end)

          Ecto.Adapters.SQL.Sandbox.checkin(Portal.Repo)
        end)

      try do
        assert_receive :locked, 5_000
        started = System.monotonic_time(:millisecond)
        log = capture_log(fn -> assert ToolchainSweep.rebuild(5) == 0 end)
        assert System.monotonic_time(:millisecond) - started < 5_000
        assert log =~ "rebuild step failed"
        assert log =~ "statement timeout"
      after
        send(holder.pid, :release)
        Task.await(holder)
      end

      assert rebuild_jobs() == []
    end
  end

  defmodule DownHex do
    def releases(name, _opts \\ []) do
      send(self(), {:hex_call, name})
      {:error, :hex_registry_unavailable}
    end
  end

  defmodule TxCheckingHex do
    def releases(name, opts \\ []) do
      send(self(), {:hex_in_transaction, Portal.Repo.in_transaction?()})
      Portal.Test.FakeHexDeps.releases(name, opts)
    end
  end

  # Queues two rebuilds of other packages at its first request, as another
  # node's step would.
  defmodule OtherNodeHex do
    def releases(name, opts \\ []) do
      unless Process.get(:other_node_done) do
        Process.put(:other_node_done, true)

        for i <- 1..2 do
          %{
            package: "othernode#{i}",
            version: "1.0.0",
            toolchain: "1.19/28",
            reason: "builder_rebuild"
          }
          |> Portal.Workers.ToolchainBuild.new()
          |> Oban.insert!()
        end
      end

      Portal.Test.FakeHexDeps.releases(name, opts)
    end
  end

  defmodule SlowHex do
    def releases(name, opts \\ []) do
      Process.sleep(100)
      Portal.Test.FakeHexDeps.releases(name, opts)
    end
  end

  defmodule RaisingHex do
    def releases(_name, _opts \\ []), do: raise("registry down")
  end

  describe "rebuild/1 and toolchain_big" do
    setup do
      for name <- ~w(bigpkg smallpkg) do
        row!(name, "1.0.0", 1, :pass)
      end

      downloads!("bigpkg", 1_000)
      downloads!("smallpkg", 10)

      Portal.Test.RunMemoryFixtures.insert_run_memory!(%{
        kind: :toolchain,
        package: "bigpkg",
        version: "0.9.0",
        exit_code: 137,
        oom_killed: true,
        memory_limit_bytes: 2 * 1024 ** 3,
        peak_used_bytes: nil,
        finished_at: DateTime.add(DateTime.utc_now(), -3600, :second)
      })

      Application.put_env(:portal, Portal.Toolchains.MemoryRouting,
        checks: fn -> [%{"queue" => "toolchain_big", "local_limit" => 1}] end
      )

      :ok
    end

    test "below its bound a big candidate goes on toolchain_big", %{previous: previous} do
      put_toolchains(previous, sweep_hold_big_when_queued: 1)

      assert ToolchainSweep.rebuild(5) == 2
      assert queues() == %{"bigpkg" => "toolchain_big", "smallpkg" => "toolchain"}
    end

    test "at its bound a big candidate is held back", %{previous: previous} do
      put_toolchains(previous, sweep_hold_big_when_queued: 1)
      waiting!(1, :toolchain_big)

      assert ToolchainSweep.rebuild(5) == 1
      assert queues() == %{"smallpkg" => "toolchain"}
    end

    # Ruling 7 (Fable F4 a): held candidates do not use the budget.
    test "past a held big candidate the next one is queued", %{previous: previous} do
      put_toolchains(previous, sweep_hold_big_when_queued: 1)
      waiting!(1, :toolchain_big)

      log = info_log(fn -> assert ToolchainSweep.rebuild(1) == 1 end)
      assert queues() == %{"smallpkg" => "toolchain"}
      assert log =~ "held back for toolchain_big 1"
    end

    test "waiting rebuilds do not start the hold", %{previous: previous} do
      put_toolchains(previous, sweep_hold_big_when_queued: 1)
      waiting!(3, :toolchain_big, reason: "builder_rebuild")

      assert ToolchainSweep.rebuild(5) == 2
      assert queues()["bigpkg"] == "toolchain_big"
    end

    defp queues do
      rebuild_jobs()
      |> Enum.reject(&String.starts_with?(&1.args["package"], "waiting"))
      |> Map.new(&{&1.args["package"], &1.queue})
    end
  end

  describe "perform/1" do
    test "with the default pace of 0 no rebuild is queued" do
      run!("fresh", "1.0.0")
      frozen!(3, "default")

      assert :ok = perform_job(ToolchainSweep, %{"force" => true})
      assert rebuild_jobs() == []
      assert [%{priority: 0}] = queued("fresh")
    end

    test "queues at most the pace a run, at priority 3" do
      pace!(5)
      frozen!(10, "perform")

      assert :ok = perform_job(ToolchainSweep, %{"force" => true})
      assert length(rebuild_jobs()) == 5
      assert Enum.all?(rebuild_jobs(), &(&1.priority == 3))

      assert :ok = perform_job(ToolchainSweep, %{"force" => true})
      assert length(rebuild_jobs()) == 5
    end

    test "600 waiting rebuilds do not make the top-up guard skip a new release",
         %{previous: previous} do
      put_toolchains(previous, max_per_run: 1_000, sweep_skip_when_queued: 500)
      pace!(5)
      waiting!(600, :toolchain, reason: "builder_rebuild")
      run!("newrel", "1.0.0")

      assert :ok = perform_job(ToolchainSweep, %{})
      assert [%{priority: 0, args: %{"builder_version" => 2}}] = queued("newrel")
    end

    test "is skipped together with the sweep by the top-up guard", %{previous: previous} do
      put_toolchains(previous, max_per_run: 1_000, sweep_skip_when_queued: 500)
      pace!(5)
      frozen!(2, "guarded")
      waiting!(500, :toolchain)

      assert :ok = perform_job(ToolchainSweep, %{})
      assert rebuild_jobs() == []
    end

    test "a failing rebuild step does not fail the sweep" do
      pace!(5)
      pinned!("sweeppin", "1.0.0", 1, :pass)
      run!("stillnew", "1.0.0")
      Application.put_env(:portal, :hex_deps, __MODULE__.RaisingHex)
      on_exit(fn -> Application.put_env(:portal, :hex_deps, Portal.Test.FakeHexDeps) end)

      capture_log(fn -> assert :ok = perform_job(ToolchainSweep, %{"force" => true}) end)
      assert [%{priority: 0}] = queued("stillnew")
    end

    test "a new release of a small package goes at priority 0, ahead of every rebuild",
         %{previous: previous} do
      put_toolchains(previous, max_per_run: 1)
      pace!(5)
      frozen!(5, "popular")
      run!("tiny", "1.0.0")
      downloads!("tiny", 1)

      assert :ok = perform_job(ToolchainSweep, %{"force" => true})
      assert [%{priority: 0}] = queued("tiny")
      assert length(rebuild_jobs()) == 5
      assert Enum.all?(rebuild_jobs(), &(&1.priority == 3))
    end
  end

  # Design section 6: a waiting rebuild job (priority 3) would turn a later
  # higher-priority insert of the same identity into a unique conflict, and
  # the build would stay at 3. Every other enqueuer must pick identities the
  # rebuild never does.
  describe "no higher-priority enqueuer meets a waiting rebuild" do
    @lv4 ~w(debug_attributes debug_heex_annotations enable_expensive_runtime_checks root_tag_attribute)
    @not_complete "Elixir.Money via Code.ensure_loaded?/1 (module index not complete)"

    setup do
      {:ok, _} = Portal.Settings.save(%{world_variants_enabled: true})
      Application.put_env(:portal, :hex_registry_source, __MODULE__.StubRegistry)

      on_exit(fn ->
        Application.delete_env(:portal, :hex_registry_source)
        Application.delete_env(:portal, ClosureDrift)
      end)

      :ok
    end

    defmodule StubRegistry do
      def snapshot(_opts), do: Process.get(:hex_answer, {:ok, []})
    end

    test "every class of identity is queued by its own enqueuer at its own priority" do
      # Rebuild classes: a frozen default, a frozen named variant of a package
      # whose v2 default passed, a frozen world, a frozen default with a
      # day-old v2 error, and a frozen pinned build.
      row!("rb_default", "1.0.0", 1, :pass)

      run!("rb_named", "1.0.0")
      row!("rb_named", "1.0.0", 2, :pass, compile_env: lv_env(@lv4))
      [%{config_variant: frozen_variant} | _] = wanted("rb_named")
      row!("rb_named", "1.0.0", 1, :pass, config_variant: frozen_variant)
      named_left? = wanted("rb_named") != []

      run!("rb_world", "1.0.0")
      downloads!("rb_world", 1_000)
      row!("rb_world", "1.0.0", 2, :pass, deps_lock: @jason)
      [world | _] = Portal.Toolchains.world_variants()
      row!("rb_world", "1.0.0", 1, :pass, variant: world)

      run!("rb_error", "1.0.0")
      row!("rb_error", "1.0.0", 1, :pass)
      row!("rb_error", "1.0.0", 2, :error, finished_at: ago(2 * @day))

      pinned!("rb_pinned", "1.0.0", 1, :pass)
      row!("rb_index", "1.0.0", 1, :skipped, reason: @not_complete)
      pinned!("rb_pin_index", "1.0.0", 1, :skipped, reason: @not_complete)

      # Higher-priority classes.
      run!("hp_new", "1.0.0")
      run!("hp_v1_error", "1.0.0")
      row!("hp_v1_error", "1.0.0", 1, :error)
      run!("hp_refresh", "1.0.0")
      row!("hp_refresh", "1.0.0", 1, :pass)
      row!("hp_refresh", "1.0.0", 2, :pass, compile_env: nil)
      run!("hp_reopen", "1.0.0")
      row!("hp_reopen", "1.0.0", 1, :pass)
      row!("hp_reopen", "1.0.0", 2, :skipped, reason: "ships priv files")
      row!("hp_drift", "0.4.0", 1, :pass, deps_lock: certifi("2.18.0"))
      row!("hp_drift", "0.4.0", 2, :pass, deps_lock: certifi("2.18.0"))
      drifted_world("hp_drift")
      row!("hp_index", "1.0.0", 1, :pass)
      row!("hp_index", "1.0.0", 2, :skipped, reason: @not_complete)
      pinned!("hp_pin_index", "1.0.0", 1, :pass)
      pinned!("hp_pin_index", "1.0.0", 2, :skipped, reason: @not_complete)

      # The rebuild queues first, then every other enqueuer runs.
      assert ToolchainSweep.rebuild(100) == 7
      rebuilt = Enum.map(rebuild_jobs(), &identity/1)

      conflicts =
        conflicts(fn ->
          log = info_log(fn -> assert :ok = perform_job(ToolchainSweep, %{"force" => true}) end)
          assert log =~ "already queued 0"
          refute log =~ ~r/already queued [1-9]/
          assert {:ok, %{enqueued: 1, pending: 0}} = ClosureDrift.run()
          assert Catalog.ModuleIndex.requeue_not_complete() == 2
        end)

      assert conflicts == []

      # Nothing conflicted: the rebuild jobs are the same seven, and every other
      # class has its own job at its own priority.
      assert Enum.sort(Enum.map(rebuild_jobs(), &identity/1)) == Enum.sort(rebuilt)

      assert Enum.sort(Enum.map(rebuilt, &elem(&1, 0))) ==
               Enum.sort(
                 ~w(rb_default rb_named rb_world rb_error rb_pinned rb_index rb_pin_index)
               )

      others =
        (all_enqueued(worker: BuildJob) ++ all_enqueued(worker: PinnedJob))
        |> Enum.reject(&(&1.args["reason"] == "builder_rebuild"))

      assert MapSet.disjoint?(MapSet.new(others, &identity/1), MapSet.new(rebuilt))

      expect = fn package, priority ->
        assert Enum.any?(others, &(&1.args["package"] == package and &1.priority == priority)),
               "#{package} at priority #{priority}"
      end

      expect.("hp_new", 0)
      expect.("hp_v1_error", 0)
      if named_left?, do: expect.("rb_named", 2)
      expect.("hp_refresh", 3)
      # A skip for shipping priv files is reopened as a default.
      expect.("hp_reopen", 0)
      expect.("hp_drift", 3)
      expect.("hp_index", 3)
      expect.("hp_pin_index", 3)
    end

    # The jobs whose insert in `fun` was a unique conflict.
    defp conflicts(fun) do
      handler = "rebuild-conflicts-#{System.unique_integer([:positive])}"
      me = self()

      :telemetry.attach(
        handler,
        [:oban, :engine, :insert_job, :stop],
        fn _event, _measure, meta, _ ->
          if match?(%{job: %Oban.Job{conflict?: true}}, meta), do: send(me, {:conflict, meta.job})
        end,
        nil
      )

      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

      collect_conflicts([])
    end

    defp collect_conflicts(acc) do
      receive do
        {:conflict, job} -> collect_conflicts([identity(job) | acc])
      after
        0 -> acc
      end
    end

    defp lv_env(keys) do
      unset =
        :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)

      for key <- keys, do: %{"app" => "phoenix_live_view", "path" => [key], "value" => unset}
    end

    defp certifi(version), do: %{"certifi" => %{"version" => version, "checksum" => "c"}}

    # `name` 0.4.0 on Hex locks `certifi ~> 2.18`; certifi 2.19.0 is out.
    defp drifted_world(name) do
      released = ~U[2026-11-12 00:00:00Z]

      Process.put(
        :hex_answer,
        {:ok,
         for {pkg, versions} <- [{"certifi", ["2.18.0", "2.19.0"]}, {name, ["0.4.0"]}] do
           %{
             name: pkg,
             latest_version: List.last(versions),
             updated_at: released,
             versions: versions,
             retired: []
           }
         end}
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
        Map.merge(Process.get({Portal.Test.FakeHexDeps, :releases}, %{}), %{
          name => [release.("0.4.0", [{"certifi", "~> 2.18"}])],
          "certifi" => [release.("2.18.0", []), release.("2.19.0", [])]
        })
      )
    end

    defp wanted(name) do
      @toolchain
      |> Catalog.toolchain_backlog(2, 1_000, backfill: [])
      |> Enum.filter(&(&1.package == name and &1.config_variant != "default"))
    end
  end

  defp identity(%Oban.Job{args: args}) do
    {args["package"], args["version"], args["toolchain"], args["variant"] || args["pin_hash"],
     args["config_variant"] || args["target"]}
  end

  defp queued(name),
    do: all_enqueued(worker: BuildJob) |> Enum.filter(&(&1.args["package"] == name))

  defp waiting!(n, queue, args \\ []) do
    1..n
    |> Enum.map(fn i ->
      %{package: "waiting#{i}", version: "1.0.0", toolchain: @toolchain, builder_version: 2}
      |> Map.merge(Map.new(args))
      |> BuildJob.new(queue: queue)
    end)
    |> Oban.insert_all()
  end

  defp info_log(fun) do
    level = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log([level: :info], fun)
    after
      Logger.configure(level: level)
    end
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

  defp row!(name, version, builder_version, status, opts \\ []) do
    variant = Keyword.get(opts, :variant, :with)
    config_variant = Keyword.get(opts, :config_variant, "default")
    compile_env = Keyword.get(opts, :compile_env, [])

    ToolchainBuild
    |> Ash.Changeset.for_create(:create, %{
      package_id: package!(name).id,
      version: version,
      toolchain: Keyword.get(opts, :toolchain, @toolchain),
      builder_version: builder_version,
      variant: variant,
      config_variant: config_variant,
      status: status,
      reason: Keyword.get(opts, :reason),
      file_manifest: if(status == :pass, do: %{"ebin" => [], "priv" => []}),
      deps_lock: Keyword.get(opts, :deps_lock, @jason),
      optional_deps: %{"added" => []},
      compile_env_rule: if(compile_env, do: 1),
      compile_env: compile_env,
      portability_rule: 2,
      judge_revision: 30,
      transient_attempts: 0,
      run_id: "tc-#{name}-#{version}-#{builder_version}-#{variant}-#{config_variant}",
      finished_at: Keyword.get(opts, :finished_at, ~U[2026-11-10 00:00:00Z])
    })
    |> Ash.create!(domain: Catalog)
  end

  defp pinned!(name, version, builder_version, status, opts \\ []) do
    pins = %{
      "hash" => "hash-#{name}-#{version}",
      "package_checksum" => "pc-#{name}",
      "deps" => [%{"name" => "jason", "hex" => "jason", "version" => "1.4.4", "checksum" => "jc"}]
    }

    hex_release!(name, version, "pc-#{name}")
    hex_release!("jason", "1.4.4", "jc")

    PinnedBuild
    |> Ash.Changeset.for_create(:upsert, %{
      package_id: package!(name).id,
      version: version,
      pin_hash: pins["hash"],
      target: "pure_elixir",
      system_version: "",
      toolchain: @toolchain,
      builder_version: builder_version,
      config_variant: "default",
      pins: pins,
      status: status,
      reason: Keyword.get(opts, :reason),
      finished_at: ago(30 * @day)
    })
    |> Ash.create!(domain: Catalog)
  end

  # `name` `version` on the registry, with `checksum` and a retirement reason.
  defp hex_release!(name, version, checksum, retired \\ nil) do
    key = {Portal.Test.FakeHexDeps, :releases}
    release = %{version: version, outer_checksum: checksum, retired_reason: retired, deps: []}
    Process.put(key, Map.put(Process.get(key, %{}), name, [release]))
  end

  # Marks the rebuild job of `name` cancelled at `at`.
  defp cancel!(name, at) do
    Repo.update_all(
      where(Oban.Job, [j], j.args["package"] == ^name and j.args["reason"] == "builder_rebuild"),
      set: [state: "cancelled", cancelled_at: at]
    )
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

  defp downloads!(name, recent) do
    package!(name)
    |> Ash.Changeset.for_update(:update_hex_meta, %{hex_downloads_recent: recent})
    |> Ash.update!(domain: Catalog)
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)
end
