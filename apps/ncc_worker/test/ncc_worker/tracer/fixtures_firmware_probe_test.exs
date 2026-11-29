defmodule NccWorker.Tracer.FixturesFirmwareProbeTest do
  # Stream S12 item 4 on a real compile, through the call
  # `NccWorker.FirmwareInputs` makes (`Portability.target_inputs/3`, which
  # traces and judges): nerves_motd's shape. Its lib probes Igniter with
  # `Code.ensure_loaded?/1` at compile time, and its mix.exs declares
  # igniter only for `[:dev, :test]`, which Hex leaves out of the release's
  # requirements. A firmware target whose trace records its inputs keeps
  # the probe as a `probe` compile input, decided by igniter's presence;
  # one that does not record them refuses it, and so does a trace refused
  # for anything else. Starts real `elixir` and `mix` VMs (the :real_vm
  # group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.{Portability, TracerFixtures}

  @moduletag :tmp_dir
  @moduletag timeout: 600_000

  @refusal "compile-time probe of a dependency outside the closure: " <>
             "Elixir.FxIgn via Code.ensure_loaded?/1"

  defp mix_exs(app) do
    """
    defmodule #{Macro.camelize(app)}.MixProject do
      use Mix.Project
      def project, do: [app: :#{app}, version: "0.1.0", deps: deps()]

      defp deps do
        [{:fx_ign, "~> 0.5", only: [:dev, :test], optional: true, runtime: false}]
      end
    end
    """
  end

  # nerves_motd's lib/mix/tasks/nerves_motd.install.ex: the task only when
  # the probe finds Igniter, a stub otherwise; `extra` is more of the
  # package's own compile-time code.
  defp lib(app, extra) do
    module = Macro.camelize(app)

    """
    if Code.ensure_loaded?(FxIgn) do
      defmodule Mix.Tasks.#{module}.Install do
        def run(argv), do: FxIgn.install(argv)
      end
    else
      defmodule Mix.Tasks.#{module}.Install do
        def run(_argv), do: :no_igniter
      end
    end

    defmodule #{module} do
      #{extra}
    end
    """
  end

  defp target_inputs(dir, app, extra, opts) do
    home = Path.join(dir, "hex")

    proj =
      TracerFixtures.project(Path.join(dir, "p"), [app], %{
        app => %{files: %{"lib/#{app}.ex" => lib(app, extra)}, mix_exs: mix_exs(app)}
      })

    release = release(home, proj, app)

    # igniter's latest release, as `Declared.fetch/4` downloads an env-only
    # declaration's: the module is in its own namespace.
    TracerFixtures.hex_release(
      home,
      "fx_ign",
      ["lib"],
      %{"lib/fx_ign.ex" => "defmodule FxIgn do\n  def install(_argv), do: :ok\nend\n"},
      [{"version", "0.5.0"}]
    )

    Portability.target_inputs(
      proj,
      app,
      [
        env: TracerFixtures.env(proj) ++ [{"MIX_TARGET", "rpi4"}],
        releases: %{app => release},
        hex_home: home,
        trace_dir: Path.join(dir, "trace"),
        log_file: Path.join(dir, "trace.log"),
        timeout_ms: 240_000,
        target: "rpi4"
      ] ++ opts
    )
  end

  # A Hex release of `app` whose tarball holds the files its source dir
  # holds before anything compiles.
  defp release(home, proj, app) do
    dir = Path.join([proj, "deps", app])

    contents =
      for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
          File.regular?(path),
          rel = Path.relative_to(path, dir),
          rel != "hex_metadata.config",
          into: %{},
          do: {rel, File.read!(path)}

    {^app, release} = TracerFixtures.hex_release(home, app, Map.keys(contents), contents)
    release
  end

  defp probes(verdict),
    do: Enum.filter(List.wrap(verdict.compile_inputs), &(&1["kind"] == "probe"))

  test "a trace that records its inputs keeps the probe as an item", %{tmp_dir: dir} do
    verdict = target_inputs(dir, "fx_motd", "", probe_inputs: true)

    assert %{status: :pass} = verdict, inspect(Map.take(verdict, [:reason, :observations]))

    assert probes(verdict) == [
             %{
               "kind" => "probe",
               "of" => "module",
               "name" => "Elixir.FxIgn",
               "answer" => "absent",
               "definers" => ["fx_ign"],
               "declared" => ["fx_ign"]
             }
           ]

    assert verdict.probe_refusals == ["fx_motd: " <> @refusal]

    assert Compatibility.CompileInputs.validate(verdict.compile_inputs) ==
             {:ok, verdict.compile_inputs}
  end

  test "a trace that does not record its inputs refuses the probe", %{tmp_dir: dir} do
    assert %{status: :skip, reason: @refusal, compile_inputs: nil} =
             target_inputs(dir, "fx_motd", "", [])
  end

  # S12 review W3: a refused trace keeps no item, so the probe is a refusal
  # text again.
  test "a trace refused for another reason keeps no item", %{tmp_dir: dir} do
    verdict =
      target_inputs(dir, "fx_motd_os", "@os :os.version()\n  def os, do: @os", probe_inputs: true)

    assert %{status: :skip, reason: "compile-time host read: os:version/0" <> _} = verdict
    assert verdict.compile_inputs == nil
    assert verdict.probe_refusals == ["fx_motd_os: " <> @refusal]
  end
end
