-module(ncc_tracer_channels).
%% The primitives the compile-time trace watches (precompiled portability
%% spec, R1 channel table) and the short summary of one call that the tracer
%% writes when the call happens in user extent. Pure: no process, no I/O.
-export([patterns/0, probe_mfas/0, patterned/3, classify/3, chars/1, term_bin/1, module_load/3,
         checker_module/1, mix_patterns/0, mix_entry/1, mix_state/3, mix_state_heads/1,
         mix_state_tid_heads/2, config_tid_heads/2, compiler_option/2, deferred/3,
         stack_pid_heads/2, late_patterns/1,
         path_os_frames/0, path_os_frame/3, os_family_callers/0, checker_pool_frames/0,
         path_os_read/3, returned_mfas/0, returned_mfa/3, returned_value/4,
         returned_term/4, recorded/1, value_etf/1, value_b64/1]).

-define(READS, [{file, read_file}, {file, read_file_info}, {file, read_link_info},
                {file, read_link}, {file, read_link_all}, {file, list_dir},
                {file, list_dir_all}, {file, consult}, {prim_file, read_file},
                {prim_file, read_file_info}, {prim_file, read_link_info},
                {prim_file, list_dir}, {prim_file, list_dir_all}, {prim_file, read_link},
                {prim_file, read_link_all},
                {erl_prim_loader, get_file}, {erl_prim_loader, list_dir},
                {erl_prim_loader, read_file_info}]).
-define(WRITES, [{file, write_file}, {file, make_dir}, {file, write_file_info},
                 {file, change_mode}, {file, change_time}, {file, delete},
                 {file, del_dir}, {file, del_dir_r}, {prim_file, write_file},
                 {prim_file, make_dir}, {prim_file, write_file_info},
                 {prim_file, delete}, {prim_file, del_dir}]).
-define(WRITE_MODES, [write, append, exclusive, read_write]).

%% S24 round 4 (review R3-B1): code a package leaves to run later, outside
%% its own window, where no frame of it may be left on the stack that runs
%% it: a timer that applies a function or sends a message, a logger or
%% event handler, a process state replaced or code changed by a system
%% message. Recorded as `deferred` (deferred/3); a tamper for the reviewed
%% host reads and native releases (NccWorker.Portability). Only a call in
%% user extent is recorded, as for every channel.
-define(DEFERRED, [{timer, apply_after, [2, 3, 4]}, {timer, apply_interval, [2, 3, 4]},
                   {timer, apply_repeatedly, [2, 3, 4]}, {timer, send_after, [2, 3]},
                   {timer, send_interval, [2, 3]}, {erlang, send_after, [3, 4]},
                   {erlang, start_timer, [3, 4]}, {logger, add_handler, [3]},
                   {logger, add_primary_filter, [2]}, {logger, add_handler_filter, [3]},
                   {gen_event, add_handler, [3]}, {gen_event, add_sup_handler, [3]},
                   {gen_event, swap_handler, [3]}, {gen_event, swap_sup_handler, [3]},
                   {sys, replace_state, [2, 3]}, {sys, change_code, [4, 5]}]).

%% S24 round 5 (Fable residual): telemetry's handlers too, which run package
%% code in whatever process emits the event. telemetry is a package, not on
%% the code path at the start: its functions are patterned once its own
%% window built it (late_patterns/1, ncc_tracer), never from the start (a
%% pattern on a module loaded mid-trace fails the window's check).
-define(LATE_DEFERRED, [{telemetry, attach, [4]}, {telemetry, attach_many, [4]}]).

deferred(M, F, A) ->
    lists:any(fun({M1, F1, As}) -> M1 =:= M andalso F1 =:= F andalso lists:member(A, As) end,
              ?DEFERRED ++ ?LATE_DEFERRED).

%% The patterns to set once `App`'s window has built it (ncc_tracer, at its
%% built line): telemetry's attach calls.
late_patterns(<<"telemetry">>) -> [{M, F, A} || {M, F, As} <- ?LATE_DEFERRED, A <- As];
late_patterns(_App) -> [].

