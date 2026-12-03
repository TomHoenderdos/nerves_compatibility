defmodule NccWorker.Tracer.ChannelsTest do
  use ExUnit.Case, async: true

  defp classify(m, f, args), do: :ncc_tracer_channels.classify(m, f, args)

  test "the pattern list covers every R1 channel" do
    patterns = :ncc_tracer_channels.patterns()

    for mfa <- [
          {:os, :type, 0},
          {:erlang, :system_info, 1},
          {:os, :getenv, 1},
          {:init, :get_plain_arguments, 0},
          {:erlang, :open_port, 2},
          {:os, :find_executable, 1},
          {:file, :read_file, 1},
          {:prim_file, :read_file, 1},
          {:erl_prim_loader, :get_file, 1},
          {:file, :write_file, 3},
          {:file, :change_time, 2},
          {:prim_file, :make_dir, 1},
          {:inet, :gethostname, 0},
          {:socket, :open, 2},
          {:code, :lib_dir, 1},
          {:application, :loaded_applications, 0},
          {:crypto, :info_lib, 0},
          {:erlang, :load_nif, 2},
          {:erl_ddll, :load_driver, 2},
          {System, :version, 0},
          {Version, :match?, 2},
          {:erlang, :system_flag, 2},
          {:trace, :_, :_},
          {:dbg, :_, :_},
          {:application, :get_env, 2},
          {:application, :get_all_env, 1},
          {:prim_file, :copy, 3},
          {:file, :set_cwd, 1},
          {:prim_file, :set_cwd, 1}
        ] do
      assert mfa in patterns, inspect(mfa)
    end
  end

  test "OS identity, environment and programs" do
    assert {:os_identity, %{}} = classify(:os, :type, [])
    assert {:os_identity, %{key: "otp_release"}} = classify(:erlang, :system_info, [:otp_release])
    assert {:env, %{name: "HOME"}} = classify(:os, :getenv, [~c"HOME"])
    assert {:programs, %{cmd: "uname"}} = classify(:os, :cmd, [~c"uname"])
    assert {:programs, %{port: port}} = classify(:erlang, :open_port, [{:spawn, ~c"ls"}, []])
    assert port =~ "spawn"
  end

  test "reads, the working directory and wildcards" do
    assert {:file_read, %{path: "/etc/hosts"}} = classify(:file, :read_file, ["/etc/hosts"])
    assert {:file_read, %{path: "x.hrl"}} = classify(:prim_file, :read_file_info, [~c"x.hrl", []])
    assert {:file_read, %{cwd: true}} = classify(:file, :get_cwd, [])
    assert {:file_read, %{path: "lib"}} = classify(:filelib, :wildcard, ["lib/*.ex"])
    assert {:file_read, %{path: "/d/priv"}} = classify(:filelib, :wildcard, [~c"priv/*", ~c"/d"])
    assert {:file_read, %{path: "a"}} = classify(:file, :open, ["a", [:read, :binary]])
    assert {:file_read, %{path: "lib", listing: true}} = classify(:file, :list_dir, ["lib"])

    assert {:file_read, %{path: "lib", listing: true}} =
             classify(:prim_file, :list_dir_all, ["lib"])

    refute Map.has_key?(elem(classify(:file, :read_file, ["a"]), 1), :listing)
  end

  # `:erl_tar.extract({:binary, bytes}, ...)` opens its archive as a RAM
  # file: `file:open/2`'s first argument is then the archive's bytes, tens
  # of MB for an icon set (material_symbols), not a path. It is never
  # written into an event: the collector JSON-encoded one 31 MB "path" past
  # its heap cap. A read stays a read and a write a write.
  test "file:open/2 of a RAM file records no path, only that it is one" do
    data = :binary.copy(<<0, 1, 2>>, 1_000_000)

    for modes <- [[:ram, :binary, :read], [:read, :ram], [:ram]] do
      assert classify(:file, :open, [data, modes]) == {:file_read, %{ram: true}}, inspect(modes)
    end

    for modes <- [[:ram, :write], [:read, :write, :ram], [:ram, :append]] do
      assert classify(:file, :open, [data, modes]) == {:file_write, %{ram: true}}, inspect(modes)
    end

    assert {:file_read, %{path: "a"}} = classify(:file, :open, ["a", :read])
  end

  # Only `file:open/2` opens a RAM file, and only for a mode list with `ram`
  # and without `raw` (both is a badarg): `prim_file:open/2` skips the
  # `ram` atom and opens, reads or writes the real file at that path.
  test "prim_file:open/2 with ram, or ram beside raw, opens the path" do
    assert {:file_write, %{path: "/etc/x"}} =
             classify(:prim_file, :open, ["/etc/x", [:write, :ram]])

    assert {:file_read, %{path: "/etc/x"}} =
             classify(:prim_file, :open, ["/etc/x", [:read, :ram]])

    assert {:file_write, %{path: "/etc/x"}} =
             classify(:file, :open, ["/etc/x", [:raw, :ram, :write]])

    assert {:file_read, %{path: "/etc/x"}} = classify(:file, :open, ["/etc/x", :ram])
  end

  # Item 5b: Path.wildcard/2 passes Path.Wildcard as filelib:wildcard/2's
  # second argument, a module, not a directory.
  test "a wildcard's module argument is not a directory; wildcard/3 is traced" do
    assert {:file_read, %{path: "lib/assets", listing: true}} =
             classify(:filelib, :wildcard, ["lib/assets/**", Path.Wildcard])

    assert {:file_read, %{path: "lib/assets", listing: true}} =
             classify(:filelib, :wildcard, ["lib/assets/*", :file])

    assert {:file_read, %{path: "/d/priv", listing: true}} =
             classify(:filelib, :wildcard, [~c"priv/*", ~c"/d", :file])

    # Any other module's reads are untraced: a read with no path, which the
    # judge refuses.
    for args <- [["x/*", :my_mod], ["x/*", ~c"/d", :my_mod]] do
      assert {:file_read, %{module: "my_mod"} = arg} = classify(:filelib, :wildcard, args)
      refute Map.has_key?(arg, :path)
    end

    assert {:filelib, :wildcard, 3} in :ncc_tracer_channels.patterns()
  end

  test "System.user_home, File.lstat and File.read_link reach a channel (R4 allowlist)" do
    patterns = :ncc_tracer_channels.patterns()

    for mfa <- [
          {:init, :get_argument, 1},
          {:file, :read_link_info, 1},
          {:file, :read_link_info, 2},
          {:file, :read_link, 1},
          {:file, :read_link_all, 1},
          {:prim_file, :read_link_info, 1},
          {:prim_file, :read_link_info, 2},
          {:prim_file, :read_link, 1},
          {:prim_file, :read_link_all, 1},
          {:prim_file, :list_dir_all, 1},
          {:prim_file, :get_cwd, 1}
        ] do
      assert mfa in patterns, inspect(mfa)
    end

    assert {:env, %{name: "home"}} = classify(:init, :get_argument, [:home])
    assert {:file_read, %{path: "/l"}} = classify(:file, :read_link_info, ["/l", [time: :posix]])
    assert {:file_read, %{path: "/l"}} = classify(:file, :read_link, ["/l"])
    assert {:file_read, %{path: "/l"}} = classify(:file, :read_link_all, ["/l"])
    assert {:file_read, %{path: "/l"}} = classify(:prim_file, :read_link_info, [~c"/l"])
    assert {:file_read, %{path: "/l"}} = classify(:prim_file, :read_link_all, [~c"/l"])
    assert {:file_read, %{path: "/d"}} = classify(:prim_file, :list_dir_all, [~c"/d"])
    assert {:file_read, %{cwd: true}} = classify(:prim_file, :get_cwd, [~c"c:"])
  end

  test "changing the working directory is its own channel" do
    assert {:cwd, %{path: "/x"}} = classify(:file, :set_cwd, ["/x"])
    assert {:cwd, %{path: "rel"}} = classify(:prim_file, :set_cwd, [~c"rel"])
    assert {:cwd, %{path: _}} = classify(:file, :set_cwd, [{:not, :a, :path}])
  end

  test "writes, including open modes, renames, copies and links" do
    assert {:file_write, %{path: "a"}} = classify(:file, :open, ["a", [:append, :binary]])
    assert {:file_write, %{path: "a"}} = classify(:file, :open, ["a", :write])
    assert {:file_write, %{path: "o"}} = classify(:file, :write_file, ["o", "x", []])

    assert {:file_write, %{path: "new", from: "old", from_kind: :write}} =
             classify(:file, :rename, ["old", "new"])

    assert {:file_write, %{path: "to", from: "from", from_kind: :read}} =
             classify(:file, :copy, [{"from", [:read]}, "to"])

    assert {:file_write, %{path: "to", from: "from", from_kind: :read}} =
             classify(:prim_file, :copy, ["from", "to", :infinity])

    assert {:file_write, %{path: "link"}} = classify(:file, :make_symlink, ["target", "link"])

    assert {:file_write, %{path: "t"}} =
             classify(:file, :change_time, ["t", {{2026, 1, 1}, {0, 0, 0}}])
  end

  test "install locations, crypto, native loading, Elixir version, integrity and config" do
    assert {:install, %{what: :lib_dir, app: :kernel}} = classify(:code, :lib_dir, [:kernel])
    assert {:install, %{what: :root_dir}} = classify(:code, :root_dir, [])
    assert {:crypto, %{}} = classify(:crypto, :info_lib, [])
    assert {:native, %{path: "priv/x"}} = classify(:erlang, :load_nif, [~c"priv/x", 0])
    assert {:elixir_version, %{}} = classify(System, :version, [])

    assert {:elixir_version, %{left: ~s("1.19.3"), right: ~s(">= 1.19.0")}} =
             classify(Version, :match?, ["1.19.3", ">= 1.19.0"])

    assert {:integrity, %{flag: "backtrace_depth"}} =
             classify(:erlang, :system_flag, [:backtrace_depth, 1])

    assert {:integrity, %{}} = classify(:dbg, :stop, [])

    assert {:config, %{app: "logger", key: "level"}} =
             classify(:application, :get_env, [:logger, :level])

    assert {:config, %{all: true}} = classify(:application, :get_all_env, [:logger])
  end

  test "probes of whether a module is or can be loaded, never in the patterns" do
    probes = :ncc_tracer_channels.probe_mfas()
    patterns = :ncc_tracer_channels.patterns()
    assert length(probes) == 8
    for mfa <- probes, do: refute(mfa in patterns, inspect(mfa))

    for {m, f, args} <- [
          {:code, :ensure_loaded, [:dbg]},
          {:code, :is_loaded, [:dbg]},
          {:code, :which, [:dbg]},
          {:code, :module_status, [:dbg]},
          {:code, :get_object_code, [:dbg]},
          {:code, :load_file, [:dbg]},
          {:erlang, :module_loaded, [:dbg]},
          {:erlang, :function_exported, [:dbg, :p, 2]}
        ] do
      assert {:probe, %{module: "dbg"}} == classify(m, f, args)
    end

    assert {:probe, %{module: ~s(<<"x">>)}} == classify(:code, :which, ["x"])
    # The install channel's code reads keep their own channel.
    assert {:install, %{what: :lib_dir}} = classify(:code, :lib_dir, [:kernel])
    assert {:install, %{what: :priv_dir}} = classify(:code, :priv_dir, [:kernel])
    assert {:install, %{what: :get_path}} = classify(:code, :get_path, [])
  end

  # The probes outside probe_mfas/0, always patterned: where a file is on
  # the code path, what the path holds, and what the application controller
  # knows of an application (loading, keys, running).
  test "code path and application probes" do
    patterns = :ncc_tracer_channels.patterns()

    for mfa <- [
          {:code, :where_is_file, 1},
          {:code, :where_is_file, 2},
          {:code, :all_available, 0},
          {:application_controller, :load_application, 1},
          {:application_controller, :get_key, 2},
          {:application_controller, :get_all_key, 1},
          {:application_controller, :is_running, 1},
          {:application_controller, :start_application, 2},
          {:application_controller, :start_application_request, 2},
          {:application_controller, :get_application_module, 1},
          {:application_controller, :which_applications, 0},
          {:application_controller, :which_applications, 1}
        ],
        do: assert(mfa in patterns, inspect(mfa))

    assert {:probe, %{module: "mnesia"}} == classify(:code, :where_is_file, [~c"mnesia.beam"])

    assert {:probe, %{module: "Elixir.Foo"}} ==
             classify(:code, :where_is_file, ["Elixir.Foo.beam"])

    assert {:app_probe, %{app: "mnesia"}} == classify(:code, :where_is_file, [~c"mnesia.app"])

    assert {:install, %{what: :where_is_file, file: "include/x.hrl"}} ==
             classify(:code, :where_is_file, [~c"include/x.hrl"])

    assert {:install, %{what: :where_is_file}} ==
             classify(:code, :where_is_file, [[~c"/p"], ~c"mnesia.beam"])

    assert {:install, %{what: :all_available}} == classify(:code, :all_available, [])

    # Round 2 (R1-D): loading modules by name through the code path, which
    # code:load_file/1 does by local calls (a probe_mfas/0 entry), and the
    # list forms: a host read.
    for f <- [:atomic_load, :prepare_loading] do
      assert {:code, f, 1} in patterns
      assert {:install, %{what: f}} == classify(:code, f, [[:mnesia]])
    end

    for {f, args} <- [
          load_application: [:mnesia],
          get_key: [:mnesia, :vsn],
          get_all_key: [:mnesia],
          is_running: [:mnesia],
          start_application: [:mnesia, :temporary],
          start_application_request: [:mnesia, :temporary]
        ],
        do: assert({:app_probe, %{app: "mnesia"}} == classify(:application_controller, f, args))

    assert {:app_probe, %{app: "fx"}} ==
             classify(:application_controller, :load_application, [{:application, :fx, []}])

    assert {:app_probe, %{app: ~s(<<"x">>)}} ==
             classify(:application_controller, :get_key, ["x", :vsn])

    assert {:probe, %{module: "mnesia_lib"}} ==
             classify(:application_controller, :get_application_module, [:mnesia_lib])

    assert {:install, %{what: :which_applications}} ==
             classify(:application_controller, :which_applications, [])

    assert {:install, %{what: :which_applications}} ==
             classify(:application_controller, :which_applications, [5000])
  end

  test "listing the loaded modules is its own channel, always patterned" do
    patterns = :ncc_tracer_channels.patterns()

    for {m, f} <- [
          code: :all_loaded,
          erlang: :loaded,
          code: :module_status,
          code: :modified_modules
        ] do
      assert {m, f, 0} in patterns
      assert {:loaded_modules, %{}} == classify(m, f, [])
    end
  end

  test "nested compiles and diagnostics captures are their own channel" do
    patterns = :ncc_tracer_channels.patterns()

    for {m, f, args} <- [
          {Code, :compile_string, ["x", "nofile"]},
          {Code, :compile_quoted, [:ok]},
          {Code, :compile_file, ["x.ex"]},
          {Code, :require_file, ["x.ex", "."]},
          {Code, :eval_string, ["1", [], []]},
          {Code, :eval_quoted, [:ok]},
          {Code, :eval_file, ["x.exs"]},
          {Code, :with_diagnostics, [[], :f]},
          {Kernel.ParallelCompiler, :compile, [[]]},
          {Code, :eval_quoted_with_env, [:ok, [], %{}]},
          {Code, :eval_quoted_with_env, [:ok, [], %{}, []]},
          {Code, :load_file, ["x.exs"]},
          {Code, :load_file, ["x.exs", "."]},
          {:elixir_compiler, :string, ["1", "nofile", :f]},
          {:elixir_compiler, :quoted, [:ok, "nofile", :f]},
          {:elixir_compiler, :file, ["x.ex", :f]},
          # S23 review round 1 (B1, F4): the primitives under them, which can
          # compile a module body under any file name.
          {:elixir_compiler, :compile, [:ok, [], [], %{}]},
          {:elixir_compiler, :interpret, [:ok, [], %{}]}
        ] do
      assert {:nested_compile, %{}} == classify(m, f, args)
      assert {m, f, length(args)} in patterns or {m, :_, :_} in patterns
    end

    # Into the type checker, any function: the tracer patterns every export.
    assert {:nested_compile, %{}} ==
             classify(Module.ParallelChecker, :fetch_export, [1, 2, 3, 4, 5])

    assert {:nested_compile, %{}} == classify(Module.ParallelChecker, :verify, [:f])
    assert {:nested_compile, %{}} == classify(Module.Types.Descr, :union, [1, 2])
    assert {:nested_compile, %{}} == classify(Module.Types, :warnings, [1, 2, 3, 4, 5, 6])
    assert {:nested_compile, %{}} == classify(:elixir_compiler, :string, [1, 2, 3])
    assert :unknown == classify(:elixir_compiler, :get_opt, [:x])
    assert :unknown == classify(Code, :ensure_loaded?, [:x])
    assert :unknown == classify(Module, :concat, [A, B])
  end

  # S23 review round 1 (B1): every module compile, with the file its Env
  # names; the judge keeps one in `NccWorker.Portability.Context`'s
  # `module_compiles` unless a module body made it in its own file.
  test "a module compile is recorded with its Env's file" do
    patterns = :ncc_tracer_channels.patterns()
    assert {:elixir_module, :compile, 6} in patterns

    env = %{__ENV__ | file: "/deps/x/priv/forged.ex"}

    assert {:module_compile, %{file: "/deps/x/priv/forged.ex"}} ==
             classify(:elixir_module, :compile, [[], X, :ok, [], false, env])

    assert {:module_compile, %{file: :null}} ==
             classify(:elixir_module, :compile, [[], X, :ok, [], false, %{}])

    assert :unknown == classify(:elixir_module, :next_counter, [nil])

    # Module.eval_quoted/2,3,4 (S23 review F4): code evaluated in a module's
    # body under any file and line.
    for args <- [[X, :ok], [X, :ok, []], [X, :ok, [], [file: "priv/forged.ex"]]] do
      assert {:module_compile, %{eval: true}} == classify(Module, :eval_quoted, args)
      assert {Module, :eval_quoted, length(args)} in patterns
    end
  end

  # S23 review round 2 (I3): package code loading a module itself (a
  # hand-made `elixir_compiler_N` module body under any file name); the
  # compiler's own loads (through `code:load_binary/3` from its frames) are
  # filtered by the tracer, and the judge keeps the rest in `module_compiles`.
  test "a module load is a module compile, with the module it loads" do
    patterns = :ncc_tracer_channels.patterns()

    for {m, f, args} <- [
          {:erlang, :load_module, [:elixir_compiler_77, <<>>]},
          {:erlang, :prepare_loading, [:elixir_compiler_77, <<>>]},
          {:code, :load_binary, [:elixir_compiler_77, ~c"x", <<>>]},
          {:code, :load_abs, [~c"/x/elixir_compiler_77"]},
          {:code, :load_abs, [~c"/x/elixir_compiler_77", :elixir_compiler_77]}
        ] do
      assert {:module_compile, %{load: true}} = classify(m, f, args), inspect({m, f})
      assert {m, f, length(args)} in patterns
    end

    assert {:module_compile, %{load: true, module: "elixir_compiler_77"}} =
             classify(:erlang, :load_module, [:elixir_compiler_77, <<>>])
  end

  # Mix's compile entry points return the compile's diagnostics to their
  # caller: running a compile task, and registering a hook that receives
  # them (Mix.Task.Compiler.after_compiler/2, which only prepends it to the
  # project stack). Patterned only where Mix has loaded them already.
  test "Mix's compile entry points are nested compiles" do
    mix = :ncc_tracer_channels.mix_patterns()

    for {m, f, args} <- [
          {Mix.Task, :run, ["compile.elixir"]},
          {Mix.Task, :run, ["compile", ["--force"]]},
          {Mix.Task, :rerun, ["compile.all"]},
          {Mix.Task, :rerun, [:"compile.elixir", []]},
          {Mix.Task, :run, ["deps.compile", []]},
          {Mix.Task, :run, ["fx.compile_it", []]},
          {Mix.ProjectStack, :prepend_after_compiler, [:elixir, :f]}
        ] do
      assert {:nested_compile, %{}} == classify(m, f, args), inspect({m, f, args})
      assert {m, f, length(args)} in mix
    end

    for args <- [["deps.loadpaths"], ["loadpaths", []], [:help, []], [~c"x", []], [1]],
        do: assert(:unknown == classify(Mix.Task, :run, args), inspect(args))

    assert :unknown == classify(Mix.ProjectStack, :peek, [])

    # `:persistent_term` for Mix's project cache (S24 fix round 2);
    # GenServer and `:gen_server` for raw calls to Mix.ProjectStack (round 5).
    assert Enum.sort(Enum.uniq(for {m, _, _} <- mix, do: m)) ==
             [
               GenServer,
               Mix,
               Mix.Project,
               Mix.ProjectStack,
               Mix.State,
               Mix.Task,
               :ets,
               :gen_server,
               :persistent_term
             ]

    refute :ncc_tracer_channels.mix_entry(GenServer)
    refute :ncc_tracer_channels.mix_entry(:gen_server)

    assert :ncc_tracer_channels.mix_entry(Mix.Task)
    assert :ncc_tracer_channels.mix_entry(Mix.ProjectStack)
    assert :ncc_tracer_channels.mix_entry(Mix.Project)
    refute :ncc_tracer_channels.mix_entry(Mix.Dep)
  end

  # Item 2's gap: Mix state read through a module name no grep sees.
  test "Mix.target and Mix.Project's path and config functions are mix_state" do
    mix = :ncc_tracer_channels.mix_patterns()

    for {f, a} <- [target: 0, target: 1],
        do: assert({Mix, f, a} in mix)

    for f <- [
          :build_path,
          :app_path,
          :compile_path,
          :manifest_path,
          :consolidation_path,
          :deps_config,
          :config
        ],
        a <- [0, 1],
        do: assert({Mix.Project, f, a} in mix)

    # S24 fix round 1 (B2): the config a dependency compiles under holds its
    # build paths (`deps_app_path`, `deps_build_path`, `consolidation_path`).
    assert {:mix_state, %{fun: "deps_config"}} = classify(Mix.Project, :deps_config, [])
    assert {:mix_state, %{fun: "config"}} = classify(Mix.Project, :config, [])
    assert {:mix_state, %{fun: "config"}} = classify(Mix.Project, :config, [[]])

    # Design S24 I4: the two that reach the others from a Mix frame.
    assert {:mix_state, %{fun: "manifest_path"}} = classify(Mix.Project, :manifest_path, [])

    assert {:mix_state, %{fun: "consolidation_path"}} =
             classify(Mix.Project, :consolidation_path, [[]])

    assert {:mix_state, %{fun: "target"}} = classify(Mix, :target, [])
    assert {:mix_state, %{fun: "build_path"}} = classify(Mix.Project, :build_path, [[]])
    assert :unknown = classify(Mix.Project, :get, [])
  end

  test "Mix.State and its table are mix_state only for the target key" do
    mix = :ncc_tracer_channels.mix_patterns()

    for mfa <- [
          {Mix.State, :get, 1},
          {Mix.State, :get, 2},
          {Mix.State, :fetch, 1},
          {:ets, :lookup, 2},
          {:ets, :lookup_element, 3},
          {:ets, :lookup_element, 4}
        ],
        do: assert(mfa in mix, inspect(mfa))

    for {m, f, args} <- [
          {Mix.State, :get, [:target]},
          {Mix.State, :get, [:target, :host]},
          {Mix.State, :fetch, [:target]},
          {:ets, :lookup, [Mix.State, :target]},
          {:ets, :lookup_element, [Mix.State, :target, 2]},
          {:ets, :lookup_element, [Mix.State, :target, 2, :host]}
        ],
        do: assert({:mix_state, %{fun: "target"}} == classify(m, f, args), inspect({m, f}))

    for {m, f, args} <- [
          {Mix.State, :get, [:env, :prod]},
          {:ets, :lookup, [Mix.State, :env]},
          {:ets, :lookup, [:other, :target]}
        ],
        do: assert(:unknown == classify(m, f, args), inspect({m, f, args}))

    for {m, f, a} <- [{Mix.State, :get, 2}, {:ets, :lookup, 2}, {Mix, :target, 0}],
        do: assert(:ncc_tracer_channels.mix_state(m, f, a), inspect({m, f, a}))

    # By table id too: the head matches any table's target key, guarded.
    assert [{[Mix.State, :target], []}, {[:"$1", :target], [{:is_reference, :"$1"}]}] =
             :ncc_tracer_channels.mix_state_heads({:ets, :lookup, 2})

    refute :ncc_tracer_channels.mix_state(Mix.Task, :run, 1)
  end

  # S24 fix round 2 (review R1-I1): a write to Mix's own state (its project
  # cache in `:persistent_term`, its table) is mix_state too, only for Mix's
  # keys and table; Mix's own writes are dropped like its reads.
  test "a write to Mix.State, its cache or its table is a mix_state write" do
    mix = :ncc_tracer_channels.mix_patterns()

    for mfa <- [
          {Mix.State, :put, 2},
          {Mix.State, :update, 2},
          {Mix.State, :write_cache, 2},
          {Mix.State, :delete_cache, 1},
          {Mix.State, :clear_cache, 0},
          {:persistent_term, :put, 2},
          {:persistent_term, :erase, 1},
          {:ets, :insert, 2},
          {:ets, :insert_new, 2},
          {:ets, :delete, 1},
          {:ets, :delete, 2},
          {:ets, :delete_object, 2},
          {:ets, :delete_all_objects, 1}
        ],
        do: assert(mfa in mix, inspect(mfa))

    for {m, f, args} <- [
          {Mix.State, :put, [:remote_converger, X]},
          {Mix.State, :update, [:k, &Function.identity/1]},
          {Mix.State, :write_cache, [{:app, :fx}, {X, "mix.exs"}]},
          {Mix.State, :delete_cache, [{:app, :fx}]},
          {Mix.State, :clear_cache, []},
          {:persistent_term, :put, [{Mix.State, {:app, :fx}}, {X, "mix.exs"}]},
          {:persistent_term, :erase, [{Mix.State, {:app, :fx}}]},
          {:ets, :insert, [Mix.State, {:target, :rpi4}]},
          {:ets, :insert_new, [Mix.State, {:k, 1}]},
          {:ets, :delete, [Mix.State]},
          {:ets, :delete, [Mix.State, :target]},
          {:ets, :delete_object, [Mix.State, {:k, 1}]},
          {:ets, :delete_all_objects, [Mix.State]}
        ],
        do: assert({:mix_state, %{fun: "write"}} = classify(m, f, args), inspect({m, f, args}))

    # Any other key or table is no Mix state.
    for {m, f, args} <- [
          {:persistent_term, :put, [{Other, :k}, 1]},
          {:persistent_term, :put, [:k, 1]},
          {:ets, :insert, [:other, {:k, 1}]}
        ],
        do: assert(:unknown == classify(m, f, args), inspect({m, f, args}))

    # The heads keep every other call out of the trace.
    assert [{[{Mix.State, :_}, :_], []}] =
             :ncc_tracer_channels.mix_state_heads({:persistent_term, :put, 2})

    # (And, S24 round 4, the compiler options' table: compiler_option/2.)
    assert [{[Mix.State, :_], []}, {[:elixir_config, :_], []}] =
             :ncc_tracer_channels.mix_state_heads({:ets, :insert, 2})

    refute :ncc_tracer_channels.mix_entry(:persistent_term)
  end

  # S24 round 3: Mix's table reached without its name (the calls that give
  # its id, `:ets.all/0` that gives its name), every other ets write to it,
  # and every read of its whole content (which holds the target). A write or
  # a reach is a mix_state write; a whole-content read is a target read.
  # By name here; by its id through mix_state_tid_heads/2, which the tracer
  # fills with the id it finds at the start.
  test "Mix's table reached without its name, written or read whole" do
    mix = :ncc_tracer_channels.mix_patterns()

    reach = [
      {:ets, :whereis, [Mix.State]},
      {:ets, :info, [Mix.State]},
      {:ets, :info, [Mix.State, :id]},
      {:ets, :all, []}
    ]

    writes = [
      {:ets, :update_element, [Mix.State, :env, {2, :prod}]},
      {:ets, :update_element, [Mix.State, :env, {2, :prod}, {:env, :dev}]},
      {:ets, :update_counter, [Mix.State, :k, 1]},
      {:ets, :update_counter, [Mix.State, :k, 1, {:k, 0}]},
      {:ets, :select_delete, [Mix.State, []]},
      {:ets, :select_replace, [Mix.State, []]},
      {:ets, :match_delete, [Mix.State, {:_, :_}]},
      {:ets, :rename, [Mix.State, :other]},
      {:ets, :setopts, [Mix.State, []]},
      {:ets, :give_away, [Mix.State, self(), :x]},
      {:ets, :init_table, [Mix.State, &Function.identity/1]},
      {:ets, :from_dets, [Mix.State, :d]}
    ]

    reads = [
      {:ets, :tab2list, [Mix.State]},
      {:ets, :match, [Mix.State, {:target, :"$1"}]},
      {:ets, :match, [Mix.State, {:target, :"$1"}, 1]},
      {:ets, :match_object, [Mix.State, {:target, :_}]},
      {:ets, :match_object, [Mix.State, {:target, :_}, 1]},
      {:ets, :select, [Mix.State, []]},
      {:ets, :select, [Mix.State, [], 1]},
      {:ets, :select_reverse, [Mix.State, []]},
      {:ets, :select_reverse, [Mix.State, [], 1]},
      {:ets, :select_count, [Mix.State, []]},
      {:ets, :foldl, [&Kernel.+/2, 0, Mix.State]},
      {:ets, :foldr, [&Kernel.+/2, 0, Mix.State]},
      {:ets, :take, [Mix.State, :target]},
      {:ets, :first_lookup, [Mix.State]},
      {:ets, :last_lookup, [Mix.State]},
      {:ets, :next_lookup, [Mix.State, :env]},
      {:ets, :prev_lookup, [Mix.State, :env]},
      {:ets, :tab2file, [Mix.State, ~c"/tmp/x"]},
      {:ets, :tab2file, [Mix.State, ~c"/tmp/x", []]},
      {:ets, :to_dets, [Mix.State, :d]}
    ]

    for {m, f, args} <- reach ++ writes ++ reads do
      assert {m, f, length(args)} in mix, inspect({m, f, length(args)})
      assert :ncc_tracer_channels.mix_state(m, f, length(args)), inspect({m, f})
    end

    for {m, f, args} <- reach ++ writes,
        do: assert({:mix_state, %{fun: "write"}} == classify(m, f, args), inspect({m, f, args}))

    for {m, f, args} <- reads,
        do: assert({:mix_state, %{fun: "target"}} == classify(m, f, args), inspect({m, f, args}))

    # Any other table is nothing.
    for {m, f, args} <- [
          {:ets, :whereis, [:other]},
          {:ets, :info, [:other, :id]},
          {:ets, :tab2list, [:other]},
          {:ets, :foldl, [&Kernel.+/2, 0, :other]},
          {:ets, :update_element, [:other, :k, {2, 1}]}
        ],
        do: assert(:unknown == classify(m, f, args), inspect({m, f, args}))

    # The heads name the table where each call takes it; ets:all/0 has none.
    assert [{[Mix.State], []}] = :ncc_tracer_channels.mix_state_heads({:ets, :whereis, 1})
    assert [{[Mix.State, :_], []}] = :ncc_tracer_channels.mix_state_heads({:ets, :info, 2})
    assert [{[:_, :_, Mix.State], []}] = :ncc_tracer_channels.mix_state_heads({:ets, :foldl, 3})
    assert [{[], []}] = :ncc_tracer_channels.mix_state_heads({:ets, :all, 0})

    # By id: the same heads with the id where the name was; none for a call
    # that takes no table or only a name, nor for the target lookups, whose
    # heads take any id already.
    tid = make_ref()
    assert [{[^tid, :_], []}] = :ncc_tracer_channels.mix_state_tid_heads({:ets, :insert, 2}, tid)
    assert [{[^tid], []}] = :ncc_tracer_channels.mix_state_tid_heads({:ets, :tab2list, 1}, tid)

    assert [{[:_, :_, ^tid], []}] =
             :ncc_tracer_channels.mix_state_tid_heads({:ets, :foldr, 3}, tid)

    assert [{[^tid, :_], []}] = :ncc_tracer_channels.mix_state_tid_heads({:ets, :info, 2}, tid)

    for mfa <- [
          {:ets, :whereis, 1},
          {:ets, :all, 0},
          {:ets, :lookup, 2},
          {:persistent_term, :put, 2},
          {Mix.State, :put, 2},
          {Mix.Project, :build_path, 0}
        ],
        do: assert([] == :ncc_tracer_channels.mix_state_tid_heads(mfa, tid), inspect(mfa))
  end

  # S24 round 4 (review R3-B1): code a package leaves to run later, outside
  # its own window: a timer that applies a function or sends a message, a
  # logger or event handler, a process state replaced or code changed by a
  # system message. `deferred`, a tamper for the reviewed rules.
  test "timers, handlers and replaced process state are deferred code" do
    patterns = :ncc_tracer_channels.patterns()

    calls = [
      {:timer, :apply_after, [3, Kernel, :node, []]},
      {:timer, :apply_after, [3, fn -> :ok end]},
      {:timer, :apply_after, [3, fn _ -> :ok end, [1]]},
      {:timer, :apply_interval, [3, Kernel, :node, []]},
      {:timer, :apply_interval, [3, fn -> :ok end]},
      {:timer, :apply_interval, [3, fn _ -> :ok end, [1]]},
      {:timer, :apply_repeatedly, [3, Kernel, :node, []]},
      {:timer, :apply_repeatedly, [3, fn -> :ok end]},
      {:timer, :apply_repeatedly, [3, fn _ -> :ok end, [1]]},
      {:timer, :send_after, [3, :msg]},
      {:timer, :send_after, [3, self(), :msg]},
      {:timer, :send_interval, [3, :msg]},
      {:timer, :send_interval, [3, self(), :msg]},
      {:erlang, :send_after, [3, self(), :msg]},
      {:erlang, :send_after, [3, self(), :msg, []]},
      {:erlang, :start_timer, [3, self(), :msg]},
      {:erlang, :start_timer, [3, self(), :msg, []]},
      {:logger, :add_handler, [:h, Kernel, %{}]},
      {:logger, :add_primary_filter, [:f, {&Function.identity/1, []}]},
      {:logger, :add_handler_filter, [:default, :f, {&Function.identity/1, []}]},
      {:gen_event, :add_handler, [:m, Kernel, []]},
      {:gen_event, :add_sup_handler, [:m, Kernel, []]},
      {:gen_event, :swap_handler, [:m, {A, 1}, {B, 2}]},
      {:gen_event, :swap_sup_handler, [:m, {A, 1}, {B, 2}]},
      {:sys, :replace_state, [Mix.ProjectStack, &Function.identity/1]},
      {:sys, :replace_state, [Mix.ProjectStack, &Function.identity/1, 5000]},
      {:sys, :change_code, [:p, M, :v, :x]},
      {:sys, :change_code, [:p, M, :v, :x, 5000]}
    ]

    for {m, f, args} <- calls do
      assert {m, f, length(args)} in patterns, inspect({m, f, length(args)})
      assert {:deferred, %{}} == classify(m, f, args), inspect({m, f, args})
    end

    assert :unknown == classify(:timer, :sleep, [1])
    assert :unknown == classify(:timer, :tc, [&Function.identity/1, [1]])
  end

  # S24 round 4: Mix's project stack holds the config the next project
  # pushed takes (`post_config`, merged on push: aliases, compilers,
  # elixirc_options) and the callbacks Mix runs later: package writes to it
  # are Mix state writes. Reads (peek, config_files, ...) are not.
  test "Mix.ProjectStack's writers are mix_state writes" do
    mix = :ncc_tracer_channels.mix_patterns()

    writes = [
      {:on_clean_slate, [fn -> :ok end]},
      {:clear_stack, []},
      {:post_config, [[aliases: []]]},
      {:pop_post_config, [:state_loader]},
      {:merge_config, [[aliases: []]]},
      {:on_recursing_root, [fn -> :ok end]},
      {:loaded_config, [[], []]},
      {:reset_config_mtime, []},
      {:compile_env, [[]]},
      {:pop_after_compiler, [:elixir]},
      {:pop, []},
      {:push, [X.MixProject, [], "mix.exs"]}
    ]

    for {f, args} <- writes do
      assert {Mix.ProjectStack, f, length(args)} in mix, inspect(f)
      assert :ncc_tracer_channels.mix_state(Mix.ProjectStack, f, length(args)), inspect(f)

      assert {:mix_state, %{fun: "write"}} == classify(Mix.ProjectStack, f, args), inspect(f)
    end

    for {f, args} <- [peek: [], config_files: [], project_file: [], recursing: []],
        do: refute(:ncc_tracer_channels.mix_state(Mix.ProjectStack, f, length(args)), inspect(f))
  end

  # S24 round 4: the compiler options live in the `elixir_config` table,
  # which `:elixir_config` writes from its own server process whoever asked:
  # every ets write to it, by name or by the id it had at the start, is
  # patterned (`table_heads/3`), and compiler_option/2 says whether a write
  # can make code run in a later compile (a non-empty `tracers` list, a fun
  # in `parser_options`, or anything it cannot read: fail closed).
  test "an ets write to elixir_config is a compiler option write, hooked or not" do
    assert [{[Mix.State, :_], []}, {[:elixir_config, :_], []}] =
             :ncc_tracer_channels.mix_state_heads({:ets, :insert, 2})

    assert [{[Mix.State], []}] = :ncc_tracer_channels.mix_state_heads({:ets, :tab2list, 1})

    tid = make_ref()
    assert [{[^tid, :_], []}] = :ncc_tracer_channels.config_tid_heads({:ets, :insert, 2}, tid)

    assert [{[^tid, :_, :_], []}] =
             :ncc_tracer_channels.config_tid_heads({:ets, :update_element, 3}, tid)

    for mfa <- [{:ets, :tab2list, 1}, {:ets, :whereis, 1}, {:ets, :lookup, 2}, {:ets, :all, 0}],
        do: assert([] == :ncc_tracer_channels.config_tid_heads(mfa, tid), inspect(mfa))

    fun = fn a, _ -> {:ok, a} end

    for {f, args, hook} <- [
          {:insert, [:elixir_config, {:tracers, []}], false},
          {:insert, [:elixir_config, {:tracers, [X]}], true},
          {:insert, [:elixir_config, {:tracers, :bad}], true},
          {:insert, [:elixir_config, {:ignore_module_conflict, true}], false},
          {:insert, [:elixir_config, {:parser_options, [columns: true]}], false},
          {:insert, [:elixir_config, {:parser_options, [static_atoms_encoder: fun]}], true},
          {:insert, [:elixir_config, {:parser_options, [x: {[{:y, [fun]}]}]}], true},
          {:insert, [:elixir_config, [{:docs, true}, {:tracers, [X]}]], true},
          {:insert, [:elixir_config, [{:docs, true}, {:debug_info, true}]], false},
          {:insert, [:elixir_config, :odd], true},
          {:insert_new, [:elixir_config, {:tracers, [X]}], true},
          {:update_element, [:elixir_config, :tracers, {2, [X]}], true},
          {:update_element, [:elixir_config, :docs, {2, false}], false},
          {:update_element, [:elixir_config, :parser_options, {2, []}, {:parser_options, []}],
           true},
          {:delete, [:elixir_config, :tracers], false},
          {:delete_object, [:elixir_config, {:docs, true}], false},
          {:match_delete, [:elixir_config, {:docs, :_}], false},
          {:select_delete, [:elixir_config, []], false},
          {:update_counter, [:elixir_config, :k, 1], false},
          {:select_replace, [:elixir_config, []], true},
          {:rename, [:elixir_config, :x], true},
          {:delete, [:elixir_config], true},
          {:delete_all_objects, [:elixir_config], true},
          {:init_table, [:elixir_config, fun], true},
          {:from_dets, [:elixir_config, :d], true},
          {:setopts, [:elixir_config, []], true},
          {:give_away, [:elixir_config, self(), :x], true}
        ] do
      assert {:compiler_option, ^hook} = :ncc_tracer_channels.compiler_option(f, args),
             inspect({f, args})
    end

    for {f, args} <- [
          {:insert, [Mix.State, {:k, 1}]},
          {:insert, [:other, {:tracers, [X]}]},
          {:lookup, [:elixir_config, :tracers]},
          {:tab2list, [:elixir_config]}
        ],
        do: assert(:none == :ncc_tracer_channels.compiler_option(f, args), inspect({f, args}))
  end

  # S24 round 5 (Fable residual): `:telemetry.attach/4` and `attach_many/4`
  # leave package code to run in whatever process emits the event. telemetry
  # is a package, loaded only once its window built it: patterned then
  # (late_patterns/1), never from the start.
  test "telemetry's attach calls are deferred code, patterned once telemetry is built" do
    for f <- [:attach, :attach_many] do
      assert {:deferred, %{}} == classify(:telemetry, f, ["h", [:e], &Function.identity/1, nil])
      refute {:telemetry, f, 4} in :ncc_tracer_channels.patterns()
    end

    assert :ncc_tracer_channels.late_patterns("telemetry") ==
             [{:telemetry, :attach, 4}, {:telemetry, :attach_many, 4}]

    assert :ncc_tracer_channels.late_patterns("other") == []
    assert :unknown == classify(:telemetry, :execute, [[:e], %{}, %{}])
  end

  # S24 round 5 (review R4-I1): `Module.create/3` names the module it
  # defines, which the reviewed rules compare with the closure's builds.
  test "Module.create/3 is a nested compile that names its module" do
    assert {:nested_compile, %{module: "Elixir.Foo.Bar"}} ==
             classify(Module, :create, [Foo.Bar, :ok, []])

    assert {:nested_compile, %{module: "<<\"x\">>"}} == classify(Module, :create, ["x", :ok, []])
  end

  # S24 round 5 (Fable residual, Opus M2): a call to Mix.ProjectStack's
  # server that does not go through its API (`GenServer.call/cast`,
  # `:gen_server.call/cast`, by its name or by the pid it had at the start)
  # is a Mix state write: its handler runs the fun it is given, inside the
  # stack's own process. Heads keep every other server out.
  test "a raw call to Mix.ProjectStack's server is a mix_state write" do
    mix = :ncc_tracer_channels.mix_patterns()

    calls = [
      {GenServer, :call, [Mix.ProjectStack, {:update_state, &Function.identity/1}]},
      {GenServer, :call, [Mix.ProjectStack, {:get_stack, &Function.identity/1}, 5000]},
      {GenServer, :cast, [Mix.ProjectStack, :x]},
      {:gen_server, :call, [Mix.ProjectStack, {:update_stack, &Function.identity/1}]},
      {:gen_server, :call, [Mix.ProjectStack, :x, :infinity]},
      {:gen_server, :cast, [Mix.ProjectStack, :x]}
    ]

    for {m, f, args} <- calls do
      assert {m, f, length(args)} in mix, inspect({m, f})
      assert :ncc_tracer_channels.mix_state(m, f, length(args))
      assert {:mix_state, %{fun: "write"}} == classify(m, f, args), inspect({m, f, args})
      head = [Mix.ProjectStack | List.duplicate(:_, length(args) - 1)]
      assert [{^head, []}] = :ncc_tracer_channels.mix_state_heads({m, f, length(args)})
    end

    pid = self()

    assert [{[^pid, :_], []}] =
             :ncc_tracer_channels.stack_pid_heads({GenServer, :call, 2}, pid)

    assert [] == :ncc_tracer_channels.stack_pid_heads({:ets, :insert, 2}, pid)

    for {m, f, args} <- [{GenServer, :call, [:other, :x]}, {:gen_server, :cast, [self(), :x]}],
        do: assert(:unknown == classify(m, f, args), inspect({m, f, args}))

    # Mix.ProjectStack's own API: its requests carry a local fun of its own
    # (the API reaches GenServer.call by tail call, so no frame tells).
    # A capture of one of its functions is no fun it made itself.
    assert {:mix_state, %{fun: "write"}} ==
             classify(GenServer, :call, [Mix.ProjectStack, {:get_stack, &Mix.ProjectStack.peek/0}])

    {:ok, local} = stack_local_fun()

    for {m, args} <- [
          {GenServer, [Mix.ProjectStack, {:get_stack, local}]},
          {GenServer, [Mix.ProjectStack, {:update_state, local}, :infinity]},
          {:gen_server, [Mix.ProjectStack, {:update_stack, local}, :infinity]}
        ],
        do: assert(:unknown == classify(m, :call, args), inspect({m, args}))

    assert {:mix_state, %{fun: "write"}} ==
             classify(GenServer, :cast, [Mix.ProjectStack, {:get_stack, local}])
  end

  # A local fun Mix.ProjectStack itself made, as its API hands its server:
  # taken from the stack's own call, traced in this VM.
  defp stack_local_fun do
    parent = self()
    s = :trace.session_create(:ncc_s24_stack_fun, parent, [])

    try do
      :trace.process(s, Process.whereis(Mix.ProjectStack), true, [:call])
      :trace.function(s, {Mix.ProjectStack, :handle_call, 3}, [], [:local])
      Mix.ProjectStack.peek()

      receive do
        {:trace, _, :call, {Mix.ProjectStack, :handle_call, [{_tag, fun}, _from, _state]}} ->
          {:ok, fun}
      after
        2000 -> :error
      end
    after
      :trace.session_destroy(s)
    end
  end

  test "patterned/3 says whether a call has a channel's pattern" do
    assert :ncc_tracer_channels.patterned(:ssl, :connect, 3)
    assert :ncc_tracer_channels.patterned(:dbg, :tracer, 0)
    refute :ncc_tracer_channels.patterned(:ssl, :versions, 0)
    refute :ncc_tracer_channels.patterned(:httpc, :set_options, 1)
  end

  test "anything else is unknown, and odd arguments do not crash" do
    assert :unknown = classify(:lists, :reverse, [[1]])
    assert {:file_read, %{path: _}} = classify(:file, :read_file, [{:not, :a, :path}])
  end

  test "the session's own BIFs, the tracer, the probe and unsticking are integrity" do
    patterns = :ncc_tracer_channels.patterns()

    for mfa <- [
          {:erts_internal, :trace, 4},
          {:erts_internal, :trace_pattern, 4},
          {:erts_internal, :trace_session_destroy, 1},
          {:erts_internal, :trace_info, 3},
          {:ncc_tracer, :_, :_},
          {:ncc_tracer_probe, :fire, 1},
          {:code, :unstick_mod, 1},
          {:code, :unstick_dir, 1}
        ] do
      assert mfa in patterns, inspect(mfa)
    end

    assert {:integrity, %{}} = classify(:erts_internal, :trace_session_destroy, [{:x, 0}])

    assert {:integrity, %{}} =
             classify(:erts_internal, :trace_pattern, [{:x, 0}, {:os, :type, 0}, false, []])

    assert {:integrity, %{}} = classify(:ncc_tracer, :finish, ["ok"])
    assert {:integrity, %{}} = classify(:ncc_tracer_probe, :fire, [~c"__final__"])
    assert {:integrity, %{}} = classify(:code, :unstick_mod, [:os])

    assert {:erlang, :process_info, 2} in patterns
    assert {:integrity, %{}} = classify(:erlang, :process_info, [self()])
    assert {:integrity, %{}} = classify(:erlang, :process_info, [self(), :dictionary])
    assert {:integrity, %{}} = classify(:erlang, :process_info, [self(), {:dictionary, :k}])
    assert {:integrity, %{}} = classify(:erlang, :process_info, [self(), [:status, :backtrace]])
    assert {:integrity, %{}} = classify(:erlang, :process_info, [self(), :messages])
    assert :unknown = classify(:erlang, :process_info, [self(), [:status, :memory]])
  end

  test "config reads carry the exact atom names a compile_env item needs" do
    assert {:config,
            %{
              app: "phoenix_live_view",
              key: "root_tag_attribute",
              app_name: "phoenix_live_view",
              key_name: "root_tag_attribute",
              atoms: true
            }} = classify(:application, :get_env, [:phoenix_live_view, :root_tag_attribute, nil])

    # term_bin/1 quotes such atoms; the name is the atom's own text.
    assert {:config, %{key: "'Elixir.Foo'", key_name: "Elixir.Foo", atoms: true}} =
             classify(:application, :get_env, [:fx, Foo])

    # Erlang's `null` is the atom :null here; the report's JSON decode makes it nil.
    assert {:config, %{app_name: :null, atoms: false}} =
             classify(:application, :get_env, ["fx", :k])

    assert {:config, %{app: :null, key_name: "k", atoms: false}} =
             classify(:application, :get_env, [:k])

    assert {:config, %{all: true, app_name: "phoenix"}} =
             classify(:application, :get_all_env, [:phoenix])

    # No arguments to name, and a non-atom app: null, not a crash.
    assert {:config, %{all: true, app: :null, app_name: :null}} =
             classify(:application, :get_all_env, [])

    assert {:config, %{app_name: :null}} = classify(:application, :get_all_env, ["fx"])
  end

  describe "the value a read returned" do
    defp rec(term),
      do: term |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)

    test "os:getenv/1 records :error or {:ok, binary}" do
      assert :ncc_tracer_channels.returned_value(:os, :getenv, [~c"X"], {:value, false}) ==
               rec(:error)

      assert :ncc_tracer_channels.returned_value(:os, :getenv, [~c"X"], {:value, ~c"on"}) ==
               rec({:ok, "on"})
    end

    test "application:get_env/2 records the fetch_env shape" do
      assert :ncc_tracer_channels.returned_value(
               :application,
               :get_env,
               [:a, :k],
               {:value, :undefined}
             ) ==
               rec(:error)

      assert :ncc_tracer_channels.returned_value(
               :application,
               :get_env,
               [:a, :k],
               {:value, {:ok, 42}}
             ) ==
               rec({:ok, 42})
    end

    test "application:get_env/3 cannot tell its default from a set value" do
      assert :ncc_tracer_channels.returned_value(:application, :get_env, [:a, :k, 7], {:value, 7}) ==
               "default"

      assert :ncc_tracer_channels.returned_value(:application, :get_env, [:a, :k, 7], {:value, 8}) ==
               rec({:ok, 8})
    end

    test "a huge or non-unicode value is unrecordable, an exception records nothing" do
      big = String.to_charlist(String.duplicate("x", 70_000))

      assert :ncc_tracer_channels.returned_value(:os, :getenv, [~c"X"], {:value, big}) ==
               "unrecordable"

      assert :ncc_tracer_channels.returned_value(:os, :getenv, [~c"X"], {:value, [0xD800]}) ==
               "unrecordable"

      assert :ncc_tracer_channels.returned_value(:os, :getenv, [~c"X"], :exception) == :null
      assert :ncc_tracer_channels.recorded(String.duplicate("y", 70_000)) == "unrecordable"
    end

    test "only the three reads are return-traced" do
      assert :ncc_tracer_channels.returned_mfas() ==
               [{:os, :getenv, 1}, {:application, :get_env, 2}, {:application, :get_env, 3}]

      assert :ncc_tracer_channels.returned_mfa(:os, :getenv, 1)
      refute :ncc_tracer_channels.returned_mfa(:os, :getenv, 2)
    end
  end

  describe "the write channel" do
    # The classifier hands the tracer the value's ETF, which it stores once
    # (a value line) and names by value_id: never base64 it encodes here.
    defp etf(term), do: :erlang.term_to_binary(term, [:deterministic])

    test "env writes name the variable and the value set" do
      assert {:env_write, %{name: "X", value_etf: value} = arg} =
               :ncc_tracer_channels.classify(:os, :putenv, [~c"X", ~c"1"])

      assert value == etf({:ok, "1"})
      refute Map.has_key?(arg, :value)

      assert {:env_write, %{name: "X", value_etf: unset}} =
               :ncc_tracer_channels.classify(:os, :unsetenv, [~c"X"])

      assert unset == etf(:error)
    end

    test "a value that cannot be recorded is marked, with no ETF" do
      big = String.to_charlist(String.duplicate("x", 70_000))

      assert {:env_write, %{value: "unrecordable"} = arg} =
               :ncc_tracer_channels.classify(:os, :putenv, [~c"X", big])

      refute Map.has_key?(arg, :value_etf)

      assert {:env_write, %{value: "unrecordable"}} =
               :ncc_tracer_channels.classify(:os, :putenv, [~c"X", [0xD800]])

      assert {:config_write, %{value: "unrecordable"}} =
               :ncc_tracer_channels.classify(:application, :set_env, [
                 :a,
                 :k,
                 String.duplicate("y", 70_000)
               ])
    end

    test "config writes name the app and key and the value set" do
      assert {:config_write, %{app_name: "a", key_name: "k", value_etf: v}} =
               :ncc_tracer_channels.classify(:application, :set_env, [:a, :k, 1, []])

      assert v == etf({:ok, 1})

      assert {:config_write, %{value_etf: e}} =
               :ncc_tracer_channels.classify(:application, :unset_env, [:a, :k])

      assert e == etf(:error)

      assert {:config_write, %{all: true}} =
               :ncc_tracer_channels.classify(:application, :set_env, [[{:a, [k: 1]}]])
    end

    test "the writes are patterned" do
      for mfa <- [
            {:os, :putenv, 2},
            {:os, :unsetenv, 1},
            {:application, :set_env, 3},
            {:application, :set_env, 4},
            {:application, :unset_env, 2},
            {:application, :unset_env, 3},
            {:application, :set_env, 1},
            {:application, :set_env, 2}
          ] do
        assert mfa in :ncc_tracer_channels.patterns(), inspect(mfa)
      end
    end
  end

  # B1: an HTTP request's URL, for the build's selection: scheme, host, port
  # and path only (F13: a query, fragment or userinfo can hold a token and
  # is never recorded; such a URL is marked stripped), at most 2048 bytes,
  # never the headers.
  test "an httpc request records its plain URL, never its headers or a token" do
    url = "https://github.com/x/y/releases/download/v1/a.tar.gz"
    headers = [{~c"authorization", ~c"Bearer secret"}]

    for args <- [
          [String.to_charlist(url)],
          [url, :default],
          [:get, {String.to_charlist(url), headers}, [], []],
          [:get, {String.to_charlist(url), headers}, [], [], :default]
        ] do
      assert {:network, arg} = classify(:httpc, :request, args)
      assert arg == %{url: url}, inspect(args)
    end

    for {raw, plain} <- [
          {url <> "?token=secret", url},
          {url <> "#frag", url},
          {"https://user:secret@github.com/x/a.tar.gz", "https://github.com/x/a.tar.gz"},
          {"https://github.com:8443/a.tar.gz?X-Amz-Signature=abc",
           "https://github.com:8443/a.tar.gz"}
        ] do
      assert {:network, %{url: ^plain, url_stripped: true} = arg} =
               classify(:httpc, :request, [:get, {String.to_charlist(raw), []}, [], []])

      refute inspect(arg) =~ "secret", raw
    end

    long = "https://github.com/" <> String.duplicate("a", 2049)
    assert {:network, %{}} = classify(:httpc, :request, [long])
    assert {:network, arg} = classify(:httpc, :request, [long])
    refute Map.has_key?(arg, :url)
    assert {:network, %{}} = classify(:httpc, :request, ["not a url"])
  end
end
