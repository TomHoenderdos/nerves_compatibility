defmodule NccWorker.Tracer.ToolchainTrustTest do
  # Which loaded code the tracer takes for the toolchain's: never by a
  # module's name or the file the code server recorded for it alone, only
  # by the code loaded for it (its md5) against the beam under a read-only
  # root, a preloaded module's or a tracer module's start md5.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  defp md5(module), do: :erlang.get_module_info(module, :md5)

  defp env(dir, overrides) do
    Map.merge(
      %{
        roots: [String.to_charlist(Path.join(dir, "root"))],
        preloaded_md5: %{},
        owned_md5: %{},
        realpath: & &1,
        file_md5: fn _path -> :error end,
        old_code: fn _module -> false end
      },
      overrides
    )
  end

  defp root_path(dir, name), do: String.to_charlist(Path.join([dir, "root", "ebin", name]))

  describe "object_verdict/4" do
    test "a beam under a root holding exactly the loaded code is the toolchain's",
         %{tmp_dir: dir} do
      path = root_path(dir, "lists.beam")
      env = env(dir, %{file_md5: fn ^path -> {:ok, {:lists, md5(:lists)}} end})
      assert :ncc_tracer.object_verdict(:lists, path, md5(:lists), env)
    end

    test "a beam under a root whose md5 is not the loaded code's is not", %{tmp_dir: dir} do
      path = root_path(dir, "lists.beam")
      other = :crypto.hash(:md5, "other code")

      for on_disk <- [{:ok, {:lists, other}}, {:ok, {:maps, md5(:lists)}}, :error] do
        env = env(dir, %{file_md5: fn _ -> on_disk end})
        refute :ncc_tracer.object_verdict(:lists, path, md5(:lists), env), inspect(on_disk)
      end
    end

    test "a recorded file outside every root is not, whatever the beam there holds",
         %{tmp_dir: dir} do
      env = env(dir, %{file_md5: fn _ -> {:ok, {:lists, md5(:lists)}} end})

      for path <- [
            Path.join([dir, "elsewhere", "lists.beam"]),
            Path.join([dir, "rootx", "lists.beam"]),
            Path.join(dir, "root")
          ] do
        refute :ncc_tracer.object_verdict(
                 :lists,
                 String.to_charlist(path),
                 md5(:lists),
                 env
               ),
               path
      end
    end

    test "the real path decides: a path that resolves outside the roots is not",
         %{tmp_dir: dir} do
      path = root_path(dir, "lists.beam")
      outside = String.to_charlist(Path.join(dir, "elsewhere/lists.beam"))

      env =
        env(dir, %{
          realpath: fn ^path -> outside end,
          file_md5: fn _ -> {:ok, {:lists, md5(:lists)}} end
        })

      refute :ncc_tracer.object_verdict(:lists, path, md5(:lists), env)
    end

    test "preloaded holds only for a module preloaded at start, with its start md5",
         %{tmp_dir: dir} do
      pre = %{prim_file: md5(:prim_file)}
      env = env(dir, %{preloaded_md5: pre})

      assert :ncc_tracer.object_verdict(:prim_file, :preloaded, md5(:prim_file), env)
      refute :ncc_tracer.object_verdict(:prim_file, :preloaded, md5(:lists), env)
      refute :ncc_tracer.object_verdict(:fx_not_preloaded, :preloaded, md5(:lists), env)
    end

    test "a tracer module holds only with its start md5, wherever it was loaded from",
         %{tmp_dir: dir} do
      start = :crypto.hash(:md5, "tracer at start")
      other = :crypto.hash(:md5, "other code")

      env =
        env(dir, %{
          owned_md5: %{ncc_tracer: start},
          file_md5: fn _ -> {:ok, {:ncc_tracer, other}} end
        })

      path = root_path(dir, "ncc_tracer.beam")

      assert :ncc_tracer.object_verdict(:ncc_tracer, ~c"/anywhere", start, env)
      refute :ncc_tracer.object_verdict(:ncc_tracer, path, other, env)
    end

    test "no loaded code, no file or a cover-compiled one is never the toolchain's",
         %{tmp_dir: dir} do
      path = root_path(dir, "lists.beam")
      env = env(dir, %{file_md5: fn _ -> {:ok, {:lists, md5(:lists)}} end})

      refute :ncc_tracer.object_verdict(:lists, path, :undefined, env)

      for which <- [~c"", :non_existing, :cover_compiled, :undefined] do
        refute :ncc_tracer.object_verdict(:lists, which, md5(:lists), env), inspect(which)
      end
    end
  end

  describe "old code" do
    # A process can keep running a module's old code after a reload, under
    # the same name: whatever the current code is, the module is not the
    # toolchain's while old code of it exists.
    test "a module with old code is not the toolchain's, even when its current code is",
         %{tmp_dir: dir} do
      module = :"fx_old_code_#{System.unique_integer([:positive])}"

      forms = [
        {:attribute, 1, :module, module},
        {:attribute, 1, :export, [f: 0]},
        {:function, 1, :f, 0, [{:clause, 1, [], [], [{:atom, 1, :ok}]}]}
      ]

      {:ok, ^module, bin} = :compile.forms(forms, [:binary])
      path = root_path(dir, "#{module}.beam")
      on_exit(fn -> for _ <- 1..2, do: :code.purge(module) || :code.delete(module) end)

      {:module, ^module} = :code.load_binary(module, path, bin)
      md5 = md5(module)

      env =
        env(dir, %{
          file_md5: fn ^path -> {:ok, {module, md5}} end,
          old_code: &:erlang.check_old_code/1
        })

      assert :ncc_tracer.object_verdict(module, path, md5, env)

      # Loaded a second time: the first load's code is old code now.
      {:module, ^module} = :code.load_binary(module, path, bin)
      assert :erlang.check_old_code(module)
      assert md5(module) == md5
      refute :ncc_tracer.object_verdict(module, path, md5, env)

      # A preloaded or tracer-owned name is no exception.
      refute :ncc_tracer.object_verdict(module, :preloaded, md5, %{
               env
               | preloaded_md5: %{module => md5}
             })

      refute :ncc_tracer.object_verdict(module, ~c"/x", md5, %{env | owned_md5: %{module => md5}})

      # Purged: no old code, the current code is judged again.
      true = :code.soft_purge(module)
      assert :ncc_tracer.object_verdict(module, path, md5, env)
    end
  end

  describe "cache_hit/2" do
    test "a kept verdict holds only for the code it was taken for" do
      a = md5(:lists)
      b = md5(:maps)

      assert {:ok, true} = :ncc_tracer.cache_hit({a, true}, a)
      assert {:ok, false} = :ncc_tracer.cache_hit({a, false}, a)
      assert :miss = :ncc_tracer.cache_hit({a, true}, b)
      assert :miss = :ncc_tracer.cache_hit({:undefined, true}, :undefined)
      assert :miss = :ncc_tracer.cache_hit(:undefined, a)
      assert :miss = :ncc_tracer.cache_hit(true, a)
    end
  end

  describe "installed_app/3" do
    test "names an installed application only for verified toolchain code" do
      path = :code.which(:public_key)
      assert :ncc_tracer.installed_app(:public_key, path, true) == "public_key"
      assert :ncc_tracer.installed_app(:public_key, path, false) == :null
    end
  end

  # S23 review rounds 1 (F3) and 2 (B2): the functions a patch-invariant
  # version form calls untraced (Version.parse!/1 in Version.Parser,
  # Float.parse/1 through :lists, Kernel's elem/2 and operators) must run the
  # install's code throughout. Not a list of names: every module the Elixir
  # install or OTP ships a beam for, prepared during the trace with any other
  # code (a version put back later still counts), is listed on the end line,
  # in a collector's process as code_prepared/3 keeps its history. Mix's
  # consolidation of an install protocol, loaded from the project's
  # consolidated dir once the last window closed, is the one other code
  # allowed.
  describe "foreign_loads/2" do
    defp fake(module) do
      forms = [
        {:attribute, 1, :module, module},
        {:attribute, 1, :export, [parse: 1]},
        {:function, 1, :parse, 1, [{:clause, 1, [{:var, 1, :S}], [], [{:var, 1, :S}]}]}
      ]

      {:ok, ^module, bin} = :compile.forms(forms, [:binary])
      bin
    end

    defp install(module), do: File.read!(:code.which(module))

    defp collector(steps, consolidated \\ :none, closed \\ 0) do
      Task.async(fn ->
        Enum.each(steps, & &1.())
        :ncc_tracer.foreign_loads(consolidated, closed)
      end)
      |> Task.await()
    end

    defp prepared(module, bin, ts), do: fn -> :ncc_tracer.code_prepared(module, bin, ts) end

    test "nothing, the install's code, or a module neither install ships: none" do
      assert collector([]) == []

      assert collector([
               prepared(Float, install(Float), 10),
               prepared(:lists, install(:lists), 11),
               prepared(FxDep.Parser, fake(FxDep.Parser), 12)
             ]) == []
    end

    test "other code under any Elixir or OTP module, even put back" do
      for module <- [
            Version,
            Float,
            String,
            Kernel,
            Version.Parser,
            Kernel.Utils,
            Enum,
            :lists,
            :erl_tar
          ] do
        assert collector([prepared(module, fake(module), 10)]) == [Atom.to_string(module)]

        assert collector([
                 prepared(module, fake(module), 10),
                 prepared(module, install(module), 20)
               ]) ==
                 [Atom.to_string(module)]
      end

      assert collector([
               prepared(Version.Parser, fake(Version.Parser), 10),
               prepared(:erl_tar, fake(:erl_tar), 11)
             ]) ==
               ["Elixir.Version.Parser", "erl_tar"]
    end

    test "a history past its cap counts as other code" do
      assert collector([fn -> Process.put({:prepared, Version.Parser}, :overflow) end]) ==
               ["Elixir.Version.Parser"]
    end

    @tag :tmp_dir
    test "a consolidated protocol from the project's consolidated dir is allowed", %{tmp_dir: dir} do
      bin = fake(Enumerable)
      File.write!(Path.join(dir, "Elixir.Enumerable.beam"), bin)
      assert collector([prepared(Enumerable, bin, 10)], String.to_charlist(dir)) == []
      assert collector([prepared(Enumerable, bin, 10)]) == ["Elixir.Enumerable"]

      # Round 3 (Fable I4, Opus R2-2): only code first prepared once the last
      # window closed, when Mix's consolidation of the project ran (its
      # reload comes on the next use, before the driver names the dir); a
      # copy loaded inside a window, or with no window closed, is listed.
      dir = String.to_charlist(dir)
      assert collector([prepared(Enumerable, bin, 10)], dir, 10) == []
      assert collector([prepared(Enumerable, bin, 10)], dir, 11) == ["Elixir.Enumerable"]

      assert collector([prepared(Enumerable, bin, 10), prepared(Enumerable, bin, 30)], dir, 20) ==
               ["Elixir.Enumerable"]

      assert collector([prepared(Enumerable, bin, 10)], dir, :none) == ["Elixir.Enumerable"]

      # The install's own beam (the test VM runs the umbrella's consolidated
      # Enumerable, so not :code.which/1's).
      own = File.read!(Path.join(:code.lib_dir(:elixir), "ebin/Elixir.Enumerable.beam"))
      assert collector([prepared(Enumerable, own, 5)], dir, 20) == []

      # Round 3 (Fable I4): only a module the install ships as a protocol;
      # a copy of any other in the consolidated dir excuses nothing.
      parser = fake(Version.Parser)
      File.write!(Path.join(dir, "Elixir.Version.Parser.beam"), parser)

      assert collector([prepared(Version.Parser, parser, 10)], dir) ==
               ["Elixir.Version.Parser"]

      assert collector([prepared(Enumerable, fake(Enumerable) <> "", 10)], ~c"/nonexistent") == [
               "Elixir.Enumerable"
             ]
    end
  end

  # S23 final check (Fable I5): a load of a module-body name is the
  # compiler's own only from elixir_compiler:spawned_compile/3, with no
  # elixir_module callback dispatcher anywhere on a stack the depth did not
  # cut. The frames are the caller's, past the code module's own.
  describe "body_loaded_by_compiler/2" do
    defp body_load(stack, depth \\ 64) do
      Task.async(fn ->
        # The collector's view of the toolchain: the loaded compiler modules.
        Process.put(
          :owned_md5,
          Map.new([:elixir_compiler, :elixir_module], &{&1, &1.module_info(:md5)})
        )

        :ncc_tracer.body_loaded_by_compiler(stack, depth)
      end)
      |> Task.await()
    end

    @code {:code, :load_binary, 3, []}
    @spawned {:elixir_compiler, :spawned_compile, 3,
              [file: ~c"src/elixir_compiler.erl", line: 60]}
    @compile_frame {:elixir_compiler, :compile, 4, []}
    @parallel {Kernel.ParallelCompiler, :spawn_workers, 8, []}

    test "the compiler's own body load" do
      assert body_load([@spawned, @compile_frame, @parallel])
      assert body_load([@code, @spawned, @compile_frame, @parallel])
      assert body_load([{:erlang, :prepare_loading, 2, []}, @code, @spawned, @compile_frame])
    end

    test "any other first frame, a callback dispatcher anywhere, or a cut stack" do
      callback = {:elixir_module, :"-expand_callback/6-fun-0-", 6, []}

      for stack <- [
            [],
            [@code],
            [{:elixir_module, :"-eval_callbacks/5-fun-0-", 3, []}, @compile_frame],
            [{:elixir_module, :compile, 6, []}, @compile_frame],
            [@compile_frame, @parallel],
            [{:elixir_compiler, :spawned_compile, 2, []}, @compile_frame],
            [{FxTail, :load, 1, []}, @spawned],
            [{:timer, :apply_after, 4, []}],
            [@spawned, @compile_frame, callback, @parallel],
            [@spawned, {:elixir_module, :eval_callbacks, 5, []}],
            [@spawned, {:elixir_module, :expand_callback, 6, []}],
            [@spawned, {:elixir_module, :"-eval_callbacks/5-fun-1-", 4, []}]
          ] do
        refute body_load(stack), inspect(stack)
      end

      refute body_load([@spawned, @compile_frame, @parallel], 3)
      assert body_load([@spawned, @compile_frame, @parallel], 4)
    end
  end

  # S24 fix round 1 (I2): the load history of mix.exs project modules the
  # end line carries (`project_modules`), each version oldest first.
  describe "project_modules/0" do
    defp project_bin(module, tag) do
      forms = [
        {:attribute, 1, :module, module},
        {:attribute, 1, :export, [tag: 0]},
        {:function, 1, :tag, 0, [{:clause, 1, [], [], [{:integer, 1, tag}]}]}
      ]

      {:ok, ^module, bin} = :compile.forms(forms, [:binary])
      bin
    end

    test "names every version of a MixProject or Mixfile module, and nothing else" do
      task =
        Task.async(fn ->
          :ncc_tracer.code_prepared(
            :"Elixir.Fx.MixProject",
            project_bin(:"Elixir.Fx.MixProject", 1),
            5
          )

          :ncc_tracer.code_prepared(
            :"Elixir.Fx.MixProject",
            project_bin(:"Elixir.Fx.MixProject", 1),
            7
          )

          :ncc_tracer.code_prepared(:"Elixir.Fy.Mixfile", project_bin(:"Elixir.Fy.Mixfile", 1), 6)

          :ncc_tracer.code_prepared(
            :"Elixir.Fy.Mixfile",
            project_bin(:"Elixir.Fy.Mixfile", 2),
            30
          )

          :ncc_tracer.code_prepared(:"Elixir.Fz", project_bin(:"Elixir.Fz", 1), 8)

          :ncc_tracer.code_prepared(
            :"Elixir.MyMixProject",
            project_bin(:"Elixir.MyMixProject", 1),
            9
          )

          :ncc_tracer.project_modules()
        end)

      assert Task.await(task) ==
               {[
                  %{module: "Elixir.Fx.MixProject", versions: [%{first: 5, last: 7}]},
                  %{
                    module: "Elixir.Fy.Mixfile",
                    versions: [%{first: 6, last: 6}, %{first: 30, last: 30}]
                  }
                ], false}
    end
  end

  # S24 round 3: the end line says whether Mix's state table is still the
  # one whose id the tracer patterned at the start (`mix_state_table`): a
  # table made again (its owner killed and restarted) has an id no pattern
  # names.
  describe "mix_state_table/1" do
    test "same, changed or none" do
      tid = :ets.whereis(Mix.State)
      assert is_reference(tid)
      assert :ncc_tracer.mix_state_table(tid) == "same"
      assert :ncc_tracer.mix_state_table(make_ref()) == "changed"
      assert :ncc_tracer.mix_state_table(:undefined) == "none"
    end

    # A call by the id the tracer patterned is Mix's table's even once that
    # table is gone (a package's `:ets.delete(tid)`, judged after it ran).
    test "table_name/1 names the patterned id, alive or not, and Mix's table by its id" do
      gone = :ets.new(:ncc_s24_gone, [])
      :ets.delete(gone)
      other = :ets.new(:ncc_s24_other, [])

      named =
        Task.async(fn ->
          Process.put(:mix_state_tid, gone)

          Enum.map(
            [gone, :ets.whereis(Mix.State), other, :atom, make_ref()],
            &:ncc_tracer.table_name/1
          )
        end)
        |> Task.await()

      assert [Mix.State, Mix.State, ^other, :atom, ref] = named
      assert is_reference(ref)
    end
  end

  # S24 round 4 (review R3-B1): what a window line says of code that can
  # run in a later window, and the frames a reviewed read is judged by.
  describe "round 4 window facts and frames" do
    test "compiler_hooks/1: tracers or a parser_options fun in force, or unreadable" do
      table = :ets.new(:ncc_s24_config, [:public])

      for {objects, hooked} <- [
            {[tracers: [], parser_options: []], false},
            {[tracers: [], parser_options: [columns: true]], false},
            {[tracers: [X], parser_options: []], true},
            {[tracers: [], parser_options: [static_atoms_encoder: fn a, _ -> {:ok, a} end]], true}
          ] do
        :ets.delete_all_objects(table)
        :ets.insert(table, objects)
        assert :ncc_tracer.compiler_hooks(table) == hooked, inspect(objects)
      end

      :ets.delete(table)
      assert :ncc_tracer.compiler_hooks(table) == true
      # This VM's own table: no hook here.
      assert :ncc_tracer.compiler_hooks(:elixir_config) == false
    end

    test "package_processes/4: alive, not there at the start, package lineage or code" do
      toolchain? = &(not String.starts_with?(Atom.to_string(&1), "Elixir.NccWorker."))

      sleeper = fn -> spawn(:timer, :sleep, [:infinity]) end
      plain = sleeper.()
      initial = sleeper.()
      lineage = sleeper.()
      tool = sleeper.()
      own = spawn(fn -> NccWorker.Tracer.ToolchainTrustTest.Park.park() end)
      dead = spawn(fn -> :ok end)
      Process.sleep(50)

      procs = %{lineage => true, tool => false, own => false}
      pids = [plain, initial, lineage, tool, own, dead]

      assert :ncc_tracer.package_processes(pids, %{initial => true}, procs, toolchain?) ==
               [lineage, own]

      Enum.each(pids, &Process.exit(&1, :kill))
    end

    test "below/2 names the frame under a mix.exs user frame, none for any other file" do
      user = {FileSystem.MixProject, :file_system, 1, [file: ~c"deps/fs/mix.exs", line: 47]}
      runner = {Mix.Task, :run_alias, 6, [file: ~c"lib/mix/task.ex", line: 583]}
      lib = {X, :f, 0, [file: ~c"lib/x.ex", line: 1]}

      assert :ncc_tracer.below([user, runner], user) == runner
      assert :ncc_tracer.below([lib, user, runner], user) == runner
      assert :ncc_tracer.below([user], user) == :none
      assert :ncc_tracer.below([lib, runner], lib) == :none
      assert :ncc_tracer.below([user, runner], :none) == :none
    end

    test "origin/3: the bottom-most package frame of a whole stack, unknown when cut" do
      toolchain? = &(&1 in [Mix.Task, :elixir_compiler, Kernel.ParallelCompiler])
      body = {:elixir_compiler_3, :__MODULE__, 1, [file: ~c"lib/oban/testing.ex", line: 4]}
      new = {Oban.Config, :new, 1, [file: ~c"lib/oban/config.ex", line: 70]}
      hook = {AaHook, :trace, 2, [file: ~c"lib/aa_hook.ex", line: 3]}
      compiler = {:elixir_compiler, :dispatch, 4, []}

      assert :ncc_tracer.origin([new, body, compiler], 64, toolchain?) == body
      assert :ncc_tracer.origin([new, hook, compiler], 64, toolchain?) == hook
      assert :ncc_tracer.origin([compiler], 64, toolchain?) == :none
      assert :ncc_tracer.origin([new, body, compiler], 3, toolchain?) == :unknown
    end
  end

  # S24 round 5 (review R4-I1): what the end line and the window lines say
  # of a module defined twice, and of telemetry handlers.
  describe "round 5 facts" do
    defp bin(module, tag) do
      forms = [
        {:attribute, 1, :module, module},
        {:attribute, 1, :export, [tag: 0]},
        {:function, 1, :tag, 0, [{:clause, 1, [], [], [{:integer, 1, tag}]}]}
      ]

      {:ok, ^module, bin} = :compile.forms(forms, [:binary])
      bin
    end

    test "reloaded/0 names every module with two versions, with its second's first time" do
      result =
        Task.async(fn ->
          :ncc_tracer.code_prepared(NccS24One, bin(NccS24One, 1), 5)
          :ncc_tracer.code_prepared(NccS24One, bin(NccS24One, 1), 7)
          :ncc_tracer.code_prepared(NccS24Two, bin(NccS24Two, 1), 6)
          :ncc_tracer.code_prepared(NccS24Two, bin(NccS24Two, 2), 9)
          :ncc_tracer.code_prepared(NccS24Two, bin(NccS24Two, 3), 12)
          Process.put({:prepared, NccS24Over}, :overflow)
          # A module body's own (`elixir_compiler_N`) is never in the history.
          :ncc_tracer.code_prepared(:elixir_compiler_9, bin(:elixir_compiler_9, 1), 3)
          :ncc_tracer.code_prepared(:elixir_compiler_9, bin(:elixir_compiler_9, 2), 4)
          :ncc_tracer.reloaded()
        end)
        |> Task.await()

      assert result ==
               {[
                  %{module: "Elixir.NccS24Over", second: :null},
                  %{module: "Elixir.NccS24Two", second: 9}
                ], false}
    end

    @tag :tmp_dir
    test "early/2: an ebin's modules first prepared before its window opened", %{tmp_dir: dir} do
      for name <- ~w(Elixir.NccS24Early Elixir.NccS24Own Elixir.NccS24Never),
          do: File.write!(Path.join(dir, name <> ".beam"), "")

      _ = :"Elixir.NccS24Never"

      result =
        Task.async(fn ->
          :ncc_tracer.code_prepared(NccS24Early, bin(NccS24Early, 1), 5)
          :ncc_tracer.code_prepared(NccS24Early, bin(NccS24Early, 2), 25)
          :ncc_tracer.code_prepared(NccS24Own, bin(NccS24Own, 1), 22)
          {:ncc_tracer.early(dir, 20), :ncc_tracer.early(dir, nil)}
        end)
        |> Task.await()

      assert {{[%{module: "Elixir.NccS24Early", first: 5}], false}, {nil_open, false}} = result

      assert nil_open == [
               %{module: "Elixir.NccS24Early", first: :null},
               %{module: "Elixir.NccS24Own", first: :null}
             ]

      assert :ncc_tracer.early(Path.join(dir, "none"), 20) == {[], false}
    end

    test "handlers/1: the telemetry handlers attached, 0 without the table" do
      table = :ets.new(:ncc_s24_handlers, [:public, :duplicate_bag])
      assert :ncc_tracer.handlers(table) == 0
      :ets.insert(table, [{:a, 1}, {:b, 2}])
      assert :ncc_tracer.handlers(table) == 2
      :ets.delete(table)
      assert :ncc_tracer.handlers(table) == 0
      assert :ncc_tracer.handlers(:ncc_s24_no_such_table) == 0
    end
  end

  defmodule Park do
    def park do
      receive do
        :never -> :ok
      end
    end
  end

  describe "code swaps" do
    # The toolchain's code for :lists, and other code under that name.
    defp real, do: File.read!(:code.which(:lists))

    defp other(tag) do
      forms = [
        {:attribute, 1, :module, :lists},
        {:attribute, 1, :export, [tag: 0]},
        {:function, 1, :tag, 0, [{:clause, 1, [], [], [{:integer, 1, tag}]}]}
      ]

      {:ok, :lists, bin} = :compile.forms(forms, [:binary])
      bin
    end

    defp prepared(bin, ts), do: :ncc_tracer.code_prepared(:lists, bin, ts)
    defp judged, do: :ncc_tracer.toolchain_code(:lists, md5(:lists))

    test "the toolchain's code loaded back after other code fails, in any order seen" do
      steps = [
        fn -> prepared(other(1), 10) end,
        fn -> prepared(real(), 20) end,
        &judged/0
      ]

      for order <- [[0, 1, 2], [1, 0, 2], [2, 1, 0], [2, 0, 1], [1, 2, 0], [0, 2, 1]] do
        task =
          Task.async(fn ->
            for i <- order, do: Enum.at(steps, i).()
            Process.get(:code_swap)
          end)

        assert Task.await(task) == :lists, inspect(order)
      end
    end

    test "other code after the toolchain's (protocol consolidation), or never replaced, passes" do
      for steps <- [
            [fn -> prepared(real(), 10) end, fn -> prepared(other(1), 20) end, &judged/0],
            [&judged/0, fn -> prepared(other(1), 20) end],
            [fn -> prepared(other(1), 10) end, fn -> prepared(other(2), 20) end]
          ] do
        task =
          Task.async(fn ->
            Enum.each(steps, & &1.())
            Process.get(:code_swap)
          end)

        assert Task.await(task) == nil
      end
    end

    # The toolchain's code prepared before other code and finished after it:
    # the finish (erlang:finish_loading/1) may reach the collector before or
    # after the prepare's return names its reference.
    test "the toolchain's code prepared first and finished after other code fails, either way round" do
      for finish_first <- [false, true] do
        task =
          Task.async(fn ->
            ref = make_ref()
            entry = prepared(real(), 10)
            prepared(other(1), 20)

            if finish_first do
              :ncc_tracer.code_finished([ref], 30)
              :ncc_tracer.prepared_ref(entry, ref)
            else
              :ncc_tracer.prepared_ref(entry, ref)
              :ncc_tracer.code_finished([ref], 30)
            end

            judged()
            Process.get(:code_swap)
          end)

        assert Task.await(task) == :lists, inspect(finish_first)
      end
    end

    test "the toolchain's code finished before other code is prepared passes" do
      task =
        Task.async(fn ->
          ref = make_ref()
          :ncc_tracer.prepared_ref(prepared(real(), 10), ref)
          :ncc_tracer.code_finished([ref], 15)
          prepared(other(1), 20)
          judged()
          Process.get(:code_swap)
        end)

      assert Task.await(task) == nil
    end

    test "other code's on_load run under the name fails, in any order seen; the toolchain's own passes" do
      on_load = fn -> :ncc_tracer.on_load_ran(:lists, 15) end

      for order <- [[0, 1, 2], [2, 0, 1], [1, 2, 0], [2, 1, 0]] do
        steps = [fn -> prepared(other(1), 10) end, on_load, &judged/0]

        task =
          Task.async(fn ->
            for i <- order, do: Enum.at(steps, i).()
            Process.get(:code_swap)
          end)

        assert Task.await(task) == :lists, inspect(order)
      end

      task =
        Task.async(fn ->
          prepared(real(), 10)
          on_load.()
          judged()
          prepared(other(1), 20)
          Process.get(:code_swap)
        end)

      assert Task.await(task) == nil
    end

    test "past the kept versions, a module ever taken for the toolchain's fails" do
      task =
        Task.async(fn ->
          for tag <- 1..17, do: prepared(other(tag), tag)
          before = Process.get(:code_swap)
          judged()
          {before, Process.get(:code_swap)}
        end)

      assert Task.await(task) == {nil, :lists}
    end
  end