patterns() ->
    [{os, type, 0}, {os, version, 0}, {erlang, system_info, 1},
     {os, getenv, 0}, {os, getenv, 1}, {os, getenv, 2}, {os, env, 0},
     {init, get_argument, 1}, {init, get_arguments, 0}, {init, get_plain_arguments, 0},
     {erlang, open_port, 2}, {os, cmd, 1}, {os, cmd, 2},
     {os, find_executable, 1}, {os, find_executable, 2},
     {file, read_file, 1}, {file, read_file, 2}, {file, read_file_info, 1},
     {file, read_file_info, 2}, {file, read_link_info, 1}, {file, read_link_info, 2},
     {file, read_link, 1}, {file, read_link_all, 1}, {file, list_dir, 1},
     {file, list_dir_all, 1},
     {file, open, 2}, {file, consult, 1}, {file, get_cwd, 0}, {file, get_cwd, 1},
     {filelib, wildcard, 1}, {filelib, wildcard, 2}, {filelib, wildcard, 3},
     {prim_file, read_file, 1}, {prim_file, read_file_info, 1},
     {prim_file, read_file_info, 2}, {prim_file, list_dir, 1}, {prim_file, open, 2},
     {prim_file, read_link, 1}, {prim_file, get_cwd, 0},
     %% The link and directory reads behind File.lstat/read_link, which R4's
     %% mix.exs allowlist (File) relies on seeing, in every entry point.
     {prim_file, read_link_info, 1}, {prim_file, read_link_info, 2},
     {prim_file, read_link_all, 1}, {prim_file, list_dir_all, 1}, {prim_file, get_cwd, 1},
     %% Changing the working directory changes what every later relative
     %% path names, so the judge must see it.
     {file, set_cwd, 1}, {prim_file, set_cwd, 1},
     {erl_prim_loader, get_file, 1}, {erl_prim_loader, list_dir, 1},
     {erl_prim_loader, read_file_info, 1},
     {file, write_file, 2}, {file, write_file, 3}, {file, make_dir, 1},
     {file, rename, 2}, {file, copy, 2}, {file, copy, 3}, {file, make_symlink, 2},
     {file, make_link, 2}, {file, write_file_info, 2}, {file, write_file_info, 3},
     {file, change_mode, 2}, {file, change_time, 2}, {file, change_time, 3},
     {file, delete, 1}, {file, del_dir, 1}, {file, del_dir_r, 1},
     {prim_file, write_file, 2}, {prim_file, make_dir, 1}, {prim_file, rename, 2},
     {prim_file, make_symlink, 2}, {prim_file, make_link, 2},
     {prim_file, write_file_info, 2}, {prim_file, write_file_info, 3},
     {prim_file, delete, 1}, {prim_file, del_dir, 1}, {prim_file, copy, 3},
     {inet, gethostname, 0}, {inet, getifaddrs, 0}, {net_adm, localhost, 0},
     {gen_tcp, connect, 3}, {gen_tcp, connect, 4},
     {ssl, connect, 2}, {ssl, connect, 3}, {ssl, connect, 4},
     {httpc, request, 1}, {httpc, request, 2}, {httpc, request, 4}, {httpc, request, 5},
     {socket, open, 2}, {socket, open, 3}, {socket, open, 4},
     {code, root_dir, 0}, {code, lib_dir, 0}, {code, lib_dir, 1}, {code, lib_dir, 2},
     {code, priv_dir, 1}, {code, get_path, 0}, {application, loaded_applications, 0},
     %% Where a file is on the code path and what the path holds, and what
     %% the application controller knows of an application (whether it is
     %% loaded or running, its keys, which module is whose): every answer is
     %% the code path's or what earlier compiles loaded, which Mix prunes
     %% and Mix.install does not (NccWorker.Portability.Probes). Not
     %% probe_mfas/0: these are rare outside Mix's own frames.
     {code, where_is_file, 1}, {code, where_is_file, 2}, {code, all_available, 0},
     {code, atomic_load, 1}, {code, prepare_loading, 1},
     {application_controller, load_application, 1}, {application_controller, get_key, 2},
     {application_controller, get_all_key, 1}, {application_controller, is_running, 1},
     {application_controller, start_application, 2},
     {application_controller, start_application_request, 2},
     {application_controller, get_application_module, 1},
     {application_controller, which_applications, 0},
     {application_controller, which_applications, 1},
     {crypto, supports, 0}, {crypto, supports, 1}, {crypto, info_lib, 0},
     {crypto, info, 0}, {crypto, info_fips, 0},
     %% erlang:load_nif/2 is kept, but it is not reliably call-traceable (no
     %% pattern fires for it on OTP 28 or 29): the tracer's /proc/self/maps
     %% snapshots (NccWorker.Portability.MappedLibs) are what catch a NIF load.
     {erlang, load_nif, 2}, {erl_ddll, load, 2}, {erl_ddll, load_driver, 2},
     {erl_ddll, try_load, 3},
     {'Elixir.System', version, 0}, {'Elixir.System', build_info, 0},
     %% The Elixir install's byte order, baked when Elixir was compiled: not
     %% erlang:system_info(endian), so it needs a pattern of its own.
     {'Elixir.System', compiled_endianness, 0},
     {'Elixir.Version', 'match?', 2}, {'Elixir.Version', 'match?', 3},
     {'Elixir.Version', compare, 2},
     {erlang, trace, 3}, {erlang, trace_pattern, 2}, {erlang, trace_pattern, 3},
     {erlang, system_flag, 2}, {erlang, suspend_process, 1},
     {erlang, suspend_process, 2},
     {trace, '_', '_'}, {dbg, '_', '_'}, {seq_trace, '_', '_'},
     %% The BIFs behind trace sessions: a package holding the session's weak
     %% handle (trace:session_info/1 lists it) can untrace or destroy it here.
     {erts_internal, trace, 3}, {erts_internal, trace, 4},
     {erts_internal, trace_pattern, 3}, {erts_internal, trace_pattern, 4},
     {erts_internal, trace_info, 3}, {erts_internal, trace_session_create, 3},
     {erts_internal, trace_session_destroy, 1},
     %% The tracer's own API and sentinel probe: the driver calls them from
     %% toolchain frames, a package calling them is recorded.
     {ncc_tracer, '_', '_'}, {ncc_tracer_probe, fire, 1},
     %% Unsticking is the first step of reloading a kernel module, which
     %% drops its trace patterns.
     {code, unstick_mod, 1}, {code, unstick_dir, 1},
     %% Reading another process's dictionary, stack or mailbox (where the
     %% driver keeps its token): the tracer's match spec for process_info/2
     %% fires only for those items.
     {erlang, process_info, 1}, {erlang, process_info, 2},
     {application, get_env, 1}, {application, get_env, 2}, {application, get_env, 3},
     {application, get_all_env, 0}, {application, get_all_env, 1},
     %% Writes a compile makes to the environment or the application env
     %% (compile-time inputs spec, section 1): a later read of the same name
     %% sees the build's own value, not the host's.
     {os, putenv, 2}, {os, unsetenv, 1},
     {application, set_env, 1}, {application, set_env, 2}, {application, set_env, 3},
     {application, set_env, 4}, {application, unset_env, 2}, {application, unset_env, 3},
     %% Listing the loaded modules: under the trace the list holds every
     %% module the tracer loaded.
     {code, all_loaded, 0}, {erlang, loaded, 0}, {code, module_status, 0},
     {code, modified_modules, 0}]
    ++ [{M, F, A} || {M, F, As} <- ?DEFERRED, A <- As]
    ++ nested_compile_patterns().

%% A nested compile or a capture of diagnostics: a type checker's lookups in
%% the window such a call is made in can reach the package (the window is
%% marked, NccWorker.Portability.Probes).
-define(NESTED_CODE, [{compile_string, [1, 2]}, {compile_quoted, [1, 2]}, {compile_file, [1, 2]},
                      {require_file, [1, 2]}, {eval_string, [1, 2, 3]}, {eval_quoted, [1, 2, 3]},
                      {eval_file, [1, 2]}, {with_diagnostics, [1, 2]},
                      {eval_quoted_with_env, [3, 4]}, {load_file, [1, 2]}]).
%% What Code's compile functions run, called directly, and (S23 review
%% round 1, B1) the compiler's own entry that compiles a module body or a
%% file's code under the Env it is given, interpret/3 on Elixir 1.20: a
%% package calling one can run code whose frames name any file.
-define(NESTED_ERLANG, [{elixir_compiler, string, 3}, {elixir_compiler, quoted, 3},
                        {elixir_compiler, file, 2}, {elixir_compiler, compile, 4},
                        {elixir_compiler, interpret, 3}]).
%% S23 review round 1 (B1): what defmodule, Module.create/3 and a defmodule
%% at run time call, recorded as `module_compile` with the file of the Env
%% it is given, and Module.eval_quoted/2,3,4, which evaluates code in a
%% module's body under the file and line it is given (:elixir.eval_quoted/3,
%% no Code function), as `module_compile` too. Only the patch-invariant
%% version rule reads them (NccWorker.Portability.Context, module_compiles):
%% every other rule's nested-compile marks stay as they were.
-define(MODULE_COMPILE, {elixir_module, compile, 6}).
-define(EVAL_QUOTED, [{'Elixir.Module', eval_quoted, A} || A <- [2, 3, 4]]).
%% S23 review round 2 (I3): loading a module from package code (a hand-made
%% `elixir_compiler_N` module body under any file name); recorded as
%% `module_compile` too. The compiler's own loads (code:load_binary/3 from
%% elixir_module and elixir_compiler, erlang:prepare_loading/2 under code)
%% are the toolchain's and never recorded (ncc_tracer toolchain_entry/7).
-define(MODULE_LOADS, [{erlang, load_module, 2}, {erlang, prepare_loading, 2},
                       {code, load_binary, 3}, {code, load_abs, 1}, {code, load_abs, 2}]).

nested_compile_patterns() ->
    [{'Elixir.Code', F, A} || {F, As} <- ?NESTED_CODE, A <- As]
        ++ ?NESTED_ERLANG
        ++ [{'Elixir.Kernel.ParallelCompiler', '_', '_'}, {'Elixir.Module', create, 3},
            {'Elixir.Module.ParallelChecker', '_', '_'}, ?MODULE_COMPILE | ?EVAL_QUOTED]
        ++ ?MODULE_LOADS.

%% The module loads above: the tracer judges who made one as it does a
%% compiler call (made by the toolchain or not), before it records it.
module_load(M, F, A) -> lists:member({M, F, A}, ?MODULE_LOADS).

