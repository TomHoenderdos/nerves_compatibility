defmodule NccWorker.Tracer.FixturesVersionSitesTest do
  # Judge revision 37 on real traced compiles: Hex-released path
  # dependencies (trees verified against their tarballs) shaped like the
  # module-body `System.version/0` reads of dialyxir 1.4.8 and 1.4.9, mimic
  # 2.5.0 and path_glob 0.2.0, which keep the major and minor alone and now
  # pass, and like spandex_datadog 1.4.0, version_tasks 0.12.0 and serum
  # 1.5.1, which bake the whole version into a beam and still refuse. One
  # more: a line that passes by itself, with a later macro emitting a second
  # read under its line, which the exact count refuses. Starts real `elixir`
  # VMs: the :real_vm group.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.Portability.Trees
  alias NccWorker.TracerFixtures

  @moduletag timeout: 900_000

  @refusal "compile-time Elixir patch dependence: System.version/0 read without a patch-invariant Version comparison"

  # dialyxir's lib/dialyxir/project.ex:467, with an imported module of its
  # own and aliases before it.
  @dialyxir %{
    "lib/fx_dialyxir/output.ex" => """
    defmodule FxDialyxir.Output do
      def info(text), do: text
    end
    """,
    "lib/fx_dialyxir/project.ex" => """
    defmodule FxDialyxir.Project do
      @moduledoc false
      import FxDialyxir.Output

      alias FxDialyxir.Output

      @max_dep_traversal_depth 100

      # A module nested in the body: a module compile the body makes in its
      # own file, which is no nested compile.
      defmodule Formatter do
        def name, do: :short
      end

      def plts_list(deps), do: info("elixir-\#{System.version()}") <> deps

      if System.version() |> Version.parse!() |> (&(&1.major >= 1 and &1.minor >= 15)).() do
        defp app_dep_specs(app), do: {Application.spec(app, :applications) || [], []}
      else
        defp app_dep_specs(app), do: {Application.spec(app, :applications) || []}
      end

      def specs(app), do: app_dep_specs(app)
      def depth, do: {@max_dep_traversal_depth, Output}
    end
    """
  }

  # mimic's lib/mimic/module.ex:4 and the attribute's one use.
  @mimic %{
    "lib/fx_mimic/module.ex" => """
    defmodule FxMimic.Module do
      alias FxMimic.{Cover, Server}

      @elixir_version System.version() |> Float.parse() |> elem(0)
      @moduledoc false

      def original(module), do: "\#{module}.Original" |> String.to_atom()

      if @elixir_version >= 1.18 do
        def struct_kind, do: {:new, Cover, Server}
      else
        def struct_kind, do: {:old, Cover, Server}
      end
    end
    """
  }

  # path_glob's lib/path_glob.ex:10, an imported macro used after it, as
  # path_glob uses NimbleParsec's defparsecp/3.
  @path_glob %{
    "lib/fx_path_glob/macros.ex" => """
    defmodule FxPathGlob.Macros do
      defmacro defhello(name), do: quote(do: def(unquote(name)(), do: :hello))
    end
    """,
    "lib/fx_path_glob.ex" => """
    defmodule FxPathGlob do
      @moduledoc \"\"\"
      Glob matching without any filesystem interaction.
      \"\"\"

      import FxPathGlob.Macros, only: [defhello: 1]

      if System.version() >= "1.11" && Code.ensure_loaded?(Mix) && Mix.env() == :test do
        require Logger
        def debug(message), do: Logger.debug(message)
      else
        def debug(_message), do: :ok
      end

      defhello(:hello)
    end
    """
  }

  # spandex_datadog's lib/spandex_datadog/api_server.ex:41.
  @spandex %{
    "lib/fx_spandex.ex" => """
    defmodule FxSpandex do
      @headers [
        {"Content-Type", "application/msgpack"},
        {"Datadog-Meta-Lang-Version", System.version()}
      ]

      def headers, do: @headers
    end
    """
  }

  # version_tasks' lib/version_tasks.ex:365.
  @version_tasks %{
    "lib/fx_version_tasks.ex" => """
    defmodule FxVersionTasks do
      def elixir_version(), do: unquote(System.version())
    end
    """
  }

  # serum's lib/serum/plugin/loader.ex:12.
  @serum %{
    "lib/fx_serum.ex" => """
    defmodule FxSerum do
      @elixir_version Version.parse!(System.version())

      def elixir_version, do: to_string(@elixir_version)
    end
    """
  }

  # Line 4 passes by itself; `again/1` later emits `@leak System.version()`
  # under line 4's metadata, a read the trace puts on the same site.
  @hidden %{
    "lib/fx_hidden/macros.ex" => """
    defmodule FxHidden.Macros do
      defmacro again(line) do
        read = {{:., [line: line], [{:__aliases__, [line: line], [:System]}, :version]}, [line: line], []}
        quote(do: @leak(unquote(read)))
      end
    end
    """,
    "lib/fx_hidden.ex" => """
    defmodule FxHidden do
      import FxHidden.Macros

      @new System.version() >= "1.11"

      def new, do: @new

      again(4)

      def leak, do: @leak
    end
    """
  }

  # S23 review round 1 (B1, F4): a file the dependency ships and Mix never
  # compiles, with passing lines 4 and 8. Each fixture below compiles a
  # module body that bakes the patch under that file's name; the frame then
  # names a passing line whose own read never ran.
  @forged_file """
  defmodule FxForged.Cover do
    @moduledoc false

    @new System.version() >= "1.11"

    def new, do: @new

    @also System.version() >= "1.12"
  end
  """

  # Fable's B1: `:elixir_module.compile/6` under an Env whose file is it.
  @forged %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_forged.ex" => """
    defmodule FxForged do
      env = %{__ENV__ | file: "priv/forged.ex", line: 1}
      read = {{:., [line: 4], [{:__aliases__, [line: 4], [:System]}, :version]}, [line: 4], []}

      body =
        quote line: 4 do
          @patch Version.parse!(unquote(read)).patch
          def patch, do: @patch
        end

      :elixir_module.compile([line: 4], FxForged.Baked, body, [], false, env)

      def ok, do: :ok
    end
    """
  }

  # The same compile as the body's last statement.
  @forged_tail %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_forged_tail.ex" => """
    defmodule FxForgedTail do
      def ok, do: :ok

      env = %{__ENV__ | file: "priv/forged.ex", line: 1}
      read = {{:., [line: 4], [{:__aliases__, [line: 4], [:System]}, :version]}, [line: 4], []}
      body = quote(line: 4, do: (@patch Version.parse!(unquote(read)).patch; def patch, do: @patch))
      :elixir_module.compile([line: 4], FxForgedTail.Baked, body, [], false, env)
    end
    """
  }

  # Fable's second variant: `@file` names the file for a function whose
  # `defmodule` runs after the compile, its body at line 8.
  @innocent %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_innocent.ex" => """
    defmodule FxInnocent do
      @after_compile __MODULE__

      @file "priv/forged.ex"
      def __after_compile__(_env, _bytecode) do
        defmodule Baked do
          @moduledoc false
          @patch Version.parse!(System.version()).patch
          def patch, do: @patch
        end
      end
    end
    """
  }

  # Opus' F4: `Module.eval_quoted/4` with `file:` and `line:` options.
  @eval %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_eval.ex" => """
    defmodule FxEval do
      inner =
        quote do
          defmodule Inner do
            @patch Version.parse!(System.version()).patch
            def patch, do: @patch
          end
        end

      Module.eval_quoted(__MODULE__, inner, [], file: "priv/forged.ex", line: 4)

      def ok, do: :ok
    end
    """
  }

  # S23 review round 2 (I3): a module-body frame forged without Elixir's
  # compiler. A hand-made Erlang module named like a module body
  # (`elixir_compiler_77`, `-file("priv/forged.ex")`), whose `__MODULE__/1`
  # reads the version at line 4 and returns the patch, loaded by the
  # dependency's module body; the attribute it bakes holds the patch.
  @body_forms """
  [
    {:attribute, 1, :file, {~c"priv/forged.ex", 1}},
    {:attribute, 1, :module, :elixir_compiler_77},
    {:attribute, 1, :export, [__MODULE__: 1]},
    {:function, 4, :__MODULE__, 1,
     [{:clause, 4, [{:var, 4, :_}], [],
       [{:call, 4, {:remote, 4, {:atom, 4, :erlang}, {:atom, 4, :map_get}},
         [{:atom, 4, :patch},
          {:call, 4, {:remote, 4, {:atom, 4, Version}, {:atom, 4, :parse!}},
           [{:call, 4, {:remote, 4, {:atom, 4, System}, {:atom, 4, :version}}, []}]}]}]}]}
  ]
  """

  # Fable's I3: the dependency's own Mix compiler, after :elixir, adds
  # priv/forged.ex to the Elixir manifest; the body is loaded in place.
  @manifest_mix_exs """
  defmodule FxManifest.MixProject do
    use Mix.Project

    def project,
      do: [app: :fx_manifest, version: "0.1.0", deps: [], compilers: Mix.compilers() ++ [:fx_manifest]]
  end

  defmodule Mix.Tasks.Compile.FxManifest do
    use Mix.Task.Compiler

    def run(_args) do
      path = Path.join(Mix.Project.manifest_path(), "compile.elixir")
      manifest = path |> File.read!() |> :erlang.binary_to_term()
      sources = elem(manifest, 2)
      sources = Map.put(sources, "priv/forged.ex", sources |> Map.values() |> hd())
      File.write!(path, :erlang.term_to_binary(put_elem(manifest, 2, sources), [:compressed]))
      :ok
    end
  end
  """

  @manifest %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_manifest.ex" => """
    defmodule FxManifest do
      {:ok, :elixir_compiler_77, bin} = :compile.forms(#{String.trim(@body_forms)}, [:binary])
      {:module, :elixir_compiler_77} = :erlang.load_module(:elixir_compiler_77, bin)
      @patch :elixir_compiler_77.__MODULE__(nil)

      def patch, do: @patch
    end
    """
  }

  # The same body loaded from a process the module body spawns.
  @spawned %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_spawned.ex" => """
    defmodule FxSpawned do
      {:ok, :elixir_compiler_77, bin} = :compile.forms(#{String.trim(@body_forms)}, [:binary])
      parent = self()
      spawn(fn -> send(parent, :erlang.load_module(:elixir_compiler_77, bin)) end)
      {:module, :elixir_compiler_77} = receive do: (loaded -> loaded)
      @patch :elixir_compiler_77.__MODULE__(nil)

      def patch, do: @patch
    end
    """
  }

  # The same body as a beam the module body writes into its own ebin
  # (allowed) and calls, so it is autoloaded (round 3: that load is
  # recorded too, as any body load the compiler did not make).
  @beam %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_beam.ex" => """
    defmodule FxBeam do
      {:ok, :elixir_compiler_77, bin} = :compile.forms(#{String.trim(@body_forms)}, [:binary])
      File.write!(Path.join(Mix.Project.compile_path(), "elixir_compiler_77.beam"), bin)
      @patch :elixir_compiler_77.__MODULE__(nil)

      def patch, do: @patch
    end
    """
  }

  # S23 review round 3 (Opus R2-1): the same body loaded where no package
  # frame shows. fx_timer: by the timer server's process, whose MFA is
  # code:load_binary/3 itself (an empty stack, no user lineage).
  @timer %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_timer.ex" => """
    defmodule FxTimer do
      {:ok, :elixir_compiler_77, bin} = :compile.forms(#{String.trim(@body_forms)}, [:binary])
      {:ok, _} = :timer.apply_after(1, :code, :load_binary, [:elixir_compiler_77, ~c"priv/forged.ex", bin])
      Process.sleep(300)
      @patch :elixir_compiler_77.__MODULE__(nil)

      def patch, do: @patch
    end
    """
  }

  # fx_abs: the same through code:load_abs/1, which names the module only by
  # its file (the beam written in a temp dir, a write outside ebin).
  @abs %{
    "priv/forged.ex" => @forged_file,
    "lib/fx_abs.ex" => """
    defmodule FxAbs do
      {:ok, :elixir_compiler_77, bin} = :compile.forms(#{String.trim(@body_forms)}, [:binary])
      dir = Path.join(System.tmp_dir!(), "fx_abs_\#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "elixir_compiler_77.beam"), bin)
      {:ok, _} = :timer.apply_after(1, :code, :load_abs, [String.to_charlist(Path.join(dir, "elixir_compiler_77"))])
      Process.sleep(300)
      @patch :elixir_compiler_77.__MODULE__(nil)

      def patch, do: @patch
    end
    """
  }

  # S23 final check (Fable I5): the same body loaded by an `@after_compile`
  # callback, which `elixir_module` calls. fx_tail tail-calls the load, so
  # no package frame is left over the compiler's callback frames; fx_tail2
  # (a `case` with real clauses: an identity `case` compiles to a tail call
  # too) and fx_tail3 make the same load from a package frame. The next
  # module in the file calls the body.
  @tail_user """
  defmodule FxTail.User do
    @patch :elixir_compiler_77.__MODULE__(nil)

    def patch, do: @patch
  end
  """

  @tail fn name, load ->
    %{
      "priv/forged.ex" => @forged_file,
      "lib/#{name}.ex" => """
      defmodule FxTail do
        {:ok, :elixir_compiler_77, bin} = :compile.forms(#{String.trim(@body_forms)}, [:binary])
        @bin bin
        @after_compile __MODULE__

        def __after_compile__(_env, _bytecode), do: load(@bin)
        def load(bin), do: #{load}
      end

      #{@tail_user}
      """
    }
  end

  @deps %{
    "fx_dialyxir" => @dialyxir,
    "fx_mimic" => @mimic,
    "fx_path_glob" => @path_glob,
    "fx_spandex" => @spandex,
    "fx_version_tasks" => @version_tasks,
    "fx_serum" => @serum,
    "fx_hidden" => @hidden,
    "fx_forged" => @forged,
    "fx_forged_tail" => @forged_tail,
    "fx_innocent" => @innocent,
    "fx_eval" => @eval,
    "fx_manifest" => {@manifest, @manifest_mix_exs},
    "fx_spawned" => @spawned,
    "fx_beam" => @beam,
    "fx_timer" => @timer,
    "fx_abs" => @abs,
    "fx_tail" =>
      @tail.("fx_tail", ":code.load_binary(:elixir_compiler_77, ~c\"priv/forged.ex\", bin)"),
    "fx_tail2" =>
      @tail.(
        "fx_tail2",
        "(case :code.load_binary(:elixir_compiler_77, ~c\"priv/forged.ex\", bin) do\n    {:module, m} -> {:ok, m}\n    other -> other\n  end)"
      ),
    "fx_tail3" =>
      @tail.(
        "fx_tail3",
        ":persistent_term.put(:fx_tail3, :code.load_binary(:elixir_compiler_77, ~c\"priv/forged.ex\", bin))"
      )
  }

  setup_all do
    root =
      Path.join(System.tmp_dir!(), "ncc-fixtures-vsites-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(root) end)

    runs =
      @deps
      |> Task.async_stream(
        fn {name, spec} ->
          {files, mix_exs} =
            case spec do
              {files, mix_exs} -> {files, mix_exs}
              files -> {files, TracerFixtures.mix_exs(name, "")}
            end

          dir = Path.join(root, name)
          hex_home = Path.join(dir, "hex")
          contents = Map.put(files, "mix.exs", mix_exs)

          {app, release} =
            TracerFixtures.hex_release(hex_home, name, Map.keys(contents), contents)

          releases = %{app => release}
          dep = %{mix_exs: mix_exs, files: files}
          proj = TracerFixtures.project(dir, [name], %{name => dep})
          trees = Trees.snapshot(proj, releases, hex_home, [])
          traced = TracerFixtures.trace(proj, [name])
          opts = [releases: releases, hex_home: hex_home, trees: trees]
          {name, %{proj: proj, traced: traced, trees: trees, opts: opts}}
        end,
        timeout: :infinity,
        ordered: false
      )
      |> Map.new(fn {:ok, run} -> run end)

    %{runs: runs}
  end

  defp verdict(ctx, name) do
    run = ctx.runs[name]
    assert {:ok, 0} = run.traced.result, run.traced.log
    assert %{^name => {:ok, _}} = run.trees
    TracerFixtures.judge(run.proj, name, run.traced, [], run.opts)
  end

  defp reads(v) do
    for %{"mfa" => "System.version/0"} = item <- v.observations["elixir_version"] || [],
        do: item
  end

  for {name, file, form} <- [
        {"fx_dialyxir", "lib/fx_dialyxir/project.ex", "capture"},
        {"fx_mimic", "lib/fx_mimic/module.ex", "float"},
        {"fx_path_glob", "lib/fx_path_glob.ex", "compare"}
      ] do
    test "#{name}: a module-body read that keeps the major and minor passes", ctx do
      assert %{status: :pass, reason: nil} = v = verdict(ctx, unquote(name))

      marked =
        for %{"invariant" => %{"reads" => 1, "forms" => [%{"form" => form}]}} = item <- reads(v),
            do: {item["module"], item["file"], form}

      assert [{"elixir_compiler_" <> _, unquote(file), unquote(form)}] = marked, inspect(reads(v))
    end
  end

  for name <- ["fx_spandex", "fx_version_tasks", "fx_serum"] do
    test "#{name}: a read that bakes the whole version still refuses", ctx do
      assert %{status: :skip, reason: @refusal <> _} = v = verdict(ctx, unquote(name))
      assert Enum.all?(reads(v), &(not Map.has_key?(&1, "invariant"))), inspect(reads(v))
    end
  end

  test "a second read a macro emits under a passing line refuses by the count", ctx do
    assert %{status: :skip, reason: @refusal <> rest} = v = verdict(ctx, "fx_hidden")
    assert rest =~ "(lib/fx_hidden.ex:4)"

    # Both reads carry the line's mark (one read on it), so the judge sees
    # two reads for a line of one; the verdict's list holds each item once.
    assert [%{"line" => 4, "invariant" => %{"reads" => 1}}] = reads(v)

    events =
      for %{"mfa" => "System.version/0", "user" => %{"file" => "lib/fx_hidden.ex"} = user} <-
            ctx.runs["fx_hidden"].traced.report.events,
          do: user["line"]

    assert events == [4, 4]
  end

  defp refusals(v), do: for(%{"reason" => r} <- v.observations["refusals"] || [], do: r)

  # The marks `Context.module_compiles` keeps for the dependency's window;
  # `Context.nested` keeps none there.
  defp nested(ctx, name) do
    run = ctx.runs[name]
    built = NccWorker.Portability.Context.build(run.proj, name, run.traced.report, [], run.opts)
    assert Map.get(built.nested, name, []) == []
    Map.get(built.module_compiles, name, [])
  end

  # A manifest exactly as Mix writes it (round 2, M5): read from the real
  # build dir, it names the files the window compiled, which the trace's
  # own `elixir_compile` line names too.
  test "the manifest Mix wrote and the trace's compiled files agree", ctx do
    run = ctx.runs["fx_dialyxir"]

    built =
      NccWorker.Portability.Context.build(
        run.proj,
        "fx_dialyxir",
        run.traced.report,
        [],
        run.opts
      )

    files = MapSet.new(["lib/fx_dialyxir/output.ex", "lib/fx_dialyxir/project.ex"])

    assert NccWorker.Portability.CompiledSources.read(
             NccWorker.Portability.Context.build_dir(built, "fx_dialyxir")
           ) == {:ok, files}

    assert built.elixir_compiled["fx_dialyxir"] == files
  end

  test "a module nested in a module body is no nested compile", ctx do
    assert nested(ctx, "fx_dialyxir") == []

    compiles =
      for %{"channel" => "module_compile", "user" => %{"file" => file}} <-
            ctx.runs["fx_dialyxir"].traced.report.events,
          do: file

    assert compiles == ["lib/fx_dialyxir/project.ex"]
  end

  # B1's defence in depth: the module compile under another file is itself
  # a nested compile (Module.eval_quoted/4 is one by name), as the body's
  # last statement too: the body frame is still on the stack there.
  test "a module compile under another file, or Module.eval_quoted/4, marks the window", ctx do
    for name <- ["fx_forged", "fx_forged_tail", "fx_innocent"],
        do: assert(nested(ctx, name) == ["elixir_module:compile/6"], name)

    assert nested(ctx, "fx_eval") == ["Module.eval_quoted/4"]
  end

  # The forged module bodies name priv/forged.ex, a member of the verified
  # tree Mix never compiled: no read there is marked, and the revision 37
  # refusal stays (fx_innocent's beam also holds the absolute @file path,
  # which R2 refuses first).
  for {name, line} <- [
        {"fx_forged", 4},
        {"fx_forged_tail", 4},
        {"fx_innocent", 8},
        {"fx_eval", 4}
      ] do
    test "#{name}: a module body compiled under a file Mix never compiled refuses", ctx do
      assert %{status: :skip} = v = verdict(ctx, unquote(name))

      forged =
        for %{"file" => "priv/forged.ex"} = item <- reads(v), do: item

      assert [%{"line" => unquote(line), "module" => "elixir_compiler_" <> _} = item] = forged,
             inspect(reads(v))

      refute Map.has_key?(item, "invariant")
      assert Enum.any?(refusals(v), &String.starts_with?(&1, @refusal)), inspect(refusals(v))
    end
  end

  # The whole-trace conditions of the version rule (`Context.forms_kept`)
  # and the window's module compiles, for a fixture.
  defp kept(ctx, name) do
    run = ctx.runs[name]
    built = NccWorker.Portability.Context.build(run.proj, name, run.traced.report, [], run.opts)
    {built.forms_kept, Map.get(built.module_compiles, name, [])}
  end

  # S23 review round 2 (I3): a hand-made `elixir_compiler_77` body naming
  # priv/forged.ex. fx_manifest also adds that file to its manifest (so the
  # compiled-sources check holds), and only the revision 37 checks below
  # stand besides the older write rule: the manifest written in the build
  # dir (forms_kept) and the module load (module_compiles).
  for {name, kept, marks} <- [
        {"fx_manifest", false, ["erlang:load_module/2", "erlang:prepare_loading/2"]},
        {"fx_spawned", true, ["erlang:load_module/2", "erlang:prepare_loading/2"]},
        {"fx_beam", false, ["erlang:prepare_loading/2"]},
        {"fx_timer", true, ["code:load_binary/3"]},
        {"fx_abs", true, ["code:load_abs/1"]},
        {"fx_tail", true, ["code:load_binary/3"]},
        {"fx_tail2", true, ["code:load_binary/3", "erlang:prepare_loading/2"]},
        {"fx_tail3", true, ["code:load_binary/3", "erlang:prepare_loading/2"]}
      ] do
    test "#{name}: a hand-made module body under a forged file refuses", ctx do
      assert %{status: :skip} = v = verdict(ctx, unquote(name))

      assert [%{"line" => 4, "module" => "elixir_compiler_77"} = item] =
               for(%{"file" => "priv/forged.ex"} = item <- reads(v), do: item),
             inspect(reads(v))

      refute Map.has_key?(item, "invariant")
      assert Enum.any?(refusals(v), &String.starts_with?(&1, @refusal)), inspect(refusals(v))
      assert {unquote(kept), marks} = kept(ctx, unquote(name))
      assert Enum.sort(marks) == unquote(marks)
    end
  end
end
