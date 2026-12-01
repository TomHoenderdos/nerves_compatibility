defmodule NccWorker.Tracer.FixturesNativeRunTest do
  # Design S24 A2 through `Portability.run/3`, as the toolchain build runs
  # it (review R1-1: every other native_clean test calls `judge/5`), on the
  # real zoneinfo 0.1.9 release (`test/fixtures/hex`): natively built in the
  # trace for its `elixir_make` mention, which its `mix.exs` uses only in
  # `:dev` and `:test`. Starts real `elixir` VMs (the :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.{BuildSelection, Portability, TracerFixtures}
  alias NccWorker.Portability.Rebar

  @moduletag timeout: 900_000

  @tarball Path.expand("../../fixtures/hex/zoneinfo-0.1.9.tar", __DIR__)
  @sum "8bc3266afe79ab668de4fb2a7f182152c90f610bdd8519528e8ea1af70e0dea8"

  # A project whose one dependency is zoneinfo, its tree the tarball's, and
  # the Hex cache holding `tarball` as zoneinfo 0.1.9.
  defp project(root, tarball) do
    proj = TracerFixtures.project(root, ["zoneinfo"], %{"zoneinfo" => %{files: %{}}})
    dest = Path.join([proj, "deps", "zoneinfo"])
    File.rm_rf!(dest)
    {:ok, tar} = Rebar.contents_tar(File.read!(@tarball))
    :ok = :erl_tar.extract({:binary, tar}, cwd: String.to_charlist(dest))

    home = Path.join(root, "hex")
    File.mkdir_p!(Path.join(home, "packages/hexpm"))
    File.write!(Path.join(home, "packages/hexpm/zoneinfo-0.1.9.tar"), tarball)
    sum = :sha256 |> :crypto.hash(tarball) |> Base.encode16(case: :lower)
    releases = %{"zoneinfo" => %{name: "zoneinfo", version: "0.1.9", checksum: sum}}
    {proj, home, releases}
  end

  defp run(proj, home, releases, root) do
    snap = [
      releases: {:ok, releases},
      hex_home: home,
      makefile_rule2: true,
      native_side: true,
      package: "zoneinfo"
    ]

    Portability.run(proj, "zoneinfo",
      env: TracerFixtures.env(proj),
      releases: {:ok, releases},
      hex_home: home,
      trees: Portability.tree_snapshot(proj, snap),
      makefile_rule2: true,
      native_side: true,
      mode: :judge,
      trace_dir: Path.join(root, "trace"),
      log_file: Path.join(root, "trace.log"),
      timeout_ms: 240_000,
      run_started_at: System.monotonic_time(:second)
    )
  end

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-native-run-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    {proj, home, releases} = project(Path.join(root, "reviewed"), File.read!(@tarball))
    %{root: root, proj: proj, verdict: run(proj, home, releases, Path.join(root, "reviewed"))}
  end

  test "the reviewed release's trace through run/3 is native_clean", ctx do
    v = ctx.verdict
    assert %{status: :pass, native_clean: true} = v, inspect({v.reason, v.observations})
    assert v.observations["trace_stats"]["native_clean"] == "yes"
    assert v.manager == "mix"
  end

  test "the static rule then clears its elixir_make mention, and only with the trace's word",
       ctx do
    scan = BeamScanner.analyze(Path.join(ctx.proj, "_build/host/lib/zoneinfo"))
    tarball = {:binary, File.read!(@tarball)}
    opts = [tarball: tarball, makefile_rule2: true, native_side: true, manager: "mix"]
    native = {:skip, "reads the target or ships native code"}

    assert BuildSelection.static_rules(ctx.proj, "zoneinfo", scan, opts) == native

    assert BuildSelection.static_rules(ctx.proj, "zoneinfo", scan, opts ++ [native_clean: true]) ==
             :ok
  end

  def sum, do: @sum
end
