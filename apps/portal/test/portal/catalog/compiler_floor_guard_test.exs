defmodule Portal.Catalog.CompilerFloorGuardTest do
  # The compiler-floor guard (OTP slow-rebuild design, T3): from
  # `Portal.Toolchains.fixed_compiler_from/0` on, a toolchain or pinned
  # `pure_elixir` result whose compiler is not known to be on the fixed side
  # of its major's floor (`Portal.Precompiled.OtpFloors`) is stored as an
  # `error` with no files: a node still on an old image writes nothing that
  # is served or that the backlog counts done. An existing pass or skip of
  # the identity is kept, as for any `error`. Firmware-path pinned builds are
  # exempt: the firmware image stays on its Nerves base's OTP.
  #
  # Not async: swaps the `Portal.Toolchains` application env.
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures

  alias Portal.Catalog
  alias Portal.Catalog.ToolchainBuild
  alias Portal.PinnedFixtures

  setup do
    previous = Application.fetch_env!(:portal, Portal.Toolchains)

    Application.put_env(
      :portal,
      Portal.Toolchains,
      Keyword.merge(previous, builder_version: 2, fixed_compiler_from: 2)
    )

    on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, previous) end)
    %{name: "flr_#{System.unique_integer([:positive])}"}
  end

  defp memberships(column, id) do
    Portal.Repo.query!(
      "SELECT count(*) FROM catalog_artifact_memberships WHERE #{column} = $1",
      [Ecto.UUID.dump!(id)]
    ).rows
  end

  describe "a toolchain result at builder_version 2" do
    for {otp_full, shown} <- [
          {"28.5.0.2", "28.5.0.2"},
          {nil, "unknown"},
          {"28.6", "28.6"},
          # A release of another major is no compiler of this OTP 28 build.
          {"29.2", "unknown"},
          {"not-a-release", "unknown"}
        ] do
      test "compiled by #{inspect(otp_full)} is an error with no files, not served", %{
        name: name
      } do
        opts = if unquote(otp_full), do: [otp_full: unquote(otp_full)], else: []
        row = ingest_toolchain_build(name, "1.0.0", [builder_version: 2] ++ opts)

        assert %ToolchainBuild{status: :error, file_manifest: nil, builder_version: 2} = row
        assert row.reason == "compiled before the OTP compiler fix (#{unquote(shown)})"
        assert row.transient_attempts == 0
        assert memberships("toolchain_build_id", row.id) == [[0]]
        assert Catalog.precompiled_manifest(name) == nil
      end
    end

    for {toolchain, elixir, otp, otp_full} <- [
          {"1.19/28", "1.19.1", "28", "28.5.0.10"},
          {"1.19/28", "1.19.1", "28", "28.5.0.11"},
          {"1.20/29", "1.20.5", "29", "29.2"},
          {"1.20/29", "1.20.5", "29", "29.3.1"},
          # A major without a floor: every build is on one side.
          {"1.16/26", "1.16.3", "26", nil}
        ] do
      test "compiled by #{inspect(otp_full)} on OTP #{otp} passes and is served", %{name: name} do
        row =
          ingest_toolchain_build(name, "1.0.0",
            builder_version: 2,
            toolchain: unquote(toolchain),
            elixir: unquote(elixir),
            otp: unquote(otp),
            otp_full: unquote(otp_full)
          )

        assert %ToolchainBuild{status: :pass, reason: nil} = row
        assert %{"versions" => %{"1.0.0" => _}} = Catalog.precompiled_manifest(name)
      end
    end

    test "a later guard error leaves an existing v2 pass as it is", %{name: name} do
      served = ingest_toolchain_build(name, "1.0.0", builder_version: 2, otp_full: "28.5.0.10")
      assert served.status == :pass
      manifest = Catalog.precompiled_manifest(name)

      # Even one whose trace reports a failed declared fetch, which on its
      # own withdraws the served build.
      kept =
        ingest_toolchain_build(name, "1.0.0",
          builder_version: 2,
          otp_full: "28.5.0.2",
          deps_lock: %{"decimal" => %{"version" => "2.3.0", "checksum" => "def"}},
          compile_observations: %{"trace_stats" => %{"declared_unknown" => ["x"]}}
        )

      assert kept.id == served.id
      assert kept.status == :pass
      assert kept.run_id == served.run_id
      assert kept.otp_compiler == "28.5.0.10"
      assert Catalog.precompiled_manifest(name) == manifest
    end

    test "a later guard error leaves an existing v2 skip as it is", %{name: name} do
      skipped =
        ingest_toolchain_build(name, "1.0.0",
          builder_version: 2,
          otp_full: "28.5.0.10",
          status: "skipped"
        )

      assert skipped.status == :skipped
      kept = ingest_toolchain_build(name, "1.0.0", builder_version: 2)
      assert {kept.id, kept.status, kept.run_id} == {skipped.id, :skipped, skipped.run_id}
    end

    test "a guarded result replaces an earlier error and is retried like one", %{name: name} do
      first = ingest_toolchain_build(name, "1.0.0", builder_version: 2, otp_full: "28.5.0.2")
      assert first.status == :error

      fixed = ingest_toolchain_build(name, "1.0.0", builder_version: 2, otp_full: "28.5.0.10")
      assert {fixed.id, fixed.status} == {first.id, :pass}
    end

    test "is not guarded below fixed_compiler_from", %{name: name} do
      config = Application.fetch_env!(:portal, Portal.Toolchains)

      Application.put_env(
        :portal,
        Portal.Toolchains,
        Keyword.put(config, :fixed_compiler_from, 3)
      )

      row = ingest_toolchain_build(name, "1.0.0", builder_version: 2, otp_full: "28.5.0.2")
      assert row.status == :pass
    end
  end

  describe "a pinned result at builder_version 2" do
    setup %{name: _} do
      name = PinnedFixtures.unique()
      %{pinned: name, pins: PinnedFixtures.pins(name)}
    end

    test "a pure_elixir build compiled before the fix is an error with no files", ctx do
      assert {:ok, row} = PinnedFixtures.ingest(ctx.pinned, ctx.pins, otp_full: "28.5.0.2")

      assert {row.status, row.reason, row.file_manifest} ==
               {:error, "compiled before the OTP compiler fix (28.5.0.2)", nil}

      assert memberships("pinned_build_id", row.id) == [[0]]
      assert Catalog.precompiled_manifest(ctx.pinned) == nil
    end

    test "a pure_elixir build with no recorded compiler is an error too", ctx do
      assert {:ok, row} = PinnedFixtures.ingest(ctx.pinned, ctx.pins)

      assert {row.status, row.reason} ==
               {:error, "compiled before the OTP compiler fix (unknown)"}
    end

    test "a pure_elixir build on the fixed compiler passes", ctx do
      assert {:ok, row} = PinnedFixtures.ingest(ctx.pinned, ctx.pins, otp_full: "28.5.0.10")
      assert row.status == :pass
    end

    test "a later guard error leaves an existing pass as it is", ctx do
      assert {:ok, served} = PinnedFixtures.ingest(ctx.pinned, ctx.pins, otp_full: "28.5.0.10")

      assert {:ok, kept} =
               PinnedFixtures.ingest(ctx.pinned, ctx.pins,
                 otp_full: "28.5.0.2",
                 beams: ["other-beam"],
                 observations: %{"trace_stats" => %{"declared_unknown" => ["x"]}}
               )

      assert {kept.id, kept.status, kept.run_id} == {served.id, :pass, served.run_id}
    end

    test "a firmware target is exempt: its image keeps its Nerves base's OTP", ctx do
      assert {:ok, row} = PinnedFixtures.ingest_firmware(ctx.pinned, ctx.pins)
      assert row.status == :pass
      assert row.builder_version == 2
    end
  end
end
