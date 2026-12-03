defmodule NccWorker.Tracer.FixturesFileSystemLinuxTest do
  # The real file_system 1.1.1 release (`test/fixtures/hex`) through
  # `Portability.run/3`, as the toolchain build runs it, alone and under a
  # dependent shaped like mix_test_watch. Its `compile.file_system` alias
  # builds `priv/mac_listener` on darwin and, everywhere else, only reads
  # `:os.type()`: on Linux, the builders' OS and CI's, that read is what
  # the A7 review (`ReviewedHostReads`) drops for a dependent, what
  # file_system's own build keeps as its `os_type` input, and what the
  # reviewed native clearance (`ReviewedNative`) lets through. Those tests
  # run on Linux only and skip with that reason elsewhere; on macOS a
  # control runs the same harness into the darwin branch, whose host reads
  # refuse. Starts real `elixir` VMs (the :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.{BuildSelection, Portability, TracerFixtures}
  alias NccWorker.Portability.Rebar

  @moduletag timeout: 900_000

  @os :os.type()
  @linux_only if(match?({:unix, :linux}, @os),
                do: false,
                else:
                  "needs Linux: real file_system 1.1.1's alias takes its darwin branch " <>
                    "(xcrun clang, priv/mac_listener) on #{inspect(@os)}"
              )
  @darwin_only if(match?({:unix, :darwin}, @os), do: false, else: "the darwin control")

  @tarball Path.expand("../../fixtures/hex/file_system-1.1.1.tar", __DIR__)
  @sum "7a15ff97dfe526aeefb090a7a9d3d03aa907e100e262a0f8f7746b78f8f87a5d"

  # mix_test_watch's use of file_system: a runtime call, nothing at compile
  # time.
  @watch %{
    files: %{
      "lib/fx_watch.ex" => """
      defmodule FxWatch do
        def start(dirs), do: FileSystem.start_link(dirs: dirs)
      end
      """
    },
    deps: ["file_system"]
  }

  # A project of `top` with file_system's tree the real tarball's, every
  # dependency a release in the Hex cache, judged through run/3 as
  # `package` with both flags.
  defp traced(root, package, top) do
    deps =
      Map.merge(
        %{"file_system" => %{files: %{}}},
        if("fx_watch" in top, do: %{"fx_watch" => @watch}, else: %{})
      )

    proj = TracerFixtures.project(root, top, deps)
    dest = Path.join([proj, "deps", "file_system"])
    File.rm_rf!(dest)
    tarball = File.read!(@tarball)
    {:ok, tar} = Rebar.contents_tar(tarball)
    :ok = :erl_tar.extract({:binary, tar}, cwd: String.to_charlist(dest))

    home = Path.join(root, "hex")
    File.mkdir_p!(Path.join(home, "packages/hexpm"))
    File.write!(Path.join(home, "packages/hexpm/file_system-1.1.1.tar"), tarball)
    fs = %{"file_system" => %{name: "file_system", version: "1.1.1", checksum: @sum}}

    watch =
      if "fx_watch" in top do
        dir = Path.join([proj, "deps", "fx_watch"])
        files = ["lib/fx_watch.ex", "mix.exs"]
        contents = Map.new(files, &{&1, File.read!(Path.join(dir, &1))})

        Map.new([
          TracerFixtures.hex_release(home, "fx_watch", files, contents, [{"build_tools", ["mix"]}])
        ])
      else
        %{}
      end

    releases = Map.merge(fs, watch)

    snap = [
      releases: {:ok, releases},
      hex_home: home,
      makefile_rule2: true,
      native_side: true,
      package: package
    ]

    verdict =
      Portability.run(proj, package,
        env: TracerFixtures.env(proj),
        releases: {:ok, releases},
        hex_home: home,
        trees: Portability.tree_snapshot(proj, snap),
        makefile_rule2: true,
        native_side: true,
        mode: :judge,
        trace_dir: Path.join(root, "trace"),
        log_file: Path.join(root, "trace.log"),
        timeout_ms: 600_000,
        run_started_at: System.monotonic_time(:second)
      )

    %{proj: proj, verdict: verdict}
  end

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-fs-linux-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)

    case @os do
      {:unix, :linux} ->
        %{
          dependent: traced(Path.join(root, "dependent"), "fx_watch", ["fx_watch"]),
          own: traced(Path.join(root, "own"), "file_system", ["file_system"])
        }

      {:unix, :darwin} ->
        %{dependent: traced(Path.join(root, "dependent"), "fx_watch", ["fx_watch"])}

      _ ->
        :ok
    end
  end

  defp os_items(v), do: Enum.filter(v.compile_inputs || [], &(&1["kind"] == "os_type"))

  @tag skip: @linux_only
  test "Linux: a dependent's build drops file_system's reviewed reads", ctx do
    v = ctx.dependent.verdict
    assert %{status: :pass} = v, inspect({v.reason, v.observations["refusals"]})
    assert os_items(v) == [], inspect(v.compile_inputs)
    assert v.observations["trace_stats"]["reviewed_host_reads"] == ["file_system"]
  end

  @tag skip: @linux_only
  test "Linux: file_system's own build keeps its os_type input and is native_clean", ctx do
    v = ctx.own.verdict
    assert %{status: :pass, native_clean: true} = v, inspect({v.reason, v.observations})
    assert os_items(v) == [%{"kind" => "os_type", "family" => "unix", "name" => "linux"}]
    assert v.observations["trace_stats"]["native_clean"] == "yes"
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end

  # The clearance itself (`ReviewedNative`, the tarball by its outer
  # checksum) on file_system's real build: its own on Linux, the dependent
  # project's on macOS (the static rule reads the build and the tarball, not
  # the OS; the trace's word comes from run/3 on Linux, above).
  test "the static rule clears file_system's native heuristics only with the trace's word",
       ctx do
    proj = if(ctx[:own], do: ctx.own.proj, else: ctx.dependent.proj)
    scan = BeamScanner.analyze(Path.join(proj, "_build/host/lib/file_system"))
    tarball = {:binary, File.read!(@tarball)}
    opts = [tarball: tarball, makefile_rule2: true, native_side: true, manager: "mix"]
    native = {:skip, "reads the target or ships native code"}

    assert BuildSelection.static_rules(proj, "file_system", scan, opts) == native

    assert BuildSelection.static_rules(proj, "file_system", scan, opts ++ [native_clean: true]) ==
             :ok
  end

  # The same harness on macOS: the alias runs `compile_mac/0` (xcrun clang and its
  # reads), which refuse as file_system's, and its tree no longer matches the
  # tarball (priv/mac_listener), so nothing is dropped.
  @tag skip: @darwin_only
  test "darwin control: the alias's own build refuses and nothing is dropped", ctx do
    v = ctx.dependent.verdict
    assert %{status: :skip} = v, inspect(v.reason)
    assert v.reason =~ "closure dependency observed the host: file_system", v.reason
    assert v.observations["trace_stats"]["reviewed_host_reads"] == []
  end
end
