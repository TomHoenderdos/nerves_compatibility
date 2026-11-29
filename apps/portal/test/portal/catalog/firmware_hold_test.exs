defmodule Portal.Catalog.FirmwareHoldTest do
  # Ingests into the shared catalog.
  use Portal.DataCase, async: false

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, SystemResult}
  alias Portal.Precompiled.{Holds, PluginWatch}

  import Portal.PrecompiledFixtures, only: [plugin_registry: 1]

  require Ash.Query

  @fixture Path.join([__DIR__, "..", "..", "support", "fixtures", "result.json"])
  @probe "compile-time probe revoked (own)"
  @plugin "rebar3 plugin revoked"
  # A reason whose class is per system: a closure's taint.
  @taint "firmware withheld: closure toolchain refusal (S8 1b: taint)"
  @judge "firmware judge refusal"
  # A worker image's digest, as `Portal.Builder.image_digest/1` reads one.
  @image "sha256:" <> String.duplicate("1", 64)
  @other_image "sha256:" <> String.duplicate("2", 64)

  defp sha(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "fw-hold-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp manifest(bytes) do
    %{
      "ebin" => [
        %{
          "path" => "ebin/Elixir.Fx.beam",
          "sha256" => sha(bytes),
          "size" => byte_size(bytes),
          "mode" => 33_188
        }
      ],
      "priv" => []
    }
  end

  # A run of jason `version` finished at `at` whose rpi4 target publishes
  # `bytes`. `scope: "targets"` makes it a partial run of `systems:` only;
  # `rpi4:` merges into the rpi4 target's result; `lock:` is the run's
  # `deps_lock` (default `%{}`, nil for none on record). `variants:` are the
  # rpi4 target's published variants, `{name, bytes, deps_lock}` each, from
  # a run whose job asked for the nerves firmware world. `builder:` is the
  # remote builder that made it. `image:` is its worker image (default
  # `@image`). `x86:` makes the x86_64 target a pass publishing
  # `bytes` too, its firmware judge verdict `x86[:judge]`.
  defp run!(version, at, bytes, opts \\ []) do
    dir = tmp_dir()
    variants = Keyword.get(opts, :variants, [])

    for b <- [bytes | Enum.map(variants, &elem(&1, 1))],
        do: File.write!(Path.join(dir, sha(b)), b)

    fixture = @fixture |> File.read!() |> Jason.decode!()

    rpi4 =
      fixture
      |> get_in(["systems", "nerves_system_rpi4"])
      |> Map.put("compile_env", [])
      |> Map.put("beam_scan", %{"footprint" => %{"file_manifest" => manifest(bytes)}})
      |> Map.put("build_root", %{"status" => "pass", "reason" => nil, "observations" => []})
      |> put_variants(variants)
      |> Map.merge(Keyword.get(opts, :rpi4, %{}))
      |> put_judge(Keyword.get(opts, :judge))

    systems =
      fixture["systems"]
      |> Map.put("nerves_system_rpi4", rpi4)
      |> put_x86(opts[:x86], bytes)
      |> Map.take(Keyword.get(opts, :systems, Map.keys(fixture["systems"])))

    result =
      fixture
      |> Map.merge(%{
        "run_id" => "fw-hold-#{version}-#{System.unique_integer([:positive])}",
        "package" => %{"name" => "jason", "version" => version},
        "deps_lock" => Keyword.get(opts, :lock, %{}),
        "package_checksum" => "outer",
        "finished_at" => at,
        "systems" => systems
      })
      |> then(fn r ->
        case Keyword.get(opts, :scope) do
          nil -> r
          scope -> Map.put(r, "scope", scope)
        end
      end)
      |> then(&if variants == [], do: &1, else: Map.put(&1, "firmware_world", "world:nerves"))

    job = %{
      package: "jason",
      version: version,
      run_id: result["run_id"],
      image_digest: Keyword.get(opts, :image, @image),
      files_dir: dir,
      scan_request_id: nil,
      log: "log"
    }

    job = if variants == [], do: job, else: Map.put(job, :firmware_world, "nerves")
    job = if b = opts[:builder], do: Map.put(job, :builder_id, b.id), else: job
    {:ok, run} = Ingestion.ingest(result, job)
    run
  end

  defp put_x86(systems, nil, _bytes), do: systems

  defp put_x86(systems, x86, bytes) do
    pass =
      systems["nerves_system_x86_64"]
      |> Map.merge(%{
        "status" => "pass",
        "compile_env" => [],
        "beam_scan" => %{"footprint" => %{"file_manifest" => manifest(bytes)}},
        "build_root" => %{"status" => "pass", "reason" => nil, "observations" => []}
      })
      |> put_judge(x86[:judge])

    Map.put(systems, "nerves_system_x86_64", pass)
  end

  defp put_variants(rpi4, []), do: rpi4

  defp put_variants(rpi4, variants) do
    Map.put(
      rpi4,
      "published_variants",
      for {name, bytes, lock} <- variants do
        %{
          "variant" => name,
          "beam_scan" => %{"footprint" => %{"file_manifest" => manifest(bytes)}},
          "compile_env" => [],
          "deps_lock" => lock
        }
      end
    )
  end

  # The worker's verdict: a "skipped" one has withheld the target's files.
  defp put_judge(rpi4, nil), do: rpi4

  defp put_judge(rpi4, %{"status" => "skipped"} = judge),
    do: rpi4 |> Map.put("firmware_judge", judge) |> Map.put("beam_scan", %{"footprint" => %{}})

  defp put_judge(rpi4, judge), do: Map.put(rpi4, "firmware_judge", judge)

  defp verdict(status, reason \\ nil, classes \\ []),
    do: %{"status" => status, "reason" => reason, "classes" => classes}

  defp result_of(run, system) do
    SystemResult
    |> Ash.Query.filter(run_id == ^run.id and system_pkg == ^system)
    |> Ash.read_one!(domain: Catalog)
  end

  defp rpi4_of(run), do: result_of(run, "nerves_system_rpi4")

  defp served_rpi4?(version) do
    case Catalog.precompiled_manifest_v2("jason") do
      nil ->
        false

      %{"versions" => versions} ->
        versions
        |> Map.get(version, %{})
        |> Map.get("builds", [])
        |> Enum.any?(&(&1["target"] == "nerves_system_rpi4"))
    end
  end

  # What a revocation snippet does (`otp-probe-r21-revoke.exs`): one
  # timestamp and reason for every row it takes.
  defp revoke!(result, reason) do
    at = NaiveDateTime.utc_now()

    Repo.query!(
      "UPDATE catalog_system_results SET unpublished_at = $1, unpublished_reason = $2 " <>
        "WHERE id = $3",
      [at, reason, Ecto.UUID.dump!(result.id)]
    )

    at
  end

  # And its undo: every row with that reason and timestamp.
  defp undo!(reason, at) do
    %{num_rows: n} =
      Repo.query!(
        "UPDATE catalog_system_results SET unpublished_at = NULL, unpublished_reason = NULL " <>
          "WHERE unpublished_reason = $1 AND unpublished_at = $2",
        [reason, at]
      )

    n
  end

  defp same_instant?(%DateTime{} = held, %NaiveDateTime{} = at),
    do: DateTime.to_naive(held) == at

  describe "a revocation of a firmware target's build" do
    test "holds a new run's build of the same version and target, with its reason and time" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      at = revoke!(rpi4_of(old), @probe)
      refute served_rpi4?("1.4.0")

      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam")

      held = rpi4_of(new)
      assert held.status == :pass
      assert held.unpublished_reason == @probe
      assert same_instant?(held.unpublished_at, at)
      refute served_rpi4?("1.4.0")

      # A probe is in the package's own code: the run's other firmware
      # target is held too (review S10), its host result never.
      assert result_of(new, "nerves_system_x86_64").unpublished_reason == @probe
      assert is_nil(result_of(new, "host").unpublished_at)
    end

    test "holds for a plugin revocation and for any other judge reason" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      at = revoke!(rpi4_of(old), @plugin)

      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam")

      assert rpi4_of(new).unpublished_reason == @plugin
      assert same_instant?(rpi4_of(new).unpublished_at, at)
    end

    test "the revocation's undo puts the new run's build back with the old one" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      at = revoke!(rpi4_of(old), @probe)
      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam")

      # The old build, and the new run's rpi4 and x86_64 (version-wide).
      assert undo!(@probe, at) == 3
      assert is_nil(rpi4_of(old).unpublished_at)
      assert is_nil(rpi4_of(new).unpublished_at)
      assert served_rpi4?("1.4.0")

      # Undone, it holds nothing any more.
      newer = run!("1.4.0", "2026-11-03T10:00:00Z", "newer-beam")
      assert is_nil(rpi4_of(newer).unpublished_at)
    end

    test "does not hold another version" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      _ = revoke!(rpi4_of(old), @probe)

      other = run!("1.4.1", "2026-11-02T10:00:00Z", "other-beam")

      assert is_nil(rpi4_of(other).unpublished_at)
      assert served_rpi4?("1.4.1")
    end

    test "holds a partial run that rebuilds the target" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      at = revoke!(rpi4_of(old), @probe)

      partial =
        run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam",
          scope: "targets",
          systems: ["nerves_system_rpi4"]
        )

      assert rpi4_of(partial).unpublished_reason == @probe
      assert same_instant?(rpi4_of(partial).unpublished_at, at)
      assert is_nil(rpi4_of(partial).carried_from_run_id)
    end

    test "takes the newest revocation when the target has several" do
      first = run!("1.4.0", "2026-11-01T10:00:00Z", "first-beam")
      second = run!("1.4.0", "2026-11-01T12:00:00Z", "second-beam")
      _ = revoke!(rpi4_of(first), @probe)
      at = revoke!(rpi4_of(second), @plugin)

      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam")

      assert rpi4_of(new).unpublished_reason == @plugin
      assert same_instant?(rpi4_of(new).unpublished_at, at)
      assert [%{"reason" => @probe}] = rpi4_of(new).other_holds
    end

    test "holds a target whose new build fails too, as the rule-2 hold does" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      _ = revoke!(rpi4_of(old), @probe)

      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam", rpi4: %{"status" => "fail"})

      assert rpi4_of(new).status == :fail
      assert rpi4_of(new).unpublished_reason == @probe
    end
  end

  describe "withdrawals a new run judges again" do
    test "a baked build path or a newer refusal's withdrawal does not hold" do
      for reason <- [SystemResult.baked_build_path(), SystemResult.superseded_by_refusal()] do
        version = "1.5.#{System.unique_integer([:positive])}"
        old = run!(version, "2026-11-01T10:00:00Z", "old-beam-#{version}")
        _ = revoke!(rpi4_of(old), reason)

        new = run!(version, "2026-11-02T10:00:00Z", "new-beam-#{version}")

        assert is_nil(rpi4_of(new).unpublished_at), reason
        assert is_nil(rpi4_of(new).unpublished_reason), reason
      end
    end

    test "a withdrawal with no reason does not hold" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      _ = revoke!(rpi4_of(old), nil)

      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam")

      assert is_nil(rpi4_of(new).unpublished_at)
    end

    test "a per-system reason on another target holds only that target" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      _ = revoke!(result_of(old, "nerves_system_x86_64"), @taint)

      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam")

      assert is_nil(rpi4_of(new).unpublished_at)
      assert result_of(new, "nerves_system_x86_64").unpublished_reason == @taint
    end

    # Review S10: a probe or a plugin is in the package's own code, so it
    # is in a build for any system, also one the version was not revoked on.
    test "a probe or plugin revocation on one target holds every target of the version" do
      for reason <- [@probe, @plugin, "otp application probe revoked"] do
        version = "1.7.#{System.unique_integer([:positive])}"
        old = run!(version, "2026-11-01T10:00:00Z", "old-#{version}")
        at = revoke!(result_of(old, "nerves_system_x86_64"), reason)

        new = run!(version, "2026-11-02T10:00:00Z", "new-#{version}")

        assert rpi4_of(new).unpublished_reason == reason, reason
        assert same_instant?(rpi4_of(new).unpublished_at, at)
      end
    end

    test "a host result is not held" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old-beam")
      _ = revoke!(result_of(old, "host"), @probe)

      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new-beam")

      assert is_nil(result_of(new, "host").unpublished_at)
    end
  end

  # Review B1: the judge's own refusal holds as a judge-class revocation
  # does. Only the target's own traced pass is served over it.
  describe "a firmware judge refusal" do
    # Every way a target ends unjudged in the worker (`NccWorker.FirmwareInputs`).
    @unjudged [
      "firmware judge budget spent",
      "closure differs from the run's",
      "Nerves env exited 1",
      "run budget exhausted",
      "the traced compile's beams differ from the published ones",
      "compile-time host read: os:getenv/1 (HOME)",
      "no inputs"
    ]

    test "holds every later run of the target that is no judge pass, whatever the cause" do
      refused =
        run!("1.4.0", "2026-11-01T10:00:00Z", "refused",
          judge: verdict("skipped", "rebar3 build runs plugins", ["plugins_hooks"])
        )

      refusal = rpi4_of(refused)
      assert is_nil(refusal.unpublished_at)
      refute served_rpi4?("1.4.0")

      # Every unjudged cause, and the judge off (no verdict at all).
      later = Enum.map(@unjudged, &verdict("unjudged", &1)) ++ [nil]

      for {judge, i} <- Enum.with_index(later) do
        run = run!("1.4.0", "2026-11-02T1#{i}:00:00Z", "later-#{i}", judge: judge)

        held = rpi4_of(run)
        assert held.unpublished_reason == @judge, inspect(judge)
        assert held.unpublished_at == refusal.inserted_at
        refute served_rpi4?("1.4.0"), inspect(judge)
      end
    end

    test "a later traced pass of the target is served" do
      _ =
        run!("1.4.0", "2026-11-01T10:00:00Z", "refused",
          judge: verdict("skipped", "x", ["probe"])
        )

      pass = run!("1.4.0", "2026-11-02T10:00:00Z", "pass", judge: verdict("pass"))

      assert is_nil(rpi4_of(pass).unpublished_at)
      assert served_rpi4?("1.4.0")
    end

    test "a later run's own refusal joins the holds of the next run" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a", judge: verdict("skipped", "x", ["probe"]))
      b = run!("1.4.0", "2026-11-02T10:00:00Z", "b", judge: verdict("skipped", "y", ["probe"]))
      c = run!("1.4.0", "2026-11-03T10:00:00Z", "c")

      assert rpi4_of(c).unpublished_reason == @judge
      assert rpi4_of(c).unpublished_at == rpi4_of(b).inserted_at

      assert [%{"reason" => @judge, "at" => older}] = rpi4_of(c).other_holds
      assert older == rpi4_of(a).inserted_at |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()
    end

    test "a probe or plugin refusal holds every system of the version; a taint only its own" do
      _ =
        run!("1.4.0", "2026-11-01T10:00:00Z", "a",
          judge: verdict("skipped", "rebar3 build runs plugins", ["plugins_hooks"])
        )

      later = run!("1.4.0", "2026-11-02T10:00:00Z", "b")
      assert result_of(later, "nerves_system_x86_64").unpublished_reason == @judge

      _ =
        run!("1.5.0", "2026-11-01T10:00:00Z", "c",
          judge:
            verdict(
              "skipped",
              "closure dependency observed the host: d (rebar3 build runs pre_hooks)",
              ["taint"]
            )
        )

      other = run!("1.5.0", "2026-11-02T10:00:00Z", "d")
      assert rpi4_of(other).unpublished_reason == @judge
      assert is_nil(result_of(other, "nerves_system_x86_64").unpublished_at)
    end

    test "a refusal in a revoked run holds nothing" do
      refused =
        run!("1.4.0", "2026-11-01T10:00:00Z", "a", judge: verdict("skipped", "x", ["probe"]))

      Repo.query!("UPDATE catalog_runs SET revoked_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(refused.id)
      ])

      later = run!("1.4.0", "2026-11-02T10:00:00Z", "b")
      assert is_nil(rpi4_of(later).unpublished_at)
    end

    # The sweep side of the rule: a later build that is no judge pass,
    # ingested before the refusal arrived (a late remote lease), is
    # withdrawn by the refusal's ingest; a later pass is not.
    test "withdraws a later build that is no judge pass, ingested before the refusal" do
      early = run!("1.4.0", "2026-11-03T10:00:00Z", "early")
      pass = run!("1.4.0", "2026-11-04T10:00:00Z", "pass", judge: verdict("pass"))

      refused =
        run!("1.4.0", "2026-11-02T10:00:00Z", "a", judge: verdict("skipped", "x", ["probe"]))

      assert rpi4_of(early).unpublished_reason == @judge
      assert rpi4_of(early).unpublished_at == rpi4_of(refused).inserted_at
      assert is_nil(rpi4_of(pass).unpublished_at)
    end

    # Review S5: the judge's withdrawals have a reason of their own, so an
    # undo of R2's (`newer build path refusal`) never puts them back.
    test "its withdrawals of older builds carry the judge's reason, not R2's" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old")

      refused =
        run!("1.4.0", "2026-11-02T10:00:00Z", "a", judge: verdict("skipped", "x", ["probe"]))

      assert rpi4_of(old).unpublished_reason == @judge
      assert rpi4_of(old).unpublished_at == rpi4_of(refused).inserted_at
      refute rpi4_of(old).unpublished_reason == SystemResult.superseded_by_refusal()
    end

    test "an undo cannot release it: the refusal withdraws the rows again" do
      _ = run!("1.4.0", "2026-11-01T10:00:00Z", "old")

      refused =
        run!("1.4.0", "2026-11-02T10:00:00Z", "a", judge: verdict("skipped", "x", ["probe"]))

      later = run!("1.4.0", "2026-11-03T10:00:00Z", "b")
      at = DateTime.to_naive(rpi4_of(refused).inserted_at)

      assert {:ok, _counts} = Holds.undo(@judge, at)
      assert rpi4_of(later).unpublished_reason == @judge
      refute served_rpi4?("1.4.0")
    end
  end

  # Stream S12 (F442): a taint refusal proves only that the tainting
  # dependency's release compiled into the refusing closure. It withdraws and
  # holds the builds of its target whose closure holds that release, and no
  # other; a probe, plugin or hook refusal is the package's own code and
  # keeps the whole version.
  describe "a taint refusal's scope" do
    @motd "compile-time probe of a dependency outside the closure: Elixir.Igniter via x"
    @lock18 %{
      "nerves_motd" => %{"version" => "0.1.18", "checksum" => "m18"},
      "nerves_runtime" => %{"version" => "0.13.9", "checksum" => "rt"}
    }
    @lock17 %{
      "nerves_motd" => %{"version" => "0.1.17", "checksum" => "m17"},
      "nerves_runtime" => %{"version" => "0.13.9", "checksum" => "rt"}
    }
    @lock_without %{"nerves_runtime" => %{"version" => "0.13.9", "checksum" => "rt"}}

    defp taint(extra \\ %{}),
      do:
        Map.merge(
          verdict("skipped", "closure dependency observed the host: nerves_motd (#{@motd})", [
            "taint"
          ]),
          Map.put(extra, "taints", Map.get(extra, "taints", ["nerves_motd"]))
        )

    # Three older builds of the version, one closure each: with nerves_motd
    # 0.1.18, with 0.1.17, without it, and one whose closure is not on record.
    defp older!(version) do
      %{
        m18: run!(version, "2026-11-01T10:00:00Z", "m18-" <> version, lock: @lock18),
        m17: run!(version, "2026-11-01T11:00:00Z", "m17-" <> version, lock: @lock17),
        without: run!(version, "2026-11-01T12:00:00Z", "wo-" <> version, lock: @lock_without),
        unknown: run!(version, "2026-11-01T13:00:00Z", "un-" <> version, lock: nil)
      }
    end

    test "withdraws only the older builds whose closure holds the dependency at that release" do
      old = older!("1.4.0")

      refused =
        run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: taint())

      assert rpi4_of(refused).firmware_judge == taint()
      assert rpi4_of(old.m18).unpublished_reason == @judge
      assert rpi4_of(old.m18).unpublished_at == rpi4_of(refused).inserted_at
      assert rpi4_of(old.unknown).unpublished_reason == @judge
      assert is_nil(rpi4_of(old.m17).unpublished_at)
      assert is_nil(rpi4_of(old.without).unpublished_at)
      assert served_rpi4?("1.4.0")
    end

    test "holds only the later builds whose closure holds the dependency at that release" do
      _ = run!("1.4.0", "2026-11-01T10:00:00Z", "refused", lock: @lock18, judge: taint())

      m18 = run!("1.4.0", "2026-11-02T10:00:00Z", "m18", lock: @lock18)
      m17 = run!("1.4.0", "2026-11-02T11:00:00Z", "m17", lock: @lock17)
      without = run!("1.4.0", "2026-11-02T12:00:00Z", "wo", lock: @lock_without)

      assert rpi4_of(m18).unpublished_reason == @judge
      assert is_nil(rpi4_of(m17).unpublished_at)
      assert is_nil(rpi4_of(without).unpublished_at)
    end

    test "a refusal that names no taint, or whose closure lacks it, keeps the whole target" do
      for {judge, lock} <- [
            {Map.delete(taint(), "taints"), @lock18},
            {taint(), @lock_without},
            {taint(%{"taints" => ["nerves_motd", "other"]}), @lock18}
          ] do
        version = "1.7.#{System.unique_integer([:positive])}"
        old = older!(version)
        _ = run!(version, "2026-11-02T10:00:00Z", "refused-" <> version, lock: lock, judge: judge)

        for key <- [:m18, :m17, :without, :unknown] do
          assert rpi4_of(old[key]).unpublished_reason == @judge, inspect({judge, key})
        end
      end
    end

    test "a probe, plugin or hook refusal keeps the whole version, every closure and system" do
      for classes <- [["probe", "taint"], ["plugins_hooks", "taint"]] do
        version = "1.8.#{System.unique_integer([:positive])}"
        old = older!(version)
        judge = %{taint() | "classes" => classes}

        _ =
          run!(version, "2026-11-02T10:00:00Z", "refused-" <> version,
            lock: @lock18,
            judge: judge
          )

        for key <- [:m18, :m17, :without, :unknown] do
          assert rpi4_of(old[key]).unpublished_reason == @judge, inspect({classes, key})
        end

        later = run!(version, "2026-11-03T10:00:00Z", "later-" <> version, lock: @lock_without)
        assert result_of(later, "nerves_system_x86_64").unpublished_reason == @judge
      end
    end

    test "an undo that serves a row again does not re-hold it outside the scope" do
      old = older!("1.4.0")
      at = revoke!(rpi4_of(old.m17), @probe)
      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: taint())

      assert {:ok, _counts} = Holds.undo(@probe, at)
      assert is_nil(rpi4_of(old.m17).unpublished_at)
      assert rpi4_of(old.m18).unpublished_reason == @judge
    end

    test "a malformed taints list is dropped, and the refusal keeps the whole target" do
      old = older!("1.4.0")
      judge = taint(%{"taints" => ["Not An App"]})
      refused = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: judge)

      assert rpi4_of(refused).firmware_judge == Map.delete(judge, "taints")
      assert rpi4_of(old.m17).unpublished_reason == @judge
    end

    # S12 fix round 1, P2: a firmware row also serves its published variants,
    # each under its own closure. Its main closure lacks nerves_motd here;
    # its world build holds 0.1.18.
    test "a row whose world variant holds the tainting release is withdrawn and held" do
      world = fn at, bytes ->
        run!("1.4.0", at, bytes,
          lock: @lock_without,
          variants: [{"world_nerves", "w-" <> bytes, @lock18}]
        )
      end

      old = world.("2026-11-01T10:00:00Z", "old")
      assert [%{"variant" => "world_nerves"}] = rpi4_of(old).published_variants
      assert is_nil(rpi4_of(old).unpublished_at)

      refused = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: taint())
      assert rpi4_of(old).unpublished_reason == @judge
      assert rpi4_of(old).unpublished_at == rpi4_of(refused).inserted_at

      later = world.("2026-11-03T10:00:00Z", "later")
      assert rpi4_of(later).unpublished_reason == @judge
    end

    test "a row with a published variant whose closure is not on record is withdrawn" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old", lock: @lock_without)

      Repo.query!(
        "UPDATE catalog_system_results SET published_variants = $2 WHERE id = $1",
        [Ecto.UUID.dump!(rpi4_of(old).id), [%{"variant" => "without", "file_manifest" => %{}}]]
      )

      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: taint())
      assert rpi4_of(old).unpublished_reason == @judge
    end

    # S12 fix round 2, F4: the sweep after an ingest or an undo takes a row
    # a world variant puts in scope too, but only as its newest hold when the
    # row was served. Here the row also takes an older probe revocation, so
    # only the ingest hold (`locks`) and the undo's re-hold (`reapply/1`)
    # reading the variant's closure store the newer judge hold first.
    defp world!(at, bytes),
      do:
        run!("1.4.0", at, bytes,
          lock: @lock_without,
          variants: [{"world_nerves", "w-" <> bytes, @lock18}]
        )

    test "the ingest hold takes a world variant's closure, newest hold first" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old", lock: @lock_without)
      _ = revoke!(rpi4_of(old), @probe)
      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: taint())

      later = rpi4_of(world!("2026-11-03T10:00:00Z", "later"))
      assert later.unpublished_reason == @judge
      assert [%{"reason" => @probe}] = later.other_holds
    end

    test "an undo's re-hold takes a world variant's closure, newest hold first" do
      old = run!("1.4.0", "2026-11-01T10:00:00Z", "old", lock: @lock_without)
      later = world!("2026-11-01T11:00:00Z", "later")
      assert is_nil(rpi4_of(later).unpublished_at)

      _ = revoke!(rpi4_of(old), @probe)
      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: taint())
      assert rpi4_of(later).unpublished_reason == @judge
      assert is_nil(rpi4_of(later).other_holds)

      assert {:ok, _counts} =
               Holds.undo(@judge, DateTime.to_naive(rpi4_of(later).unpublished_at))

      assert rpi4_of(later).unpublished_reason == @judge
      assert [%{"reason" => @probe}] = rpi4_of(later).other_holds
    end

    # The ingest hold's own scope (`Holds.for_targets/4`), which the sweep
    # after it would otherwise hide: a target's closures are its own build's
    # and each published variant's.
    test "the ingest hold reads every closure a target publishes" do
      run = run!("1.4.0", "2026-11-01T10:00:00Z", "refused", lock: @lock18, judge: taint())
      rpi4 = "nerves_system_rpi4"
      hold = &Holds.for_targets(run.package_id, "1.4.0", %{rpi4 => nil}, %{rpi4 => &1})[rpi4]

      assert hold.([@lock_without]) == []
      assert hold.([@lock17, @lock_without]) == []
      assert [{_, @judge}] = hold.([@lock_without, @lock18])
      assert [{_, @judge}] = hold.([@lock_without, nil])
      assert [{_, @judge}] = hold.([])
    end

    # Review P6: a result's own `deps_lock` is its closure before the run's,
    # and a carried copy's is that of the run that built it.
    test "a result's own closure comes before its run's, a carried copy's from its building run" do
      own17 =
        run!("1.4.0", "2026-11-01T10:00:00Z", "o17",
          lock: @lock18,
          rpi4: %{"deps_lock" => @lock17}
        )

      own18 =
        run!("1.4.0", "2026-11-01T11:00:00Z", "o18",
          lock: @lock17,
          rpi4: %{"deps_lock" => @lock18}
        )

      built18 = run!("1.4.0", "2026-11-01T12:00:00Z", "b18", lock: @lock18)

      carrier =
        run!("1.4.0", "2026-11-01T13:00:00Z", "carrier",
          lock: @lock17,
          scope: "targets",
          systems: ["nerves_system_x86_64"]
        )

      assert rpi4_of(carrier).carried_from_run_id == built18.id

      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @lock18, judge: taint())

      assert is_nil(rpi4_of(own17).unpublished_at)
      assert rpi4_of(own18).unpublished_reason == @judge
      assert rpi4_of(carrier).unpublished_reason == @judge
    end
  end

  # Stream S17 (nerves_motd 0.1.18): nerves_time_zones' make writes into its
  # own source dir, so the worker's native output check refuses every closure
  # that holds it, and the class "probe" comes only from the Igniter probe the
  # trace kept for a compile input, which the same judge records as an item on
  # a pass. The refusal names the release (`causes`): it still takes every
  # build that is no judge pass, on every target, but an older judge pass of
  # its own image only when one of that pass's closures holds the release.
  describe "a cause refusal's scope" do
    @ntz_lock %{
      "nerves_runtime" => %{"version" => "0.13.9", "checksum" => "rt"},
      "nerves_time_zones" => %{"version" => "0.3.11", "checksum" => "ntz"}
    }
    @ntz_other %{
      "nerves_runtime" => %{"version" => "0.13.9", "checksum" => "rt"},
      "nerves_time_zones" => %{"version" => "0.3.10", "checksum" => "ntz10"}
    }
    @no_ntz %{"nerves_runtime" => %{"version" => "0.13.9", "checksum" => "rt"}}
    @tree "natively built dependency's source tree is not its verified tarball's: " <>
            "nerves_time_zones"

    defp cause(extra \\ %{}),
      do:
        "skipped"
        |> verdict(@tree, ["probe"])
        |> Map.put("causes", [%{"app" => "nerves_time_zones", "version" => "0.3.11"}])
        |> Map.merge(extra)

    defp judge_pass!(version, at, bytes, opts),
      do: run!(version, at, bytes, Keyword.put(opts, :judge, verdict("pass")))

    test "keeps an older judge pass of its image whose closure holds no cause release" do
      kept = judge_pass!("1.4.0", "2026-11-01T10:00:00Z", "kept", lock: @no_ntz)
      other10 = judge_pass!("1.4.0", "2026-11-01T10:30:00Z", "ntz10", lock: @ntz_other)
      with_ntz = judge_pass!("1.4.0", "2026-11-01T11:00:00Z", "ntz", lock: @ntz_lock)
      unknown = judge_pass!("1.4.0", "2026-11-01T12:00:00Z", "unknown", lock: nil)

      other_image =
        judge_pass!("1.4.0", "2026-11-01T13:00:00Z", "image",
          lock: @no_ntz,
          image: @other_image
        )

      unjudged = run!("1.4.0", "2026-11-01T14:00:00Z", "unjudged", lock: @no_ntz)

      refused = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @ntz_lock, judge: cause())
      assert rpi4_of(refused).firmware_judge == cause()

      assert is_nil(rpi4_of(kept).unpublished_at)
      assert is_nil(rpi4_of(other10).unpublished_at)
      assert served_rpi4?("1.4.0")

      for run <- [with_ntz, unknown, other_image, unjudged] do
        assert rpi4_of(run).unpublished_reason == @judge
        assert rpi4_of(run).unpublished_at == rpi4_of(refused).inserted_at
      end
    end

    test "keeps such a pass on another target, and still takes every other build there" do
      kept =
        run!("1.4.0", "2026-11-01T10:00:00Z", "kept",
          lock: @no_ntz,
          x86: [judge: verdict("pass")]
        )

      with_ntz =
        run!("1.4.0", "2026-11-01T11:00:00Z", "ntz",
          lock: @ntz_lock,
          x86: [judge: verdict("pass")]
        )

      unjudged = run!("1.4.0", "2026-11-01T12:00:00Z", "unjudged", lock: @no_ntz, x86: [])

      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @ntz_lock, judge: cause())

      x86 = &result_of(&1, "nerves_system_x86_64")
      assert is_nil(x86.(kept).unpublished_at)
      assert x86.(with_ntz).unpublished_reason == @judge
      assert x86.(unjudged).unpublished_reason == @judge

      # A later build that is no judge pass is held on every target.
      later = run!("1.4.0", "2026-11-03T10:00:00Z", "later", lock: @no_ntz, x86: [])
      assert x86.(later).unpublished_reason == @judge
      assert rpi4_of(later).unpublished_reason == @judge

      # A later judge pass is held by nothing, as before.
      pass =
        run!("1.4.0", "2026-11-03T11:00:00Z", "pass",
          lock: @no_ntz,
          x86: [judge: verdict("pass")]
        )

      assert is_nil(x86.(pass).unpublished_at)
    end

    test "takes an older pass whose published variant holds a cause release" do
      old =
        judge_pass!("1.4.0", "2026-11-01T10:00:00Z", "old",
          lock: @no_ntz,
          variants: [{"world_nerves", "w-old", @ntz_lock}]
        )

      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @ntz_lock, judge: cause())
      assert rpi4_of(old).unpublished_reason == @judge
    end

    # Review T4: a carried copy is decided by the run that built it: its
    # image, its closure and its build time, not the carrying run's.
    test "a carried copy takes its building run's image and closure" do
      carry = fn version, at, image, lock ->
        run!(version, at, "carrier-" <> version,
          lock: lock,
          image: image,
          scope: "targets",
          systems: ["nerves_system_x86_64"]
        )
      end

      # Built by another image, carried by the refusal's: withdrawn.
      other =
        judge_pass!("1.4.0", "2026-11-01T10:00:00Z", "other", lock: @no_ntz, image: @other_image)

      withdrawn = carry.("1.4.0", "2026-11-01T11:00:00Z", @image, @no_ntz)
      assert rpi4_of(withdrawn).carried_from_run_id == other.id

      # Built by the refusal's image without the cause, carried by another
      # image whose own closure holds it: kept.
      same = judge_pass!("1.5.0", "2026-11-01T10:00:00Z", "same", lock: @no_ntz)
      kept = carry.("1.5.0", "2026-11-01T11:00:00Z", @other_image, @ntz_lock)
      assert rpi4_of(kept).carried_from_run_id == same.id

      for version <- ["1.4.0", "1.5.0"],
          do:
            run!(version, "2026-11-02T10:00:00Z", "r-" <> version,
              lock: @ntz_lock,
              judge: cause()
            )

      assert rpi4_of(withdrawn).unpublished_reason == @judge
      assert is_nil(rpi4_of(kept).unpublished_at)
      assert is_nil(rpi4_of(same).unpublished_at)
    end

    # Review T1: `Portal.Builder.image_digest/1` returns the zero digest when
    # `docker inspect` fails, for any image. A digest that is no image's names
    # no judge, so it exempts nothing, also when both builds carry it.
    test "a zero or malformed worker image exempts no pass" do
      for image <- [
            Portal.Builder.zero_digest(),
            "sha256:precompiled",
            "sha256:" <> String.duplicate("A", 64),
            String.duplicate("1", 64)
          ] do
        version = "1.10.#{System.unique_integer([:positive])}"

        old =
          judge_pass!(version, "2026-11-01T10:00:00Z", "o-" <> version,
            lock: @no_ntz,
            image: image
          )

        _ =
          run!(version, "2026-11-02T10:00:00Z", "r-" <> version,
            lock: @ntz_lock,
            judge: cause(),
            image: image
          )

        assert rpi4_of(old).unpublished_reason == @judge, image
      end
    end

    test "a refusal without causes, or whose causes are not its closure's, keeps the whole scope" do
      for {judge, lock} <- [
            {Map.delete(cause(), "causes"), @ntz_lock},
            {cause(), @no_ntz},
            {cause(), @ntz_other},
            {cause(%{"classes" => ["probe", "taint"], "taints" => ["nerves_runtime"]}), @ntz_lock}
          ] do
        version = "1.9.#{System.unique_integer([:positive])}"
        kept = judge_pass!(version, "2026-11-01T10:00:00Z", "kept-" <> version, lock: @no_ntz)
        _ = run!(version, "2026-11-02T10:00:00Z", "refused-" <> version, lock: lock, judge: judge)
        assert rpi4_of(kept).unpublished_reason == @judge, inspect({judge, lock})
      end
    end

    test "ingest keeps causes only whole and only on a refusal whose class is probe alone" do
      ok = [%{"app" => "nerves_time_zones", "version" => "0.3.11", "extra" => 1}]
      stored = &rpi4_of(run!("1.4.0", "2026-11-02T10:00:00Z", &2, lock: @ntz_lock, judge: &1))

      assert stored.(cause(%{"causes" => ok}), "a").firmware_judge == cause()

      for {judge, name} <- [
            {cause(%{"classes" => ["probe", "taint"]}), "b"},
            {cause(%{"classes" => ["plugins_hooks", "probe"]}), "c"},
            {cause(%{"causes" => [%{"app" => "Not An App", "version" => "1"}]}), "d"},
            {cause(%{"causes" => [%{"app" => "ntz"}]}), "e"},
            {cause(%{"causes" => ["nerves_time_zones"]}), "f"},
            {cause(%{"causes" => List.duplicate(hd(ok), 65)}), "g"},
            {cause(%{"causes" => [%{"app" => "ntz", "version" => "0.1"} | ["x"]]}), "h"}
          ] do
        refute Map.has_key?(stored.(judge, name).firmware_judge, "causes"), inspect(judge)
      end

      pass =
        run!("1.4.0", "2026-11-03T10:00:00Z", "p", judge: Map.put(verdict("pass"), "causes", ok))

      refute Map.has_key?(rpi4_of(pass).firmware_judge, "causes")
    end

    # The undo of a stale judge hold on such a pass serves it, and the sweep
    # after the undo puts back only what the refusal's scope takes.
    test "an undo of a pass's stale judge hold serves it outside the cause scope" do
      kept = judge_pass!("1.4.0", "2026-11-01T10:00:00Z", "kept", lock: @no_ntz)
      with_ntz = judge_pass!("1.4.0", "2026-11-01T11:00:00Z", "ntz", lock: @ntz_lock)
      at = revoke!(rpi4_of(kept), @judge)

      Repo.query!(
        "UPDATE catalog_system_results SET unpublished_at = $1, unpublished_reason = $2 " <>
          "WHERE id = $3",
        [at, @judge, Ecto.UUID.dump!(rpi4_of(with_ntz).id)]
      )

      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "refused", lock: @ntz_lock, judge: cause())

      assert {:ok, %{released: 1, kept: 1}} = Holds.undo(@judge, at)
      assert is_nil(rpi4_of(kept).unpublished_at)
      assert rpi4_of(with_ntz).unpublished_reason == @judge
    end
  end

  # S12 fix round 4: a builder's revocation never makes the catalog hold
  # less. A run's revocation records no reason, so a refusal in a revoked
  # run stands while that run's builder is revoked too; the operator's
  # `Catalog.revoke_run/1` of a run whose builder stands releases it.
  describe "a revoked run's refusal" do
    defp builder! do
      Portal.Builders.Builder
      |> Ash.Changeset.for_create(:enrol, %{
        name: "box-#{System.unique_integer([:positive])}",
        fingerprint: "fp-#{System.unique_integer([:positive])}",
        cert_pem: "p",
        cert_expires_at: DateTime.utc_now(),
        enrolled_at: DateTime.utc_now()
      })
      |> Ash.create!(domain: Portal.Builders)
    end

    defp refusals!(builder) do
      %{
        wide:
          run!("1.4.0", "2026-11-01T10:00:00Z", "wide",
            builder: builder,
            judge: verdict("skipped", "x", ["probe"])
          ),
        taint:
          run!("1.5.0", "2026-11-01T10:00:00Z", "taint",
            builder: builder,
            lock: @lock18,
            judge: taint()
          )
      }
    end

    test "stands when its builder is revoked: a wide one every target, a taint one its scope" do
      builder = builder!()
      refused = refusals!(builder)

      assert {:ok, %{runs_revoked: 2}} = Portal.Builders.revoke(builder)

      for {_, run} <- refused,
          do: assert(%{revoked_at: %DateTime{}} = Ash.get!(Catalog.Run, run.id, domain: Catalog))

      at = rpi4_of(refused.wide).inserted_at
      later = run!("1.4.0", "2026-11-02T10:00:00Z", "later")
      assert result_of(later, "nerves_system_x86_64").unpublished_reason == @judge
      assert result_of(later, "nerves_system_x86_64").unpublished_at == at
      assert rpi4_of(later).unpublished_reason == @judge

      # A judge pass built before the refusal is withdrawn by its sweep.
      late = run!("1.4.0", "2026-10-31T10:00:00Z", "late", judge: verdict("pass"))
      assert rpi4_of(late).unpublished_reason == @judge
      refute served_rpi4?("1.4.0")

      m18 = run!("1.5.0", "2026-11-02T10:00:00Z", "m18", lock: @lock18)
      m17 = run!("1.5.0", "2026-11-02T11:00:00Z", "m17", lock: @lock17)
      assert rpi4_of(m18).unpublished_reason == @judge
      assert rpi4_of(m18).unpublished_at == rpi4_of(refused.taint).inserted_at
      assert is_nil(rpi4_of(m17).unpublished_at)
    end

    test "is released by the operator's revoke_run/1 while its builder stands" do
      builder = builder!()
      refused = refusals!(builder)

      for {_, run} <- refused, do: assert({:ok, _} = Catalog.revoke_run(run.run_id))

      later = run!("1.4.0", "2026-11-02T10:00:00Z", "later")
      assert is_nil(result_of(later, "nerves_system_x86_64").unpublished_at)
      assert is_nil(rpi4_of(later).unpublished_at)

      late = run!("1.4.0", "2026-10-31T10:00:00Z", "late", judge: verdict("pass"))
      assert is_nil(rpi4_of(late).unpublished_at)

      m18 = run!("1.5.0", "2026-11-02T10:00:00Z", "m18", lock: @lock18)
      assert is_nil(rpi4_of(m18).unpublished_at)
    end
  end

  # Review S3 and S4: a row carries every hold it was given; an undo
  # releases only its own, keeps what else holds, and re-runs the
  # superseding refusals.
  describe "Holds.undo/2" do
    test "a row held twice stays withdrawn until both holds are undone" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      b = run!("1.4.0", "2026-11-01T12:00:00Z", "b")
      probe_at = revoke!(rpi4_of(a), @probe)
      taint_at = revoke!(rpi4_of(b), @taint)
      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new")

      assert rpi4_of(new).unpublished_reason == @taint
      assert [%{"reason" => @probe}] = rpi4_of(new).other_holds

      # `new` keeps its probe hold; `b`, released, is held again by the
      # probe revocation of the version (re-derived, below).
      assert {:ok, %{released: 0, kept: 2}} = Holds.undo(@taint, taint_at)
      assert rpi4_of(new).unpublished_reason == @probe
      assert same_instant?(rpi4_of(new).unpublished_at, probe_at)
      assert rpi4_of(new).other_holds in [nil, []]
      assert rpi4_of(b).unpublished_reason == @probe

      # a, b, and the new run's rpi4 and x86_64 (the probe is version-wide).
      assert {:ok, %{released: 4, kept: 0}} = Holds.undo(@probe, probe_at)
      assert Enum.all?([a, b, new], &is_nil(rpi4_of(&1).unpublished_at))
      assert served_rpi4?("1.4.0")
    end

    test "a bare undo of one hold of a row that has another fails, and serves nothing" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      b = run!("1.4.0", "2026-11-01T12:00:00Z", "b")
      _ = revoke!(rpi4_of(a), @probe)
      taint_at = revoke!(rpi4_of(b), @taint)
      new = run!("1.4.0", "2026-11-02T10:00:00Z", "new")

      assert_raise Postgrex.Error, ~r/catalog_system_results_holds_withdrawn/, fn ->
        undo!(@taint, taint_at)
      end

      assert rpi4_of(new).unpublished_reason == @taint
    end

    # Review R4, the reviewer's T8: a newer refusal records its hold on a row
    # that is already withdrawn, so the bare printed undo of the older
    # withdrawal fails rather than serve a row the refusal covers.
    test "a newer judge refusal records its hold on an already withdrawn row" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      at = revoke!(rpi4_of(a), @taint)

      refused =
        run!("1.4.0", "2026-11-02T10:00:00Z", "r", judge: verdict("skipped", "x", ["probe"]))

      held = rpi4_of(a)
      assert held.unpublished_reason == @taint
      refusal_at = refused |> rpi4_of() |> Map.fetch!(:inserted_at) |> DateTime.to_naive()

      assert [%{"reason" => @judge, "at" => entry}] = held.other_holds
      assert NaiveDateTime.compare(NaiveDateTime.from_iso8601!(entry), refusal_at) == :eq

      assert_raise Postgrex.Error, ~r/catalog_system_results_holds_withdrawn/, fn ->
        undo!(@taint, at)
      end

      # Idempotent: the next sweep adds nothing.
      _ = Portal.Precompiled.FirmwareRefusal.withdraw_superseded()
      assert length(rpi4_of(a).other_holds) == 1
    end

    test "a newer build path refusal records its hold on an already withdrawn row" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      at = revoke!(rpi4_of(a), @taint)

      _ =
        run!("1.4.0", "2026-11-02T10:00:00Z", "r",
          rpi4: %{
            "beam_scan" => %{"footprint" => %{}},
            "build_root" => %{
              "status" => "skipped",
              "reason" => "bakes the build path: X",
              "observations" => []
            }
          }
        )

      assert [%{"reason" => reason}] = rpi4_of(a).other_holds
      assert reason == SystemResult.superseded_by_refusal()

      assert_raise Postgrex.Error, ~r/catalog_system_results_holds_withdrawn/, fn ->
        undo!(@taint, at)
      end

      _ = Portal.Precompiled.FirmwareRefusal.withdraw_superseded()
      assert length(rpi4_of(a).other_holds) == 1

      # Released through the hold set, the row stays out by the refusal.
      assert {:ok, _} = Holds.undo(@taint, at)
      assert rpi4_of(a).unpublished_reason == SystemResult.superseded_by_refusal()
    end

    test "re-runs the superseding refusals: a released row a newer refusal covers stays withdrawn" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      at = revoke!(rpi4_of(a), @taint)
      # A newer refusal, which skipped the already withdrawn row.
      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "r", judge: verdict("skipped", "x", ["taint"]))
      assert rpi4_of(a).unpublished_reason == @taint

      assert {:ok, _} = Holds.undo(@taint, at)
      assert rpi4_of(a).unpublished_reason == @judge
    end

    test "re-applies a hold the released row never recorded" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      b = run!("1.4.0", "2026-11-01T12:00:00Z", "b")
      taint_at = revoke!(rpi4_of(a), @taint)
      # A later probe revocation of another row skipped the withdrawn one.
      probe_at = revoke!(rpi4_of(b), @probe)

      assert {:ok, _} = Holds.undo(@taint, taint_at)
      assert rpi4_of(a).unpublished_reason == @probe
      assert same_instant?(rpi4_of(a).unpublished_at, probe_at)
    end

    # The R2 undo (`FirmwareBuildPathWithdrawal.undo/1`) releases only its
    # own withdrawal too: a row another hold keeps stays out.
    test "the build path withdrawal's undo keeps a row's other holds" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      at = ~N[2026-11-15 17:23:55.529839]

      Repo.query!(
        "UPDATE catalog_system_results SET unpublished_at = $2, unpublished_reason = $3, " <>
          "other_holds = $4 WHERE id = $1",
        [
          Ecto.UUID.dump!(rpi4_of(a).id),
          at,
          SystemResult.baked_build_path(),
          [%{"reason" => @taint, "at" => "2026-11-21T10:00:00.000000"}]
        ]
      )

      assert {:restored, 0} = Portal.Precompiled.FirmwareBuildPathWithdrawal.undo(at)
      assert rpi4_of(a).unpublished_reason == @taint
      assert rpi4_of(a).other_holds in [nil, []]
    end

    test "lists a reason's holds by timestamp, with the rows each holds" do
      a = run!("1.4.0", "2026-11-01T10:00:00Z", "a")
      b = run!("1.4.0", "2026-11-01T12:00:00Z", "b")
      at = revoke!(rpi4_of(a), @taint)
      _ = revoke!(rpi4_of(b), @probe)
      _ = run!("1.4.0", "2026-11-02T10:00:00Z", "new")

      assert [{listed, 2}] = Holds.list(@taint)
      assert NaiveDateTime.compare(listed, at) == :eq
    end
  end

  # The plugin watch (stream S5) covers firmware results too: each passing
  # target's `rebar3_plugins` is recorded under its run, and `mix firmware`
  # ran them without the worker's pin check, so a release that is not a
  # reviewed one, with the reviewed checksum, withholds the target whatever
  # the watch holds.
  describe "the rebar3 plugin watch" do
    @reviewed_hex Compatibility.RebarPlugins.pins()["rebar3_hex"] |> Map.keys() |> Enum.sort()

    defp plugin(name, version, sha),
      do: %{"name" => name, "version" => version, "sha256" => sha, "owners" => ["dep"]}

    defp pinned_hex do
      {version, sha} =
        Compatibility.RebarPlugins.pins()["rebar3_hex"] |> Enum.max_by(&elem(&1, 0))

      plugin("rebar3_hex", version, sha)
    end

    setup do
      PluginWatch.refresh(plugin_registry([{"rebar3_hex", @reviewed_hex}]))
      :ok
    end

    test "a target that ran only reviewed releases is served while the watch is clean" do
      _ = run!("1.4.0", "2026-11-01T10:00:00Z", "a", rpi4: %{"rebar3_plugins" => [pinned_hex()]})
      assert served_rpi4?("1.4.0")

      PluginWatch.refresh(plugin_registry([{"rebar3_hex", @reviewed_hex ++ ["99.0.0"]}]))
      refute served_rpi4?("1.4.0")
    end

    test "a release outside the review, or another tarball of a reviewed one, withholds it" do
      for {record, version} <- [
            {[plugin("rebar3_dirs", "0.1.0", String.duplicate("a", 64))], "1.5.0"},
            {[%{pinned_hex() | "sha256" => String.duplicate("b", 64)}], "1.5.1"},
            {[%{pinned_hex() | "version" => nil, "sha256" => nil}], "1.5.2"}
          ] do
        _ =
          run!(version, "2026-11-01T10:00:00Z", "x-" <> version,
            rpi4: %{"rebar3_plugins" => record}
          )

        refute served_rpi4?(version), inspect(record)
      end
    end

    # Review R3, the reviewer's T11: ingest stores no record for these (all
    # or nothing), and the watch must not read that as "no plugin": it marks
    # the run withheld, as S5 marks a toolchain build's (review S5 R3).
    test "a record over the bound, malformed, or not a list fails closed" do
      many = for i <- 1..65, do: plugin("rebar3_x#{i}", "1.0.#{i}", String.duplicate("a", 64))

      for {record, version} <- [
            {many, "1.6.0"},
            {[%{pinned_hex() | "sha256" => "not hex"}], "1.6.1"},
            {[Map.delete(pinned_hex(), "owners")], "1.6.2"},
            {%{"rebar3_hex" => "7.0.8"}, "1.6.3"},
            {"rebar3_hex", "1.6.4"}
          ] do
        run =
          run!(version, "2026-11-01T10:00:00Z", "m-" <> version,
            rpi4: %{"rebar3_plugins" => record}
          )

        assert rpi4_of(run).rebar3_plugins == nil, inspect(record, limit: 3)
        refute served_rpi4?(version), inspect(record, limit: 3)
      end
    end

    test "a target that ran no plugin is served" do
      _ = run!("1.4.0", "2026-11-01T10:00:00Z", "a", rpi4: %{"rebar3_plugins" => []})
      assert served_rpi4?("1.4.0")
    end
  end
end
