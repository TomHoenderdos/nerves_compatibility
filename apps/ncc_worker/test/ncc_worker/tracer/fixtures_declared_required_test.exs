defmodule NccWorker.Tracer.FixturesDeclaredRequiredTest do
  # Starts real `elixir` and `mix` VMs (the :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.{Portability, TracerFixtures}

  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  # Stream S15: websock_adapter's shape. fx_wsa declares fx_pc (optional,
  # plug_cowboy) and this build lacks it; fx_pc requires fx_cow (cowboy),
  # whose `fx_cow_websocket` (cowboy_websocket) fx_wsa probes with
  # `Code.ensure_loaded?/1` at compile time. Neither tarball is in the
  # run's Hex cache: the pre-judge fetch gets fx_pc, then what it requires.
  # fx_cow is no declared dependency of any member, so the item was a
  # plain one, which client 0.10 decides only with every other dependency's
  # exact module list; the module lies in fx_cow's own namespace, so the
  # item now names fx_cow as `declared`, which the client decides by the
  # release index.
  test "a probe of a module a declared dependency's requirement defines", %{tmp_dir: dir} do
    home = Path.join(dir, "hex")

    req = fn name, optional ->
      [
        {"name", name},
        {"app", name},
        {"optional", optional},
        {"requirement", "~> 0.1"},
        {"repository", "hexpm"}
      ]
    end

    {app, release} =
      TracerFixtures.hex_release(home, "fx_wsa", ["lib", "mix.exs"], %{}, [
        {"requirements", [req.("fx_pc", true)]}
      ])

    proj =
      TracerFixtures.project(Path.join(dir, "p"), ["fx_wsa"], %{
        "fx_wsa" => %{
          files: %{
            "lib/fx_wsa.ex" =>
              TracerFixtures.attr_module("FxWsa", "Code.ensure_loaded?(:fx_cow_websocket)")
          }
        }
      })

    me = self()

    fetch = fn names, opts ->
      send(me, {:fetch, names})

      case names do
        ["fx_pc"] ->
          TracerFixtures.hex_release(opts[:home], "fx_pc", ["lib"], %{}, [
            {"requirements", [req.("fx_cow", false)]}
          ])

          {:ok, %{fetched: ["fx_pc-0.1.0"], failed: []}}

        ["fx_cow"] ->
          TracerFixtures.hex_release(opts[:home], "fx_cow", ["src"], %{
            "src/fx_cow.erl" => "-module(fx_cow).\n",
            "src/fx_cow_websocket.erl" => "-module(fx_cow_websocket).\n"
          })

          {:ok, %{fetched: ["fx_cow-0.1.0"], failed: []}}
      end
    end

    verdict =
      Portability.run(proj, "fx_wsa",
        env: TracerFixtures.env(proj),
        releases: %{app => release},
        hex_home: home,
        trace_dir: Path.join(dir, "trace"),
        log_file: Path.join(dir, "trace.log"),
        timeout_ms: 240_000,
        mode: :host,
        declared_fetch: fetch
      )

    assert %{status: :pass} = verdict, inspect(Map.take(verdict, [:reason, :observations]))
    assert_received {:fetch, ["fx_pc"]}
    assert_received {:fetch, ["fx_cow"]}

    assert verdict.compile_inputs == [
             %{
               "kind" => "probe",
               "of" => "module",
               "name" => "fx_cow_websocket",
               "answer" => "absent",
               "definers" => ["fx_cow"],
               "declared" => ["fx_cow"]
             }
           ]

    # No declared-absent record: fx_cow is no declared dependency.
    assert verdict.observations["declared_absent"] == []

    assert Compatibility.CompileInputs.validate(verdict.compile_inputs) ==
             {:ok, verdict.compile_inputs}
  end
end