%% Mix's compile entry points, which hand a compile's diagnostics to their
%% caller: running a task whose name says it compiles (Mix.Task.run/rerun of
%% compile, compile.elixir, deps.compile, a package's own "x.compile"), and
%% registering a hook that receives them (Mix.Task.Compiler.after_compiler/2,
%% whose only work is prepend_after_compiler/2). Mix's own pipeline calls the
%% same functions, so a call marks only when Mix did not make it
%% (ncc_tracer_stack:made_by_mix/2). The tracer patterns them only in the
%% Mix VM and only where the module is loaded already (Mix.Task and
%% Mix.ProjectStack are, by the time Mix runs the driver): loading a Mix
%% module for a pattern would make it `preloaded`. A task module's own
%% run/1 (Mix.Tasks.Compile.Elixir) is not loaded then and is not
%% patterned; its compile reaches Kernel.ParallelCompiler, which is.
-define(NESTED_MIX, [{'Elixir.Mix.Task', run, [1, 2]}, {'Elixir.Mix.Task', rerun, [1, 2]},
                     {'Elixir.Mix.ProjectStack', prepend_after_compiler, [2]}]).

%% Mix state a package can read at compile time through a module name no
%% grep sees (`Module.concat(["Mi" <> "x"]).target()`), precompiled judge
%% refinements item 2: the target, which refuses, and the build paths, which
%% hold `<target>_<env>` on a Nerves build and are observed. The target is
%% also read where Mix keeps it: Mix.State.get/fetch and the Mix.State ETS
%% table by name or id, whose patterns fire only for the `target` key
%% (mix_state_heads/1), and (S24 round 3) every read of that table's whole
%% content (?MIX_TABLE, `read`). Patterned like
%% ?NESTED_MIX: in the Mix VM, where loaded, and recorded only when Mix did
%% not make the call: a target read only from the Mix functions that read
%% it for Mix's own work (ncc_tracer_stack:target_read_by_mix/2), a build
%% path read when Mix made it with no dispatcher or fun-calling helper on
%% top (ncc_tracer_stack:made_by_mix_strict/2), so Mix's own reads are never
%% written. manifest_path and consolidation_path too (design S24, I4): a
%% package's call to one reaches build_path or app_path from a Mix frame,
%% which that check takes for Mix's own. And (S24 fix round 1, B2)
%% deps_config and config: the config a dependency compiles under holds its
%% build paths (`deps_app_path`, `deps_build_path`, `consolidation_path`)
%% with no build_path call at all; observed like the others (a package
%% reading `:version` from it only loses native_clean).
-define(MIX_STATE, [{'Elixir.Mix', target, [0, 1]},
                    {'Elixir.Mix.Project', build_path, [0, 1]},
                    {'Elixir.Mix.Project', app_path, [0, 1]},
                    {'Elixir.Mix.Project', compile_path, [0, 1]},
                    {'Elixir.Mix.Project', manifest_path, [0, 1]},
                    {'Elixir.Mix.Project', consolidation_path, [0, 1]},
                    {'Elixir.Mix.Project', deps_config, [0, 1]},
                    {'Elixir.Mix.Project', config, [0, 1]},
                    {'Elixir.Mix.State', get, [1, 2]},
                    {'Elixir.Mix.State', fetch, [1]},
                    {ets, lookup, [2]},
                    {ets, lookup_element, [3, 4]}]
        ++ ?MIX_STATE_WRITES).
%% S24 fix round 2 (review R1-I1): a write to Mix's own state by package
%% code: its functions, its project cache (`:persistent_term` keys
%% `{Mix.State, _}`, where Mix.Project's load_project/2 finds a project
%% module before it compiles a mix.exs) and its table by name, each with a
%% head that keeps every other key and table out. Observed only; the
%% reviewed rules refuse their drop and clearance after one
%% (NccWorker.Portability.ReviewedHostReads, ReviewedNative). Mix's own
%% writes are dropped like its reads (ncc_tracer_stack:made_by_mix_strict/2).
%% Its table's ets calls are in ?MIX_TABLE.
%% S24 round 4: Mix.ProjectStack's writers too, whose state holds the config
%% the next project pushed takes (`post_config`, merged on push: aliases,
%% compilers, elixirc_options) and the callbacks Mix runs later.
-define(MIX_STATE_WRITES, [{'Elixir.Mix.State', put, [2]},
                           {'Elixir.Mix.State', update, [2]},
                           {'Elixir.Mix.State', write_cache, [2]},
                           {'Elixir.Mix.State', delete_cache, [1]},
                           {'Elixir.Mix.State', clear_cache, [0]},
                           {persistent_term, put, [2]},
                           {persistent_term, erase, [1]}]
        ++ [{'Elixir.Mix.ProjectStack', PsF, [PsA]} || {PsF, PsA} <- ?PROJECT_STACK_WRITES]
        ++ ?STACK_CALLS
        ++ [{ets, TableF, TableAs} || {TableF, TableAs, _, _} <- ?MIX_TABLE]).
%% S24 round 5: a call to Mix.ProjectStack's server that does not go through
%% its API (its handlers run the fun they are given inside the stack's own
%% process), by its name (heads) or by its pid at the start
%% (stack_pid_heads/2). Mix's own API calls are not one
%% (stack_api_message/1).
-define(STACK_CALLS, [{'Elixir.GenServer', call, [2, 3]}, {'Elixir.GenServer', cast, [2]},
                      {gen_server, call, [2, 3]}, {gen_server, cast, [2]}]).
-define(PROJECT_STACK_WRITES, [{on_clean_slate, 1}, {clear_stack, 0}, {post_config, 1},
                               {pop_post_config, 1}, {merge_config, 1}, {on_recursing_root, 1},
                               {loaded_config, 2}, {reset_config_mtime, 0}, {compile_env, 1},
                               {pop_after_compiler, 1}, {pop, 0}, {push, 3}]).
%% S24 round 3: the ets calls on Mix's state table, each with the position
%% of its table argument and what it is: `write`, any change to the table;
%% `reach`, a call that gives the table's id (or, ets:all/0, its name)
%% without naming it in the package's code, counted as a write (fail
%% closed: a write by the id needs one, or a forged id); `read`, a read of
%% the table's whole content, which holds the target, so a target read.
%% Each is patterned with a head that names the table (mix_state_heads/1)
%% and, in the Mix VM, one that names the id it had at the start
%% (mix_state_tid_heads/2, ncc_tracer match_spec/3): a write by the id is a
%% write however the package got it, and every other table's calls (every
%% module attribute write is an ets:insert/2 by id) stay out of the trace.
%% The target lookups by key are ?MIX_STATE's own (table_heads/1).
-define(MIX_TABLE, [{insert, [2], 1, write}, {insert_new, [2], 1, write},
                    {delete, [1, 2], 1, write}, {delete_object, [2], 1, write},
                    {delete_all_objects, [1], 1, write}, {update_element, [3, 4], 1, write},
                    {update_counter, [3, 4], 1, write}, {select_delete, [2], 1, write},
                    {select_replace, [2], 1, write}, {match_delete, [2], 1, write},
                    {rename, [2], 1, write}, {setopts, [2], 1, write},
                    {give_away, [3], 1, write}, {init_table, [2], 1, write},
                    {from_dets, [2], 1, write},
                    {whereis, [1], 1, reach}, {info, [1, 2], 1, reach}, {all, [0], none, reach},
                    {tab2list, [1], 1, read}, {match, [2, 3], 1, read},
                    {match_object, [2, 3], 1, read}, {select, [2, 3], 1, read},
                    {select_reverse, [2, 3], 1, read}, {select_count, [2], 1, read},
                    {foldl, [3], 3, read}, {foldr, [3], 3, read}, {take, [2], 1, read},
                    {first_lookup, [1], 1, read}, {last_lookup, [1], 1, read},
                    {next_lookup, [2], 1, read}, {prev_lookup, [2], 1, read},
                    {tab2file, [2, 3], 1, read}, {to_dets, [2], 1, read}]).

