defmodule Portal.PinnedFirmwareIngestTest do
  # A pinned firmware build's result.json (lock-driven builds spec, phase 2):
  # only the job's target, only at the job's release, only under the set's
  # own closure, and never a run.
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  require Ash.Query

  import Portal.PinnedFixtures

  alias Portal.Catalog
  alias Portal.Catalog.Ingestion

  @b String.duplicate("b", 64)

  # Replays the build the test put in the process dictionary, as the
  # scratch dir would.
  defmodule StubBuilder do
    def load_run(_run_id), do: {:ok, Process.get(:pinned_build)}
  end

  defp runs(name) do
    Catalog.Run
    |> Ash.Query.filter(package.name == ^name)
    |> Ash.read!(domain: Catalog)
  end

  defp row_name(row), do: Ash.get!(Catalog.Package, row.package_id, domain: Catalog).name

  defp package(name) do
    Catalog.Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog)
  end

  test "a reproduced set on its target and release is a pass with its files and facts" do
    name = unique()
    pins = pins(name)
    assert {:ok, row} = ingest_firmware(name, pins)

    assert row.status == :pass
    assert row.target == "nerves_system_rpi4"
    assert row.system_version == "2.1.2"
    assert row.toolchain == "1.20/29"
    assert row.pin_hash == pins["hash"]
    assert row.deps_lock == Compatibility.Pins.to_lock(pins["deps"])
    assert row.elixir == "1.20.5" and row.otp == "29" and row.otp_full == "29.0.6"
    assert row.toolchain_pkg == "nerves_toolchain_aarch64_nerves_linux_gnu"
    assert row.toolchain_version == "15.3.1"
    assert row.compile_env == [] and row.compile_env_rule == nil
    assert row.native == false and row.elf_needs == %{}
    assert shas(row) == [sha("beam-" <> name)]
  end

  # `Portal.Pins.from_lock/2`'s `deterministic: true` builds a served pass
  # again for its sibling only while its row records no attempt. The worker
  # gives a passing target it could not build one for a `skipped` sibling.
  test "a target that was tried for a sibling records the attempt, held or not" do
    name = unique()
    pins = pins(name)
    assert {:ok, %{status: :pass, sibling_attempted: false}} = ingest_firmware(name, pins)

    result =
      name
      |> firmware_result(pins)
      |> put_in(["systems", "nerves_system_rpi4", "deterministic_build"], %{
        "status" => "skipped",
        "reason" => "run budget exhausted"
      })

    job = firmware_opts(name, pins, files(["beam-" <> name]))
    assert {:ok, %{status: :pass, sibling_attempted: true}} = Ingestion.ingest_pinned(result, job)
  end

  # The bug: R2 (`NccWorker.FirmwareBuildRoot`) withholds a passing target's
  # files but leaves its own `status` at "pass"; only `build_root` says so.
  # Stored as a pass, the row would show as served when nothing of it is.
  test "a target withheld by the baked build path rule (R2) is skipped with the reason and no files" do
    name = unique()
    reason = "bakes the build path: Elixir.Foo string table \"<root>\""

    assert {:ok, row} =
             ingest_firmware(name, pins(name),
               build_root: %{"status" => "skipped", "reason" => reason}
             )

    assert row.status == :skipped
    assert row.reason == reason
    assert row.file_manifest == nil
    assert row.native == nil and row.portable == nil
    assert shas(row) == []
  end

  describe "the firmware judge and the holds (stream S8, review S2)" do
    @refused %{
      "status" => "skipped",
      "reason" => "rebar3 build runs plugins",
      "classes" => ["plugins_hooks"]
    }

    # Review R2, the reviewer's T10: the plugin watch covers a pinned
    # firmware target, as it covers a regular one.
    test "a pinned target that ran an unreviewed plugin release is not served" do
      reviewed = Compatibility.RebarPlugins.pins()["rebar3_hex"] |> Map.keys() |> Enum.sort()

      Portal.Precompiled.PluginWatch.refresh(
        Portal.PrecompiledFixtures.plugin_registry([{"rebar3_hex", reviewed}])
      )

      {version, sha} =
        Compatibility.RebarPlugins.pins()["rebar3_hex"] |> Enum.max_by(&elem(&1, 0))

      hex = %{"name" => "rebar3_hex", "version" => version, "sha256" => sha, "owners" => ["dep"]}

      dirs = %{
        "name" => "rebar3_dirs",
        "version" => "0.1.0",
        "sha256" => String.duplicate("a", 64),
        "owners" => ["dep"]
      }

      served = fn row ->
        row.id in Enum.map(Portal.Pins.Served.served(row.package_id, row_name(row), []), & &1.id)
      end

      clean = unique()
      assert {:ok, ok_row} = ingest_firmware(clean, pins(clean), plugins: [hex])
      assert ok_row.status == :pass and served.(ok_row)

      bad = unique()
      assert {:ok, bad_row} = ingest_firmware(bad, pins(bad), plugins: [hex, dirs])
      assert bad_row.status == :pass
      refute served.(bad_row)
    end

    # Review Q1, the reviewer's T12: a sibling backfill keeps the key's row
    # for any rebuild but a pass with its sibling. A judge refusal is no
    # such rebuild: it is written over the row, which is then served no
    # more, and it holds the target as any judge refusal does.
    test "a sibling backfill the judge refuses replaces the served pass" do
      name = unique()
      assert {:ok, pass} = ingest_firmware(name, pins(name))
      assert pass.status == :pass and pass.firmware_judge == nil
      served = fn -> Enum.map(Portal.Pins.Served.served(pass.package_id, name, []), & &1.id) end
      assert pass.id in served.()

      assert {:ok, row} =
               ingest_firmware(name, pins(name), judge: @refused, job: [sibling_backfill: true])

      assert row.id == pass.id
      assert row.status == :skipped
      assert row.firmware_judge == @refused
      assert row.sibling_attempted
      assert shas(row) == []
      refute pass.id in served.()

      # The refusal holds a later pinned build of the target that is no pass.
      other =
        pins(name, [
          %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}
        ])

      assert {:ok, later} = ingest_firmware(name, other)
      assert later.unpublished_reason == Catalog.SystemResult.judge_refusal()
    end

    test "a sibling backfill with any other failed rebuild keeps the served pass" do
      name = unique()
      assert {:ok, pass} = ingest_firmware(name, pins(name))

      assert {:ok, row} =
               ingest_firmware(name, pins(name), status: "fail", job: [sibling_backfill: true])

      assert row.id == pass.id and row.status == :pass and row.sibling_attempted
      assert shas(row) == [sha("beam-" <> name)]
    end

    test "a target the judge refused is skipped with its verdict and no files" do
      name = unique()
      assert {:ok, row} = ingest_firmware(name, pins(name), judge: @refused)

      assert row.status == :skipped
      assert row.reason == "firmware judge (plugins_hooks): rebar3 build runs plugins"
      assert row.firmware_judge == @refused
      assert shas(row) == []
    end

    test "a judge pass is stored with its verdict and its files" do
      name = unique()
      pass = %{"status" => "pass", "reason" => nil, "classes" => []}
      assert {:ok, row} = ingest_firmware(name, pins(name), judge: pass)

      assert row.status == :pass and row.firmware_judge == pass
      assert shas(row) == [sha("beam-" <> name)]
    end

    test "a revoked pinned build of the version holds a new one of another set" do
      name = unique()
      assert {:ok, first} = ingest_firmware(name, pins(name))

      Repo.query!(
        "UPDATE catalog_pinned_builds SET revoked_at = $2, revoked_reason = $3 WHERE id = $1",
        [
          Ecto.UUID.dump!(first.id),
          ~N[2026-11-21 13:01:33.162146],
          "compile-time probe revoked (own)"
        ]
      )

      other =
        pins(name, [
          %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}
        ])

      assert {:ok, row} = ingest_firmware(name, other)

      assert row.status == :pass
      assert row.unpublished_reason == "compile-time probe revoked (own)"
      assert row.unpublished_at == ~U[2026-11-21 13:01:33.162146Z]
      refute row.id in Enum.map(Portal.Pins.Served.served(row.package_id, name, []), & &1.id)
    end

    test "a judge refusal holds a later pinned build of the target that is no judge pass" do
      name = unique()
      assert {:ok, refusal} = ingest_firmware(name, pins(name), judge: @refused)

      other =
        pins(name, [
          %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}
        ])

      assert {:ok, row} = ingest_firmware(name, other)

      assert row.unpublished_reason == Catalog.SystemResult.judge_refusal()
      assert row.unpublished_at == refusal.inserted_at
    end

    test "a newer judge refusal withdraws an older pinned pass of the target" do
      name = unique()
      assert {:ok, old} = ingest_firmware(name, pins(name))

      Repo.query!("UPDATE catalog_pinned_builds SET finished_at = $2 WHERE id = $1", [
        Ecto.UUID.dump!(old.id),
        ~U[2026-11-18 10:00:00.000000Z]
      ])

      other =
        pins(name, [
          %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}
        ])

      # Review R1: the pinned ingest runs the sweep itself.
      assert {:ok, _refusal} = ingest_firmware(name, other, judge: @refused)

      old = Ash.get!(Catalog.PinnedBuild, old.id, domain: Catalog)
      assert old.unpublished_reason == Catalog.SystemResult.judge_refusal()
    end

    # Stream S12 (F442): a pinned refusal for nerves_motd's taint takes the
    # pinned builds of its target whose closure holds nerves_motd 0.1.18,
    # older or later, and leaves the ones with 0.1.17 or without it.
    test "a pinned taint refusal takes only the closures holding the tainting release" do
      name = unique()

      motd =
        &%{"name" => "nerves_motd", "hex" => "nerves_motd", "version" => &1, "checksum" => &2}

      decimal = %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}
      m18 = motd.("0.1.18", String.duplicate("e", 64))
      m17 = motd.("0.1.17", String.duplicate("f", 64))

      older = fn deps ->
        assert {:ok, row} = ingest_firmware(name, pins(name, deps), beams: ["b-#{inspect(deps)}"])

        Repo.query!("UPDATE catalog_pinned_builds SET finished_at = $2 WHERE id = $1", [
          Ecto.UUID.dump!(row.id),
          ~U[2026-11-18 10:00:00.000000Z]
        ])

        row
      end

      old18 = older.([m18])
      old17 = older.([m17])
      old_without = older.([decimal])

      judge = %{
        "status" => "skipped",
        "reason" => "closure dependency observed the host: nerves_motd (compile-time probe ...)",
        "classes" => ["taint"],
        "taints" => ["nerves_motd"]
      }

      assert {:ok, refusal} = ingest_firmware(name, pins(name, [m18, decimal]), judge: judge)
      assert refusal.firmware_judge == judge

      reload = &Ash.get!(Catalog.PinnedBuild, &1.id, domain: Catalog)
      assert reload.(old18).unpublished_reason == Catalog.SystemResult.judge_refusal()
      assert is_nil(reload.(old17).unpublished_at)
      assert is_nil(reload.(old_without).unpublished_at)

      ring = %{
        "name" => "ring_logger",
        "hex" => "ring_logger",
        "version" => "0.11.7",
        "checksum" => @b
      }

      assert {:ok, later18} = ingest_firmware(name, pins(name, [m18, ring]))
      assert later18.unpublished_reason == Catalog.SystemResult.judge_refusal()

      assert {:ok, later17} = ingest_firmware(name, pins(name, [m17, decimal]))
      assert is_nil(later17.unpublished_at)
    end

    defp motd(version, checksum),
      do: %{
        "name" => "nerves_motd",
        "hex" => "nerves_motd",
        "version" => version,
        "checksum" => checksum
      }

    defp taint_judge(taints \\ ["nerves_motd"]),
      do: %{
        "status" => "skipped",
        "reason" => "closure dependency observed the host: nerves_motd (compile-time probe ...)",
        "classes" => ["taint"],
        "taints" => taints
      }

    # S12 fix round 1, P1: the rows a refusal withdrew carry it no further, so
    # the refusing row itself must stay a refusal. A forced rebuild of its key
    # that is no judge pass (unjudged, judge off, a failed or errored build)
    # keeps the row as it is, and the refusal holds as before.
    test "a same-key rebuild that is no judge pass keeps the pinned refusal holding" do
      name = unique()
      m18 = motd("0.1.18", String.duplicate("e", 64))
      decimal = %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}
      refused_pins = pins(name, [m18, decimal])

      assert {:ok, refusal} = ingest_firmware(name, refused_pins, judge: taint_judge())

      unjudged = %{"status" => "unjudged", "reason" => "judge budget spent", "classes" => []}

      for opts <- [[judge: unjudged], [], [status: "fail", error: "boom"], [status: "error"]] do
        assert {:ok, again} = ingest_firmware(name, refused_pins, opts)
        assert again.id == refusal.id, inspect(opts)
        assert again.status == :skipped, inspect(opts)
        assert again.firmware_judge == taint_judge(), inspect(opts)
        assert again.deps_lock == refusal.deps_lock, inspect(opts)
        assert shas(again) == [], inspect(opts)
      end

      ring = %{
        "name" => "ring_logger",
        "hex" => "ring_logger",
        "version" => "0.11.7",
        "checksum" => @b
      }

      assert {:ok, later} = ingest_firmware(name, pins(name, [m18, ring]))
      assert later.unpublished_reason == Catalog.SystemResult.judge_refusal()
      assert later.unpublished_at == refusal.inserted_at
    end

    # A rebuild the judge refuses again keeps both refusals' scope: every
    # class of either, and the old taints only when the new refusal names the
    # same ones in the same closure. A wide refusal never narrows.
    test "a same-key rebuild refused again keeps the wider scope of both refusals" do
      name = unique()
      m17 = motd("0.1.17", String.duplicate("f", 64))
      m18 = motd("0.1.18", String.duplicate("e", 64))
      refused_pins = pins(name, [m18])
      wide = %{"status" => "skipped", "reason" => "compile-time probe", "classes" => ["probe"]}

      assert {:ok, refusal} = ingest_firmware(name, refused_pins, judge: wide)
      assert {:ok, again} = ingest_firmware(name, refused_pins, judge: taint_judge())

      assert again.id == refusal.id
      assert again.firmware_judge["classes"] == ["probe", "taint"]
      refute Map.has_key?(again.firmware_judge, "taints")

      assert {:ok, later17} = ingest_firmware(name, pins(name, [m17]))
      assert later17.unpublished_reason == Catalog.SystemResult.judge_refusal()

      narrow = unique()
      narrow_pins = pins(narrow, [m18])
      assert {:ok, _} = ingest_firmware(narrow, narrow_pins, judge: taint_judge())

      other = taint_judge(["nerves_motd", "ring_logger"])
      assert {:ok, again} = ingest_firmware(narrow, narrow_pins, judge: other)
      assert again.firmware_judge["classes"] == ["taint"]
      refute Map.has_key?(again.firmware_judge, "taints")

      assert {:ok, same} = ingest_firmware(narrow, narrow_pins, judge: taint_judge())
      refute Map.has_key?(same.firmware_judge, "taints")
    end

    # Stream S17 (nerves_motd 0.1.18): a refusal by nerves_time_zones'
    # source tree alone names the release. It keeps an older pinned judge
    # pass of its own image whose closure holds no cause release, on any
    # target, and takes every other build of the version, on every target.
    @ntz %{
      "name" => "nerves_time_zones",
      "hex" => "nerves_time_zones",
      "version" => "0.3.11",
      "checksum" => String.duplicate("c", 64)
    }
    @cause_judge %{
      "status" => "skipped",
      "reason" =>
        "natively built dependency's source tree is not its verified tarball's: nerves_time_zones",
      "classes" => ["probe"],
      "causes" => [%{"app" => "nerves_time_zones", "version" => "0.3.11"}]
    }

    test "a pinned cause refusal keeps only the older judge passes of its image outside it" do
      name = unique()
      pass = %{"status" => "pass", "reason" => nil, "classes" => []}
      decimal = %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}

      ring = %{
        "name" => "ring_logger",
        "hex" => "ring_logger",
        "version" => "0.11.7",
        "checksum" => @b
      }

      # Review T1: a worker image the exemption reads is a digest.
      image = "sha256:" <> String.duplicate("1", 64)
      at = &[job: [image_digest: image] ++ &1]

      rpi5 = fn job ->
        [
          target: "nerves_system_rpi5",
          job: [target: "nerves_system_rpi5", image_digest: image] ++ job
        ]
      end

      older = fn deps, opts ->
        beams = ["b-#{System.unique_integer([:positive])}"]
        opts = [beams: beams, finished_at: "2026-11-18T10:00:00Z"] ++ opts
        assert {:ok, row} = ingest_firmware(name, pins(name, deps), opts)
        assert is_nil(row.unpublished_at)
        row
      end

      kept5 = older.([decimal], [judge: pass] ++ rpi5.([]))
      kept4 = older.([decimal], [judge: pass] ++ at.([]))
      ntz5 = older.([@ntz], [judge: pass] ++ rpi5.([]))

      image5 =
        older.(
          [ring],
          [judge: pass] ++ rpi5.(image_digest: "sha256:" <> String.duplicate("2", 64))
        )

      unjudged5 = older.([decimal, ring], rpi5.([]))

      assert {:ok, refusal} =
               ingest_firmware(
                 name,
                 pins(name, [@ntz, decimal]),
                 [judge: @cause_judge] ++ at.([])
               )

      assert refusal.firmware_judge == @cause_judge

      reload = &Ash.get!(Catalog.PinnedBuild, &1.id, domain: Catalog)
      assert is_nil(reload.(kept5).unpublished_at)
      assert is_nil(reload.(kept4).unpublished_at)

      for row <- [ntz5, image5, unjudged5] do
        assert reload.(row).unpublished_reason == Catalog.SystemResult.judge_refusal()
        assert reload.(row).unpublished_at == refusal.inserted_at
      end

      # A later build of another target that is no judge pass is held.
      assert {:ok, later} = ingest_firmware(name, pins(name, [ring]), rpi5.([]))
      assert later.unpublished_reason == Catalog.SystemResult.judge_refusal()
    end

    # Its causes stand only while both refusals name the same ones in the
    # same closure (`refused_again/3`), as a taint refusal's taints do.
    test "a same-key rebuild refused again keeps the causes only when both name the same" do
      name = unique()
      refused_pins = pins(name, [@ntz])
      assert {:ok, refusal} = ingest_firmware(name, refused_pins, judge: @cause_judge)
      assert {:ok, again} = ingest_firmware(name, refused_pins, judge: @cause_judge)
      assert again.id == refusal.id and again.firmware_judge == @cause_judge

      wide = %{"status" => "skipped", "reason" => "compile-time probe", "classes" => ["probe"]}
      zone = put_in(@cause_judge["causes"], [%{"app" => "zoneinfo", "version" => "0.1.8"}])

      for judge <- [wide, zone] do
        other = unique()
        other_pins = pins(other, [@ntz])
        assert {:ok, _} = ingest_firmware(other, other_pins, judge: @cause_judge)
        assert {:ok, again} = ingest_firmware(other, other_pins, judge: judge)
        refute Map.has_key?(again.firmware_judge, "causes"), inspect(judge)
        assert again.firmware_judge["classes"] == ["probe"]

        # Also the other way round: a refusal stored without causes keeps none.
        assert {:ok, back} = ingest_firmware(other, other_pins, judge: @cause_judge)
        refute Map.has_key?(back.firmware_judge, "causes"), inspect(judge)
      end

      lock = Compatibility.Pins.to_lock(pins(name, [@ntz, ring_logger()])["deps"])
      moved = unique()
      moved_pins = pins(moved, [@ntz])
      assert {:ok, _} = ingest_firmware(moved, moved_pins, judge: @cause_judge)
      assert {:ok, again} = ingest_firmware(moved, moved_pins, judge: @cause_judge, lock: lock)
      refute Map.has_key?(again.firmware_judge, "causes")
    end

    defp ring_logger,
      do: %{
        "name" => "ring_logger",
        "hex" => "ring_logger",
        "version" => "0.11.7",
        "checksum" => @b
      }

    test "a same-key rebuild that is a judge pass replaces the pinned refusal" do
      name = unique()
      refused_pins = pins(name, [motd("0.1.18", String.duplicate("e", 64))])
      assert {:ok, refusal} = ingest_firmware(name, refused_pins, judge: taint_judge())

      pass = %{"status" => "pass", "reason" => nil, "classes" => []}
      assert {:ok, row} = ingest_firmware(name, refused_pins, judge: pass)
      assert row.id == refusal.id and row.status == :pass and row.firmware_judge == pass
    end

    # S12 fix round 2, F3: a pass is gated to its set's closure, a refusal is
    # not. A pass of the key releases only a refusal of the same closure, as
    # a re-refusal keeps the taints only in it (`refused_again/3`).
    test "a same-key judge pass in another closure keeps the pinned refusal" do
      name = unique()
      refused_pins = pins(name, [motd("0.1.18", String.duplicate("e", 64))])
      other_lock = Compatibility.Pins.to_lock(pins(name, [motd("0.1.17", @b)])["deps"])

      assert {:ok, refusal} =
               ingest_firmware(name, refused_pins, judge: taint_judge(), lock: other_lock)

      assert refusal.deps_lock == other_lock

      pass = %{"status" => "pass", "reason" => nil, "classes" => []}
      assert {:ok, row} = ingest_firmware(name, refused_pins, judge: pass)
      assert row.id == refusal.id and row.status == :skipped
      assert row.firmware_judge == taint_judge() and row.deps_lock == other_lock
      assert shas(row) == []
    end

    # S12 fix round 3, K5: a malformed closure is stored as none, and a pass
    # of a set with no deps may have none either. Neither is a closure, so
    # the pass does not release the refusal.
    test "a same-key judge pass with no closure keeps a refusal stored with a malformed one" do
      name = unique()
      no_deps = pins(name, [])

      assert {:ok, refusal} =
               ingest_firmware(name, no_deps, judge: taint_judge(), lock: %{"decimal" => "x"})

      assert refusal.status == :skipped and is_nil(refusal.deps_lock)

      pass = %{"status" => "pass", "reason" => nil, "classes" => []}
      assert {:ok, row} = ingest_firmware(name, no_deps, judge: pass, lock: nil)
      assert row.id == refusal.id and row.status == :skipped
      assert row.firmware_judge == taint_judge()
    end

    # Stream S12, the ops release (s12-nerves-pack-release.exs): a refusal
    # stored before S12 (no `taints`) holds its whole target. Revoked as
    # released, it holds nothing, and the undo of its hold serves the rows
    # it withdrew; a new build of the target is not held either.
    test "a judge refusal revoked as released holds nothing, and its undo serves the rows" do
      name = unique()
      assert {:ok, old} = ingest_firmware(name, pins(name))

      Repo.query!("UPDATE catalog_pinned_builds SET finished_at = $2 WHERE id = $1", [
        Ecto.UUID.dump!(old.id),
        ~U[2026-11-18 10:00:00.000000Z]
      ])

      judge = %{
        "status" => "skipped",
        "reason" => "compile-time host read: file:get_cwd/0",
        "classes" => ["taint"]
      }

      other = fn version ->
        pins(name, [
          %{"name" => "decimal", "hex" => "decimal", "version" => version, "checksum" => @b}
        ])
      end

      assert {:ok, refusal} = ingest_firmware(name, other.("2.2.0"), judge: judge)
      reload = &Ash.get!(Catalog.PinnedBuild, &1.id, domain: Catalog)
      assert reload.(old).unpublished_reason == Catalog.SystemResult.judge_refusal()

      refusal
      |> Ash.Changeset.for_update(:revoke, %{
        revoked_reason: Catalog.SystemResult.refusal_released()
      })
      |> Ash.update!(domain: Catalog)

      at = DateTime.to_naive(refusal.inserted_at)

      # The old pass, and the refusal's own row (revoked, no files).
      assert {:ok, %{released: 2, kept: 0}} =
               Portal.Precompiled.Holds.undo(Catalog.SystemResult.judge_refusal(), at)

      assert is_nil(reload.(old).unpublished_at)
      assert {:ok, later} = ingest_firmware(name, other.("2.1.0"))
      assert is_nil(later.unpublished_at)
    end

    # S12 fix round 2, F1: a rebuild never writes `revoked_at`, so a key
    # revoked as released keeps it when a forced requeue refuses it again.
    # Built after the revocation, it is a refusal again for the sweep and the
    # ingest hold, and a later rebuild that is no judge pass keeps it.
    test "a released refusal that a forced rebuild of its key refuses again holds again" do
      name = unique()
      m18 = motd("0.1.18", String.duplicate("e", 64))
      decimal = %{"name" => "decimal", "hex" => "decimal", "version" => "2.2.0", "checksum" => @b}
      refused_pins = pins(name, [m18, decimal])
      reload = &Ash.get!(Catalog.PinnedBuild, &1.id, domain: Catalog)

      assert {:ok, refusal} = ingest_firmware(name, refused_pins, judge: taint_judge())

      Repo.query!(
        "UPDATE catalog_pinned_builds SET revoked_at = $2, revoked_reason = $3 WHERE id = $1",
        [
          Ecto.UUID.dump!(refusal.id),
          ~N[2026-11-19 12:00:00.000000],
          Catalog.SystemResult.refusal_released()
        ]
      )

      ring = fn version ->
        %{"name" => "ring_logger", "hex" => "ring_logger", "version" => version, "checksum" => @b}
      end

      later_pins = pins(name, [m18, ring.("0.11.7")])
      assert {:ok, later} = ingest_firmware(name, later_pins)
      assert is_nil(later.unpublished_at)

      assert {:ok, again} =
               ingest_firmware(name, refused_pins,
                 judge: taint_judge(),
                 finished_at: "2026-11-19T13:00:00Z"
               )

      assert again.id == refusal.id and again.status == :skipped
      assert reload.(later).unpublished_reason == Catalog.SystemResult.judge_refusal()

      lock = Compatibility.Pins.to_lock(pins(name, [m18, ring.("0.11.8")])["deps"])

      assert %{"nerves_system_rpi4" => [{_at, reason}]} =
               Portal.Precompiled.Holds.for_targets(
                 refusal.package_id,
                 "1.0.0",
                 %{"nerves_system_rpi4" => nil},
                 %{"nerves_system_rpi4" => [lock]}
               )

      assert reason == Catalog.SystemResult.judge_refusal()

      unjudged = %{"status" => "unjudged", "reason" => "judge budget spent", "classes" => []}

      assert {:ok, kept} =
               ingest_firmware(name, refused_pins,
                 judge: unjudged,
                 finished_at: "2026-11-19T14:00:00Z"
               )

      assert kept.status == :skipped and kept.firmware_judge == taint_judge()

      assert {:ok, held} = ingest_firmware(name, pins(name, [m18, ring.("0.11.9")]))
      assert held.unpublished_reason == Catalog.SystemResult.judge_refusal()
    end

    # Review R1, the reviewer's T4: an older regular firmware build of the
    # target is withdrawn by a pinned refusal's own ingest, not only by the
    # next regular run of the version.
    test "a pinned judge refusal withdraws an older served regular build of the target" do
      name = unique()

      fixture =
        [__DIR__, "..", "support", "fixtures", "result.json"]
        |> Path.join()
        |> File.read!()
        |> Jason.decode!()

      bytes = "regular-" <> name
      dir = files([bytes])

      rpi4 =
        fixture["systems"]["nerves_system_rpi4"]
        |> Map.put("compile_env", [])
        |> Map.put("beam_scan", %{
          "footprint" => %{
            "file_manifest" => %{"ebin" => [entry("ebin/m0.beam", bytes)], "priv" => []}
          }
        })

      result =
        Map.merge(fixture, %{
          "run_id" => "regular-#{name}",
          "package" => %{"name" => name, "version" => "1.0.0"},
          "deps_lock" => %{},
          "finished_at" => "2026-11-01T10:00:00Z",
          "systems" => %{"nerves_system_rpi4" => rpi4}
        })

      {:ok, run} =
        Ingestion.ingest(result, %{
          package: name,
          version: "1.0.0",
          run_id: result["run_id"],
          image_digest: "sha256:x",
          files_dir: dir,
          scan_request_id: nil,
          log: "log"
        })

      regular = fn ->
        Catalog.SystemResult
        |> Ash.Query.filter(run_id == ^run.id and system_pkg == "nerves_system_rpi4")
        |> Ash.read_one!(domain: Catalog)
      end

      assert is_nil(regular.().unpublished_at)
      assert {:ok, _refusal} = ingest_firmware(name, pins(name), judge: @refused)
      assert regular.().unpublished_reason == Catalog.SystemResult.judge_refusal()
    end
  end

  test "a target R2 passed is still stored as pass with its files" do
    name = unique()

    assert {:ok, row} =
             ingest_firmware(name, pins(name), build_root: %{"status" => "pass", "reason" => nil})

    assert row.status == :pass
    assert shas(row) == [sha("beam-" <> name)]
  end

  test "a native priv file is recorded as native" do
    name = unique()
    elf = <<0x7F, "ELF", "not a real one">>
    assert {:ok, row} = ingest_firmware(name, pins(name), priv: [{"priv/nif.so", elf}])

    assert row.status == :pass
    assert row.native == true
    assert row.portable == false
    assert Enum.sort(shas(row)) == Enum.sort([sha("beam-" <> name), sha(elf)])
  end

  # Review focus 2: a build is never stored under a release it was not built on.
  test "another system release is skipped with no files" do
    name = unique()
    assert {:ok, row} = ingest_firmware(name, pins(name), system_version: "2.2.0")

    assert row.status == :skipped
    assert row.reason =~ "2.2.0"
    assert row.system_version == "2.1.2"
    assert row.file_manifest == nil
    assert shas(row) == []
  end

  # Review focus 3: the published `deps` is what Mix resolved, and it must be the set.
  test "a lock that is not the set is skipped with no files" do
    name = unique()
    lock = %{"decimal" => %{"version" => "2.2.0", "checksum" => @b}}
    assert {:ok, row} = ingest_firmware(name, pins(name), lock: lock)

    assert row.status == :skipped
    assert row.reason =~ "pins not reproduced on the host: pins_closure_mismatch (~decimal)"
    assert shas(row) == []
  end

  test "a result echoing another set, or none, is skipped" do
    name = unique()
    assert {:ok, row} = ingest_firmware(name, pins(name), hash: @b)
    assert row.status == :skipped and row.reason =~ "does not echo the set"

    other = unique()
    assert {:ok, row} = ingest_firmware(other, pins(other), pins_status: "refused")
    assert row.status == :skipped and shas(row) == []
  end

  # Review focus 5: only the job's target is ever read.
  test "only the job's target is read: a pure selection or another target is skipped" do
    name = unique()
    pure = firmware_result(name, pins(name))["systems"]["nerves_system_rpi4"]

    assert {:ok, row} = ingest_firmware(name, pins(name), systems: %{"pure_elixir" => pure})
    assert row.status == :skipped
    assert row.reason == "pinned target not built: the worker judged the closure pure Elixir"
    assert shas(row) == []

    other = unique()

    assert {:ok, row} =
             ingest_firmware(other, pins(other), systems: %{"nerves_system_rpi5" => pure})

    assert row.status == :skipped
    assert row.reason == "pinned target not built: the result has no nerves_system_rpi4"
    assert row.target == "nerves_system_rpi4"
  end

  test "a run of another scope is skipped" do
    name = unique()
    assert {:ok, row} = ingest_firmware(name, pins(name), scope: "full")
    assert row.status == :skipped and shas(row) == []
  end

  test "a refused set is skipped with the worker's reason" do
    name = unique()
    reason = "pins not reproduced: pins_closure_mismatch (+logger_backends)"

    assert {:ok, row} =
             ingest_firmware(name, pins(name),
               status: "skipped",
               log_tail: reason,
               error: "pins_not_reproduced",
               pins_status: "refused"
             )

    assert row.status == :skipped
    assert row.reason == reason
    assert shas(row) == []
  end

  test "a failed target is a fail verdict, an errored one no verdict" do
    name = unique()
    assert {:ok, row} = ingest_firmware(name, pins(name), status: "fail", error: "build_failed")
    assert row.status == :fail and row.reason =~ "build_failed"
    assert shas(row) == []

    other = unique()
    assert {:ok, row} = ingest_firmware(other, pins(other), status: "error", error: "timeout")
    assert row.status == :error
  end

  # Review I1: a firmware image off the job's toolchain wastes every build;
  # the error row it leaves says so in the catalog, and never serves.
  test "a result built on another toolchain is an error row naming that toolchain, with no files" do
    name = unique()
    pins = pins(name)
    result = firmware_result(name, pins, otp: "30")

    assert {:ok, row} =
             Ingestion.ingest_pinned(result, firmware_opts(name, pins, files(["beam-" <> name])))

    assert row.status == :error
    assert row.toolchain == "1.20/29"
    assert {row.elixir, row.otp} == {"1.20.5", "30"}
    assert row.reason == "pinned build on toolchain 1.20/30, not the job's 1.20/29"
    assert row.file_manifest == nil and row.deps_lock == nil
    assert shas(row) == []
    assert runs(name) == []
  end

  test "a toolchain mismatch never replaces a served pass" do
    name = unique()
    pins = pins(name)
    assert {:ok, %{status: :pass} = pass} = ingest_firmware(name, pins)

    assert {:ok, row} =
             Ingestion.ingest_pinned(
               firmware_result(name, pins, otp: "30"),
               firmware_opts(name, pins, files(["beam-" <> name]))
             )

    assert row.id == pass.id and row.status == :pass and row.attempted_at != nil
    assert shas(row) == [sha("beam-" <> name)]
  end

  test "the ingest job keys the row on the job's target and release" do
    Application.put_env(:portal, :build_runner, StubBuilder)
    on_exit(fn -> Application.delete_env(:portal, :build_runner) end)

    name = unique()
    pins = pins(name)
    files_dir = files(["beam-" <> name])

    Process.put(:pinned_build, %{
      result: firmware_result(name, pins),
      files_dir: files_dir,
      output_dir: files_dir
    })

    args = %{
      "kind" => "pinned",
      "run_id" => "pin-#{name}",
      "image_digest" => "sha256:fw",
      "package" => name,
      "version" => "1.0.0",
      "toolchain" => "1.20/29",
      "builder_version" => Portal.Toolchains.builder_version(),
      "config_variant" => "default",
      "pins" => pins,
      "pin_hash" => pins["hash"],
      "target" => "nerves_system_rpi4",
      "system_version" => "2.1.2"
    }

    assert :ok = perform_job(Portal.Workers.Ingest, args)

    assert [%Catalog.PinnedBuild{status: :pass} = row] =
             Catalog.PinnedBuild
             |> Ash.Query.filter(package.name == ^name)
             |> Ash.read!(domain: Catalog)

    assert {row.target, row.system_version, row.run_id} ==
             {"nerves_system_rpi4", "2.1.2", "pin-#{name}"}
  end

  # Review focus 5: never a run, and never the package's latest version.
  test "never a run, never the latest version" do
    name = unique()

    Catalog.Package
    |> Ash.Changeset.for_create(:create, %{name: name, latest_version: "0.9.0"})
    |> Ash.create!(domain: Catalog)

    assert {:ok, %{status: :pass}} = ingest_firmware(name, pins(name))
    assert runs(name) == []
    assert package(name).latest_version == "0.9.0"

    fresh = unique()
    assert {:ok, _row} = ingest_firmware(fresh, pins(fresh))
    assert package(fresh).latest_version == nil
  end
end
