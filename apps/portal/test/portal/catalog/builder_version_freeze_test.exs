defmodule Portal.Catalog.BuilderVersionFreezeTest do
  # The freeze (OTP slow-rebuild design, T2): once `builder_version` is
  # bumped, nothing writes a row of an older version again. A job of an
  # older version is cancelled before anything runs, and a result of one is
  # not ingested, whatever it says: the served build of the older row, its
  # memberships, earlier builds and manifest entry stay exactly as they were.
  #
  # Not async: swaps the `Portal.Toolchains` application env.
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  require Ash.Query

  import ExUnit.CaptureLog
  import Portal.PrecompiledFixtures

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, ToolchainBuild}
  alias Portal.PinnedFixtures
  alias Portal.Repo

  defmodule StubBuilder do
    def build(args, _opts \\ []) do
      send(self(), {:build_args, args})
      {:error, :not_expected}
    end

    def cleanup(run_id) do
      send(self(), {:cleanup, run_id})
      :ok
    end

    def image_digest(image) do
      send(self(), {:image_digest, image})
      "sha256:toolchain-image"
    end
  end

  setup do
    previous = Application.fetch_env!(:portal, Portal.Toolchains)

    Application.put_env(
      :portal,
      Portal.Toolchains,
      Keyword.merge(previous, builder_version: 2, fixed_compiler_from: 2)
    )

    Application.put_env(:portal, :build_runner, StubBuilder)

    on_exit(fn ->
      Application.put_env(:portal, Portal.Toolchains, previous)
      Application.delete_env(:portal, :build_runner)
    end)

    %{previous: previous}
  end

  # Runs `fun` with `builder_version` at `version`, as a release before the
  # bump ran: how the served v1 rows below came to be.
  defp at_version(version, fun) do
    current = Application.fetch_env!(:portal, Portal.Toolchains)

    Application.put_env(
      :portal,
      Portal.Toolchains,
      Keyword.put(current, :builder_version, version)
    )

    try do
      fun.()
    after
      Application.put_env(:portal, Portal.Toolchains, current)
    end
  end

  describe "a job of an older builder_version" do
    test "a toolchain build is cancelled before any image or docker call" do
      args = %{
        "package" => "jason",
        "version" => "1.4.4",
        "toolchain" => "1.19/28",
        "image" => "ncc-worker:elixir-1.19-otp-28",
        "builder_version" => 1,
        "variant" => "with",
        "config_variant" => "default"
      }

      assert {:cancel, "builder_version 1 is older than 2"} =
               perform_job(Portal.Workers.ToolchainBuild, args)

      refute_received {:image_digest, _}
      refute_received {:build_args, _}
      assert rows(ToolchainBuild, "jason") == []
    end

    test "a pinned build is cancelled on either path before anything runs" do
      name = PinnedFixtures.unique()
      pins = PinnedFixtures.pins(name)

      base = %{
        "package" => name,
        "version" => "1.0.0",
        "toolchain" => "1.20/28",
        "image" => "ncc-worker:elixir-1.20-otp-28",
        "builder_version" => 1,
        "pin_hash" => pins["hash"],
        "pins" => pins
      }

      for path <- [
            %{"target" => "pure_elixir"},
            %{"target" => "nerves_system_rpi4", "system_version" => "2.1.2"}
          ] do
        assert {:cancel, "builder_version 1 is older than 2"} =
                 perform_job(Portal.Workers.PinnedBuild, Map.merge(base, path))
      end

      refute_received {:image_digest, _}
      refute_received {:build_args, _}
      assert rows(Portal.Catalog.PinnedBuild, name) == []
    end

    test "a host-native build is cancelled against its own builder_version" do
      {:ok, _} = Portal.Settings.save(%{host_native_enabled: true})
      triple = "x86_64-linux-gnu"
      previous = Application.get_env(:portal, Portal.HostNative)
      Application.put_env(:portal, Portal.HostNative, triple: triple)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:portal, Portal.HostNative, previous),
          else: Application.delete_env(:portal, Portal.HostNative)
      end)

      current = Portal.HostNative.builder_version()

      args = %{
        "package" => "fx",
        "version" => "1.0.0",
        "toolchain" => "1.20/29",
        "triple" => triple,
        "builder_version" => current - 1
      }

      assert {:cancel, message} = perform_job(Portal.Workers.HostNativeBuild, args)
      assert message == "builder_version #{current - 1} is older than #{current}"
      refute_received {:image_digest, _}
      refute_received {:build_args, _}
    end

    test "a stale job's last-attempt row is not written" do
      {:ok, _package_id} = Ingestion.ensure_package_id("jason")

      args = %{
        "package" => "jason",
        "version" => "1.4.4",
        "toolchain" => "1.19/28",
        "builder_version" => 1,
        "variant" => "with",
        "config_variant" => "default",
        "run_id" => "tc-stale",
        "image_digest" => "sha256:x"
      }

      Portal.Workers.ToolchainBuild.record_ingest_failure(args, "ingest failed: x")
      assert rows(ToolchainBuild, "jason") == []

      # A pinned job's, on either path (`Portal.Pins.FirmwareBuild` writes
      # its own through `PinnedBuild.write_row/5`).
      name = PinnedFixtures.unique()
      pins = PinnedFixtures.pins(name)
      {:ok, _package_id} = Ingestion.ensure_package_id(name)

      pinned = %{
        "package" => name,
        "version" => "1.0.0",
        "toolchain" => "1.20/29",
        "builder_version" => 1,
        "pin_hash" => pins["hash"],
        "pins" => pins,
        "target" => "nerves_system_rpi4",
        "system_version" => "2.1.2"
      }

      Portal.Workers.PinnedBuild.write_row(pinned, :error, "timeout", "pn-stale", "sha256:x")
      assert rows(Portal.Catalog.PinnedBuild, name) == []
    end
  end

  describe "a toolchain result of an older builder_version" do
    setup do
      name = "frz_#{System.unique_integer([:positive])}"

      served =
        at_version(1, fn ->
          ingest_toolchain_build(name, "1.0.0", builder_version: 1, otp_full: "28.1.2")
        end)

      assert %ToolchainBuild{status: :pass, revoked_at: nil, builder_version: 1} = served
      %{name: name, served: served}
    end

    for {kind, overrides} <- [
          {"a pass with another lock",
           [deps_lock: %{"decimal" => %{"version" => "2.3.0", "checksum" => "def"}}]},
          {"a refusal fail", [status: "error", reason: "processes survived the sweep: x"]},
          {"a skip", [status: "skipped", reason: "rule 2: a host-tainted dependency"]},
          {"a declared-unknown transient",
           [
             status: "skipped",
             reason: :could_not_judge,
             compile_observations: %{
               "trace_stats" => %{"transient" => true, "declared_unknown" => ["x"]}
             }
           ]}
        ] do
      test "#{kind} is not ingested and leaves the served v1 row as it was", ctx do
        before = snapshot(ctx.name)
        overrides = unquote(Macro.escape(overrides))

        log =
          capture_log(fn ->
            assert {:ok, :stale} = ingest_v1(ctx.name, overrides)
          end)

        assert log =~ "builder_version 1 is older than 2"
        assert snapshot(ctx.name) == before
      end
    end
  end

  describe "a pinned result of an older builder_version" do
    setup do
      name = PinnedFixtures.unique()
      pins = PinnedFixtures.pins(name)

      {:ok, %Portal.Catalog.PinnedBuild{status: :pass, builder_version: 1}} =
        at_version(1, fn -> PinnedFixtures.ingest(name, pins, otp_full: "28.1.2") end)

      %{name: name, pins: pins}
    end

    for {kind, overrides} <- [
          {"a pass of other files", [beams: ["other-beam"]]},
          {"a skip", [status: "skipped", reason: "rule 2: tainted"]},
          {"a declared-unknown transient",
           [
             status: "skipped",
             reason: :could_not_judge,
             observations: %{
               "trace_stats" => %{"transient" => true, "declared_unknown" => ["x"]}
             }
           ]}
        ] do
      test "#{kind} is not ingested and leaves the v1 row as it was", ctx do
        before = pinned_snapshot(ctx.name)
        overrides = unquote(Macro.escape(overrides)) |> could_not_judge()

        log =
          capture_log(fn ->
            beams = Keyword.get(overrides, :beams, ["beam-" <> ctx.name])
            result = PinnedFixtures.result(ctx.name, ctx.pins, overrides)

            opts =
              ctx.name
              |> PinnedFixtures.opts(ctx.pins, PinnedFixtures.files(beams))
              |> Map.put(:builder_version, 1)

            assert {:ok, :stale} = Ingestion.ingest_pinned(result, opts)
          end)

        assert log =~ "builder_version 1 is older than 2"
        assert pinned_snapshot(ctx.name) == before
      end
    end

    test "a firmware target result is not ingested either", ctx do
      before = pinned_snapshot(ctx.name)
      result = PinnedFixtures.firmware_result(ctx.name, ctx.pins, status: "skipped")

      opts =
        ctx.name
        |> PinnedFixtures.opts(ctx.pins, PinnedFixtures.files([]))
        |> Map.merge(%{
          builder_version: 1,
          target: "nerves_system_rpi4",
          system_version: "2.1.2",
          toolchain: "1.20/29"
        })

      capture_log(fn -> assert {:ok, :stale} = Ingestion.ingest_pinned(result, opts) end)
      assert pinned_snapshot(ctx.name) == before
    end
  end

  describe "a host-native result of an older builder_version" do
    test "is not ingested and leaves the older row as it was" do
      name = "frz_hn_#{System.unique_integer([:positive])}"
      {:ok, package_id} = Ingestion.ensure_package_id(name)
      stale = Portal.HostNative.builder_version() - 1

      {:ok, _row} =
        Portal.Catalog.HostNativeBuild
        |> Ash.Changeset.for_create(:upsert, %{
          package_id: package_id,
          version: "1.0.0",
          toolchain: "1.20/29",
          triple: "x86_64-linux-gnu",
          builder_version: stale,
          status: :pass,
          run_id: "hn-old",
          image_digest: "sha256:old",
          finished_at: DateTime.utc_now()
        })
        |> Ash.create(domain: Catalog)

      result = %{
        "scope" => "host_native",
        "finished_at" => "2026-12-11T10:00:00Z",
        "package" => %{"name" => name, "version" => "1.0.0"},
        "systems" => %{},
        "host_native_build" => %{
          "status" => "skipped",
          "reason" => "no native files",
          "triple" => "x86_64-linux-gnu",
          "elixir" => "1.20.5",
          "otp" => "29",
          "otp_full" => "29.2"
        }
      }

      opts = %{
        run_id: "hn-new",
        image_digest: "sha256:new",
        files_dir: System.tmp_dir!(),
        package: name,
        version: "1.0.0",
        toolchain: "1.20/29",
        triple: "x86_64-linux-gnu",
        builder_version: stale
      }

      before = rows(Portal.Catalog.HostNativeBuild, name)
      assert [%{status: :pass}] = before

      log =
        capture_log(fn ->
          assert {:ok, :stale} = Portal.HostNative.Ingest.ingest(result, opts)
        end)

      assert log =~ "builder_version #{stale} is older than #{stale + 1}"
      assert rows(Portal.Catalog.HostNativeBuild, name) == before
    end
  end

  defp ingest_v1(name, overrides) do
    overrides = could_not_judge(overrides)
    {status_reason, overrides} = Keyword.split(overrides, [:reason])
    content = "toolchain-beam-#{name}-new"
    dir = Path.join(System.tmp_dir!(), "frz-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    File.write!(Path.join(dir, sha(content)), content)

    result =
      name
      |> toolchain_result("1.0.0", [content: content, otp_full: "28.5.0.10"] ++ overrides)
      |> put_in(["toolchain_build", "reason"], status_reason[:reason])

    Ingestion.ingest_toolchain(
      result,
      ingest_opts(name, "1.0.0", files_dir: dir, builder_version: 1)
    )
  end

  defp could_not_judge(opts) do
    case Keyword.fetch(opts, :reason) do
      {:ok, :could_not_judge} ->
        Keyword.put(opts, :reason, Compatibility.Portability.could_not_judge())

      _ ->
        opts
    end
  end

  defp sha(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp rows(resource, name) do
    resource
    |> Ash.Query.filter(package.name == ^name)
    |> Ash.read!(domain: Catalog)
  end

  # Every row of the package, its memberships and its manifest: what a
  # stale ingest must leave byte-identical.
  defp snapshot(name) do
    rows = rows(ToolchainBuild, name)

    %{
      rows: rows,
      memberships: memberships("toolchain_build_id", Enum.map(rows, & &1.id)),
      manifest: Catalog.precompiled_manifest(name)
    }
  end

  defp pinned_snapshot(name) do
    rows = rows(Portal.Catalog.PinnedBuild, name)

    %{
      rows: rows,
      memberships: memberships("pinned_build_id", Enum.map(rows, & &1.id)),
      manifest: Catalog.precompiled_manifest(name)
    }
  end

  defp memberships(column, ids) do
    Repo.query!(
      "SELECT #{column}::text, sha256 FROM catalog_artifact_memberships " <>
        "WHERE #{column} = ANY($1::uuid[]) ORDER BY 1, 2",
      [Enum.map(ids, &Ecto.UUID.dump!/1)]
    ).rows
  end
end
