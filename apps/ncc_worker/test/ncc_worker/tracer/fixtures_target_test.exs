defmodule NccWorker.Tracer.FixturesTargetTest do
  # A firmware target's compile-time inputs on real compiles
  # (`NccWorker.Portability.target_inputs/3`, judge revision 19): the
  # circuits_i2c shape built for a Nerves target, with a stand-in for
  # elixir_make, the reviewed native build tool. Starts real `elixir` VMs
  # (the :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.TracerFixtures

  import NccWorker.TracerFixtures, only: [lib: 3]

  @moduletag timeout: 600_000

  @toolchain "/opt/nerves-fx/toolchain-15"

  # elixir_make's shape: a Mix compiler that reads the host to run `make`.
  @tool %{
    files: %{
      "lib/elixir_make/compiler.ex" => """
      defmodule ElixirMake.Compiler do
        def compile do
          _ = System.get_env("PATH")
          _ = :os.type()

          # elixir_make's make/2 runs a `make_env` fun from the package's
          # project config.
          case Mix.Project.config()[:make_env] do
            fun when is_function(fun, 0) -> _ = fun.()
            _ -> :ok
          end

          # `make`: a program the tracer does not follow, which may write
          # anywhere it likes.
          case Mix.Project.config()[:make_gen] do
            script when is_binary(script) ->
              env = [{"COMPILE_PATH", Mix.Project.compile_path()}]
              {_, 0} = System.cmd("sh", [script], env: env, stderr_to_stdout: true)

            _ ->
              :ok
          end

          {:ok, []}
        end

        def os, do: Atom.to_string(elem(:os.type(), 1))
        def hook(_args), do: System.put_env("FX_BOARD_DEV", os())
      end
      """,
      "lib/mix/tasks/compile.elixir_make.ex" => """
      defmodule Mix.Tasks.Compile.ElixirMake do
        use Mix.Task.Compiler
        def run(_args), do: ElixirMake.Compiler.compile()
      end
      """
    }
  }

  # circuits_i2c's mix.exs: the backend from the app's config, else from
  # whether Nerves set CROSSCOMPILE on a target; an alias fun puts the mode
  # where lib/ reads it at compile time.
  defp board_mix_exs(app, lib_extra) do
    module = Macro.camelize(app)

    {"""
     defmodule #{module}.MixProject do
       use Mix.Project

       def project do
         [
           app: :#{app},
           version: "0.1.0",
           compilers: [:elixir_make | Mix.compilers()],
           deps: [{:elixir_make, path: "../elixir_make"}],
           aliases: [compile: [&set_make_env/1, "compile"]]
         ]
       end

       def application, do: [env: [default_backend: default_backend()]]

       defp default_backend, do: default_backend(Mix.env(), Mix.target())
       defp default_backend(_env, :host), do: {#{module}, test: true}

       defp default_backend(env, _target) do
         case System.fetch_env("CROSSCOMPILE") do
           {:ok, _} -> #{module}
           :error -> default_backend(env, :host)
         end
       end

       defp set_make_env(_args) do
         backend = Application.get_env(:#{app}, :default_backend, default_backend())
         System.put_env("FX_BOARD_DEV", mode(backend))
       end

       defp mode({_, opts}), do: if(opts[:test], do: "test", else: "normal")
       defp mode(_backend), do: "normal"
     end
     """,
     """
     defmodule #{module} do
       case System.get_env("FX_BOARD_DEV") do
         "normal" -> def bus, do: :normal
         _ -> def bus, do: :none
       end
       #{lib_extra}
     end
     """}
  end

  defp board(app, lib_extra \\ "") do
    {mix_exs, body} = board_mix_exs(app, lib_extra)
    Map.merge(lib(app, body, %{mix_exs: mix_exs}), %{deps: ["elixir_make"]})
  end

  @gen_source """
  cat > lib/gen.ex <<EOS
  defmodule FxBoardGen.Gen do
    def mode, do: "$FX_GEN_MODE"
  end
  EOS
  """

  @gen_beam """
  d=$(mktemp -d)
  cat > "$d/fx_board_beam_gen.erl" <<EOS
  -module(fx_board_beam_gen).
  -export([mode/0]).
  mode() -> "$FX_GEN_MODE".
  EOS
  mkdir -p "$COMPILE_PATH"
  erlc -o "$COMPILE_PATH" "$d/fx_board_beam_gen.erl"
  """

  @gen_data """
  mkdir -p "$COMPILE_PATH"
  printf '%s' "$FX_GEN_MODE" > "$COMPILE_PATH/mode.txt"
  """

  # nerves_time_zones' shape (stream S17): its make writes into its own
  # source dir, a file nothing of the package's compile reads.
  @gen_tree """
  printf '%s' "$FX_GEN_MODE" > generated.txt
  """

  defp deps do
    %{
      "elixir_make" => @tool,
      "fx_board" => board("fx_board"),
      # Another host read in the package's own compile: no client can check it.
      "fx_board_os" => board("fx_board_os", "@os :os.version()\n  def os, do: @os"),
      # A module named like the tool's, but the package's own: not set apart.
      "fx_board_sneaky" =>
        board(
          "fx_board_sneaky",
          "defmodule ElixirMake.Sneaky, do: def(os, do: :os.version())\n  @os ElixirMake.Sneaky.os()"
        ),
      # The package's own compile reading the host through the tool's code.
      "fx_board_tool_lib" => board("fx_board_tool_lib", "@os ElixirMake.Compiler.os()"),
      "fx_board_tool_alias" => tool_alias_board(),
      # The native build writing a source the package's compile then
      # compiles, from a variable only the native build reads.
      "fx_board_gen" => gen_board("fx_board_gen", @gen_source),
      # The native build putting a module of its own in the package's ebin.
      "fx_board_beam" => gen_board("fx_board_beam", @gen_beam),
      # A natively built dependency whose native build puts a file in its
      # ebin, and a package whose compile reads it there.
      "fx_dep_data" => gen_board("fx_dep_data", @gen_data),
      "fx_board_dep_data" =>
        gen_board(
          "fx_board_dep_data",
          "true",
          "@mode File.read!(Path.join(:code.lib_dir(:fx_dep_data), \"ebin/mode.txt\"))\n  def mode, do: @mode"
        )
        |> Map.update!(:mix_exs, &add_dep(&1, "fx_dep_data"))
        |> Map.update!(:deps, &["fx_dep_data" | &1]),
      # A natively built dependency whose native build writes into its own
      # source dir, and a package that depends on it: alone, and with a
      # module its own native build puts in its ebin.
      "fx_dep_tree" => gen_board("fx_dep_tree", @gen_tree),
      "fx_board_dep_tree" => dep_tree_board(board("fx_board_dep_tree")),
      "fx_board_beam_dep_tree" => dep_tree_board(gen_board("fx_board_beam_dep_tree", @gen_beam)),
      # Review T2: a package whose own native build writes into its own
      # source dir. Review T3: a package that reads the host, with such a
      # dependency in its closure.
      "fx_board_tree" => gen_board("fx_board_tree", @gen_tree),
      "fx_board_os_dep_tree" =>
        dep_tree_board(board("fx_board_os_dep_tree", "@os :os.version()\n  def os, do: @os")),
      # The package's compile reading a file the native build put in its ebin.
      "fx_board_data" =>
        gen_board(
          "fx_board_data",
          @gen_data,
          "@mode File.read!(Path.join(Mix.Project.compile_path(), \"mode.txt\"))\n  def mode, do: @mode"
        ),
      "fx_board_make_env" =>
        make_env_board(
          "fx_board_make_env",
          ~s|fn -> System.put_env("FX_MAKE_DEV", "normal") end|,
          "@make System.get_env(\"FX_MAKE_DEV\")\n  def make, do: @make"
        )
    }
  end

  # A package whose `make_env` fun the tool runs: a call the fun tail-calls
  # leaves the tool's frame on top, but it is the package's code.
  defp make_env_board(app, fun, lib_extra \\ "") do
    %{files: files, mix_exs: mix_exs} = board(app, lib_extra)
    mix_exs = String.replace(mix_exs, "compilers: [", "make_env: #{fun},\n          compilers: [")
    %{files: files, mix_exs: mix_exs, deps: ["elixir_make"]}
  end

  # The tool's function as the package's own alias: Mix runs it, but not as
  # its compiler.
  defp tool_alias_board do
    %{files: files, mix_exs: mix_exs} = board("fx_board_tool_alias")

    mix_exs =
      String.replace(
        mix_exs,
        "[&set_make_env/1, \"compile\"]",
        "[&ElixirMake.Compiler.hook/1, \"compile\"]"
      )

    %{files: files, mix_exs: mix_exs, deps: ["elixir_make"]}
  end

  defp add_dep(mix_exs, dep),
    do:
      String.replace(
        mix_exs,
        "deps: [{:elixir_make, path: \"../elixir_make\"}]",
        "deps: [{:elixir_make, path: \"../elixir_make\"}, {:#{dep}, path: \"../#{dep}\"}]"
      )

  defp dep_tree_board(board) do
    board
    |> Map.update!(:mix_exs, &add_dep(&1, "fx_dep_tree"))
    |> Map.update!(:deps, &["fx_dep_tree" | &1])
  end

  # A package whose native build runs `gen.sh`, a file of its own tarball.
  defp gen_board(app, script, lib_extra \\ "") do
    %{files: files, mix_exs: mix_exs} = board(app, lib_extra)

    mix_exs =
      String.replace(mix_exs, "compilers: [", "make_gen: \"gen.sh\",\n          compilers: [")

    %{files: Map.put(files, "gen.sh", script), mix_exs: mix_exs, deps: ["elixir_make"]}
  end

  @apps ~w(elixir_make fx_board fx_board_os fx_board_sneaky fx_board_tool_lib fx_board_tool_alias
           fx_board_make_env fx_board_gen fx_board_beam fx_board_data fx_dep_data
           fx_board_dep_data fx_dep_tree fx_board_dep_tree fx_board_beam_dep_tree fx_board_tree
           fx_board_os_dep_tree)

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-target-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    proj = TracerFixtures.project(Path.join(root, "p"), @apps, deps())
    home = Path.join(root, "hex")
    releases = Map.new(@apps, &release(home, proj, &1))

    traced =
      TracerFixtures.trace(proj, @apps,
        native: @apps,
        extra_env: [
          {"MIX_TARGET", "rpi4"},
          {"CROSSCOMPILE", @toolchain <> "/bin/aarch64-nerves-linux-gnu"},
          {"NERVES_TOOLCHAIN", @toolchain},
          {"FX_GEN_MODE", "fast"}
        ]
      )

    %{proj: proj, traced: traced, hex: [releases: releases, hex_home: home]}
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

    TracerFixtures.hex_release(home, app, Map.keys(contents), contents)
  end

  defp rec(term),
    do: term |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)

  defp target_verdict(ctx, app, opts \\ []) do
    opts =
      Keyword.merge([target: "rpi4", roots: [{"NERVES_TOOLCHAIN", @toolchain}]] ++ ctx.hex, opts)

    TracerFixtures.judge(ctx.proj, app, ctx.traced, @apps, opts)
  end

  test "the circuits shape records what a client compares, and nothing of the tool", ctx do
    v = target_verdict(ctx, "fx_board")
    assert %{status: :pass} = v, inspect(v.observations, pretty: true)

    assert Enum.sort_by(v.compile_inputs, &{&1["kind"], &1["name"]}) == [
             %{
               "kind" => "env",
               "name" => "CROSSCOMPILE",
               "set_by" => "nerves",
               "value" => [%{"root" => "NERVES_TOOLCHAIN"}, "/bin/aarch64-nerves-linux-gnu"]
             },
             %{
               "kind" => "env",
               "name" => "FX_BOARD_DEV",
               "set_by" => "build",
               "inputs" => "recorded",
               "value" => rec({:ok, "normal"})
             },
             %{"kind" => "mix_target", "value" => "rpi4"}
           ]

    assert %{app: "fx_board", path: ["default_backend"], value: rec(:error)} in v.compile_env
    assert Compatibility.CompileInputs.validate(v.compile_inputs) == {:ok, v.compile_inputs}
    assert v.observations["native_build"] != []
    refute Enum.any?(v.compile_inputs, &(&1["name"] == "PATH"))
  end

  test "the host judge still refuses the same trace", ctx do
    assert %{status: :skip} = TracerFixtures.judge(ctx.proj, "fx_board", ctx.traced, @apps)
  end

  test "any other host read in the package's compile records nothing", ctx do
    assert %{
             status: :skip,
             compile_inputs: nil,
             reason: "compile-time host read: os:version/0" <> _
           } =
             target_verdict(ctx, "fx_board_os")
  end

  test "a module the package names like the tool's is not the tool's", ctx do
    assert %{status: :skip, compile_inputs: nil} = target_verdict(ctx, "fx_board_sneaky")
  end

  test "the package's own code reading the host through the tool records nothing", ctx do
    for app <- ["fx_board_tool_lib", "fx_board_tool_alias"] do
      assert %{status: :skip, compile_inputs: nil} = v = target_verdict(ctx, app)
      assert v.reason =~ "ElixirMake.Compiler", app
    end
  end

  test "a write the package's fun makes from the tool's frame is the package's, not the tool's",
       ctx do
    assert %{status: :skip, compile_inputs: nil} = v = target_verdict(ctx, "fx_board_make_env")
    assert v.reason == "compile-time write from the native build tool's frame: os:putenv/2"
  end

  # An integrity refusal stands wherever it fell, so this one gets a trace
  # of its own. `Process.info/1` is no BIF: the fun's tail call to it leaves
  # the tool's frame first when it calls `:erlang.process_info/1`.
  describe "the tracer's integrity through the tool's frame" do
    setup do
      root =
        Path.join(
          System.tmp_dir!(),
          "ncc-fixtures-target-integrity-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf(root) end)
      apps = ["elixir_make", "fx_board_probe"]

      deps = %{
        "elixir_make" => @tool,
        "fx_board_probe" => make_env_board("fx_board_probe", "fn -> Process.info(self()) end")
      }

      proj = TracerFixtures.project(Path.join(root, "p"), apps, deps)

      traced =
        TracerFixtures.trace(proj, apps,
          native: apps,
          extra_env: [
            {"MIX_TARGET", "rpi4"},
            {"CROSSCOMPILE", @toolchain <> "/bin/aarch64-nerves-linux-gnu"},
            {"NERVES_TOOLCHAIN", @toolchain}
          ]
        )

      %{proj: proj, traced: traced, apps: apps}
    end

    test "is never the tool's own activity", ctx do
      v =
        TracerFixtures.judge(ctx.proj, "fx_board_probe", ctx.traced, ctx.apps,
          target: "rpi4",
          roots: [{"NERVES_TOOLCHAIN", @toolchain}]
        )

      assert %{status: :skip, compile_inputs: nil} = v
      assert v.reason =~ "process_info"
    end
  end

  # Judge revision 35: circuits_uart 1.7.0's own mix.exs reads, built for a
  # target, in a trace of their own. `{:win32, _} -> ...; _ -> ...` reaches
  # the family alone; file_system's `{:unix, :darwin}` reaches the name.
  describe "the package's mix.exs matching :os.type() for make_executable" do
    setup do
      root =
        Path.join(
          System.tmp_dir!(),
          "ncc-fixtures-target-os-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf(root) end)
      apps = ["elixir_make", "fx_board_osfam", "fx_board_osname"]

      deps = %{
        "elixir_make" => @tool,
        "fx_board_osfam" => os_board("fx_board_osfam", "{:win32, _}"),
        "fx_board_osname" => os_board("fx_board_osname", "{:unix, :darwin}")
      }

      proj = TracerFixtures.project(Path.join(root, "p"), apps, deps)
      home = Path.join(root, "hex")
      releases = Map.new(apps, &release(home, proj, &1))

      traced =
        TracerFixtures.trace(proj, apps,
          native: apps,
          extra_env: [
            {"MIX_TARGET", "rpi4"},
            {"CROSSCOMPILE", @toolchain <> "/bin/aarch64-nerves-linux-gnu"},
            {"NERVES_TOOLCHAIN", @toolchain}
          ]
        )

      %{proj: proj, traced: traced, apps: apps, hex: [releases: releases, hex_home: home]}
    end

    defp os_verdict(ctx, app) do
      TracerFixtures.judge(
        ctx.proj,
        app,
        ctx.traced,
        ctx.apps,
        [target: "rpi4", roots: [{"NERVES_TOOLCHAIN", @toolchain}]] ++ ctx.hex
      )
    end

    defp os_items(v), do: Enum.filter(v.compile_inputs, &(&1["kind"] == "os_type"))

    test "a case on {:win32, _} and _ records the family alone", ctx do
      v = os_verdict(ctx, "fx_board_osfam")
      assert %{status: :pass} = v, inspect(v.observations, pretty: true)
      {family, _name} = :os.type()
      assert os_items(v) == [%{"kind" => "os_type", "family" => Atom.to_string(family)}]
      assert %{"kind" => "mix_target", "value" => "rpi4"} in v.compile_inputs
      assert Compatibility.CompileInputs.validate(v.compile_inputs) == {:ok, v.compile_inputs}

      for read <- v.observations["os_type_reads"] do
        assert read["owner"] == "fx_board_osfam", inspect(read)
        assert Path.basename(read["file"]) == "mix.exs", inspect(read)
        assert read["scope"] in ["family", "covered"], inspect(read)
      end
    end

    test "a case on {:unix, :darwin} records the whole OS type", ctx do
      v = os_verdict(ctx, "fx_board_osname")
      assert %{status: :pass} = v, inspect(v.observations, pretty: true)
      {family, name} = :os.type()

      assert os_items(v) == [
               %{
                 "kind" => "os_type",
                 "family" => Atom.to_string(family),
                 "name" => Atom.to_string(name)
               }
             ]
    end
  end

  # A board whose project/0 sets `make_executable` from `:os.type()`, as
  # circuits_uart 1.7.0 does: `pattern -> "mingw32-make"; _ -> :default`.
  defp os_board(app, pattern) do
    %{files: files, mix_exs: mix_exs} = board(app)

    mix_exs =
      mix_exs
      |> String.replace(
        "compilers: [",
        "make_executable: make_executable(),\n          compilers: ["
      )
      |> String.replace("  defp set_make_env(_args) do", """
        defp make_executable do
          case :os.type() do
            #{pattern} -> "mingw32-make"
            _ -> :default
          end
        end

        defp set_make_env(_args) do\
      """)

    %{files: files, mix_exs: mix_exs, deps: ["elixir_make"]}
  end

  test "a tool the tracer did not pattern sets nothing apart", ctx do
    natives = @apps -- ["elixir_make"]

    assert %{status: :skip, compile_inputs: nil} =
             TracerFixtures.judge(ctx.proj, "fx_board", ctx.traced, natives,
               target: "rpi4",
               roots: [{"NERVES_TOOLCHAIN", @toolchain}]
             )
  end

  # `make` is no traced process, and the tool's own activity is set apart:
  # what the native build wrote, from inputs nobody records, is in both
  # builds alike, so binding the published beams to the trace's cannot
  # tell. Nothing it generated may reach the package's beams.
  test "a source the native build generated and the package compiled records nothing", ctx do
    assert %{status: :skip, compile_inputs: nil} = v = target_verdict(ctx, "fx_board_gen")
    assert v.reason =~ "fx_board_gen"
  end

  test "a module the native build put in the package's ebin records nothing", ctx do
    assert %{status: :skip, compile_inputs: nil} = v = target_verdict(ctx, "fx_board_beam")
    assert v.reason =~ "fx_board_beam_gen"
  end

  test "a file the native build put in the package's ebin is no beam of its own compile", ctx do
    assert %{status: :skip, compile_inputs: nil} = v = target_verdict(ctx, "fx_board_data")
    assert v.reason =~ "mode.txt"
  end

  test "a file a dependency's native build put in its ebin is no input it recorded", ctx do
    assert %{status: :skip, compile_inputs: nil} = v = target_verdict(ctx, "fx_board_dep_data")
    assert v.reason =~ "mode.txt"
  end

  test "a natively built tree no verified tarball vouches for records nothing", ctx do
    assert %{status: :skip, compile_inputs: nil} =
             v = target_verdict(ctx, "fx_board", releases: %{})

    assert v.reason =~ "source tree is not its verified tarball's"
    # Stream S17: no locked release to name.
    assert v.native_causes == nil
  end

  # Stream S17: a refusal by a dependency's source tree alone names the
  # release, from the run's lock.
  test "a dependency whose native build wrote into its source tree is the refusal's cause",
       ctx do
    assert %{status: :skip, compile_inputs: nil} = v = target_verdict(ctx, "fx_board_dep_tree")

    assert v.reason ==
             "natively built dependency's source tree is not its verified tarball's: fx_dep_tree"

    assert v.native_causes == [%{app: "fx_dep_tree", version: "0.1.0"}]
  end

  test "a tree refusal with a foreign beam in the package's ebin, or another refusal, names none",
       ctx do
    assert %{status: :skip} = v = target_verdict(ctx, "fx_board_beam_dep_tree")
    assert v.reason =~ "source tree is not its verified tarball's: fx_dep_tree"
    assert v.native_causes == nil

    for app <- ["fx_board_os", "fx_board_dep_data"] do
      assert %{status: :skip, native_causes: nil} = target_verdict(ctx, app)
    end

    assert %{status: :pass, native_causes: nil} = target_verdict(ctx, "fx_board")
  end

  # Review T3: an earlier refusal is the reason, whatever the trees are.
  test "a host read with a dependency's dirty tree in the closure names no causes", ctx do
    assert %{status: :skip} = v = target_verdict(ctx, "fx_board_os_dep_tree")
    refute v.reason =~ "source tree is not its verified tarball's"

    assert "natively built dependency's source tree is not its verified tarball's: fx_dep_tree" in v.refusal_texts

    assert v.native_causes == nil
  end

  # Review T2: the package's own tree is no dependency's release.
  test "a package whose own native build wrote into its source tree names no causes", ctx do
    assert %{status: :skip} = v = target_verdict(ctx, "fx_board_tree")

    assert v.reason ==
             "natively built dependency's source tree is not its verified tarball's: fx_board_tree"

    assert v.native_causes == nil
  end

  test "without the Nerves roots the toolchain path is the builder's own", ctx do
    v = target_verdict(ctx, "fx_board", roots: [])
    assert %{status: :pass} = v
    assert %{"set_by" => "host"} = Enum.find(v.compile_inputs, &(&1["name"] == "CROSSCOMPILE"))
  end
end
