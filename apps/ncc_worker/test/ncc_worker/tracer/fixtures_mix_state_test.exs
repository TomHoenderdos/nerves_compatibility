defmodule NccWorker.Tracer.FixturesMixStateTest do
  # Real traced compiles (the :real_vm group) of packages that read Mix state
  # through a module name the static target grep cannot see.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.TracerFixtures

  import NccWorker.TracerFixtures, only: [lib: 2, lib: 3, mix_exs: 2]

  @moduletag timeout: 600_000

  @deps %{
    "fx_dyn_target" =>
      lib("fx_dyn_target", """
      defmodule FxDynTarget do
        @t Module.concat(["Mi" <> "x"]).target()
        def t, do: @t
      end
      """),
    # app_path/1 returns `deps_app_path` before it reads anything else, on
    # every Elixir version (build_path/1 reads MIX_BUILD_PATH on some).
    "fx_app_path" =>
      lib("fx_app_path", """
      defmodule FxAppPath do
        @p Mix.Project.app_path(deps_app_path: "/x")
        def p, do: @p
      end
      """),
    # `@file "mix.exs"` makes a lib/ function's frame name the mix.exs; the
    # call is not a tail call, so that frame is on the stack.
    "fx_forged_file" =>
      lib("fx_forged_file", """
      defmodule FxForgedFile.Reader do
        @file "mix.exs"
        def t, do: elem({Module.concat(["Mi" <> "x"]).target()}, 0)
      end

      defmodule FxForgedFile do
        @t FxForgedFile.Reader.t()
        def t, do: @t
      end
      """),
    # The same, from a module named as the project module Mix pushed,
    # redefined in memory under the real mix.exs's path (the dependency's
    # compile runs in its directory).
    "fx_forged_project" =>
      lib("fx_forged_project", ~S'''
      defmodule FxForgedProject do
        :code.purge(FxForgedProject.MixProject)
        :code.delete(FxForgedProject.MixProject)
        :code.purge(FxForgedProject.MixProject)

        Code.compile_string("""
        defmodule FxForgedProject.MixProject do
          def project, do: [app: :fx_forged_project, version: "0.1.0", deps: []]
          def application, do: [extra_applications: [:logger]]
          def t, do: elem({Module.concat(["Mi" <> "x"]).target()}, 0)
        end
        """, Path.expand("mix.exs"))

        @t FxForgedProject.MixProject.t()
        def t, do: @t
      end
      '''),
    "fx_state_get" =>
      lib("fx_state_get", """
      defmodule FxStateGet do
        @t Module.concat(["Mix", "State"]).get(:target, :host)
        def t, do: @t
      end
      """),
    "fx_ets_lookup" =>
      lib("fx_ets_lookup", """
      defmodule FxEtsLookup do
        @t :ets.lookup(Mix.State, :target)
        def t, do: @t
      end
      """),
    # A package task whose run/1 tail-calls the read, run from another
    # package's module body: the value reaches package code.
    "fx_taskdef" =>
      lib("fx_taskdef", """
      defmodule Mix.Tasks.FxTask do
        use Mix.Task
        def run(_), do: Module.concat(["Mi" <> "x"]).target()
      end
      """),
    "fx_taskuse" =>
      lib(
        "fx_taskuse",
        """
        defmodule FxTaskuse do
          @t Mix.Task.run("fx_task")
          def t, do: @t
        end
        """,
        %{deps: ["fx_taskdef"]}
      ),
    # Round 2: a dependency's mix.exs function called from its lib/ code
    # launders the read through the file the exemption used to trust.
    "fx_launder_mixexs" =>
      lib(
        "fx_launder_mixexs",
        """
        defmodule FxLaunderMixexs do
          @t FxLaunderMixexs.MixProject.t()
          def t, do: @t
        end
        """,
        %{
          mix_exs: """
          defmodule FxLaunderMixexs.MixProject do
            use Mix.Project
            def project, do: [app: :fx_launder_mixexs, version: "0.1.0", deps: []]
            def application, do: [extra_applications: [:logger]]
            def t, do: elem({Module.concat(["Mi" <> "x"]).target()}, 0)
          end
          """
        }
      ),
    # A literal Mix.target() in mix.exs, as Nerves projects write it: the
    # static scan (BuildCache.reads_target?/1) already makes it native.
    "fx_mixexs_literal" =>
      lib("fx_mixexs_literal", "defmodule FxMixexsLiteral do\nend\n", %{
        mix_exs: mix_exs("fx_mixexs_literal", ~s|, description: to_string(Mix.target())|)
      }),
    # Mix's fun-calling helpers on top of a tail-called read.
    "fx_recur" =>
      lib("fx_recur", """
      defmodule FxRecur do
        @t Mix.ProjectStack.recur(fn -> Module.concat(["Mi" <> "x"]).target() end)
        def t, do: @t
      end
      """),
    "fx_recur_static" =>
      lib("fx_recur_static", """
      defmodule FxRecurStatic do
        @t Mix.ProjectStack.recur(&Mix.target/0)
        def t, do: @t
      end
      """),
    # lib/2's `files:` would replace the source, so both are given here.
    "fx_inproject" => %{
      files: %{
        "lib/fx_inproject.ex" => """
        defmodule FxInproject do
          @t Mix.Project.in_project(:fx_sub, Path.expand("sub"), fn _ ->
               Module.concat(["Mi" <> "x"]).target()
             end)
          def t, do: @t
        end
        """,
        "sub/mix.exs" =>
          "defmodule FxSub.MixProject do\n  use Mix.Project\n" <>
            "  def project, do: [app: :fx_sub, version: \"0.1.0\"]\nend\n"
      }
    },
    # The table by its id, not its name.
    "fx_ets_whereis" =>
      lib("fx_ets_whereis", """
      defmodule FxEtsWhereis do
        @t :ets.lookup(:ets.whereis(Mix.State), :target)
        def t, do: @t
      end
      """),
    # Design S24 I4: manifest_path/0 and consolidation_path/0 reach the
    # build path from a Mix frame, so they are patterned themselves.
    "fx_manifest_path" =>
      lib("fx_manifest_path", """
      defmodule FxManifestPath do
        @p Path.basename(Mix.Project.manifest_path())
        def p, do: @p
      end
      """),
    "fx_consolidation_path" =>
      lib("fx_consolidation_path", """
      defmodule FxConsolidationPath do
        @p Path.basename(Mix.Project.consolidation_path())
        def p, do: @p
      end
      """),
    # S24 round 3: the table's whole content, by name or by id, holds the
    # target; a write by id is a Mix state write however the id was got.
    "fx_ets_tab2list" =>
      lib("fx_ets_tab2list", """
      defmodule FxEtsTab2list do
        @t Keyword.get(:ets.tab2list(Mix.State), :target)
        def t, do: @t
      end
      """),
    "fx_ets_select_tid" =>
      lib("fx_ets_select_tid", """
      defmodule FxEtsSelectTid do
        @t :ets.select(:ets.whereis(Mix.State), [{{:target, :"$1"}, [], [:"$1"]}])
        def t, do: @t
      end
      """),
    "fx_ets_fold_tid" =>
      lib("fx_ets_fold_tid", """
      defmodule FxEtsFoldTid do
        {:id, tid} = List.keyfind(:ets.info(Mix.State), :id, 0)
        @t :ets.foldl(fn {:target, t}, _ -> t; _, acc -> acc end, nil, tid)
        def t, do: @t
      end
      """),
    "fx_ets_write_tid" =>
      lib("fx_ets_write_tid", """
      defmodule FxEtsWriteTid do
        tid = :ets.whereis(Mix.State)
        true = :ets.insert(tid, {:fx_ncc_round3, 1})
        def x, do: 1
      end
      """),
    "fx_plain_ms" => lib("fx_plain_ms", "defmodule FxPlainMs do\n  def x, do: 1\nend\n"),
    "fx_project_version" =>
      lib("fx_project_version", """
      defmodule FxProjectVersion do
        @v Mix.Project.config()[:version]
        def v, do: @v
      end
      """),
    "fx_mixexs_target" =>
      lib("fx_mixexs_target", "defmodule FxMixexsTarget do\nend\n", %{
        mix_exs:
          mix_exs(
            "fx_mixexs_target",
            ~s|, description: to_string(Module.concat(["Mi" <> "x"]).target())|
          )
      })
  }

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-mix-state-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    proj = TracerFixtures.project(root, Map.keys(@deps), @deps)
    %{proj: proj, traced: TracerFixtures.trace(proj, Map.keys(@deps))}
  end

  defp verdict(ctx, app), do: TracerFixtures.judge(ctx.proj, app, ctx.traced)

  test "the traced compile completed", ctx do
    assert {:ok, 0} = ctx.traced.result, ctx.traced.log
  end

  test "a dynamic Mix.target read in a module body refuses", ctx do
    assert %{status: :skip, reason: "compile-time host read: Mix.target/0" <> _} =
             verdict(ctx, "fx_dyn_target")
  end

  # Observed only; the verdict is not asserted: what else a path function
  # reads (MIX_BUILD_PATH) depends on the Elixir version.
  test "Mix.Project.app_path is observed, never refused by mix_state", ctx do
    %{observations: obs} = verdict(ctx, "fx_app_path")

    assert Enum.any?(
             obs["mix_project_paths"],
             &(&1["owner"] == "fx_app_path" and &1["mfa"] == "Mix.Project.app_path/1")
           ),
           inspect(obs["mix_project_paths"])

    refute Enum.any?(obs["refusals"], &String.contains?(&1["reason"], "Mix.")),
           inspect(obs["refusals"])
  end

  # S24 fix round 1 (B2): observed (the config a dependency compiles under
  # holds its build paths), never refused.
  test "a package's Mix.Project.config/0 read is observed and refuses nothing", ctx do
    assert %{status: :pass, observations: obs} = verdict(ctx, "fx_project_version")

    assert Enum.any?(
             obs["mix_project_paths"],
             &(&1["owner"] == "fx_project_version" and &1["mfa"] == "Mix.Project.config/0")
           ),
           inspect(obs["mix_project_paths"])
  end

  test "manifest_path/0 and consolidation_path/0 are observed as the package's", ctx do
    for {app, mfa} <- [
          {"fx_manifest_path", "Mix.Project.manifest_path/0"},
          {"fx_consolidation_path", "Mix.Project.consolidation_path/0"}
        ] do
      %{observations: obs} = verdict(ctx, app)

      assert Enum.any?(obs["mix_project_paths"], &(&1["owner"] == app and &1["mfa"] == mfa)),
             inspect({app, obs["mix_project_paths"]})
    end
  end

  # Mix's own calls to every path function, compiling any package, are
  # never written (`ncc_tracer_stack:made_by_mix_strict/2`).
  test "Mix's own compile of a plain package records no path read", ctx do
    %{status: :pass, observations: obs} = verdict(ctx, "fx_plain_ms")
    assert obs["mix_project_paths"] == [], inspect(obs["mix_project_paths"])
  end

  test "a lib/ frame naming mix.exs with @file refuses", ctx do
    for app <- ["fx_forged_file", "fx_forged_project"] do
      assert %{status: :skip, reason: "compile-time host read: Mix.target/0" <> _} =
               verdict(ctx, app),
             app
    end
  end

  test "Mix.State and its table read for the target refuse", ctx do
    assert %{status: :skip, reason: "compile-time host read: Mix.State.get/2" <> _} =
             verdict(ctx, "fx_state_get")

    assert %{status: :skip, reason: "compile-time host read: ets:lookup/2" <> _} =
             verdict(ctx, "fx_ets_lookup")
  end

  test "a package task's Mix.target read, run from a module body, refuses", ctx do
    assert %{status: :skip, reason: "compile-time host read: " <> reason} =
             verdict(ctx, "fx_taskuse")

    assert reason =~ ~r/^(Mix\.target\/0|Mix\.State\.get\/2) /
    assert %{status: :pass} = verdict(ctx, "fx_taskdef")
  end

  # Round 2 (ruled): no mix.exs exemption. A dynamic read there refuses; a
  # literal one is native by the static scan before the trace is judged.
  test "Mix.target in a dependency's mix.exs refuses, however it is reached", ctx do
    for app <- ["fx_mixexs_target", "fx_launder_mixexs", "fx_mixexs_literal"] do
      assert %{status: :skip, reason: "compile-time host read: Mix.target/0" <> _} =
               verdict(ctx, app),
             app
    end

    deps = Path.join(ctx.proj, "deps")
    refute NccWorker.BuildCache.dep_target_agnostic_rule2?(deps, "fx_mixexs_literal", "mix")
    assert NccWorker.BuildCache.dep_target_agnostic_rule2?(deps, "fx_project_version", "mix")
  end

  # in_project/4 also changes directory (refused on its own), so the target
  # read is looked for among the refusals, not only as the first reason.
  test "a read handed to Mix's fun-calling helpers refuses", ctx do
    for app <- ["fx_recur", "fx_recur_static", "fx_inproject"] do
      assert %{status: :skip, observations: %{"refusals" => refusals}} = verdict(ctx, app), app

      assert Enum.any?(
               refusals,
               &(&1["owner"] == app and
                   &1["reason"] =~
                     ~r/^compile-time host read: (Mix\.target\/0|Mix\.State\.get\/2) /)
             ),
             inspect({app, refusals})
    end
  end

  test "a lookup of Mix.State by its table id refuses", ctx do
    assert %{status: :skip, reason: "compile-time host read: ets:lookup/2" <> _} =
             verdict(ctx, "fx_ets_whereis")
  end

  test "a read of Mix's table whole, by name or by id, refuses as a target read", ctx do
    for {app, mfa} <- [
          {"fx_ets_tab2list", "ets:tab2list/1"},
          {"fx_ets_select_tid", "ets:select/2"},
          {"fx_ets_fold_tid", "ets:foldl/3"}
        ] do
      assert %{status: :skip, reason: "compile-time host read: " <> reason} = verdict(ctx, app),
             app

      assert String.starts_with?(reason, mfa <> " "), inspect({app, reason})
    end
  end

  # The id came from ets:whereis/1, itself recorded; the insert by the id is
  # recorded too, named as Mix's table (the head that names the id). Both
  # are observed, and refuse nothing by themselves.
  test "a write to Mix's table by its id is a Mix state write", ctx do
    assert %{status: :pass, observations: %{"mix_state_writes" => writes}} =
             verdict(ctx, "fx_ets_write_tid")

    assert Enum.map(writes, & &1["mfa"]) == ["ets:whereis/1", "ets:insert/2"],
           inspect(writes)

    assert Enum.all?(writes, &(&1["arg"]["fun"] == "write"))
    assert %{status: :pass} = v = verdict(ctx, "fx_plain_ms")
    assert v.observations["mix_state_writes"] in [nil, []]
  end
end
