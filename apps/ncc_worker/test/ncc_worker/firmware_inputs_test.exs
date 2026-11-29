defmodule NccWorker.FirmwareInputsTest do
  use ExUnit.Case, async: true

  alias NccWorker.FirmwareInputs

  @moduletag :tmp_dir

  @manifest %{"footprint" => %{"file_manifest" => %{"ebin" => []}}}
  @inputs [%{"kind" => "mix_target", "value" => "rpi4"}]
  @env [%{app: "pkg", path: ["default_backend"], value: "g3cFZXJyb3I"}]
  @os_type [%{"kind" => "os_type", "family" => "unix", "name" => "linux"}]
  @purge %{app: "logger", path: ["compile_time_purge_matching"], value: "g3cFZXJyb3I"}

  defp pass(extra \\ %{}),
    do: Map.merge(%{status: :pass, beam_scan: @manifest, compile_env: []}, extra)

  defp project(tmp_dir, lib) do
    dir = Path.join([tmp_dir, "deps", "pkg", "lib"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "pkg.ex"), lib)
    tmp_dir
  end

  @module_read """
  defmodule Pkg do
    case System.get_env("PKG_DEV") do
      "normal" -> def dev, do: :normal
      _ -> def dev, do: :none
    end
  end
  """

  defp ctx(project_dir, names) do
    %{
      project_dir: project_dir,
      package: "pkg",
      targets: Map.new(names, &{&1, {"rpi4", [{"MIX_TARGET", "rpi4"}]}}),
      releases: %{},
      trees: %{},
      started_at: nil,
      work_dir: project_dir,
      log_dir: project_dir
    }
  end

  defp recorder(test_pid, outcome) do
    fn name, target_env, _ctx, _result ->
      send(test_pid, {:recorded, name, target_env})
      outcome
    end
  end

  describe "env_reads?/1" do
    test "a module-level env read in lib/ is one", %{tmp_dir: tmp_dir} do
      assert FirmwareInputs.env_reads?(Path.join([project(tmp_dir, @module_read), "deps", "pkg"]))
    end

    test "a read in a function body runs at runtime and is not", %{tmp_dir: tmp_dir} do
      lib = "defmodule Pkg do\n  def dev, do: System.get_env(\"PKG_DEV\")\nend\n"
      refute FirmwareInputs.env_reads?(Path.join([project(tmp_dir, lib), "deps", "pkg"]))
    end

    test "every spelling the client scans for", %{tmp_dir: tmp_dir} do
      for call <- ~w[System.fetch_env("X") System.fetch_env!("X") :os.getenv(~c"X")] do
        lib = "defmodule Pkg do\n  @x #{call}\n  def x, do: @x\nend\n"
        dir = Path.join(tmp_dir, Base.encode16(call))
        assert FirmwareInputs.env_reads?(Path.join([project(dir, lib), "deps", "pkg"])), call
      end
    end

    test "no lib/ reads nothing", %{tmp_dir: tmp_dir} do
      refute FirmwareInputs.env_reads?(Path.join(tmp_dir, "nothing"))
    end
  end

  describe "put/3" do
    test "records a passing target that publishes its own first build", %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})

      {systems, lines} =
        FirmwareInputs.put(%{"nerves_system_rpi4" => pass()}, ctx(proj, ["nerves_system_rpi4"]),
          record: record
        )

      assert %{compile_inputs: @inputs, compile_env: @env, status: :pass} =
               systems["nerves_system_rpi4"]

      assert_received {:recorded, "nerves_system_rpi4", {"rpi4", [{"MIX_TARGET", "rpi4"}]}}
      assert lines == ["Compile inputs of nerves_system_rpi4 recorded"]
    end

    test "a target that fails, publishes nothing, or was built against another closure is left",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)

      systems = %{
        "failed" => %{status: :fail, beam_scan: @manifest},
        "withheld" => %{status: :pass, beam_scan: %{"footprint" => %{}}},
        "optional" => pass(%{deps_lock: %{"x" => %{}}}),
        "variants" => pass(%{published_variants: [%{variant: "without"}]}),
        "no_env" => pass()
      }

      names = Map.keys(systems) -- ["no_env"]
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})

      assert FirmwareInputs.put(systems, ctx(proj, names), record: record) == {systems, []}
      refute_received {:recorded, _, _}
    end

    test "the portal's rollback (NCC_INPUT firmware_inputs: false) traces nothing",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)
      systems = %{"rpi4" => pass()}
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})
      off = Map.put(ctx(proj, ["rpi4"]), :enabled, false)

      assert FirmwareInputs.put(systems, off, record: record) == {systems, []}
      refute_received {:recorded, _, _}
    end

    test "a package that reads no env at module level is never traced", %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, "defmodule Pkg do\n  def x, do: System.get_env(\"X\")\nend\n")
      systems = %{"rpi4" => pass()}
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})

      assert FirmwareInputs.put(systems, ctx(proj, ["rpi4"]), record: record) == {systems, []}
      refute_received {:recorded, _, _}
    end

    # `Portal.Builder` kills the container at 2 h and the whole run is lost:
    # past the tracer's ceiling no target starts its Nerves env or trace.
    test "no target is tried once the run's budget is spent", %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)
      systems = %{"rpi4" => pass(), "rpi5" => pass()}
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})

      late = %{
        ctx(proj, ["rpi4", "rpi5"])
        | started_at: System.monotonic_time(:second) - 105 * 60
      }

      assert FirmwareInputs.put(systems, late, record: record) ==
               {systems,
                [
                  "Compile inputs of rpi4 not recorded: run budget exhausted",
                  "Compile inputs of rpi5 not recorded: run budget exhausted"
                ]}

      refute_received {:recorded, _, _}
    end

    test "a target whose inputs could not be recorded keeps none, and says why",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)
      systems = %{"rpi4" => pass()}
      record = recorder(self(), {:error, "the traced compile's beams differ"})

      assert FirmwareInputs.put(systems, ctx(proj, ["rpi4"]), record: record) ==
               {systems,
                ["Compile inputs of rpi4 not recorded: the traced compile's beams differ"]}
    end
  end

  describe "put/3 with the firmware judge" do
    @plain "defmodule Pkg do\n  def x, do: System.get_env(\"X\")\nend\n"
    @probe "compile-time probe of whether a module is loaded: Jason"

    defp judging(ctx, extra \\ %{}), do: ctx |> Map.put(:judge, true) |> Map.merge(extra)

    defp withheld?(result), do: not Map.has_key?(result.beam_scan["footprint"], "file_manifest")

    # Stream S11: a firmware build's compile-time host reads (an OS type a
    # module attribute bakes, Logger's purge config) reached the published
    # beams with no client check. A judge pass keeps what its trace read.
    test "traces a package that reads no env; a pass records the judge and the trace's inputs",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @plain)
      record = recorder(self(), {:ok, %{compile_inputs: @os_type, compile_env: @env}})

      {systems, lines} =
        FirmwareInputs.put(%{"rpi4" => pass()}, judging(ctx(proj, ["rpi4"])), record: record)

      assert_received {:recorded, "rpi4", _}
      result = systems["rpi4"]
      assert result.firmware_judge == %{status: "pass", reason: nil, classes: []}
      assert result.compile_inputs == @os_type
      assert result.compile_env == @env
      refute withheld?(result)
      assert lines == ["Compile inputs of rpi4 recorded", "Firmware judge of rpi4: pass"]
    end

    # Review W6: a probe is an item only where a pass records it (`put_one/4`
    # needs the inputs on), so the trace keeps probes as items only with the
    # inputs switch on; with it off, they refuse as before stream S12.
    test "the trace keeps probes as items only when the inputs are recorded",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @plain)
      me = self()

      record = fn _name, _target_env, ctx, _result ->
        send(me, {:probe_inputs, ctx.probe_inputs})
        {:ok, %{compile_inputs: [], compile_env: []}}
      end

      for {enabled, probe_inputs} <- [{true, true}, {false, false}] do
        ctx = ctx(proj, ["rpi4"]) |> Map.put(:enabled, enabled) |> judging()
        _ = FirmwareInputs.put(%{"rpi4" => pass()}, ctx, record: record)
        assert_received {:probe_inputs, ^probe_inputs}
      end
    end

    test "a pass lists the trace's config reads after the .app's own, as R5 does",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @plain)
      app_item = %{app: "pkg", path: ["default_backend"], value: "g2gCdwJva20AAAAB"}
      trace = [hd(@env), @purge]
      record = recorder(self(), {:ok, %{compile_inputs: [], compile_env: trace}})

      {systems, _lines} =
        FirmwareInputs.put(
          %{"rpi4" => pass(%{compile_env: [app_item]})},
          judging(ctx(proj, ["rpi4"])),
          record: record
        )

      assert systems["rpi4"].compile_env == [app_item, @purge]
      assert systems["rpi4"].compile_inputs == []
    end

    test "a .app whose compile_env could not be read stays unmatchable", %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @plain)
      record = recorder(self(), {:ok, %{compile_inputs: [], compile_env: @env}})

      {systems, _lines} =
        FirmwareInputs.put(
          %{"rpi4" => pass(%{compile_env: nil})},
          judging(ctx(proj, ["rpi4"])),
          record: record
        )

      assert systems["rpi4"].compile_env == nil
      assert systems["rpi4"].compile_inputs == []
    end

    test "an env-reading package gets its inputs and the judge", %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})

      {systems, lines} =
        FirmwareInputs.put(%{"rpi4" => pass()}, judging(ctx(proj, ["rpi4"])), record: record)

      assert %{compile_inputs: @inputs, firmware_judge: %{status: "pass"}} = systems["rpi4"]

      assert lines == [
               "Compile inputs of rpi4 recorded",
               "Firmware judge of rpi4: pass"
             ]
    end

    test "a probe, plugin or hook refusal withholds the target's files, its status kept",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)

      for {texts, classes, taints} <- [
            {["portability could not be judged", "pkg: " <> @probe], ["probe"], nil},
            {["rebar3 build runs plugins"], ["plugins_hooks"], nil},
            # Stream S12: a taint names its dependencies, for the portal's
            # closure scope.
            {["closure dependency observed the host: crc32cer (rebar3 build runs pre_hooks)"],
             ["taint"], ["crc32cer"]}
          ] do
        record = recorder(self(), {:skip, hd(texts), texts})

        {systems, lines} =
          FirmwareInputs.put(%{"rpi4" => pass()}, judging(ctx(proj, ["rpi4"])), record: record)

        result = systems["rpi4"]
        assert result.status == :pass
        assert withheld?(result), inspect(texts)
        refute Map.has_key?(result, :compile_inputs)
        judge = %{status: "skipped", reason: hd(texts), classes: classes}
        judge = if taints, do: Map.put(judge, :taints, taints), else: judge
        assert result.firmware_judge == judge

        assert lines == [
                 "Compile inputs of rpi4 not recorded: #{hd(texts)}",
                 "Files of rpi4 not published: firmware judge (#{Enum.join(classes, ", ")}): " <>
                   hd(texts)
               ]
      end
    end

    # Stream S17: causes go only on the refusal the judge writes with the
    # class "probe" alone, and never without the judge.
    test "a recorded refusal's causes are kept only on a probe refusal of the judge",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)
      tree = "natively built dependency's source tree is not its verified tarball's: ntz"
      causes = [%{app: "ntz", version: "0.3.11"}]

      for {texts, judge} <- [
            {[tree, "pkg: " <> @probe], %{classes: ["probe"], causes: causes}},
            {[tree, "rebar3 build runs plugins"], %{classes: ["plugins_hooks"]}},
            {[tree], nil}
          ] do
        record = recorder(self(), {:skip, tree, texts, causes})

        {systems, _lines} =
          FirmwareInputs.put(%{"rpi4" => pass()}, judging(ctx(proj, ["rpi4"])), record: record)

        expected =
          if judge,
            do: Map.merge(%{status: "skipped", reason: tree}, judge),
            else: %{status: "unjudged", reason: tree, classes: []}

        assert systems["rpi4"].firmware_judge == expected
      end

      record = recorder(self(), {:skip, tree, [tree, "pkg: " <> @probe], causes})

      {systems, _lines} =
        FirmwareInputs.put(%{"rpi4" => pass()}, ctx(proj, ["rpi4"]), record: record)

      refute Map.has_key?(systems["rpi4"], :firmware_judge)
    end

    # Stream S12 (F442): nerves_pack 0.7.2 has no lib/, so every firmware
    # build of it publishes its `.app` alone, which Mix writes from its own
    # mix.exs. A dependency's taint cannot reach that file.
    @app_only_mix_exs """
    defmodule Pkg.MixProject do
      use Mix.Project

      @version "0.7.2"

      def project do
        [app: :pkg, version: @version, start_permanent: Mix.env() == :prod, deps: deps()]
      end

      def application, do: []

      defp deps do
        [{:nerves_motd, "> 0.0.0"}, {:ex_doc, "~> 0.22", only: :docs, runtime: false}]
      end
    end
    """
    @motd_taint "closure dependency observed the host: nerves_motd (compile-time probe of a " <>
                  "dependency outside the closure: Elixir.Igniter via Code.ensure_loaded?/1)"
    @cwd_read "compile-time host read: file:get_cwd/0 (dispatcher stack, first frame Elixir.Enum)"

    defp manifest(paths, priv \\ []) do
      entry = &%{"path" => &1, "size" => 1, "sha256" => String.duplicate("a", 64), "mode" => 420}
      ebin = Enum.map(paths, entry)
      %{"footprint" => %{"file_manifest" => %{"ebin" => ebin, "priv" => Enum.map(priv, entry)}}}
    end

    # `mix_exs` nil: the package dir has no mix.exs.
    defp judge_app_only(dir, mix_exs, scan, texts) do
      pkg = Path.join([dir, "deps", "pkg"])
      File.mkdir_p!(pkg)
      if mix_exs, do: File.write!(Path.join(pkg, "mix.exs"), mix_exs)
      record = recorder(self(), {:skip, hd(texts), texts})

      {systems, _lines} =
        FirmwareInputs.put(
          %{"rpi4" => pass(%{beam_scan: scan})},
          judging(ctx(dir, ["rpi4"])),
          record: record
        )

      systems["rpi4"]
    end

    test "a target that publishes its .app alone takes no dependency's taint",
         %{tmp_dir: tmp_dir} do
      texts = [@cwd_read, @motd_taint]
      result = judge_app_only(tmp_dir, @app_only_mix_exs, manifest(["ebin/pkg.app"]), texts)

      refute withheld?(result)
      assert result.firmware_judge == %{status: "unjudged", reason: @cwd_read, classes: []}
    end

    test "the same taint still withholds a target with a beam or a priv file",
         %{tmp_dir: tmp_dir} do
      for scan <- [
            manifest(["ebin/pkg.app", "ebin/Elixir.Pkg.beam"]),
            manifest(["ebin/pkg.app"], ["priv/x.so"]),
            manifest([])
          ] do
        result = judge_app_only(tmp_dir, @app_only_mix_exs, scan, [@motd_taint])
        assert withheld?(result)
        assert result.firmware_judge.classes == ["taint"]
      end
    end

    test "an .app-only target keeps its own probe, plugin or hook class", %{tmp_dir: tmp_dir} do
      for {texts, classes} <- [
            {["pkg: " <> @probe, @motd_taint], ["probe", "taint"]},
            {["rebar3 build runs plugins", @motd_taint], ["plugins_hooks", "taint"]}
          ] do
        result = judge_app_only(tmp_dir, @app_only_mix_exs, manifest(["ebin/pkg.app"]), texts)
        assert withheld?(result)
        assert result.firmware_judge.classes == classes -- ["taint"]
      end
    end

    test "an .app-only target keeps the taint when its mix.exs can run a dependency's code",
         %{tmp_dir: tmp_dir} do
      application = "def application, do: []"

      for {mix_exs, n} <-
            Enum.with_index([
              # application/0 calls into a dependency module, by alias, by
              # name or as an Erlang module
              String.replace(
                @app_only_mix_exs,
                application,
                "def application, do: [env: [m: NervesMotd.f()]]"
              ),
              String.replace(
                @app_only_mix_exs,
                application,
                ~s|def application, do: [env: [m: apply(String.to_atom("Elixir.X"), :f, [])]]|
              ),
              String.replace(
                @app_only_mix_exs,
                application,
                "def application, do: [env: [m: :motd.f()]]"
              ),
              String.replace(
                @app_only_mix_exs,
                application,
                "def application, do: [env: Application.get_all_env(:motd)]"
              ),
              # a dependency's compiler or a compile alias
              String.replace(@app_only_mix_exs, "deps: deps()", "deps: deps(), compilers: [:x]"),
              String.replace(@app_only_mix_exs, "deps: deps()", "deps: deps(), aliases: [x: []]"),
              # not parseable, or none
              "defmodule Pkg.MixProject do",
              nil
            ]) do
        dir = Path.join(tmp_dir, Integer.to_string(n))
        result = judge_app_only(dir, mix_exs, manifest(["ebin/pkg.app"]), [@motd_taint])

        assert withheld?(result), inspect(mix_exs)
        assert result.firmware_judge.classes == ["taint"]
      end
    end

    test "any other refusal, or no verdict, leaves the files and records unjudged",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @plain)

      for {outcome, reason} <- [
            {{:skip, "compile-time host read: os:getenv/1 (HOME)",
              ["compile-time host read: os:getenv/1 (HOME)"]},
             "compile-time host read: os:getenv/1 (HOME)"},
            {{:error, "the traced compile's beams differ from the published ones"},
             "the traced compile's beams differ from the published ones"}
          ] do
        record = recorder(self(), outcome)

        {systems, lines} =
          FirmwareInputs.put(%{"rpi4" => pass()}, judging(ctx(proj, ["rpi4"])), record: record)

        refute withheld?(systems["rpi4"])

        assert systems["rpi4"].firmware_judge == %{
                 status: "unjudged",
                 reason: reason,
                 classes: []
               }

        assert lines == ["Firmware judge of rpi4: unjudged (#{reason})"]
      end
    end

    test "a target built against another closure than the run's is unjudged and not traced",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @plain)

      systems = %{
        "optional" => pass(%{deps_lock: %{"x" => %{}}}),
        "variants" => pass(%{published_variants: [%{variant: "without"}]}),
        "failed" => %{status: :fail, beam_scan: @manifest},
        "withheld" => %{status: :pass, beam_scan: %{"footprint" => %{}}}
      }

      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})

      {out, lines} =
        FirmwareInputs.put(systems, judging(ctx(proj, Map.keys(systems))), record: record)

      refute_received {:recorded, _, _}

      for name <- ["optional", "variants"] do
        assert out[name].firmware_judge ==
                 %{status: "unjudged", reason: "closure differs from the run's", classes: []}
      end

      assert out["failed"] == systems["failed"]
      assert out["withheld"] == systems["withheld"]
      assert length(lines) == 2
    end

    test "the judge's own budget leaves the rest unjudged; an env reader's inputs are still tried",
         %{tmp_dir: tmp_dir} do
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})
      spent = %{judge_budget_sec: 0}

      plain = project(Path.join(tmp_dir, "plain"), @plain)

      {systems, lines} =
        FirmwareInputs.put(%{"rpi4" => pass()}, judging(ctx(plain, ["rpi4"]), spent),
          record: record
        )

      refute_received {:recorded, _, _}

      assert systems["rpi4"].firmware_judge ==
               %{status: "unjudged", reason: "firmware judge budget spent", classes: []}

      assert lines == ["Firmware judge of rpi4: unjudged (firmware judge budget spent)"]

      reader = project(Path.join(tmp_dir, "reader"), @module_read)

      {systems, _lines} =
        FirmwareInputs.put(%{"rpi4" => pass()}, judging(ctx(reader, ["rpi4"]), spent),
          record: record
        )

      assert_received {:recorded, "rpi4", _}
      assert %{compile_inputs: @inputs, firmware_judge: %{status: "pass"}} = systems["rpi4"]
    end

    test "with the inputs pass off, an env reader is judged but records no inputs",
         %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @module_read)
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})
      ctx = judging(ctx(proj, ["rpi4"]), %{enabled: false})

      {systems, lines} = FirmwareInputs.put(%{"rpi4" => pass()}, ctx, record: record)

      refute Map.has_key?(systems["rpi4"], :compile_inputs)
      assert systems["rpi4"].firmware_judge.status == "pass"
      assert lines == ["Firmware judge of rpi4: pass"]
    end

    test "the judge off leaves a package that reads no env untraced", %{tmp_dir: tmp_dir} do
      proj = project(tmp_dir, @plain)
      record = recorder(self(), {:ok, %{compile_inputs: @inputs, compile_env: @env}})
      ctx = Map.put(ctx(proj, ["rpi4"]), :judge, false)

      assert FirmwareInputs.put(%{"rpi4" => pass()}, ctx, record: record) ==
               {%{"rpi4" => pass()}, []}

      refute_received {:recorded, _, _}
    end
  end

  # The judge ships off (review S7): only a portal node with
  # NCC_FIRMWARE_JUDGE=1 sends `NCC_INPUT.firmware_judge: true`. The
  # worker's own env cannot reach the container (review N1), so nothing else
  # turns it on.
  test "judge_enabled?/1 is on only when the input says true" do
    assert FirmwareInputs.judge_enabled?(%{firmware_judge: true})
    refute FirmwareInputs.judge_enabled?(%{})
    refute FirmwareInputs.judge_enabled?(%{firmware_judge: false})
    refute FirmwareInputs.judge_enabled?(%{firmware_judge: "true"})
  end

  test "judge_budget/1 is the input's, else 1800 s" do
    assert FirmwareInputs.judge_budget(%{firmware_judge_budget_sec: 600}) == 600
    assert FirmwareInputs.judge_budget(%{firmware_judge_budget_sec: 0}) == 0
    assert FirmwareInputs.judge_budget(%{}) == 1800
    assert FirmwareInputs.judge_budget(%{firmware_judge_budget_sec: -1}) == 1800
    assert FirmwareInputs.judge_budget(%{firmware_judge_budget_sec: "600"}) == 1800
  end

  test "a target whose dirs could not be put back fails the run", %{tmp_dir: tmp_dir} do
    proj = project(tmp_dir, @module_read)
    systems = %{"rpi3" => pass(), "rpi4" => pass()}

    record = fn name, _target_env, _ctx, _result ->
      send(self(), {:recorded, name})
      raise FirmwareInputs.LayoutNotRestored, "stash -> deps: :eacces"
    end

    assert FirmwareInputs.put(systems, ctx(proj, ["rpi3", "rpi4"]), record: record) ==
             {:error, {:firmware_inputs_layout_not_restored, "stash -> deps: :eacces"}}

    assert_received {:recorded, "rpi3"}
    refute_received {:recorded, "rpi4"}

    assert NccWorker.CLI.exit_code(
             {:error, {:firmware_inputs_layout_not_restored, "stash -> deps: :eacces"}}
           ) == 10
  end

  test "pairs/1 reads name NUL value NUL, and nothing else" do
    assert FirmwareInputs.pairs("") == {:ok, []}
    assert FirmwareInputs.pairs("A\0one\0B\0\0") == {:ok, [{"A", "one"}, {"B", ""}]}

    for bad <- ["A\0one", "A\0one\0B\0", "\0x\0", "A\0" <> <<0xFF>> <> "\0"] do
      assert {:error, _} = FirmwareInputs.pairs(bad), inspect(bad)
    end
  end

  describe "roots/2" do
    setup %{tmp_dir: tmp_dir} do
      artifacts = Path.join(tmp_dir, "artifacts")
      tc = Path.join(artifacts, "nerves_toolchain_aarch64_nerves_linux_gnu-15.3.1")
      sys = Path.join(artifacts, "nerves_system_rpi4-2.2.2")
      File.mkdir_p!(tc)
      File.mkdir_p!(sys)
      %{artifacts: artifacts, tc: tc, sys: sys}
    end

    test "the two Nerves paths, artifact dirs of one artifacts dir", c do
      nerves = [
        {"CROSSCOMPILE", c.tc <> "/bin/x"},
        {"NERVES_TOOLCHAIN", c.tc},
        {"NERVES_SYSTEM", c.sys}
      ]

      roots = [{"NERVES_TOOLCHAIN", c.tc}, {"NERVES_SYSTEM", c.sys}]

      assert FirmwareInputs.roots(nerves, c.artifacts) == {:ok, c.artifacts, roots}
      assert FirmwareInputs.roots(nerves, nil) == {:ok, c.artifacts, roots}
    end

    test "anything else is no root", c do
      other = Path.join(c.tmp_dir, "elsewhere/nerves_system_rpi4-2.2.2")
      File.mkdir_p!(other)

      for nerves <- [
            [{"CROSSCOMPILE", c.tc}],
            [{"NERVES_TOOLCHAIN", c.tc}, {"NERVES_SYSTEM", other}],
            [{"NERVES_TOOLCHAIN", c.artifacts}],
            [{"NERVES_TOOLCHAIN", Path.join(c.artifacts, "missing-1.0")}],
            [{"NERVES_TOOLCHAIN", "relative/nerves_toolchain_x-1.0"}]
          ] do
        assert {:error, _} = FirmwareInputs.roots(nerves, nil), inspect(nerves)
      end

      assert {:error, _} = FirmwareInputs.roots([{"NERVES_TOOLCHAIN", c.tc}], "/other/artifacts")
    end
  end

  describe "move/4" do
    setup %{tmp_dir: tmp_dir} do
      artifacts = Path.join(tmp_dir, "artifacts")
      tc = Path.join(artifacts, "nerves_toolchain_aarch64_nerves_linux_gnu-15.3.1")
      sys = Path.join(artifacts, "nerves_system_rpi4-2.2.2")
      work = Path.join(tmp_dir, "work")
      Enum.each([tc, sys, work], &File.mkdir_p!/1)

      %{
        artifacts: artifacts,
        roots: [{"NERVES_TOOLCHAIN", tc}, {"NERVES_SYSTEM", sys}],
        work: work
      }
    end

    # A client takes a build made on another release of its system (another
    # system version, a toolchain of the same series), whose roots are named
    # for it: the trace must not have them under their builder names, or a
    # beam that keeps a root's name (its version) binds as well.
    test "moves each root whole, its name included, and every variable with it", c do
      [{_, tc}, {_, sys}] = c.roots

      nerves = [
        {"CROSSCOMPILE", tc <> "/bin/aarch64-nerves-linux-gnu"},
        {"NERVES_TOOLCHAIN", tc},
        {"NERVES_SYSTEM", sys},
        {"CFLAGS", "--sysroot=#{sys}/staging -O2"},
        {"OTHER", "plain"}
      ]

      assert {:ok, moved, moved_roots} = FirmwareInputs.move(nerves, c.artifacts, c.roots, c.work)
      assert Enum.map(moved_roots, &elem(&1, 0)) == ["NERVES_TOOLCHAIN", "NERVES_SYSTEM"]

      for {{_name, root}, {_moved_name, link}} <- Enum.zip(c.roots, moved_roots) do
        refute String.contains?(link, Path.basename(root)), link
        refute String.contains?(link, c.artifacts)
        assert File.read_link!(link) == root
      end

      for {{name, value}, {moved_name, moved_value}} <- Enum.zip(nerves, moved) do
        assert moved_name == name
        refute String.contains?(moved_value, c.artifacts)

        assert Compatibility.CompileInputs.split(moved_value, moved_roots) ==
                 Compatibility.CompileInputs.split(value, c.roots)
      end
    end

    test "a variable naming the artifacts dir anywhere but at a root is not moved", c do
      other = Path.join(c.artifacts, "nerves_toolchain_other-1.0")
      nerves = [{"NERVES_TOOLCHAIN", elem(hd(c.roots), 1)}, {"OTHER_TOOLCHAIN", other}]

      assert {:error, _} = FirmwareInputs.move(nerves, c.artifacts, c.roots, c.work)
    end
  end

  # A persisted attribute is in the beam's attributes chunk, which
  # `:beam_lib.md5/1` leaves out, and a running system reads it
  # (`module_info(:attributes)`): a value the compile took from a root's path
  # would bind otherwise.
  test "fingerprints/1 tells apart beams whose code is the same and persisted attributes differ",
       %{tmp_dir: tmp_dir} do
    ebins =
      for value <- ["/a/nerves_system_rpi4-2.2.2", "/b/nerves_system_rpi4-2.3.0"] do
        source = """
        defmodule FirmwareInputsAttrProbe do
          Module.register_attribute(__MODULE__, :system, persist: true)
          @system #{inspect(value)}
          def x, do: 1
        end
        """

        [{mod, bin}] = Code.compile_string(source, "probe.ex")
        :code.purge(mod)
        :code.delete(mod)
        ebin = Path.join([tmp_dir, Base.encode16(value), "ebin"])
        File.mkdir_p!(ebin)
        File.write!(Path.join(ebin, "#{mod}.beam"), bin)
        ebin
      end

    [a, b] = Enum.map(ebins, &FirmwareInputs.fingerprints/1)
    assert map_size(a) == 1
    assert a != b
  end

  test "fingerprints/1 reads each beam's code md5 and attributes, and nothing when one is unreadable",
       %{tmp_dir: tmp_dir} do
    [{mod, bin}] =
      Code.compile_string("defmodule FirmwareInputsMd5Probe, do: def(x, do: 1)", "probe.ex")

    ebin = Path.join(tmp_dir, "ebin")
    File.mkdir_p!(ebin)
    File.write!(Path.join(ebin, "#{mod}.beam"), bin)
    {:ok, {^mod, md5}} = :beam_lib.md5(bin)
    {:ok, {^mod, [{~c"Attr", attrs}]}} = :beam_lib.chunks(bin, [~c"Attr"])

    assert FirmwareInputs.fingerprints(ebin) == %{mod => {md5, attrs}}
    File.write!(Path.join(ebin, "broken.beam"), "not a beam")
    assert FirmwareInputs.fingerprints(ebin) == %{}
    assert FirmwareInputs.fingerprints(Path.join(tmp_dir, "none")) == %{}
  end

  describe "the build's layout" do
    # A project after a target's firmware build: the run's own `deps/`, and
    # the target's deps and build dirs, each with a file naming it.
    setup %{tmp_dir: tmp_dir} do
      proj = Path.join(tmp_dir, "proj")

      for {rel, name} <- [
            {"deps/pkg", "run"},
            {"deps_rpi4/pkg", "target"},
            {"_build/rpi4", "build"}
          ] do
        File.mkdir_p!(Path.join(proj, rel))
        File.write!(Path.join([proj, rel, "which"]), name)
      end

      env = [
        {"MIX_TARGET", "rpi4"},
        {"MIX_BUILD_PATH", Path.join(proj, "_build/rpi4")},
        {"MIX_DEPS_PATH", Path.join(proj, "deps_rpi4")},
        {"MIX_ENV", "prod"}
      ]

      dir = Path.join(tmp_dir, "fw-inputs-rpi4")
      %{proj: proj, env: env, dir: dir, kept: Path.join(dir, "_build")}
    end

    defp which(proj, rel), do: File.read(Path.join([proj, rel, "which"]))

    test "is the target's own build and deps dirs, and the run's deps/", c do
      assert {:ok, layout} = FirmwareInputs.layout(c.proj, "rpi4", c.env)

      assert layout == %{
               build: Path.join(c.proj, "_build/rpi4"),
               deps: Path.join(c.proj, "deps_rpi4"),
               host_deps: Path.join(c.proj, "deps")
             }

      relative = List.keyreplace(c.env, "MIX_DEPS_PATH", 0, {"MIX_DEPS_PATH", "deps_rpi4"})
      assert {:ok, ^layout} = FirmwareInputs.layout(c.proj, "rpi4", relative)
    end

    test "anything else is no layout to trace in", c do
      put = fn name, value -> List.keystore(c.env, name, 0, {name, value}) end
      outside = Path.join(Path.dirname(c.proj), "elsewhere")

      for env <- [
            put.("MIX_TARGET", "rpi3"),
            List.keydelete(c.env, "MIX_BUILD_PATH", 0),
            put.("MIX_BUILD_PATH", outside),
            put.("MIX_DEPS_PATH", outside),
            put.("MIX_BUILD_PATH", Path.join(c.proj, "deps_rpi4/_build")),
            put.("MIX_DEPS_PATH", Path.join(c.proj, "deps/rpi4")),
            put.("MIX_BUILD_PATH", Path.join(c.proj, "_build/none"))
          ] do
        assert {:error, _why} = FirmwareInputs.layout(c.proj, "rpi4", env), inspect(env)
      end
    end

    test "the trace sees the run's deps at the target's paths, and the project is put back",
         c do
      {:ok, layout} = FirmwareInputs.layout(c.proj, "rpi4", c.env)

      seen =
        FirmwareInputs.in_build_layout(layout, c.dir, c.kept, fn ->
          # The trace builds where the build did, and leaves a deps/ behind.
          File.mkdir_p!(Path.join(c.proj, "_build/rpi4/lib"))
          File.write!(Path.join(c.proj, "_build/rpi4/which"), "trace")
          File.mkdir_p!(Path.join(c.proj, "deps"))

          {:seen, which(c.proj, "deps_rpi4/pkg"),
           File.exists?(Path.join(c.proj, "_build/rpi4/lib")) and
             not File.exists?(Path.join(c.proj, "deps/pkg"))}
        end)

      assert seen == {:seen, {:ok, "run"}, true}
      assert which(c.proj, "deps/pkg") == {:ok, "run"}
      assert which(c.proj, "deps_rpi4/pkg") == {:ok, "target"}
      assert which(c.proj, "_build/rpi4") == {:ok, "build"}
      assert which(c.dir, "_build") == {:ok, "trace"}
      refute File.exists?(Path.join(c.dir, "published"))
    end

    test "a trace that raises leaves the project as it was", c do
      {:ok, layout} = FirmwareInputs.layout(c.proj, "rpi4", c.env)

      assert_raise RuntimeError, fn ->
        FirmwareInputs.in_build_layout(layout, c.dir, c.kept, fn -> raise "boom" end)
      end

      assert which(c.proj, "deps/pkg") == {:ok, "run"}
      assert which(c.proj, "deps_rpi4/pkg") == {:ok, "target"}
      assert which(c.proj, "_build/rpi4") == {:ok, "build"}
    end

    # A target whose build read the run's own `deps/` has its published
    # `priv` there (Mix links `_build/<target>/lib/<p>/priv` to the source
    # tree's), and the trace compiles in that very tree: what its compile
    # writes in source (a NIF made into `$(MIX_APP_PATH)/priv`) would be the
    # published file once the build is back. The worker gives every target
    # its own deps dir, so such a target is not traced.
    test "a target that used the run's deps/ itself is no layout to trace in", c do
      priv = Path.join(c.proj, "deps/pkg/priv")
      File.mkdir_p!(priv)
      File.write!(Path.join(priv, "pkg.so"), "build")
      File.mkdir_p!(Path.join(c.proj, "_build/rpi4/lib/pkg"))
      File.ln_s!(priv, Path.join(c.proj, "_build/rpi4/lib/pkg/priv"))

      for env <- [
            List.keydelete(c.env, "MIX_DEPS_PATH", 0),
            List.keystore(c.env, "MIX_DEPS_PATH", 0, {"MIX_DEPS_PATH", "deps"})
          ] do
        result =
          with {:ok, layout} <- FirmwareInputs.layout(c.proj, "rpi4", env) do
            FirmwareInputs.in_build_layout(layout, c.dir, c.kept, fn ->
              File.write!(Path.join(c.proj, "deps/pkg/priv/pkg.so"), "trace")
            end)
          end

        assert {:error, _why} = result, inspect(env)

        assert File.read(Path.join(c.proj, "_build/rpi4/lib/pkg/priv/pkg.so")) ==
                 {:ok, "build"}
      end
    end

    # The binding reads the trace's build where `in_build_layout` moved it.
    # A native build in the trace (a Makefile, which the tracer does not see
    # write) could put the published beams, which it can read where they
    # are moved aside, at that path itself: had the path been fixed, they
    # would bind in place of whatever the trace compiled.
    test "nothing the trace put where its build is kept is taken for its build", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end
      ctx = %{ctx(c.proj, []) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}

      ebin = Path.join(c.proj, "_build/rpi4/lib/pkg/ebin")
      File.mkdir_p!(ebin)
      [{module, beam}] = Code.compile_string("defmodule FirmwareInputsPlanted, do: nil")
      File.write!(Path.join(ebin, "#{module}.beam"), beam)
      File.write!(Path.join(ebin, "pkg.app"), "{application, pkg, []}.\n")

      # The trace compiles nothing and copies the published build to every
      # path under its dir it might be read from.
      plant = fn _proj, _package, opts ->
        dir = opts |> Keyword.fetch!(:trace_dir) |> Path.dirname()
        published = Path.join([dir, "published", "build"])

        for kept <- ["_build", "build", "trace_build", "traced"] do
          File.cp_r!(published, Path.join(dir, kept))
        end

        %{status: :pass, compile_inputs: [], compile_env: []}
      end

      assert {:error, _why} =
               FirmwareInputs.record("rpi4", {"rpi4", c.env}, ctx, pass(),
                 nerves_env: nerves_env,
                 target_inputs: plant
               )

      assert which(c.proj, "_build/rpi4") == {:ok, "build"}
    end

    # Stream S12: with `probe_inputs`, the trace keeps the probes it would
    # refuse as compile inputs. A pass whose beams then do not bind would
    # publish without them: it comes back as the refusal it replaced, so
    # the target is withheld as before.
    test "a trace pass with probe items whose beams do not bind is the probes' refusal", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end

      ctx =
        Map.put(%{ctx(c.proj, []) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}, :probe_inputs, true)

      refusal = "compile-time probe of a dependency outside the closure: Elixir.Igniter via x"
      me = self()

      probed = fn _proj, _package, opts ->
        send(me, {:probe_inputs, Keyword.get(opts, :probe_inputs)})

        %{
          status: :pass,
          compile_inputs: [
            %{
              "kind" => "probe",
              "of" => "module",
              "name" => "Elixir.Igniter",
              "answer" => "absent",
              "definers" => ["igniter"]
            }
          ],
          compile_env: [],
          # The verdict's own record of what each probe replaced: its
          # observations never carry the refusal (`public_item/1`).
          observations: %{"probe_inputs" => [%{"of" => "module", "name" => "Elixir.Igniter"}]},
          probe_refusals: ["pkg: " <> refusal, "dep: " <> refusal]
        }
      end

      assert FirmwareInputs.record("rpi4", {"rpi4", c.env}, ctx, pass(),
               nerves_env: nerves_env,
               target_inputs: probed
             ) ==
               {:skip, "the traced compile's beams differ from the published ones",
                ["pkg: " <> refusal, "dep: " <> refusal]}

      assert_received {:probe_inputs, true}
      assert which(c.proj, "_build/rpi4") == {:ok, "build"}
    end

    # S12 fix round 1, review W3: a refused trace's probes never became items,
    # so they are its refusals again, whatever its reason. A could-not-judge
    # reason has no class of its own: without them the target would publish
    # unjudged, with no item and no class.
    test "a refused trace's probes withhold the target, its own and a dependency's", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end
      probe = "compile-time probe of a dependency outside the closure: Elixir.Igniter via x"
      cnj = "portability could not be judged"

      for {owner, classes, taints} <- [{"pkg", ["probe"], nil}, {"dep", ["taint"], ["dep"]}] do
        refused = fn _proj, _package, _opts ->
          %{
            status: :skip,
            reason: cnj,
            observations: %{},
            probe_refusals: ["#{owner}: " <> probe]
          }
        end

        record = fn name, _target_env, ctx, result ->
          FirmwareInputs.record(name, {"rpi4", c.env}, ctx, result,
            nerves_env: nerves_env,
            target_inputs: refused
          )
        end

        ctx =
          %{ctx(c.proj, ["rpi4"]) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}
          |> Map.put(:probe_inputs, true)
          |> judging()

        {systems, _lines} = FirmwareInputs.put(%{"rpi4" => pass()}, ctx, record: record)

        result = systems["rpi4"]
        assert withheld?(result), owner
        judge = %{status: "skipped", reason: cnj, classes: classes}
        judge = if taints, do: Map.put(judge, :taints, taints), else: judge
        assert result.firmware_judge == judge
      end
    end

    # Stream S17 (nerves_motd 0.1.18): nerves_time_zones' make writes into
    # its own source dir, so the native output check refuses. The class
    # "probe" comes only from the package's Igniter probe, kept for a compile
    # input (W3): the refusal names the release, its classes and withholding
    # unchanged.
    test "a tree refusal whose class comes only from its kept probes names the releases", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end
      probe = "compile-time probe of a dependency outside the closure: Elixir.Igniter via x"
      tree = "natively built dependency's source tree is not its verified tarball's: ntz"
      ntz = %{app: "ntz", version: "0.3.11"}

      for {probes, texts, judge} <- [
            {["pkg: " <> probe], [], %{classes: ["probe"], causes: [ntz]}},
            # A probe refused on its merits, a rebar3 rule, a dependency's
            # kept probe (its taint): no causes.
            {["pkg: " <> probe], ["pkg: compile-time probe of whether a module is loaded: J"],
             %{classes: ["probe"]}},
            {["pkg: " <> probe], ["rebar3 build runs plugins"],
             %{classes: ["plugins_hooks", "probe"]}},
            {["dep: " <> probe], [], %{classes: ["taint"], taints: ["dep"]}},
            {["pkg: " <> probe, "dep: " <> probe], [],
             %{classes: ["probe", "taint"], taints: ["dep"]}}
          ] do
        refused = fn _proj, _package, _opts ->
          %{
            status: :skip,
            reason: tree,
            observations: %{},
            refusal_texts: [tree | texts],
            probe_refusals: probes,
            native_causes: [ntz]
          }
        end

        record = fn name, _target_env, ctx, result ->
          FirmwareInputs.record(name, {"rpi4", c.env}, ctx, result,
            nerves_env: nerves_env,
            target_inputs: refused
          )
        end

        ctx =
          %{ctx(c.proj, ["rpi4"]) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}
          |> Map.put(:probe_inputs, true)
          |> judging()

        {systems, lines} = FirmwareInputs.put(%{"rpi4" => pass()}, ctx, record: record)

        result = systems["rpi4"]
        assert result.status == :pass
        assert withheld?(result), inspect(probes)
        assert result.firmware_judge == Map.merge(%{status: "skipped", reason: tree}, judge)

        assert lines == [
                 "Files of rpi4 not published: firmware judge " <>
                   "(#{Enum.join(judge.classes, ", ")}): #{tree}"
               ]
      end
    end

    # A refusal is evidence whether or not the beams bind: the judge's
    # texts come back for `put/3` to class.
    test "a refused trace returns its reason and texts, the project put back", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end
      ctx = %{ctx(c.proj, []) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}

      refused = fn _proj, _package, _opts ->
        %{
          status: :skip,
          reason: "rebar3 build runs plugins",
          observations: %{
            "problems" => ["pkg: compile-time probe of whether a module is loaded: X"]
          }
        }
      end

      assert FirmwareInputs.record("rpi4", {"rpi4", c.env}, ctx, pass(),
               nerves_env: nerves_env,
               target_inputs: refused
             ) ==
               {:skip, "rebar3 build runs plugins",
                [
                  "rebar3 build runs plugins",
                  "pkg: compile-time probe of whether a module is loaded: X"
                ]}

      assert which(c.proj, "deps/pkg") == {:ok, "run"}
      assert which(c.proj, "_build/rpi4") == {:ok, "build"}
    end

    # S8 pilot (F382): the trace compiles the run's `deps/` renamed to the
    # target's deps dir, so it names the dir it was moved from, as Mix and
    # rebar3 wrote it, for the plugin check (`RebarPlugins`).
    test "the trace is told the dir its deps were moved from", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end
      ctx = %{ctx(c.proj, []) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}
      test_pid = self()

      seen = fn _proj, _package, opts ->
        send(test_pid, {:moved_deps, opts[:moved_deps]})
        %{status: :skip, reason: "not traced", observations: %{}}
      end

      _ =
        FirmwareInputs.record("rpi4", {"rpi4", c.env}, ctx, pass(),
          nerves_env: nerves_env,
          target_inputs: seen
        )

      assert_received {:moved_deps, moved}
      assert Path.join(c.proj, "deps") in moved
      assert NccWorker.Portability.Context.realpath(Path.join(c.proj, "deps")) in moved
    end

    # The trace builds into the published build's own paths, so a process it
    # left running that the tracer could not kill (a writer on
    # `_build/<target>` or `deps_<target>`) would write into the published
    # files once they are back. Such a trace fails the run, as a traced host
    # compile that leaves one does (`NccWorker.HostTrace`).
    test "a trace that leaves processes running stops the run", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end
      ctx = %{ctx(c.proj, []) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}

      for {error, left_running?} <- [
            {{:writers_survived, ["4242"]}, true},
            {{:group_survived, ["4242"]}, true},
            {:cleanup_unverified, true},
            {:timeout, false}
          ] do
        # The real judge, with a compile that ends and a reap that reports.
        target_inputs = fn proj, package, opts ->
          NccWorker.Portability.target_inputs(
            proj,
            package,
            opts ++
              [
                cmd: fn _caller, _ref, _timeout, _argv, _log -> {:ok, 0} end,
                reap: fn _build -> {:error, error} end
              ]
          )
        end

        record = fn ->
          FirmwareInputs.record("rpi4", {"rpi4", c.env}, ctx, pass(),
            nerves_env: nerves_env,
            target_inputs: target_inputs
          )
        end

        if left_running? do
          assert_raise FirmwareInputs.LayoutNotRestored, ~r/left processes running/, record
        else
          assert {:skip, _reason, _texts} = record.()
        end

        assert which(c.proj, "deps/pkg") == {:ok, "run"}, inspect(error)
        assert which(c.proj, "deps_rpi4/pkg") == {:ok, "target"}
        assert which(c.proj, "_build/rpi4") == {:ok, "build"}
      end
    end

    # What `mix firmware` or Nerves's env left running is swept before the
    # trace, and the container again after it (`NccWorker.Tracer.sweep/2`):
    # a survivor of either may write the target's dirs once they are back.
    test "processes the sweeps around the trace could not kill stop the run", c do
      toolchain = Path.join([c.tmp_dir, "artifacts", "nerves_toolchain_fx-1.0.0"])
      File.mkdir_p!(toolchain)
      nerves_env = fn _proj, _env, _dir -> {:ok, [{"NERVES_TOOLCHAIN", toolchain}]} end
      ctx = %{ctx(c.proj, []) | work_dir: c.tmp_dir, log_dir: c.tmp_dir}
      survivors = {:error, {:survivors, [%{pid: 40, comm: "sh"}]}}

      for {answers, message} <- [
            {[survivors], ~r/processes left running before the trace of rpi4/},
            {[:ok, survivors], ~r/the trace of rpi4 left processes running \(sweep_survived\)/}
          ] do
        calls = :counters.new(1, [])

        sweep = fn ->
          :counters.add(calls, 1, 1)
          Enum.at(answers, :counters.get(calls, 1) - 1, List.last(answers))
        end

        target_inputs = fn proj, package, opts ->
          NccWorker.Portability.target_inputs(
            proj,
            package,
            opts ++ [cmd: fn _caller, _ref, _timeout, _argv, _log -> {:ok, 0} end, sweep: sweep]
          )
        end

        assert_raise FirmwareInputs.LayoutNotRestored, message, fn ->
          FirmwareInputs.record("rpi4", {"rpi4", c.env}, ctx, pass(),
            nerves_env: nerves_env,
            target_inputs: target_inputs
          )
        end

        assert which(c.proj, "deps/pkg") == {:ok, "run"}
        assert which(c.proj, "deps_rpi4/pkg") == {:ok, "target"}
        assert which(c.proj, "_build/rpi4") == {:ok, "build"}
      end
    end

    test "a dir that cannot be put back stops the run", c do
      {:ok, layout} = FirmwareInputs.layout(c.proj, "rpi4", c.env)

      try do
        assert_raise FirmwareInputs.LayoutNotRestored, fn ->
          FirmwareInputs.in_build_layout(layout, c.dir, c.kept, fn ->
            File.chmod!(c.proj, 0o555)
          end)
        end
      after
        File.chmod!(c.proj, 0o755)
      end
    end
  end
end
