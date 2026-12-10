defmodule Portal.Catalog.ManifestOtpCompilerTest do
  @moduledoc """
  `build.otp_compiler`: the full OTP release whose compiler built a build's
  files (the worker's `toolchain.otp_full`), stored with every build and
  published on every build kind, which the client compares with the batch's
  `otp_compiler_floors` (the OTP security release of 2026-12-09).
  """
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures
  import PortalWeb.ApiSpecAssertions

  alias Portal.Catalog
  alias Portal.Catalog.Ingestion
  alias Portal.PinnedFixtures

  @fixture Path.expand("../../support/fixtures/result.json", __DIR__)

  defp builds(name) do
    case Catalog.precompiled_manifest(name) do
      nil -> []
      %{"versions" => versions} -> versions |> Map.values() |> Enum.flat_map(& &1["builds"])
    end
  end

  defp name, do: "otpc_#{System.unique_integer([:positive])}"

  defp lock(certifi), do: %{"certifi" => %{"version" => certifi, "checksum" => "c-#{certifi}"}}

  describe "Ingestion.otp_compiler/1" do
    test "takes a full release of the run's own OTP major" do
      for full <- ["28.5.0.10", "28.5.0.11", "28.0"] do
        assert Ingestion.otp_compiler(tc(full, "28")) == full
      end
    end

    test "is nil for another major, a malformed or a missing release" do
      for {full, major} <- [
            {"29.2", "28"},
            # A bare major says nothing about a boundary inside it, and the
            # client reads it as unknown.
            {"28", "28"},
            {"28.5.0.10-rc1", "28"},
            {"", "28"},
            {"28..1", "28"},
            {String.duplicate("1", 40), "1" <> String.duplicate("1", 39)},
            {28, "28"},
            {nil, "28"}
          ] do
        assert Ingestion.otp_compiler(tc(full, major)) == nil, inspect(full)
      end

      assert Ingestion.otp_compiler(%{"toolchain" => %{"erlang" => "28"}}) == nil
      assert Ingestion.otp_compiler(%{}) == nil
    end

    defp tc(full, major), do: %{"toolchain" => %{"erlang" => major, "otp_full" => full}}
  end

  test "a toolchain build stores and publishes the release that compiled it" do
    name = name()
    tb = ingest_toolchain_build(name, "0.3.0", otp_full: "28.5.0.10")
    assert tb.otp_compiler == "28.5.0.10"
    assert [%{"build" => build}] = builds(name)
    assert build["otp_compiler"] == "28.5.0.10"
    assert_api_schema(Catalog.precompiled_manifest(name), "Manifest")
  end

  # Review M1: a release that does not know the column re-ingests the row
  # under its own run and leaves the value it did not produce: the value
  # counts only beside the run that recorded it.
  test "a release recorded by another run is not published" do
    name = name()
    tb = ingest_toolchain_build(name, "0.3.0", otp_full: "28.5.0.10")
    assert tb.otp_compiler_run_id == tb.run_id

    Repo.query!("UPDATE catalog_toolchain_builds SET run_id = 'old-node-run' WHERE id = $1", [
      Ecto.UUID.dump!(tb.id)
    ])

    assert [%{"build" => build}] = builds(name)
    refute Map.has_key?(build, "otp_compiler")
  end

  test "a pinned build's release recorded by another run is not published" do
    name = PinnedFixtures.unique()
    {:ok, row} = PinnedFixtures.ingest(name, PinnedFixtures.pins(name), otp_full: "28.5.0.10")
    assert row.otp_compiler_run_id == row.run_id

    Repo.query!("UPDATE catalog_pinned_builds SET run_id = 'old-node-run' WHERE id = $1", [
      Ecto.UUID.dump!(row.id)
    ])

    assert [%{"build" => build}] = builds(name)
    refute Map.has_key?(build, "otp_compiler")
  end

  test "a build without the release renders no key" do
    name = name()
    tb = ingest_toolchain_build(name, "0.3.0")
    assert tb.otp_compiler == nil and tb.otp_compiler_run_id == nil
    assert [%{"build" => build}] = builds(name)
    refute Map.has_key?(build, "otp_compiler")
  end

  # A rebuild clears a release the new build does not report, as it does
  # every other mutable field.
  test "a rebuild replaces the release" do
    name = name()
    ingest_toolchain_build(name, "0.3.0", otp_full: "28.5.0.2")
    tb = ingest_toolchain_build(name, "0.3.0", otp_full: "28.5.0.10")
    assert tb.otp_compiler == "28.5.0.10"

    tb = ingest_toolchain_build(name, "0.3.0")
    assert tb.otp_compiler == nil
  end

  # An earlier build keeps the release it was compiled on: the client
  # judges each served build by its own.
  test "an earlier build keeps its own release" do
    name = name()
    ingest_toolchain_build(name, "0.4.0", deps_lock: lock("2.18.0"), otp_full: "28.5.0.2")
    tb = ingest_toolchain_build(name, "0.4.0", deps_lock: lock("2.19.0"), otp_full: "28.5.0.10")
    assert [%{"otp_compiler" => "28.5.0.2", "otp_compiler_run_id" => run}] = tb.earlier_builds
    assert run == hd(tb.earlier_builds)["run_id"]

    by_lock =
      Map.new(builds(name), fn %{"build" => b} ->
        {b["deps"]["certifi"]["version"], b["otp_compiler"]}
      end)

    assert by_lock == %{"2.18.0" => "28.5.0.2", "2.19.0" => "28.5.0.10"}
  end

  describe "both sides of a floor are served (review H1)" do
    # The client takes a build only on the user's own side of every floor of
    # its major: a rebuild on the fixed OTP must not take the pre-fix build
    # away from users still below the floor, nor the reverse.
    defp compilers(name),
      do: name |> builds() |> Enum.map(&get_in(&1, ["build", "otp_compiler"])) |> Enum.sort()

    test "a pre-fix and a fixed build of one key are both listed" do
      name = name()
      ingest_toolchain_build(name, "0.3.0", builder_version: 1, otp_full: "28.5.0.2")
      ingest_toolchain_build(name, "0.3.0", builder_version: 2, otp_full: "28.5.0.10")
      assert compilers(name) == ["28.5.0.10", "28.5.0.2"]
    end

    test "an unknown compiler is its own side" do
      name = name()
      ingest_toolchain_build(name, "0.3.0", builder_version: 1)
      ingest_toolchain_build(name, "0.3.0", builder_version: 2, otp_full: "28.5.0.10")
      assert compilers(name) == [nil, "28.5.0.10"]
    end

    test "two builds on one side stay one: the newest" do
      name = name()

      ingest_toolchain_build(name, "0.3.0",
        builder_version: 1,
        otp_full: "28.5.0.10",
        finished_at: "2026-12-10T00:00:00Z"
      )

      ingest_toolchain_build(name, "0.3.0",
        builder_version: 2,
        otp_full: "28.5.0.11",
        finished_at: "2026-12-11T00:00:00Z"
      )

      assert compilers(name) == ["28.5.0.11"]
    end

    # A same-identity rebuild with the same lock on the other side keeps the
    # build it replaced as an earlier build, as one with another lock does.
    test "a rebuild of one identity and lock across the floor keeps the build it replaced" do
      name = name()
      ingest_toolchain_build(name, "0.4.0", deps_lock: lock("2.18.0"), otp_full: "28.5.0.2")
      tb = ingest_toolchain_build(name, "0.4.0", deps_lock: lock("2.18.0"), otp_full: "28.5.0.10")
      assert [%{"otp_compiler" => "28.5.0.2"}] = tb.earlier_builds
      assert compilers(name) == ["28.5.0.10", "28.5.0.2"]

      # On the same side, the rebuild replaces it, as before.
      tb = ingest_toolchain_build(name, "0.4.0", deps_lock: lock("2.18.0"), otp_full: "28.5.0.11")
      assert [%{"otp_compiler" => "28.5.0.2"}] = tb.earlier_builds
      assert compilers(name) == ["28.5.0.11", "28.5.0.2"]
    end
  end

  # Re-review L-c: the files route selects an earlier build by the same
  # guarded {lock, side} slot the manifest lists it by: a value another run
  # recorded counts as unknown in both.
  test "the files route serves an earlier build exactly when the manifest lists it" do
    name = name()
    old = ingest_toolchain_build(name, "0.4.0", deps_lock: lock("2.18.0"), otp_full: "28.5.0.2")
    [%{"sha256" => old_sha}] = old.file_manifest["ebin"]
    tb = ingest_toolchain_build(name, "0.4.0", deps_lock: lock("2.18.0"), otp_full: "28.5.0.10")
    assert [_entry] = tb.earlier_builds
    assert Catalog.published_sha256?(old_sha)

    # The entry's value is now the row's, but recorded by another run: its
    # side is unknown, the row's is "with", so the manifest lists it.
    [entry] = tb.earlier_builds
    stale = %{entry | "otp_compiler" => "28.5.0.10", "otp_compiler_run_id" => "elsewhere"}

    Repo.query!("UPDATE catalog_toolchain_builds SET earlier_builds = $2 WHERE id = $1", [
      Ecto.UUID.dump!(tb.id),
      [stale]
    ])

    assert compilers(name) == [nil, "28.5.0.10"]
    assert Catalog.published_sha256?(old_sha)

    # The same release, of its own run, on the row's side: the manifest
    # leaves it out, and so do the files.
    own = %{stale | "otp_compiler_run_id" => stale["run_id"], "otp_compiler" => "28.5.0.11"}

    Repo.query!("UPDATE catalog_toolchain_builds SET earlier_builds = $2 WHERE id = $1", [
      Ecto.UUID.dump!(tb.id),
      [own]
    ])

    assert compilers(name) == ["28.5.0.10"]
    refute Catalog.published_sha256?(old_sha)
  end

  test "a pinned build stores and publishes it" do
    name = PinnedFixtures.unique()
    pins = PinnedFixtures.pins(name)
    {:ok, row} = PinnedFixtures.ingest(name, pins, otp_full: "28.5.0.10")
    assert row.otp_compiler == "28.5.0.10"
    assert [%{"build" => build}] = builds(name)
    assert build["otp_compiler"] == "28.5.0.10"
  end

  test "a pinned firmware build stores and publishes it, beside the system's otp_full" do
    name = PinnedFixtures.unique()
    pins = PinnedFixtures.pins(name)
    {:ok, row} = PinnedFixtures.ingest_firmware(name, pins, otp_full: "29.2")
    assert row.otp_compiler == "29.2"
    assert [%{"build" => build}] = builds(name)
    assert build["otp_compiler"] == "29.2"
    assert build["otp_full"] == "29.0.6"
  end

  # A firmware or full-run result takes it from its run's `toolchain` map,
  # which the run row keeps.
  test "a run result publishes its run's release" do
    name = name()

    @fixture
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("deps_lock", %{"jason" => %{"version" => "1.4.1", "checksum" => "j"}})
    |> Map.put("package_checksum", "outer")
    |> put_in(["systems", "nerves_system_rpi4", "compile_env"], [])
    |> put_in(["toolchain", "otp_full"], "26.2.5")
    |> put_in(["package", "name"], name)
    |> Map.put("run_id", "#{name}-run")
    |> ingest_with_artifact()

    assert [%{"target" => "nerves_system_rpi4", "build" => build}] = builds(name)
    assert build["otp_compiler"] == "26.2.5"
    assert_api_schema(Catalog.precompiled_manifest(name), "Manifest")
  end
end