mix_patterns() -> [{M, F, A} || {M, F, As} <- ?NESTED_MIX ++ ?MIX_STATE, A <- As].

mix_entry(M) ->
    lists:keymember(M, 1, ?NESTED_MIX) orelse
        (M =/= ets andalso M =/= persistent_term andalso not lists:keymember(M, 1, ?STACK_CALLS)
         andalso lists:keymember(M, 1, ?MIX_STATE)).

mix_state(M, F, A) ->
    lists:any(fun({M1, F1, As}) -> M1 =:= M andalso F1 =:= F andalso lists:member(A, As) end,
              ?MIX_STATE).

%% The ?MIX_TABLE entry of an ets call: {Position, Kind}, else none.
mix_table(F, A) ->
    case [{Pos, Kind} || {F1, As, Pos, Kind} <- ?MIX_TABLE, F1 =:= F, lists:member(A, As)] of
        [Found] -> Found;
        [] -> none
    end.

%% The match-spec heads and guards of the patterns that must fire only for
%% the target key: ets:lookup/2 is called everywhere, and the head keeps
%% every other call out of the trace. A table id (`:ets.whereis(Mix.State)`)
%% matches any table's target key; the tracer names the table
%% (ncc_tracer mix_state_args/2). `undefined` for a pattern without one.
mix_state_heads({'Elixir.Mix.State', get, 1}) -> [{[target], []}];
mix_state_heads({'Elixir.Mix.State', get, 2}) -> [{[target, '_'], []}];
mix_state_heads({'Elixir.Mix.State', fetch, 1}) -> [{[target], []}];
mix_state_heads({ets, lookup, 2}) -> table_heads([]);
mix_state_heads({ets, lookup_element, 3}) -> table_heads(['_']);
mix_state_heads({ets, lookup_element, 4}) -> table_heads(['_', '_']);
mix_state_heads({M, F, A}) when M =:= 'Elixir.GenServer'; M =:= gen_server ->
    case stack_call(M, F, A) of
        true -> [{['Elixir.Mix.ProjectStack' | lists:duplicate(A - 1, '_')], []}];
        false -> undefined
    end;
mix_state_heads({persistent_term, put, 2}) -> [{[{'Elixir.Mix.State', '_'}, '_'], []}];
mix_state_heads({persistent_term, erase, 1}) -> [{[{'Elixir.Mix.State', '_'}], []}];
mix_state_heads({ets, F, A}) ->
    case mix_table(F, A) of
        {none, _Kind} -> [{[], []}];
        {Pos, write} ->
            [{table_head(Pos, A, 'Elixir.Mix.State'), []}, {table_head(Pos, A, elixir_config), []}];
        {Pos, _Kind} -> [{table_head(Pos, A, 'Elixir.Mix.State'), []}];
        none -> undefined
    end;
mix_state_heads(_MFA) -> undefined.

%% The heads of a ?MIX_TABLE call by the table's id `Tid` (S24 round 3), []
%% for any other call and for ets:whereis/1 (a name) and ets:all/0.
mix_state_tid_heads({ets, F, A}, Tid) ->
    case mix_table(F, A) of
        {Pos, _Kind} when is_integer(Pos), F =/= whereis -> [{table_head(Pos, A, Tid), []}];
        _ -> []
    end;
mix_state_tid_heads(_MFA, _Tid) -> [].

%% S24 round 5: the heads of a ?STACK_CALLS call by Mix.ProjectStack's pid
%% `Pid` at the start; [] for any other call.
stack_pid_heads({M, F, A}, Pid) ->
    case stack_call(M, F, A) of
        true -> [{[Pid | lists:duplicate(A - 1, '_')], []}];
        false -> []
    end;
stack_pid_heads(_MFA, _Pid) -> [].