end

defmodule NccWorker.Tracer.ToolchainTrustVmTest do
  # A real tracer in a real VM: a benign module whose recorded file lies
  # outside every read-only root is package code to the tracer.
  use ExUnit.Case, async: true, group: :real_vm

  @moduletag :tmp_dir
  @moduletag timeout: 300_000

  defp ebin, do: :ncc_tracer |> :code.which() |> List.to_string() |> Path.dirname()

  test "code recorded under a path outside the roots is the user frame", %{tmp_dir: dir} do
    src = Path.join(dir, "fx_benign.erl")

    File.write!(src, """
    -module(fx_benign).
    -export([f/0]).
    f() -> V = os:getenv("NCC_FX_BENIGN"), {V}.
    """)

    recorded = Path.join([dir, "elsewhere", "ebin", "fx_benign.beam"])
    script = Path.join(dir, "script.exs")

    File.write!(script, """
    {:ok, :fx_benign, bin} = :compile.file(#{inspect(String.to_charlist(src))}, [:binary])
    {:ok, tok} = :ncc_tracer.start_main()
    {:module, :fx_benign} =
      :code.load_binary(:fx_benign, #{inspect(String.to_charlist(recorded))}, bin)
    _ = :fx_benign.f()
    :ok = :ncc_tracer.finish(tok, "ok")
    """)

    {out, 0} =
      System.cmd("elixir", ["-pa", ebin(), script],
        env: [{"NCC_TRACE_DIR", dir}],
        stderr_to_stdout: true
      )

    events =
      dir
      |> Path.join("trace-main.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.filter(&(&1["kind"] == "event" and &1["arg"]["name"] == "NCC_FX_BENIGN"))

    assert [%{"extent" => "frame", "user" => %{"module" => "fx_benign"}}] = events,
           inspect({events, out})
  end
end
