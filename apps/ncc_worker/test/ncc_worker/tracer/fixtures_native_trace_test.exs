defmodule NccWorker.Tracer.FixturesNativeTraceTest do
  # Design S24 A2 under the real tracer: packages under test that ship
  # native sources (`c_src`), so the trace's native list holds them, whose
  # compile may or may not run a native step. `native_clean` holds only
  # when the trace shows none could have run unrecorded. The native branch
  # of each is gated on `{:unix, :sunos}`, which no test host takes. Starts
  # real `elixir` VMs (the :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.Portability.Trees
  alias NccWorker.{BuildSelection, TracerFixtures}

  @moduletag timeout: 900_000

  # A mix.exs whose compile runs `alias_body` as its first compiler, the
  # shape of file_system's `compile.file_system` alias. `extra` is more
  # `project/0` keys, `defs` more functions.
  defp mix_exs(app, alias_body, extra \\ "", defs \\ "") do
    """
    defmodule #{Macro.camelize(app)}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{app},
          version: "0.1.0",
          deps: [],
          compilers: [:#{app} | Mix.compilers()],
          aliases: ["compile.#{app}": &native/1]#{extra}
        ]
      end

      def application, do: [extra_applications: [:logger]]

      defp native(_args) do
    #{alias_body}
      end
    #{defs}
    end
    """
  end

  @sunos """
      case :os.type() do
        {:unix, :sunos} -> System.cmd("true", [])
        _ -> :ok
      end
  """

  defp c_pkg(app, mix_exs, lib \\ nil) do
    lib = lib || "defmodule #{Macro.camelize(app)} do\n  def x, do: 1\nend\n"

    %{
      mix_exs: mix_exs,
      files: %{"lib/#{app}.ex" => lib, "c_src/#{app}.c" => "int x(void) { return 1; }\n"}
    }
  end

  defp deps do
    %{
      # 1: the branch is not taken: no native step ran.
      "fx_nc_clean" => c_pkg("fx_nc_clean", mix_exs("fx_nc_clean", @sunos)),
      # 2: a program runs on every OS.
      "fx_nc_cmd" => c_pkg("fx_nc_cmd", mix_exs("fx_nc_cmd", ~s|    System.cmd("true", [])|)),
      # 3: xla's shape, a compiler chosen by an environment variable.
      "fx_nc_env" =>
        c_pkg("fx_nc_env", """
        defmodule FxNcEnv.MixProject do
          use Mix.Project

          def project do
            [
              app: :fx_nc_env,
              version: "0.1.0",
              deps: [],
              compilers:
                Mix.compilers() ++
                  if(System.get_env("FIXTURE_BUILD") in ~w(1 true), do: [:fixture_native], else: []),
              aliases: ["compile.fixture_native": &native/1]
            ]
          end

          def application, do: [extra_applications: [:logger]]

          defp native(_args) do
            System.cmd("true", [])
            :ok
          end
        end
        """),
      # 4: its compile writes into its own source dir.
      "fx_nc_write" =>
        c_pkg(
          "fx_nc_write",
          mix_exs("fx_nc_write", ~s|    File.write!("c_src/generated.h", "#define X 1\\n")|)
        ),
      # 5 (I4): a native step gated on a build path, which names the target.
      "fx_nc_bpath" =>
        c_pkg(
          "fx_nc_bpath",
          mix_exs("fx_nc_bpath", """
              if Path.basename(Mix.Project.build_path()) == "rpi4_prod",
                do: System.cmd("true", []),
                else: :ok
          """)
        ),
      "fx_nc_apath" =>
        c_pkg(
          "fx_nc_apath",
          mix_exs(
            "fx_nc_apath",
            """
                alias Mix.Project, as: Proj
                if String.contains?(Proj.app_path(), "rpi4"), do: System.cmd("true", []), else: :ok
            """
          )
        ),
      "fx_nc_mpath" =>
        c_pkg(
          "fx_nc_mpath",
          mix_exs("fx_nc_mpath", """
              if String.contains?(Mix.Project.manifest_path(), "rpi4"),
                do: System.cmd("true", []),
                else: :ok
          """)
        ),
      # Fix round 1 (B2), review attacks: the build path reached without a
      # build-path call of the package's own. (a) its own config
      # (`deps_app_path`), (b) `deps_config/0` (`deps_build_path`), (c) a
      # closure dependency's mix.exs helper, called from its own alias.
      "fx_nc_config" =>
        c_pkg(
          "fx_nc_config",
          mix_exs("fx_nc_config", """
              if String.contains?(Mix.Project.config()[:deps_app_path] || "", "rpi4"),
                do: System.cmd("true", []),
                else: :ok
          """)
        ),
      "fx_nc_depscfg" =>
        c_pkg(
          "fx_nc_depscfg",
          mix_exs("fx_nc_depscfg", """
              if String.contains?(Mix.Project.deps_config()[:deps_build_path] || "", "rpi4"),
                do: System.cmd("true", []),
                else: :ok
          """)
        ),
      "fx_nc_viahelper" =>
        c_pkg(
          "fx_nc_viahelper",
          "fx_nc_viahelper"
          |> mix_exs("""
              if String.contains?(FxNcHelperMx.MixProject.bp(), "rpi4"),
                do: System.cmd("true", []),
                else: :ok
          """)
          |> String.replace(
            "deps: [],",
            ~s|deps: [{:fx_nc_helper_mx, path: "../fx_nc_helper_mx"}],|
          )
        ),
      "fx_nc_helper_mx" => %{
        mix_exs: """
        defmodule FxNcHelperMx.MixProject do
          use Mix.Project
          def project, do: [app: :fx_nc_helper_mx, version: "0.1.0", deps: []]
          def application, do: [extra_applications: [:logger]]
          def bp, do: String.trim(Mix.Project.build_path())
        end
        """,
        files: %{"lib/fx_nc_helper_mx.ex" => "defmodule FxNcHelperMx do\n  def x, do: 1\nend\n"}
      },
      # Fix round 2, review attacks R1-B1 and R1-B2 (Fable): what the trace
      # does not see. (A) an unpatterned Mix function named at run time,
      # (B) a helper's mix.exs stashing the build path at deps loading.
      # General A2 is parked: neither is a reviewed release, so neither is
      # ever native_clean.
      "fx_r1_peek" =>
        c_pkg(
          "fx_r1_peek",
          mix_exs("fx_r1_peek", """
              cfg = apply(Module.concat(["Mix", "ProjectStack"]), :peek, [])[:config]
              path = Keyword.get(cfg, String.to_atom("deps_app" <> "_path")) || ""
              if String.contains?(path, "rpi4"), do: System.cmd("true", []), else: :ok
          """)
        ),
      "fx_r1_stash" =>
        c_pkg(
          "fx_r1_stash",
          "fx_r1_stash"
          |> mix_exs("""
              if String.contains?(:persistent_term.get(:fx_r1_bp, ""), "rpi4"),
                do: System.cmd("true", []),
                else: :ok
          """)
          |> String.replace("deps: [],", ~s|deps: [{:fx_r1_helper, path: "../fx_r1_helper"}],|)
        ),
      "fx_r1_helper" => %{
        mix_exs: """
        defmodule FxR1Helper.MixProject do
          use Mix.Project
          def project do
            :persistent_term.put(:fx_r1_bp, String.trim(Mix.Project.build_path()))
            [app: :fx_r1_helper, version: "0.1.0", deps: []]
          end
          def application, do: [extra_applications: [:logger]]
        end
        """,
        files: %{"lib/fx_r1_helper.ex" => "defmodule FxR1Helper do\n  def x, do: 1\nend\n"}
      }
    }
  end

  # 6: a beam in its ebin compiled from a file outside its tree. Its own
  # project: its nested compile would count against every package compiled
  # after it (fix round 2, R1-I1).
  defp gen_dep do
    %{
      "fx_nc_gen" =>
        c_pkg("fx_nc_gen", mix_exs("fx_nc_gen", "    :ok"), """
        defmodule FxNcGen do
          [{mod, beam}] =
            Code.compile_string(
              "defmodule FxNcGen.Gen do\\n  def x, do: 1\\nend\\n",
              "/nonexistent/fx_nc_gen/gen.ex"
            )

          File.write!(
            Path.join([__DIR__, "../../../_build/host/lib/fx_nc_gen/ebin", "\#{mod}.beam"]),
            beam
          )

          def x, do: 1
        end
        """)
    }
  end

  defp packages, do: Map.keys(deps())

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-native-trace-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    home = Path.join(root, "hex")
    proj = TracerFixtures.project(Path.join(root, "p"), packages(), deps())
    {releases, tarballs} = releases(proj, home, packages())
    # Right after `deps.get`, before the compile, the packages kept.
    trees = Trees.snapshot(proj, releases, home, packages(), keep: packages())
    traced = TracerFixtures.trace(proj, packages(), native: packages())

    opts = [
      releases: releases,
      hex_home: home,
      trees: trees,
      makefile_rule2: true,
      native_side: true
    ]

    %{proj: proj, root: root, traced: traced, opts: opts, tarballs: tarballs, home: home}
  end

  # Each package's Hex release: its files as the fixture wrote them, built
  # with mix.
  defp releases(proj, home, apps) do
    for app <- apps, reduce: {%{}, %{}} do
      {releases, tarballs} ->
        dir = Path.join([proj, "deps", app])

        files =
          for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
              File.regular?(path),
              rel = Path.relative_to(path, dir),
              rel not in ["hex_metadata.config"],
              do: rel

        contents = Map.new(files, &{&1, File.read!(Path.join(dir, &1))})

        {^app, release} =
          TracerFixtures.hex_release(home, app, files, contents, [{"build_tools", ["mix"]}])

        tar = Path.join(home, "packages/hexpm/#{app}-0.1.0.tar")
        {Map.put(releases, app, release), Map.put(tarballs, app, File.read!(tar))}
    end
  end

  # Fix round 2 (ruling): only a reviewed release is cleared. Each fixture
  # package is judged here as if it were one (`judge/5`'s `reviewed_native:`,
  # its own release and closure), so the trace's conditions stay tested;
  # `shipped/3` judges with the shipped reviews, which name none of them.
  defp verdict(ctx, app, opts \\ []) do
    opts = Keyword.put_new(opts, :reviewed_native, review(ctx, app))
    TracerFixtures.judge(ctx.proj, app, ctx.traced, packages(), ctx.opts ++ opts)
  end

  defp shipped(ctx, app),
    do: TracerFixtures.judge(ctx.proj, app, ctx.traced, packages(), ctx.opts)

  @children %{"fx_nc_viahelper" => ["fx_nc_helper_mx"], "fx_r1_stash" => ["fx_r1_helper"]}

  defp review(ctx, app) do
    release = ctx.opts[:releases][app]

    %{
      app => %{
        deps: Map.get(@children, app, []),
        releases: [
          %{
            version: release.version,
            checksum: release.checksum,
            module: "Elixir.#{Macro.camelize(app)}.MixProject"
          }
        ]
      }
    }
  end

  defp stat(v), do: v.observations["trace_stats"]["native_clean"]

  {family, name} = :os.type()

  @os_full %{
    "kind" => "os_type",
    "family" => Atom.to_string(family),
    "name" => Atom.to_string(name)
  }

  test "the traced compile completed", ctx do
    assert {:ok, 0} = ctx.traced.result, ctx.traced.log
  end

  test "1: a branch not taken leaves the trace native_clean, with the OS type recorded", ctx do
    v = verdict(ctx, "fx_nc_clean")
    assert %{status: :pass, native_clean: true} = v, inspect({v.reason, v.observations})
    assert stat(v) == "yes"
    assert v.compile_inputs == [@os_full]
    assert v.manager == "mix"
  end

  test "2: a program the package runs refuses with the trace's reason", ctx do
    v = verdict(ctx, "fx_nc_cmd")
    assert %{status: :skip, native_clean: false} = v
    # `System.cmd/2` looks the program up first: a `programs` refusal.
    assert v.reason =~ ~r/^compile-time host read.*os:find_executable/, v.reason
    assert stat(v) == "no: not a pass"
  end

  test "3: a compiler chosen by an unset variable passes with that input", ctx do
    v = verdict(ctx, "fx_nc_env")
    assert %{status: :pass, native_clean: true} = v, inspect({v.reason, v.observations})

    assert Enum.any?(
             v.compile_inputs,
             &match?(%{"kind" => "env", "name" => "FIXTURE_BUILD"}, &1)
           ),
           inspect(v.compile_inputs)
  end

  test "4: a write into its own source dir is never native_clean", ctx do
    v = verdict(ctx, "fx_nc_write")
    assert %{native_clean: false} = v
    assert stat(v) =~ "no: "
  end

  test "5: a build-path read of the package's own makes it not native_clean", ctx do
    for {app, mfa} <- [
          {"fx_nc_bpath", "Mix.Project.build_path/0"},
          {"fx_nc_apath", "Mix.Project.app_path/0"},
          {"fx_nc_mpath", "Mix.Project.manifest_path/0"}
        ] do
      v = verdict(ctx, app)
      assert %{status: :pass, native_clean: false} = v, inspect({app, v.reason})
      assert stat(v) == "no: build path read", app

      assert Enum.any?(v.observations["mix_project_paths"], &(&1["mfa"] == mfa)),
             inspect({app, v.observations["mix_project_paths"]})
    end
  end

  test "fix round 1 (B2): the build path through config, deps_config or a helper is not clean",
       ctx do
    for app <- ~w(fx_nc_config fx_nc_depscfg fx_nc_viahelper) do
      v = verdict(ctx, app)
      assert %{status: :pass, native_clean: false} = v, inspect({app, v.reason})
      assert stat(v) == "no: build path read", inspect({app, stat(v)})
    end
  end

  test "6: a beam compiled from a file outside the package's tree", %{root: root} do
    home = Path.join(root, "gen-hex")
    proj = TracerFixtures.project(Path.join(root, "gen"), ["fx_nc_gen"], gen_dep())
    {releases, _tarballs} = releases(proj, home, ["fx_nc_gen"])
    trees = Trees.snapshot(proj, releases, home, ["fx_nc_gen"], keep: ["fx_nc_gen"])
    traced = TracerFixtures.trace(proj, ["fx_nc_gen"], native: ["fx_nc_gen"])
    assert {:ok, 0} = traced.result, traced.log

    opts = [
      releases: releases,
      hex_home: home,
      trees: trees,
      makefile_rule2: true,
      native_side: true,
      reviewed_native: review(%{opts: [releases: releases]}, "fx_nc_gen")
    ]

    v = TracerFixtures.judge(proj, "fx_nc_gen", traced, ["fx_nc_gen"], opts)
    assert %{native_clean: false} = v, inspect({v.reason, v.observations["problems"]})

    # Its nested compile is in its own window too, which comes first.
    if v.status == :pass,
      do:
        assert(
          stat(v) in [
            "no: package code changed Mix or the compiler, compiled, loaded or left code to run before its window closed",
            "no: beam not compiled from the package's own sources"
          ]
        )
  end

  # FIXTURE_BUILD=1: the compiler that runs a program is chosen, and refuses.
  test "3: the same package with the variable set refuses", %{root: root} do
    proj =
      TracerFixtures.project(
        Path.join(root, "env1"),
        ["fx_nc_env"],
        Map.take(deps(), ["fx_nc_env"])
      )

    traced =
      TracerFixtures.trace(proj, ["fx_nc_env"],
        native: ["fx_nc_env"],
        extra_env: [{"FIXTURE_BUILD", "1"}]
      )

    v =
      TracerFixtures.judge(proj, "fx_nc_env", traced, ["fx_nc_env"],
        makefile_rule2: true,
        native_side: true
      )

    assert %{status: :skip, native_clean: false} = v
    # `System.cmd/2` looks the program up first: a `programs` refusal.
    assert v.reason =~ ~r/^compile-time host read.*os:find_executable/, v.reason
  end

  test "the static rule passes a native_clean package only with the trace's word", ctx do
    v = verdict(ctx, "fx_nc_clean")
    scan = BeamScanner.analyze(Path.join(ctx.proj, "_build/host/lib/fx_nc_clean"))

    opts = [
      tarball: {:binary, ctx.tarballs["fx_nc_clean"]},
      makefile_rule2: true,
      manager: v.manager
    ]

    native = {:skip, "reads the target or ships native code"}
    assert BuildSelection.static_rules(ctx.proj, "fx_nc_clean", scan, opts) == native

    reviewed = opts ++ [native_clean: true, reviewed_native: review(ctx, "fx_nc_clean")]
    assert BuildSelection.static_rules(ctx.proj, "fx_nc_clean", scan, reviewed) == :ok

    # The shipped reviews name no fixture package: as on main.
    assert BuildSelection.static_rules(
             ctx.proj,
             "fx_nc_clean",
             scan,
             opts ++ [native_clean: true]
           ) ==
             native
  end

  # Fix round 2 (ruling): with the shipped reviews no fixture package is a
  # reviewed release, a clean one included, and the static rule keeps its
  # native heuristics.
  test "an unreviewed package is never native_clean, however clean its trace", ctx do
    for app <- ~w(fx_nc_clean fx_nc_env fx_r1_peek fx_r1_stash) do
      v = shipped(ctx, app)
      assert %{status: :pass, native_clean: false} = v, inspect({app, v.reason})
      assert stat(v) == "no: not a reviewed release", app
    end
  end

  # The two review attacks the trace does not see, as must-refuse static
  # results on the shipped reviews.
  test "review attacks R1-B1 and R1-B2 keep their native heuristics", ctx do
    for app <- ~w(fx_r1_peek fx_r1_stash) do
      v = shipped(ctx, app)
      scan = BeamScanner.analyze(Path.join(ctx.proj, "_build/host/lib/#{app}"))

      static =
        BuildSelection.static_rules(ctx.proj, app, scan,
          tarball: {:binary, ctx.tarballs[app]},
          makefile_rule2: true,
          native_side: true,
          manager: v.manager,
          native_clean: v.status == :pass and v[:native_clean] == true
        )

      assert static == {:skip, "reads the target or ships native code"}, app
    end
  end
end