%% A request Mix.ProjectStack's own API sends its server: `{get_stack, Fun}`,
%% `{update_stack, Fun}` or `{update_state, Fun}` with a fun Mix.ProjectStack
%% itself defines (a local fun of that module). The API makes its calls by
%% tail call, so its frame is not on the stack to tell; the fun it hands the
%% server is. Anything else (a package's fun, a capture, a cast) is a raw
%% call.
stack_api_message({Tag, Fun})
  when (Tag =:= get_stack orelse Tag =:= update_stack orelse Tag =:= update_state),
       is_function(Fun) ->
    erlang:fun_info(Fun, module) =:= {module, 'Elixir.Mix.ProjectStack'}
        andalso erlang:fun_info(Fun, type) =:= {type, local};
stack_api_message(_Message) -> false.

stack_call(M, F, A) ->
    lists:any(fun({M1, F1, As}) -> M1 =:= M andalso F1 =:= F andalso lists:member(A, As) end,
              ?STACK_CALLS).

%% S24 round 4: the heads of a ?MIX_TABLE write to the compiler options'
%% table (`elixir_config`) by the id `Tid` it had at the start; [] for any
%% other call.
config_tid_heads({ets, F, A}, Tid) ->
    case mix_table(F, A) of
        {Pos, write} when is_integer(Pos) -> [{table_head(Pos, A, Tid), []}];
        _ -> []
    end;
config_tid_heads(_MFA, _Tid) -> [].

%% S24 round 4 (review R3-B1): an ets write to the compiler options' table
%% (`elixir_config`, named or an id the tracer named), which `:elixir_config`
%% makes from its own server process whoever asked for it, so every
%% `Code.put_compiler_option/2` and `Code.compiler_options/1` (Mix's own
%% included) ends here: `{compiler_option, Hook}`, `Hook` true when the write
%% can make code run in a later compile: a `tracers` list that is not empty
%% (Mix merges the global tracers into every compile), a fun anywhere in
%% `parser_options` (the tokenizer's encoders), and any write this cannot
%% read (fail closed). A deletion runs no code. `none` for any other call.
compiler_option(F, Args) when is_list(Args) ->
    case mix_table(F, length(Args)) of
        {Pos, write} when is_integer(Pos) ->
            case lists:nth(Pos, Args) of
                elixir_config -> {compiler_option, option_hook(F, Args)};
                _ -> none
            end;
        _ -> none
    end;
compiler_option(_F, _Args) -> none.

option_hook(F, [_Table, Objects]) when F =:= insert; F =:= insert_new -> objects_hook(Objects);
option_hook(update_element, [_Table, Key | _]) -> Key =:= tracers orelse Key =:= parser_options;
option_hook(delete, [_Table]) -> true;
option_hook(F, _Args)
  when F =:= delete; F =:= delete_object; F =:= match_delete; F =:= select_delete;
       F =:= update_counter ->
    false;
option_hook(_F, _Args) -> true.

objects_hook(Objects) when is_list(Objects) -> lists:any(fun object_hook/1, Objects);
objects_hook(Object) -> object_hook(Object).

object_hook({tracers, []}) -> false;
object_hook({tracers, _Value}) -> true;
object_hook({parser_options, Value}) -> has_fun(Value, 8);
object_hook({_Key, _Value}) -> false;
object_hook(_Object) -> true.

has_fun(_Term, 0) -> true;
has_fun(Fun, _Depth) when is_function(Fun) -> true;
has_fun([H | T], Depth) -> has_fun(H, Depth - 1) orelse has_fun(T, Depth);
has_fun(Tuple, Depth) when is_tuple(Tuple) -> has_fun(tuple_to_list(Tuple), Depth - 1);
has_fun(Map, Depth) when is_map(Map) -> has_fun(maps:to_list(Map), Depth - 1);
has_fun(_Term, _Depth) -> false.

table_head(Pos, A, Table) -> [if I =:= Pos -> Table; true -> '_' end || I <- lists:seq(1, A)].

table_heads(Rest) ->
    [{['Elixir.Mix.State', target | Rest], []},
     {['$1', target | Rest], [{is_reference, '$1'}]}].

%% A task name that mentions compiling, as a string or an atom.
compile_task(Task) when is_atom(Task) -> compile_task(atom_to_binary(Task));
compile_task(Task) when is_binary(Task) -> binary:match(Task, <<"compile">>) =/= nomatch;
compile_task(_Task) -> false.

%% A call into Elixir's type checker is one too: a package can run it
%% directly. Module.ParallelChecker is patterned (above); a call into it is
%% recorded only when package code made it (the compiler calls the checker
%% for every module; ncc_tracer toolchain_entry). Module.Types modules are
%% classified the same way but not patterned: their every internal call
%% would be traced.
checker_module('Elixir.Module.ParallelChecker') -> true;
checker_module('Elixir.Module.Types') -> true;
checker_module(M) when is_atom(M) -> lists:prefix("Elixir.Module.Types.", atom_to_list(M));
checker_module(_M) -> false.

%% Whether a call has a pattern from patterns/0, so a channel of its own:
%% the tracer's calls into a module it loaded (ncc_tracer app_call) are only
%% the calls nothing else watches.
patterned(M, F, A) ->
    lists:any(fun({PM, PF, PA}) -> PM =:= M andalso (PF =:= '_' orelse (PF =:= F andalso PA =:= A)) end,
              patterns()).

%% Calls that tell whether a module is loaded or can be loaded. The tracer
%% loads every module it patterns before anything compiles, so under the
%% trace such a probe can answer `true` where an untraced compile, on Mix's
%% pruned code path, answers `false`. They are never in patterns/0: the
%% tracer patterns them only with match specs naming the modules it loaded
%% itself (ncc_tracer probe_spec/3), so no other call of them is traced.
probe_mfas() ->
    [{code, ensure_loaded, 1}, {code, is_loaded, 1}, {code, which, 1},
     {code, module_status, 1}, {code, get_object_code, 1},
     %% Round 2 (R1-D): loads by name through the code path, by local calls
     %% (code:get_object_code/1 never sees it).
     {code, load_file, 1},
     {erlang, module_loaded, 1}, {erlang, function_exported, 3}].

%% The functions whose OS-family read is path handling, as the first frame
%% past the wrappers names them ({module, function, arity}, as text): the
%% path internals of OTP's filename and of Elixir's Path that call
%% os:type/0 themselves, to pick separators or a path type, and reach no fun
%% or caller-chosen module through any local call (a pin checks both, on
%% each toolchain). Not filelib:exists/2: it calls the caller's
%% Mod:read_link_info/1. Only an exact
%% frame counts: a package fun that tail-calls os:type/0 from a callback
%% leaves its caller's frame first (filelib:fold_files/5, Code), and that
%% caller is never on this list. The judge's path rule
%% (`NccWorker.Portability.Events`) and the tracer's count (path_os_read/3)
%% both take it from here. erl_prim_loader's three read
%% erlang:system_info(os_type) themselves while resolving a beam's path for
%% code loading (precompiled judge refinements, item 5a); a package calling
%% erl_prim_loader directly still has its prim_file:read_link/1 reads
%% refused, which carry no code-loading flag (ncc_tracer code_load/5).
path_os_frames() ->
    [{<<"Elixir.Path">>, <<"major_os_type">>, 0},
     {<<"erl_prim_loader">>, <<"normalize">>, 2},
     {<<"erl_prim_loader">>, <<"pathtype">>, 1},
     {<<"erl_prim_loader">>, <<"real_path">>, 4},
     {<<"filename">>, <<"basename">>, 1},
     {<<"filename">>, <<"major_os_type">>, 0},
     {<<"filename">>, <<"nativename">>, 1},
     {<<"filename">>, <<"pathtype">>, 1},
     {<<"filename">>, <<"separators">>, 0},
     {<<"filename">>, <<"split">>, 1}].

path_os_frame(Module, Function, Arity) ->
    lists:member({Module, Function, Arity}, path_os_frames()).

%% The toolchain functions whose own os:type/0 read keeps only the family
%% ({major, _} = :os.type()) and runs no package code, as text: the judge
%% records such a read, made by the toolchain's code for the function
%% (the event's caller_kind), as the family alone
%% (NccWorker.Portability.Events; pinned on the running toolchain by
%% NccWorker.Tracer.OsFamilyCallersTest). The collector takes caller_kind
%% from the code loaded when it gets to the read, so the tracer sets a
%% pattern on each one's module that never fires: a package that loads
%% other code for the module and puts the toolchain's back in between drops
%% it, which fails the check (ncc_tracer canary_patterns/0, which covers the
%% path internals' modules the same way).
os_family_callers() ->
    [{<<"Elixir.File">>, <<"rm_rf">>, 1}].

%% The frame of Elixir's type checker that sizes its pool of verification
%% processes, as text: init/1's lazy default for `:max_concurrency`,
%% `max(erlang:system_info(schedulers_online), 2)`, Elixir 1.19 and 1.20.
%% The value only caps how many cache and check processes run at once, so
%% the judge ignores that read when this frame, the toolchain's code for it
%% (first_kind and caller_kind), made it directly, at the bottom of a
%% process proc_lib started, with no package frame on the stack
%% (NccWorker.Portability.Events; pinned on the running toolchain by
%% NccWorker.Tracer.CheckerPoolTest). The module carries a canary like the
%% callers above (ncc_tracer canary_patterns/0).
checker_pool_frames() ->
    [{<<"Elixir.Module.ParallelChecker">>, <<"-init/1-fun-2-">>, 0}].

%% The OS-identity reads the judge allows as path handling, by the summary
%% classify/3 made of them: os:type/0, os:version/0 and
%% erlang:system_info(os_type).
path_os_read(os, type, _Arg) -> true;
path_os_read(os, version, _Arg) -> true;
path_os_read(erlang, system_info, #{key := <<"os_type">>}) -> true;
path_os_read(_M, _F, _Arg) -> false.

%% The reads whose returned value the trace records (compile-time inputs
%% spec, section 1): the tracer sets {exception_trace} on these alone, and
%% writes a `returned` line for each one it wrote an event for. os:getenv/2
%% is not here: OTP's os:getenv/2 calls os:getenv/1 through a remote call,
%% so its read is the getenv/1 event below it (FixturesReturnsTest pins it).
returned_mfas() -> [{os, getenv, 1}, {application, get_env, 2}, {application, get_env, 3}].

returned_mfa(M, F, A) -> lists:member({M, F, A}, returned_mfas()).

%% What the read returned, as a manifest records a value: base64url of the
%% deterministic ETF of `error` or `{ok, Value}`, the shape of
%% Application.fetch_env/2 and of an unset or set variable. get_env/3 folds
%% its default in, so a result equal to the default cannot say whether the
%% key was set: `default`. A value over 64 KiB, or a variable that is not
%% unicode, is `unrecordable`; a call that raised returned nothing (null).
returned_value(M, F, Args, Outcome) ->
    case returned_term(M, F, Args, Outcome) of
        {recorded, Term} -> recorded(Term);
        Marker -> Marker
    end.

%% returned_value/4 before encoding: {recorded, Term} for a value to record,
%% else the marker itself. The collector encodes and stores each distinct
%% value once (ncc_tracer's value lines).
returned_term(_M, _F, _Args, exception) -> null;
returned_term(os, getenv, [_Name], {value, false}) -> {recorded, error};
returned_term(os, getenv, [_Name], {value, Value}) -> chars_term(Value);
returned_term(application, get_env, [_App, _Key], {value, undefined}) -> {recorded, error};
returned_term(application, get_env, [_App, _Key], {value, {ok, Value}}) -> {recorded, {ok, Value}};
returned_term(application, get_env, [_App, _Key, Default], {value, Default}) -> <<"default">>;
returned_term(application, get_env, [_App, _Key, _Default], {value, Value}) -> {recorded, {ok, Value}};
returned_term(_M, _F, _Args, _Outcome) -> <<"unrecordable">>.

recorded(Term) ->
    case value_etf(Term) of
        {ok, Etf} -> value_b64(Etf);
        unrecordable -> <<"unrecordable">>
    end.

%% Sized before it is encoded, so a huge value is never copied into a binary.
value_etf(Term) ->
    case erlang:external_size(Term, [deterministic]) =< 65536 of
        true -> {ok, term_to_binary(Term, [deterministic])};
        false -> unrecordable
    end.

value_b64(Etf) -> base64:encode(Etf, #{mode => urlsafe, padding => false}).

chars_term(Value) when is_list(Value) ->
    case erlang:external_size(Value) =< 65536 andalso
         (catch unicode:characters_to_binary(Value)) of
        Bin when is_binary(Bin) -> {recorded, {ok, Bin}};
        _ -> <<"unrecordable">>
    end;
chars_term(_Value) -> <<"unrecordable">>.

config_key(App, Key) ->
    #{app => term_bin(App), key => term_bin(Key), app_name => atom_name(App),
      key_name => atom_name(Key)}.

%% The value an env write set, recorded as a read of it would return it.
env_value(Value) ->
    case chars_term(Value) of
        {recorded, Term} -> written(Term);
        Marker -> #{value => Marker}
    end.

%% The value a write set, as its ETF (value_etf): the collector stores it
%% once in a value line and names it by value_id, as it does a read's
%% (ncc_tracer stored/2). One too big to record is `unrecordable`.
written(Term) ->
    case value_etf(Term) of
        {ok, Etf} -> #{value_etf => Etf};
        unrecordable -> #{value => <<"unrecordable">>}
    end.

nested_compile(true) -> {nested_compile, #{}};
nested_compile(false) -> unknown.

%% The file an Env names (a %Macro.Env{}, a map): a binary, else null.
env_file(#{file := File}) when is_binary(File) -> File;
env_file(_Env) -> null.

classify(M, F, Args) ->
    case early(M, F, Args) of
        unknown -> late(M, F, Args);
        Class -> Class
    end.

%% S24 round 4: deferred code and Mix.ProjectStack's writers, by their
%% lists, before the per-function clauses.
early(M, F, Args) when is_atom(M), is_atom(F), is_list(Args) ->
    case {deferred(M, F, length(Args)),
          M =:= 'Elixir.Mix.ProjectStack' andalso
              lists:member({F, length(Args)}, ?PROJECT_STACK_WRITES)} of
        {true, _} -> {deferred, #{}};
        {false, true} -> mix_state_write();
        {false, false} -> unknown
    end;
early(_M, _F, _Args) -> unknown.

late(M, F, Args) ->
    case specific(M, F, Args) of
        unknown -> generic(M, F, Args);
        Class -> Class
    end.

specific(code, F, [_]) when F =:= unstick_mod; F =:= unstick_dir -> {integrity, #{}};
specific(erlang, F, [Mod, _Code]) when F =:= load_module; F =:= prepare_loading ->
    {module_compile, #{load => true, module => term_name(Mod)}};
specific(code, load_binary, [Mod, _File, _Bin]) ->
    {module_compile, #{load => true, module => term_name(Mod)}};
specific(code, load_abs, [File | _]) -> {module_compile, #{load => true, file => chars(File)}};
specific(code, where_is_file, [File]) -> where_is_file(File);
specific(code, where_is_file, [_Path, _File]) -> {install, #{what => where_is_file}};
specific(application_controller, F, [App | _])
  when F =:= load_application; F =:= get_key; F =:= get_all_key; F =:= is_running;
       F =:= start_application; F =:= start_application_request ->
    {app_probe, #{app => app_name(App)}};
specific(application_controller, get_application_module, [M]) ->
    {probe, #{module => term_name(M)}};
specific(application_controller, which_applications, _) ->
    {install, #{what => which_applications}};
%% Before the install channel's by_module(code, ...) clauses, which would
%% take code:which/1 for a lib_dir-like read.
specific(code, F, [M]) when F =:= ensure_loaded; F =:= is_loaded; F =:= which;
                            F =:= module_status; F =:= get_object_code; F =:= load_file ->
    {probe, #{module => term_name(M)}};
specific(code, F, [_Modules]) when F =:= atomic_load; F =:= prepare_loading ->
    {install, #{what => F}};
specific(erlang, module_loaded, [M]) -> {probe, #{module => term_name(M)}};
specific(code, F, []) when F =:= all_loaded; F =:= module_status; F =:= modified_modules ->
    {loaded_modules, #{}};
specific(erlang, loaded, []) -> {loaded_modules, #{}};
specific('Elixir.Code', F, Args) ->
    case lists:keyfind(F, 1, ?NESTED_CODE) of
        {F, Arities} -> nested_compile(lists:member(length(Args), Arities));
        false -> unknown
    end;
specific('Elixir.Kernel.ParallelCompiler', _F, _Args) -> {nested_compile, #{}};
specific('Elixir.Mix.Task', F, [Task | Rest]) when (F =:= run orelse F =:= rerun), length(Rest) =< 1 ->
    nested_compile(compile_task(Task));
specific('Elixir.Mix.ProjectStack', prepend_after_compiler, [_, _]) -> {nested_compile, #{}};
specific('Elixir.Module', create, [Mod, _, _]) -> {nested_compile, #{module => term_name(Mod)}};
specific(M, F, ['Elixir.Mix.ProjectStack', Message | _] = Args)
  when (M =:= 'Elixir.GenServer' orelse M =:= gen_server) andalso (F =:= call orelse F =:= cast)
       andalso length(Args) =< 3 ->
    case F =:= call andalso stack_api_message(Message) of
        true -> unknown;
        false -> mix_state_write()
    end;
specific('Elixir.Module', eval_quoted, Args) when length(Args) >= 2, length(Args) =< 4 ->
    {module_compile, #{eval => true}};
specific(elixir_module, compile, [_Meta, _Module, _Block, _Vars, _Prune, Env]) ->
    {module_compile, #{file => env_file(Env)}};
specific(elixir_compiler, F, Args) ->
    nested_compile(lists:member({elixir_compiler, F, length(Args)}, ?NESTED_ERLANG));
specific(erlang, function_exported, [M, _F, _A]) -> {probe, #{module => term_name(M)}};
specific(erlang, process_info, [_Pid]) -> {integrity, #{item => <<"all">>}};
specific(erlang, process_info, [_Pid, Item]) -> process_item(Item);
specific(os, type, []) -> {os_identity, #{}};
specific(os, version, []) -> {os_identity, #{}};
specific(erlang, system_info, [Key]) -> {os_identity, #{key => term_bin(Key)}};
specific(os, getenv, []) -> {env, #{}};
specific(os, getenv, [Name | _]) -> {env, #{name => chars(Name)}};
specific(os, env, []) -> {env, #{}};
specific(init, get_argument, [Name]) -> {env, #{name => term_bin(Name)}};
specific(init, F, []) when F =:= get_arguments; F =:= get_plain_arguments -> {env, #{}};
specific(erlang, open_port, [Name | _]) -> {programs, #{port => term_bin(Name)}};
specific(os, cmd, [Cmd | _]) -> {programs, #{cmd => chars(Cmd)}};
specific(os, find_executable, [Name | _]) -> {programs, #{name => chars(Name)}};
specific(M, open, [Path, Modes]) when M =:= file; M =:= prim_file -> open(M, Path, Modes);
specific(M, get_cwd, _) when M =:= file; M =:= prim_file -> {file_read, #{cwd => true}};
specific(M, set_cwd, [Dir]) when M =:= file; M =:= prim_file -> {cwd, #{path => chars(Dir)}};
specific(filelib, wildcard, [Pattern]) -> wildcard(Pattern, "");
specific(filelib, wildcard, [Pattern, Mod]) when is_atom(Mod) -> wildcard_mod(Pattern, "", Mod);
specific(filelib, wildcard, [Pattern, Cwd]) -> wildcard(Pattern, Cwd);
specific(filelib, wildcard, [Pattern, Cwd, Mod]) -> wildcard_mod(Pattern, Cwd, Mod);
specific(M, rename, [From, To]) when M =:= file; M =:= prim_file ->
    {file_write, #{path => chars(To), from => chars(From), from_kind => write}};
specific(M, copy, [From, To | _]) when M =:= file; M =:= prim_file ->
    {file_write, #{path => chars(copy_name(To)), from => chars(copy_name(From)), from_kind => read}};
specific(M, F, [_Existing, New])
  when (M =:= file orelse M =:= prim_file), (F =:= make_symlink orelse F =:= make_link) ->
    {file_write, #{path => chars(New)}};
specific('Elixir.Mix', target, Args) when length(Args) =< 1 -> mix_target();
specific('Elixir.Mix.State', get, [target | Rest]) when length(Rest) =< 1 -> mix_target();
specific('Elixir.Mix.State', fetch, [target]) -> mix_target();
specific(ets, lookup, ['Elixir.Mix.State', target]) -> mix_target();
specific(ets, lookup_element, ['Elixir.Mix.State', target | Rest]) when length(Rest) =< 2 ->
    mix_target();
specific('Elixir.Mix.State', F, Args)
  when (F =:= put andalso length(Args) =:= 2) orelse (F =:= update andalso length(Args) =:= 2)
       orelse (F =:= write_cache andalso length(Args) =:= 2)
       orelse (F =:= delete_cache andalso length(Args) =:= 1)
       orelse (F =:= clear_cache andalso Args =:= []) ->
    mix_state_write();
specific(persistent_term, put, [{'Elixir.Mix.State', _}, _]) -> mix_state_write();
specific(persistent_term, erase, [{'Elixir.Mix.State', _}]) -> mix_state_write();
specific(ets, F, Args) when is_list(Args) -> mix_table_call(mix_table(F, length(Args)), Args);
specific('Elixir.Mix.Project', F, Args)
  when (F =:= build_path orelse F =:= app_path orelse F =:= compile_path orelse
        F =:= manifest_path orelse F =:= consolidation_path orelse F =:= deps_config orelse
        F =:= config), length(Args) =< 1 ->
    {mix_state, #{'fun' => atom_to_binary(F)}};
%% An HTTP request's URL (B1: the archive a host-native downloader fetched,
%% which the portal fetches again). Never its headers or body.
specific(httpc, request, [Url]) -> {network, http_url(Url)};
specific(httpc, request, [Url, Profile]) when is_atom(Profile); is_pid(Profile) ->
    {network, http_url(Url)};
specific(httpc, request, [_Method, Request | _]) when is_tuple(Request), tuple_size(Request) >= 2 ->
    {network, http_url(element(1, Request))};
specific(os, putenv, [Name, Value]) -> {env_write, (env_value(Value))#{name => chars(Name)}};
specific(os, unsetenv, [Name]) -> {env_write, (written(error))#{name => chars(Name)}};
specific(_M, _F, _Args) -> unknown.

mix_target() -> {mix_state, #{'fun' => <<"target">>}}.

mix_state_write() -> {mix_state, #{'fun' => <<"write">>}}.

%% A ?MIX_TABLE call whose table argument is Mix's (the tracer names the
%% table for a call by its id, ncc_tracer mix_state_args/2).
mix_table_call({none, reach}, _Args) -> mix_state_write();
mix_table_call({Pos, Kind}, Args) when is_integer(Pos) ->
    case lists:nth(Pos, Args) of
        'Elixir.Mix.State' when Kind =:= read -> mix_target();
        'Elixir.Mix.State' -> mix_state_write();
        _ -> unknown
    end;
mix_table_call(none, _Args) -> unknown.

%% A request URL of at most 2048 bytes as text, its scheme, host, port and
%% path only: a query, a fragment or userinfo can hold a token and is never
%% recorded, and a URL that had one is marked stripped (B1 never takes it as
%% a download URL). Anything else is no URL.
http_url(Url) when is_list(Url); is_binary(Url) ->
    case chars(Url) of
        B when is_binary(B), byte_size(B) =< 2048 -> plain_url(B);
        _ -> #{}
    end;
http_url(_Url) -> #{}.

plain_url(B) ->
    case uri_string:parse(B) of
        #{scheme := _, host := _} = U ->
            case uri_string:recompose(maps:with([scheme, host, port, path], U)) of
                P when is_binary(P) ->
                    case maps:size(maps:with([query, fragment, userinfo], U)) of
                        0 -> #{url => P};
                        _ -> #{url => P, url_stripped => true}
                    end;
                _ -> #{}
            end;
        _ -> #{}
    end.

%% code:where_is_file/1 of a module's beam or an application's .app, by
%% its bare file name, is a probe of that module or application; of any
%% other file a read of the code path.
where_is_file(File) ->
    Name = chars(File),
    Plain = is_binary(Name) andalso filename:basename(Name) =:= Name,
    case Plain andalso filename:extension(Name) of
        <<".beam">> -> {probe, #{module => filename:rootname(Name)}};
        <<".app">> -> {app_probe, #{app => filename:rootname(Name)}};
        _ -> {install, #{what => where_is_file, file => Name}}
    end.

%% An application's name, also from the {application, Name, Props}
%% descriptor load_application/1 takes.
app_name({application, Name, _Props}) -> term_name(Name);
app_name(App) -> term_name(App).

generic(M, F, Args) ->
    case {lists:member({M, F}, ?READS), lists:member({M, F}, ?WRITES)} of
        {true, _} -> {file_read, listing(F, #{path => first_path(Args)})};
        {_, true} -> {file_write, #{path => first_path(Args)}};
        _ -> by_module(M, F, Args)
    end.

%% A directory listing, which the judge checks against the tarball's
%% members under that directory (precompiled judge refinements, item 5e).
listing(F, Arg) when F =:= list_dir; F =:= list_dir_all -> Arg#{listing => true};
listing(_F, Arg) -> Arg.

by_module(M, _F, _Args) when M =:= inet; M =:= net_adm; M =:= gen_tcp; M =:= ssl;
                             M =:= httpc; M =:= socket ->
    {network, #{}};
by_module(code, F, []) -> {install, #{what => F}};
by_module(code, F, [App | _]) -> {install, #{what => F, app => App}};
by_module(application, loaded_applications, []) -> {install, #{what => loaded_applications}};
by_module(crypto, _F, _Args) -> {crypto, #{}};
by_module(erlang, load_nif, [Path | _]) -> {native, #{path => chars(Path)}};
by_module(erl_ddll, _F, [Path | _]) -> {native, #{path => chars(Path)}};
by_module('Elixir.System', _F, _Args) -> {elixir_version, #{}};
by_module('Elixir.Version', _F, [A, B | _]) ->
    {elixir_version, #{left => quoted_chars(A), right => quoted_chars(B)}};
by_module(erlang, system_flag, [Flag | _]) -> {integrity, #{flag => term_bin(Flag)}};
by_module(erlang, F, _Args) when F =:= trace; F =:= trace_pattern; F =:= suspend_process ->
    {integrity, #{}};
by_module(M, _F, _Args) when M =:= trace; M =:= dbg; M =:= seq_trace; M =:= ncc_tracer;
                             M =:= ncc_tracer_probe ->
    {integrity, #{}};
by_module(erts_internal, F, _Args) when F =:= trace; F =:= trace_pattern; F =:= trace_info;
                                       F =:= trace_session_create;
                                       F =:= trace_session_destroy ->
    {integrity, #{}};
by_module(application, get_env, [Key]) ->
    {config, #{app => null, key => term_bin(Key), key_name => atom_name(Key), atoms => false}};
by_module(application, get_env, [App, Key | _]) ->
    {config, #{app => term_bin(App), key => term_bin(Key), app_name => atom_name(App),
               key_name => atom_name(Key), atoms => is_atom(App) andalso is_atom(Key)}};
by_module(application, set_env, [App, Key, Value | _]) ->
    {config_write, maps:merge(config_key(App, Key), written({ok, Value}))};
by_module(application, set_env, [_Config | _]) -> {config_write, #{all => true}};
by_module(application, unset_env, [App, Key | _]) ->
    {config_write, maps:merge(config_key(App, Key), written(error))};
by_module(application, get_all_env, Args) ->
    {config, #{app => first_term(Args), app_name => first_atom_name(Args), all => true}};
by_module(M, _F, _Args) ->
    case checker_module(M) of
        true -> {nested_compile, #{}};
        false -> unknown
    end.

%% A RAM file's "path" is its contents (`:erl_tar.extract({:binary, Bytes},
%% ...)` opens its archive that way): tens of MB, never a path, and never
%% written into an event (the collector died JSON-encoding a 31 MB one).
%% Only file:open/2 opens one, and only for a mode list with `ram` and
%% without `raw` (both is a badarg), as file.erl decides; prim_file:open/2
%% skips `ram` and opens the real file at that path. A read stays a read and
%% a write a write: the judge refuses them as it did the contents taken for
%% a path (NccWorker.Portability.Events).
open(M, Path, Modes) ->
    List = case is_list(Modes) of true -> Modes; false -> [Modes] end,
    Write = lists:any(fun(Mode) -> lists:member(Mode, ?WRITE_MODES) end, List),
    Ram = M =:= file andalso is_list(Modes) andalso lists:member(ram, Modes)
        andalso not lists:member(raw, Modes),
    case {Ram, Write} of
        {true, true} -> {file_write, #{ram => true}};
        {true, false} -> {file_read, #{ram => true}};
        {false, true} -> {file_write, #{path => chars(Path)}};
        {false, false} -> {file_read, #{path => chars(Path)}}
    end.

%% A wildcard lists the literal directory it starts from (`listing`).
%% filelib:wildcard/2 takes a module, not a directory, when its second
%% argument is an atom (Path.wildcard/2 passes Path.Wildcard), and
%% wildcard/3 takes both: its file calls go through that module, so only a
%% module whose calls reach the traced file functions can be judged (item
%% 5b). Any other module's reads are untraced, so the call is a read with
%% no path, which the judge refuses as a host read (a could-not-judge would
%% withdraw nothing).
-define(WILDCARD_MODS, [file, 'Elixir.Path.Wildcard']).

wildcard(Pattern, Cwd) -> {file_read, #{path => wildcard_dir(Pattern, Cwd), listing => true}}.

wildcard_mod(Pattern, Cwd, Mod) ->
    case lists:member(Mod, ?WILDCARD_MODS) of
        true -> wildcard(Pattern, Cwd);
        false -> {file_read, #{module => term_bin(Mod)}}
    end.

%% The process_info/2 items that expose another process's state.
-define(PEEKS, [dictionary, backtrace, messages]).

process_item(Item) ->
    case lists:any(fun peek/1, case is_list(Item) of true -> Item; false -> [Item] end) of
        true -> {integrity, #{item => term_bin(Item)}};
        false -> unknown
    end.

peek({dictionary, _Key}) -> true;
peek(Item) -> lists:member(Item, ?PEEKS).

copy_name({Name, _Modes}) -> Name;
copy_name(Name) -> Name.

%% A version string or requirement, rendered with chars/1 and quoted the way
%% Elixir inspects a string, so a run through chars/1's binary path never
%% carries the <<"...">> wrapper term_bin/1 would print for it.
quoted_chars(X) ->
    case chars(X) of
        null -> null;
        B -> <<$", B/binary, $">>
    end.

first_path([Path | _]) -> chars(Path);
first_path([]) -> null.

first_term([Term | _]) -> term_bin(Term);
first_term([]) -> null.

%% The exact text of an atom (a compile_env item names apps and keys by it),
%% null for anything else. Only an existing atom is rendered: nothing here
%% creates one.
atom_name(A) when is_atom(A) -> atom_to_binary(A);
atom_name(_X) -> null.

%% A probe's module: its name, or the term it was called with.
term_name(A) when is_atom(A) -> atom_to_binary(A);
term_name(X) -> term_bin(X).

first_atom_name([A | _]) -> atom_name(A);
first_atom_name([]) -> null.

%% The literal directory a wildcard starts from: everything before the first
%% glob character, cut back to a directory, joined to the wildcard's Cwd.
wildcard_dir(Pattern, Cwd) ->
    Literal = lists:takewhile(fun(C) -> not lists:member(C, "*?[{") end, to_list(Pattern)),
    Dir = case Literal =:= "" orelse lists:last(Literal) =:= $/ of
              true -> string:trim(Literal, trailing, "/");
              false -> filename:dirname(Literal)
          end,
    chars(join_cwd(to_list(Cwd), Dir)).

join_cwd("", Dir) -> Dir;
join_cwd(Cwd, Dir) ->
    case filename:pathtype(Dir) of
        absolute -> Dir;
        _ -> filename:join(Cwd, Dir)
    end.

to_list(X) when is_binary(X) -> unicode:characters_to_list(X);
to_list(X) when is_atom(X) -> atom_to_list(X);
to_list(X) when is_list(X) -> X;
to_list(_X) -> "".

chars(null) -> null;
chars(X) when is_atom(X) -> atom_to_binary(X);
chars(X) when is_binary(X); is_list(X) ->
    try unicode:characters_to_binary(filename:flatten(X)) of
        B when is_binary(B) -> B;
        _ -> term_bin(X)
    catch
        _:_ -> term_bin(X)
    end;
chars(X) -> term_bin(X).

term_bin(Term) ->
    case unicode:characters_to_binary(io_lib:format("~0tP", [Term, 10])) of
        B when is_binary(B) -> B;
        _ -> <<"?">>
    end.
