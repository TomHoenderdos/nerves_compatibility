-module(ncc_tracer_edges).
%% Compile-time call edges (spec #108, section 4): which closure members each
%% window's compile reached. A collector of its own, on a trace session of
%% its own, beside ncc_tracer's: whatever goes wrong here (a flood, a lost
%% pattern, a crash) costs the build its edges, which the worker then reads
%% as incomplete (NccWorker.Portability.CallEdges), never the trace the judge
%% stands on. Started by the ncc_tracer collector, which forwards it the
%% closure, every window and quiet interval, and at each close what its own
%% session saw for the edges (ncc_tracer edges_touch/7: file touches,
%% application arguments, listings, programs, each judged on the call's
%% stack and lineage).
%%
%% What this collector records per segment (a window, a native-pattern
%% quiet interval, a child VM's life), whoever made the call (package code,
%% Mix, the compiler, the type checker), extent-free:
%%   * calls: a call_count counter on every function of every loaded module
%%     that is not the toolchain's or the tracer's, restarted at each open
%%     and each close; modules loaded meanwhile get theirs at load
%%     (on_load). A module with a count, loaded during the segment,
%%     reloaded or unloaded is a hit for its owner;
%%   * lookups: every call that asks whether a module exists, is loaded or
%%     exports something, or that loads it or reads its object code or
%%     docs, by name, without a stack; resolved at the close: a closure
%%     member's module is a hit, a name nothing defines is `absent`;
%%   * loud: state the segment left for later ones: a process or a named
%%     ETS table that outlived it, the OS environment, persistent terms,
%%     registered or global names, the logger's config, the compiler's
%%     options.
%%
%% Between windows nothing should run: a counter that moved there names its
%% owner (an `edges_gap` line: that owner is loud), and one whose owner is
%% unknown, or a program there, is a problem.
-export([start/4, call/2, cast/2, lookup_name/3, owner_of_path/3, member_prefixes/1,
         child_prefixes/2, member_of/2, touch_kind/3, app_loader/1, rebar3_run/1,
         mix_lock/2, norm/1, edge_mfas/1, edge_only/3, checker_apps/1]).

-define(TIMEOUT, 120000).
%% Distinct looked-up names in one segment past which the segment's edges
%% are incomplete, and the absent names written per line.
-define(MAX_NAMES, 20000).
-define(MAX_ABSENT, 4096).
-define(MAX_QUEUE, 1000000).

%% The calls that look a module up by name (spec R4), message only: the
%% module is the first argument, normalised by lookup_name/3.
-define(LOOKUPS,
        [{code, ensure_loaded, 1}, {code, is_loaded, 1}, {code, which, 1},
         {code, module_status, 1}, {code, get_object_code, 1}, {code, load_file, 1},
         {code, ensure_modules_loaded, 1}, {code, get_doc, 1}, {code, get_doc, 2},
         {code, where_is_file, 1}, {code, where_is_file, 2}, {code, is_sticky, 1},
         {code, load_abs, 1}, {code, load_abs, 2}, {code, load_binary, 3},
         {code, purge, 1}, {code, soft_purge, 1}, {code, delete, 1},
         {code, atomic_load, 1}, {code, prepare_loading, 1},
         {erlang, module_loaded, 1}, {erlang, function_exported, 3},
         {erlang, get_module_info, 1}, {erlang, get_module_info, 2},
         {erlang, prepare_loading, 2}, {erlang, load_module, 2},
         {erlang, delete_module, 1}, {erlang, check_old_code, 1},
         {beam_lib, chunks, 2}, {beam_lib, chunks, 3}, {beam_lib, info, 1},
         {beam_lib, md5, 1}, {beam_lib, version, 1},
         {'Elixir.Code', ensure_loaded, 1}, {'Elixir.Code', 'ensure_loaded?', 1},
         {'Elixir.Code', ensure_compiled, 1}, {'Elixir.Code', ensure_compiled, 2},
         {'Elixir.Code', 'ensure_compiled?', 1}, {'Elixir.Code', 'ensure_compiled!', 1},
         {'Elixir.Code', fetch_docs, 1}]).

%% The calls ncc_tracer's own session patterns for the edges (edge_mfas/1)
%% beyond what it patterns anyway: application arguments (spec R8, matched
%% only when the first argument names a closure member's application in the
%% Mix VM), version-bearing listings and Mix's dependency state (R10).
-define(APP_CALLS,
        [{application_controller, get_env, 2}, {application_controller, get_env, 3},
         {application_controller, get_all_env, 1}, {application_controller, get_key, 2},
         {application_controller, get_all_key, 1},
         {application, load, 1}, {application, load, 2}, {application, unload, 1},
         {application, ensure_loaded, 1}, {application, ensure_all_started, 1},
         {application, ensure_all_started, 2}, {application, ensure_all_started, 3},
         {application, ensure_started, 1}, {application, ensure_started, 2},
         {application, start, 1}, {application, start, 2}]).
-define(LISTINGS,
        [{application, which_applications, 0}, {application, which_applications, 1},
         {application, info, 0}, {code, all_available, 0},
         {'Elixir.Mix.Dep', cached, 0}, {'Elixir.Mix.Dep', load_and_cache, 0},
         {'Elixir.Mix.Dep', load_on_environment, 1}, {'Elixir.Mix.Dep.Converger', converge, 1},
         {'Elixir.Mix.Dep.Converger', converge, 4}, {'Elixir.Mix.Project', deps_tree, 0},
         {'Elixir.Mix.Project', deps_tree, 1}]).
%% Listings ncc_tracer patterns anyway (ncc_tracer_channels:patterns/0).
-define(OLD_LISTINGS, [{application, loaded_applications, 0}, {code, all_loaded, 0},
                       {erlang, loaded, 0}]).
%% Application arguments ncc_tracer patterns anyway.
-define(OLD_APP_CALLS, [{application, get_env, 2}, {application, get_env, 3},
                        {application, get_all_env, 1}, {code, lib_dir, 1},
                        {code, lib_dir, 2}, {code, priv_dir, 1}]).

-record(e, {fd, role, app, session, main, owned = [], members = #{}, prefixes = [],
            lib = none, owners = #{}, patterned = #{}, wanted = [], seg = pre, snap = none,
            names = #{}, n_names = 0, problems = [], gap_problems = [], msgs = 0,
            overflow = false}).

%% --- API used by ncc_tracer's collector ------------------------------------

%% Info: roots, preloaded_md5 and owned_md5 as the collector computed them
%% (ncc_tracer toolchain_module/1 reads them from the process dictionary),
%% `owned`, the tracer's own modules, and `main`, the collector's pid, which
%% is never traced. The collector calls this before its `preloaded`
%% snapshot: what loading this collector loads is the tracer's.
start(Role, Dir, App, Info) ->
    Parent = self(),
    Opts = [monitor, {priority, high}, {message_queue_data, off_heap},
            {max_heap_size, #{size => 16777216, kill => true, error_logger => false}}],
    try spawn_opt(fun() -> init(Parent, Role, Dir, App, Info) end, Opts) of
        {Pid, Ref} ->
            receive
                {Pid, ready} -> erlang:demonitor(Ref, [flush]), {ok, Pid};
                {'DOWN', Ref, process, Pid, _} -> error
            after ?TIMEOUT -> exit(Pid, kill), error
            end
    catch _:_ -> error
    end.

%% A request; anything but a reply in time is `error`, after which the
%% caller sends nothing more (the file then has no end line: incomplete).
call(none, _Req) -> error;
call(Pid, Req) ->
    Ref = erlang:monitor(process, Pid),
    Pid ! {edges_call, self(), Ref, Req},
    receive
        {Ref, Reply} -> erlang:demonitor(Ref, [flush]), Reply;
        {'DOWN', Ref, process, Pid, _} -> error
    after ?TIMEOUT -> erlang:demonitor(Ref, [flush]), exit(Pid, kill), error
    end.

%% A request no one waits for (a child VM's facts and marks).
cast(none, _Req) -> ok;
cast(Pid, Req) ->
    Pid ! {edges_cast, self(), Req},
    ok.

%% The MFAs ncc_tracer's session patterns for the edges once the closure is
%% known, with their match specs: the application calls only for a
%% member's application in the Mix VM (Apps, atoms), for any in a child
%% (`any`); the listings for every call. Depth is the stack depth.
edge_mfas({Apps, Depth}) ->
    Msg = [{message, {current_stacktrace, Depth}}],
    [{MFA, app_spec(MFA, Apps, Msg)} || MFA <- ?APP_CALLS, Apps =/= []]
        ++ [{MFA, [{'_', [], Msg}]} || MFA <- ?LISTINGS].

app_spec(_MFA, any, Msg) -> [{'_', [], Msg}];
app_spec({application, load, A}, Apps, Msg) ->
    Rest = lists:duplicate(A - 1, '_'),
    [{[App | Rest], [], Msg} || App <- Apps]
        ++ [{[{application, App, '_'} | Rest], [], Msg} || App <- Apps];
app_spec({_M, _F, A}, Apps, Msg) ->
    Rest = lists:duplicate(A - 1, '_'),
    [{[App | Rest], [], Msg} || App <- Apps].

%% Whether ncc_tracer's session patterns MFA for the edges alone: such a
%% call is never judged there.
edge_only(M, F, A) -> lists:member({M, F, A}, ?APP_CALLS) orelse lists:member({M, F, A}, ?LISTINGS).

%% What one call the tracer's session saw means for the edges:
%% {read, Path}, {app, App} (a binary), {listing, Why}, {program, Cmd} or
%% none. Pure.
touch_kind(M, F, Args) ->
    MFA = {M, F, length(Args)},
    case lists:member(MFA, ?APP_CALLS) orelse lists:member(MFA, ?OLD_APP_CALLS) of
        true -> app_touch(Args);
        false ->
            case lists:member(MFA, ?LISTINGS) orelse lists:member(MFA, ?OLD_LISTINGS) of
                true -> {listing, ncc_tracer_stack:mfa_bin(M, F, length(Args))};
                false -> other_touch(M, F, Args)
            end
    end.

app_touch([App | _]) when is_atom(App) -> {app, atom_to_binary(App)};
app_touch([{application, App, _} | _]) when is_atom(App) -> {app, atom_to_binary(App)};
app_touch(_Args) -> none.

other_touch(erlang, open_port, [{Type, Cmd} | _])
  when Type =:= spawn; Type =:= spawn_executable; Type =:= spawn_driver ->
    {program, short(Cmd)};
other_touch(os, cmd, [Cmd | _]) -> {program, short(Cmd)};
other_touch(M, F, Args) ->
    try ncc_tracer_channels:classify(M, F, Args) of
        {file_read, #{path := Path}} when is_binary(Path) -> {read, Path};
        _ -> none
    catch _:_ -> none
    end.

short(Cmd) ->
    B = ncc_tracer_channels:chars(Cmd),
    case byte_size(B) > 200 of
        true -> binary:part(B, 0, 200);
        false -> B
    end.

%% Mix's own application loading in every window (spec 4.4, U11): the
%% traversal Mix.Tasks.Compile.All runs over the compiled app's tree
%% (Mix.AppLoader.load_apps/5) reads each dependency's `.app` once
%% (read_app/2) and asks for its `vsn`, `applications`,
%% `included_applications` and `modules` (app_children/1). It makes the code
%% path and the loaded app specs, never a value the package compiles in: a
%% package that then reads a member's env or spec makes its own call, which
%% counts. The caller passes only calls of toolchain extent (no package
%% frame, no package process: ncc_tracer's lineage); this checks that the
%% first frame past the file and application wrappers is Mix.AppLoader's.
app_loader(Stack) when is_list(Stack) ->
    Wrappers = [application, application_controller, 'Elixir.Application', 'Elixir.File',
                file, prim_file, erl_prim_loader],
    case lists:dropwhile(fun({M, _, _, _}) -> lists:member(M, Wrappers);
                            (_) -> false
                         end, Stack) of
        [{'Elixir.Mix.AppLoader', F, _, _} | _] ->
            lists:member(F, [load_app, read_app, app_children, traverse_apps, load_apps]);
        _ -> false
    end;
app_loader(_Stack) -> false.

%% Elixir 1.19's and 1.20's type checker, starting for a compile, reads the
%% module list of every application whose signatures it may infer
%% (Module.ParallelChecker init/1, :elixir_config infer_signatures: Mix's
%% list of the dependencies' apps). That seeds which modules have
%% signatures; a module the compile references is then looked up, read and
%% counted on its own (the lookups, R6). Toolchain extent only, as
%% app_loader/1.
checker_apps(Stack) when is_list(Stack) ->
    case lists:dropwhile(fun({M, _, _, _}) -> lists:member(M, [application, application_controller]);
                            (_) -> false
                         end, Stack) of
        [{'Elixir.Module.ParallelChecker', F, _, _} | _] ->
            lists:prefix("init", atom_to_list(F)) orelse lists:prefix("-init/", atom_to_list(F));
        _ -> false
    end;
checker_apps(_Stack) -> false.

%% A program Mix ran for the window's rebar3 dependency (Mix.Tasks.Deps.Compile
%% do_rebar3/2 on a stack of toolchain extent): its BEAM is traced as a
%% child, whose own edges stand for it.
rebar3_run(Stack) when is_list(Stack) ->
    lists:any(fun({'Elixir.Mix.Tasks.Deps.Compile', do_rebar3, _, _}) -> true;
                 (_) -> false
              end, Stack);
rebar3_run(_Stack) -> false.

%% Whether a read path is the project's lock (R10: every version at once).
mix_lock(Path, Project) when is_list(Project) ->
    norm(to_list(Path)) =:= filename:join(Project, "mix.lock");
mix_lock(_Path, _Project) -> false.

%% --- start -------------------------------------------------------------------

init(Parent, Role, Dir, App, Info) ->
    [put(K, maps:get(K, Info)) || K <- [roots, preloaded_md5, owned_md5]],
    put(driver, maps:get(driver, Info, undefined)),
    put(initial_tables, maps:from_keys([T || T <- ets:all(), is_atom(T)], true)),
    File = filename:join(Dir, file_name(Role, App)),
    {ok, Fd} = file:open(File, [write, raw, binary]),
    Main = maps:get(main, Info),
    Session = trace:session_create(binary_to_atom(<<"ncc_edges_", (hex())/binary>>), self(), []),
    _ = trace:process(Session, existing, true, [call, set_on_spawn]),
    _ = trace:process(Session, self(), false, [call, set_on_spawn]),
    _ = trace:process(Session, Main, false, [call, set_on_spawn]),
    Wanted = [want(Session, MFA) || MFA <- ?LOOKUPS],
    %% Modules loaded from here on carry counters from their first call.
    _ = trace:function(Session, on_load, true, [call_count]),
    _ = case Role of
            main -> put(project, case file:get_cwd() of {ok, Cwd} -> norm(Cwd); _ -> none end);
            child -> put(project, none)
        end,
    St0 = #e{fd = Fd, role = Role, app = bin(App), session = Session, main = Main,
             owned = maps:get(owned, Info, []), wanted = Wanted},
    write(St0, #{kind => edges_start, role => Role, app => bin(App), ts => now_ns()}),
    St = case Role of
             child -> child_open(St0, maps:get(prefixes, Info, []), maps:get(lib, Info, none));
             main -> St0#e{snap = snapshot(St0)}
         end,
    Parent ! {self(), ready},
    loop(St).

file_name(main, _App) -> "trace-edges-main.jsonl";
file_name(child, App) -> "trace-edges-child-" ++ to_list(App) ++ "-" ++ os:getpid() ++ ".jsonl".

%% Only a pattern on a module that is loaded: loading one here would load it
%% under the trace. One that was not loaded and is later is a lost pattern
%% (patterns_ok/1), which makes the segment's edges incomplete.
want(Session, {M, _, _} = MFA) ->
    Loaded = erlang:module_loaded(M),
    _ = Loaded andalso (catch trace:function(Session, MFA, [{'_', [], []}], [global])),
    {MFA, Loaded}.

%% The child VM (rebar3) records one segment for its whole life.
%% A child VM (rebar3) can halt the moment its last compile returns, so it
%% computes nothing: it writes each fact as it arrives (a looked-up name, a
%% touch, a listing, a program) and, at each compile's return, a `mark`
%% with the compiles so far, once every earlier trace message is written.
%% The worker resolves the names and holds the last mark to the child's
%% compile lines (NccWorker.Portability.CallEdges). No call counters: in a
%% fresh VM no member's code runs without being loaded first, and every
%% load is a lookup (erlang:prepare_loading/2 and the code functions).
child_open(St, Prefixes, Lib) ->
    St#e{prefixes = Prefixes, lib = Lib, seg = {child, St#e.app}}.

%% The member dirs a child VM maps paths to: every app already in the build
%% lib dir (Lib), under it and under the dependencies' source dir (Deps).
child_prefixes(Lib, Deps) when is_list(Lib) ->
    Apps = case file:list_dir(Lib) of
               {ok, Names} -> Names;
               _ -> []
           end,
    Pairs = [{filename:join(Lib, A) ++ "/", list_to_binary(A)} || A <- Apps]
        ++ [{filename:join(Deps, A) ++ "/", list_to_binary(A)} || A <- Apps, is_list(Deps)],
    longest_first(Pairs);
child_prefixes(_Lib, _Deps) -> [].

%% The member dirs a path maps to, longest first: `<dest>/` and `<build>/`.
member_prefixes(Deps) ->
    longest_first([{norm(to_list(Dir)) ++ "/", bin(maps:get(app, D))}
                   || D <- Deps, is_map(D), Key <- [dest, build],
                      Dir <- [maps:get(Key, D, null)], is_binary(Dir) orelse is_list(Dir)]).

longest_first(Pairs) -> lists:sort(fun({A, _}, {B, _}) -> length(A) >= length(B) end, Pairs).

%% The member a path lies under, none otherwise.
member_of(Path, Prefixes) ->
    P = norm(to_list(Path)) ++ "/",
    case [App || {Prefix, App} <- Prefixes, lists:prefix(Prefix, P)] of
        [App | _] -> App;
        [] -> none
    end.

%% --- loop ----------------------------------------------------------------------

loop(St) ->
    receive
        {trace, _Pid, call, {M, F, Args}} -> loop(counted(lookup(M, F, Args, St)));
        {edges_cast, From, Req} when From =:= St#e.main -> loop(cast_req(Req, St));
        {edges_call, From, Ref, Req} when From =:= St#e.main ->
            {Reply, St1} = request(Req, St),
            From ! {Ref, Reply},
            case Req of
                finish -> ok;
                _ -> loop(St1)
            end;
        _Other -> loop(St)
    end.

%% A queue past its cap: the session goes, the edges are incomplete.
counted(#e{msgs = N} = St) when N band 4095 =:= 0 ->
    {message_queue_len, Q} = process_info(self(), message_queue_len),
    case Q > ?MAX_QUEUE andalso not St#e.overflow of
        true ->
            _ = (catch trace:session_destroy(St#e.session)),
            St#e{msgs = N + 1, overflow = true};
        false -> St#e{msgs = N + 1}
    end;
counted(St) -> St#e{msgs = St#e.msgs + 1}.

%% Lookups outside every segment change nothing a window reads through
%% them: the process that made one is a loud member's or Mix's.
lookup(_M, _F, _Args, #e{seg = Seg} = St) when Seg =:= pre; Seg =:= gap -> St;
lookup(_M, _F, _Args, #e{overflow = true} = St) -> St;
lookup(M, F, Args, #e{names = Names, n_names = N} = St) ->
    case lookup_name(M, F, Args) of
        none -> St;
        Name when is_map_key(Name, Names) -> St;
        _Name when N >= ?MAX_NAMES ->
            Why = <<"more than 20000 distinct names looked up">>,
            child_line(St, #{kind => problem, why => Why}),
            St#e{problems = add(Why, St#e.problems)};
        Name ->
            child_line(St, #{kind => name, name => name_bin(Name)}),
            St#e{names = Names#{Name => true}, n_names = N + 1}
    end.

name_bin({app, App}) -> <<"app:", App/binary>>;
name_bin(Name) when is_atom(Name) -> atom_to_binary(Name).

%% In a child VM every fact is a line of its own, written at once.
child_line(#e{role = child} = St, Map) -> write(St, Map);
child_line(_St, _Map) -> ok.

%% The module a lookup names: an atom, else a path's or file name's base
%% name without `.beam`; `{app, Name}` for an application resource file
%% (code:where_is_file("x.app")); none for a binary or anything else.
lookup_name(code, F, [Mods]) when (F =:= atomic_load orelse F =:= prepare_loading
                                   orelse F =:= ensure_modules_loaded), is_list(Mods) ->
    first_module(Mods);
lookup_name(_M, _F, [Mod | _]) when is_atom(Mod) -> Mod;
lookup_name(code, F, [File | _]) when F =:= where_is_file; F =:= load_abs -> file_lookup(File);
lookup_name(beam_lib, _F, [File | _]) when is_list(File) -> file_lookup(File);
lookup_name(_M, _F, _Args) -> none.

%% A module list counts through its first atom here; the code server loads
%% each module through erlang:prepare_loading/2, which names it on its own.
first_module([M | _]) when is_atom(M) -> M;
first_module([{M, _, _} | _]) when is_atom(M) -> M;
first_module(_) -> none.

file_lookup(File) ->
    try
        Base = filename:basename(to_list(File)),
        case filename:extension(Base) of
            ".beam" -> list_to_atom(filename:rootname(Base));
            ".app" -> {app, list_to_binary(filename:rootname(Base))};
            "" -> list_to_atom(Base);
            _ -> none
        end
    catch _:_ -> none
    end.

%% --- requests --------------------------------------------------------------------

%% A child's mark: every trace message generated before it is delivered
%% and handled first (so every lookup the compile made is written), then
%% the mark with the compiles so far.
cast_req({mark, Compiles}, #e{role = child} = St0) ->
    Ref = erlang:trace_delivered(all),
    Delivered = receive {trace_delivered, all, Ref} -> true after ?TIMEOUT -> false end,
    St = drain(St0),
    write(St, #{kind => mark, compiles => Compiles,
                problems => [<<"overflow">> || St#e.overflow]
                    ++ [<<"undelivered">> || not Delivered]
                    ++ [<<"a lookup pattern was lost">> || not patterns_ok(St)]}),
    St;
cast_req({fact, Map}, #e{role = child} = St) when is_map(Map) -> write(St, Map), St;
cast_req(_Req, St) -> St.

drain(St) ->
    receive
        {trace, _Pid, call, {M, F, Args}} -> drain(counted(lookup(M, F, Args, St)))
    after 0 -> St
    end.

request({closure, Deps, UserProcs}, St) when is_list(Deps) ->
    Members = maps:from_list([{bin(maps:get(app, D)), D} || D <- Deps, is_map(D)]),
    Changed = pre_changes(St#e.snap, snapshot(St))
        ++ [<<"process: started by package code">> || UserProcs > 0],
    write(St, #{kind => edges_pre, ts => now_ns(), changed => Changed}),
    {ok, St#e{members = Members, prefixes = member_prefixes(Deps)}};
request({open, App, Kind}, St) -> {ok, open(bin(App), Kind, St)};
request({close, App, Kind, Touch}, St) -> {ok, close(bin(App), Kind, Touch, St)};
request(finish, St) -> {ok, finish(St)};
request(_Req, St) -> {error, St}.

open(App, Kind, St0) ->
    St = gap_check(St0),
    open_seg(St, {Kind, App}).

open_seg(St, Seg) ->
    Snap = snapshot(St),
    St#e{seg = Seg, snap = Snap, patterned = rearm(maps:get(modules, Snap), St), names = #{},
         n_names = 0, problems = []}.

%% Counters on every module given: a fresh `true` restarts its counts.
rearm(Modules, #e{session = S}) ->
    maps:fold(fun(M, Md5, Acc) ->
                      case catch trace:function(S, {M, '_', '_'}, true, [call_count]) of
                          N when is_integer(N), N > 0 -> Acc#{M => Md5};
                          _ -> Acc#{M => {unpatterned, Md5}}
                      end
              end, #{}, Modules).

%% A counter that moved since the last close: its owner ran code outside
%% every window (a surviving process, a handler), so it is loud. A module
%% nobody owns, or a program there (ncc_tracer's report), is a problem.
gap_check(#e{seg = gap} = St) ->
    {Owners, Unknown} = owners(hits(St), St),
    Problems = St#e.gap_problems ++ [<<"code of no member ran between windows: ",
                                       (atom_to_binary(M))/binary>> || M <- Unknown],
    case Owners =:= [] andalso Problems =:= [] of
        true -> ok;
        false -> write(St, #{kind => edges_gap, owners => Owners, problems => Problems,
                             ts => now_ns()})
    end,
    St#e{gap_problems = []};
gap_check(St) -> St.

close(App, Kind, Touch, #e{seg = {Kind, App}} = St0) ->
    St = adopt(App, St0),
    write(St, seg_line(App, Kind, Touch, true, St)),
    %% The gap starts from zero: every module loaded now carries a counter.
    St#e{seg = gap, patterned = rearm(loaded_modules(St), St)};
close(App, Kind, _Touch, St) ->
    write(St, #{kind => edges, app => App, seg => Kind, ts => now_ns(), reached => #{},
                absent => [], all => [], programs => [], loud => [],
                problems => [<<"closed a segment that was not open">>]}),
    St#e{seg = gap}.

%% Modules defined in memory during the segment (no beam, no source in a
%% member's dir) are the segment's own: a later call into one is a hit for
%% this app.
adopt(App, #e{patterned = Patterned, owners = Owners} = St) ->
    New = [M || M <- maps:keys(loaded_modules(St)), not is_map_key(M, Patterned),
                not is_map_key(M, Owners)],
    Adopted = [M || M <- New, owner(M, St) =:= unknown],
    St#e{owners = maps:merge(Owners, maps:from_keys(Adopted, App))}.

seg_line(App, Kind, Touch0, Loud, St) ->
    Touch = case is_map(Touch0) of
                true -> Touch0;
                false -> #{problems => [<<"no touches from the tracer">>]}
            end,
    Hits = hits(St),
    {Owners, Unknown} = owners(Hits, St),
    {Present, Absent, Odd} = resolve_names(maps:keys(St#e.names), St),
    Reached0 = lists:foldl(fun({O, Why}, Acc) -> add_hit(O, Why, Acc) end, #{},
                           [{O, <<"call">>} || O <- Owners]
                           ++ [{O, <<"lookup">>} || O <- Present]),
    Reached = maps:fold(fun(Member, Kinds, A) ->
                                lists:foldl(fun(K, A1) -> add_hit(Member, K, A1) end, A, Kinds)
                        end, Reached0, maps:get(members, Touch, #{})),
    Problems = St#e.problems ++ maps:get(problems, Touch, [])
        ++ [<<"code of no member ran: ", (atom_to_binary(M))/binary>> || M <- Unknown]
        ++ [<<"looked up a module of no member: ", (atom_to_binary(M))/binary>> || M <- Odd]
        ++ [<<"a lookup pattern was lost">> || not patterns_ok(St)]
        ++ [<<"overflow">> || St#e.overflow],
    LoudWhy = case Loud of
                  true -> loud(St#e.snap, snapshot(St));
                  false -> []
              end,
    AbsentList = lists:usort(Absent),
    #{kind => edges, app => App, seg => Kind, ts => now_ns(),
      reached => maps:map(fun(_K, V) -> lists:usort(V) end, Reached),
      absent => lists:sublist(AbsentList, ?MAX_ABSENT),
      absent_truncated => length(AbsentList) > ?MAX_ABSENT,
      %% Every looked-up name a member defines, with that member: the
      %% names a client holds a drifted member's modules against.
      looked => lists:sublist(lists:sort(get_looked()), ?MAX_ABSENT),
      looked_truncated => length(get_looked()) > ?MAX_ABSENT,
      all => maps:get(all, Touch, []), programs => maps:get(programs, Touch, []),
      loud => LoudWhy, problems => Problems,
      samples => maps:merge_with(fun(_K, A, B) -> A ++ B end, maps:get(samples, Touch, #{}),
                                 call_samples(Owners, Hits, Present, St))}.

%% Up to three hit modules per member reached by a call, load or change.
call_samples(Owners, Hits, Present, St) ->
    Calls = maps:from_list([{O, [<<"call ", (atom_to_binary(M))/binary>>
                                 || M <- lists:sublist([M || M <- Hits,
                                                             owner(M, St) =:= {member, O}], 3)]}
                            || O <- Owners]),
    Lookups = maps:from_list([{O, [<<"lookup ", (atom_to_binary(N))/binary>>
                                   || N <- case erase({looked_up, O}) of
                                               undefined -> [];
                                               L -> L
                                           end]}
                              || O <- Present]),
    maps:merge_with(fun(_K, A, B) -> A ++ B end, Calls, Lookups).

finish(#e{fd = Fd, session = S} = St) ->
    Problems = [<<"overflow">> || St#e.overflow] ++ St#e.gap_problems,
    write(St, #{kind => edges_end, ts => now_ns(), problems => Problems}),
    _ = (catch trace:session_destroy(S)),
    _ = file:close(Fd),
    St.

%% --- counters, loads and owners --------------------------------------------------

%% Every module with a count, loaded since the last rearm, reloaded or gone.
hits(#e{session = S, patterned = Patterned} = St) ->
    Now = loaded_modules(St),
    New = [M || M <- maps:keys(Now), not is_map_key(M, Patterned)],
    Old = maps:fold(fun(M, Was, Acc) ->
                            case {maps:get(M, Now, gone), Was} of
                                {Md5, Md5} ->
                                    case counted_any(S, M) of
                                        false -> Acc;
                                        true -> [M | Acc]
                                    end;
                                _Changed -> [M | Acc]
                            end
                    end, [], Patterned),
    lists:usort(New ++ Old).

%% Whether any function of M was called (erlang:get_module_info/2 is a BIF:
%% it runs none of M's code). A counter that cannot be read counts.
counted_any(S, M) ->
    try erlang:get_module_info(M, functions) of
        Fs -> lists:any(fun({F, A}) ->
                                case trace:info(S, {M, F, A}, call_count) of
                                    {call_count, N} when is_integer(N) -> N > 0;
                                    _ -> true
                                end
                        end, Fs)
    catch _:_ -> true
    end.

%% Owners (closure members) of hit modules, and the hit modules no member,
%% the project or the toolchain owns.
owners(Mods, St) ->
    lists:foldl(fun(M, {Os, Un}) ->
                        case owner(M, St) of
                            {member, O} -> {lists:usort([O | Os]), Un};
                            ignore -> {Os, Un};
                            unknown -> {Os, [M | Un]}
                        end
                end, {[], []}, Mods).

%% A module's owner: by the beam it was loaded from (a member's ebin), by its
%% compile source (a member's dir: a dependency's mix.exs project module),
%% else by the segment it was first seen loaded in (a module a window's
%% compile defined in memory). The toolchain's, the tracer's and the
%% project's own are ignored.
owner(M, St) ->
    case lists:member(M, St#e.owned) orelse (catch toolchain(M)) =:= true of
        true -> ignore;
        false ->
            case catch code:is_loaded(M) of
                {file, Path} when is_list(Path), Path =/= [] ->
                    by_path(owner_of_path(Path, St#e.prefixes, St#e.lib), M, St);
                _ -> by_source(M, St)
            end
    end.

by_path({member, _} = O, _M, _St) -> O;
by_path(project, _M, _St) -> ignore;
by_path(none, M, St) -> by_source(M, St).

by_source(M, St) ->
    case maps:get(M, St#e.owners, none) of
        none ->
            Source = try proplists:get_value(source, erlang:get_module_info(M, compile))
                     catch _:_ -> undefined end,
            case is_list(Source) andalso Source =/= [] andalso
                 owner_of_path(Source, St#e.prefixes, St#e.lib) of
                {member, _} = O -> O;
                project -> ignore;
                _ -> unknown
            end;
        O -> {member, O}
    end.

%% The member a path lies under (the closure's dirs; in a child the build
%% lib dir's `<app>/` too), `project` under the project dir, else none.
owner_of_path(Path, Prefixes, Lib) ->
    P = norm(to_list(Path)),
    case member_of(P, Prefixes) of
        none -> lib_owner(P, Lib);
        App -> {member, App}
    end.

lib_owner(P, Lib) when is_list(Lib) ->
    case lists:prefix(Lib ++ "/", P) of
        true ->
            case filename:split(lists:nthtail(length(Lib) + 1, P)) of
                [App, _ | _] -> {member, list_to_binary(App)};
                _ -> none
            end;
        false -> project(P)
    end;
lib_owner(P, _Lib) -> project(P).

%% The project is the Mix VM's working dir when the trace started.
project(P) ->
    case get(project) of
        Dir when is_list(Dir) ->
            case lists:prefix(Dir ++ "/", P) of
                true -> project;
                false -> none
            end;
        _ -> none
    end.

%% Names looked up in the segment: a loaded module or a member's beam is
%% that member's (`present`); the toolchain's, the tracer's and the
%% project's are not counted; a loaded module nobody owns is odd (a
%% problem); any other name is absent.
resolve_names(Names, St) ->
    put(looked, []),
    app_names(resolve_atoms(Names, St), Names, St).

get_looked() ->
    case get(looked) of
        L when is_list(L) -> L;
        _ -> []
    end.

resolve_atoms(Names, St) ->
    lists:foldl(fun(Name, {P, A, O}) ->
                        case resolve(Name, St) of
                            {member, M} ->
                                Seen = get({looked_up, M}),
                                _ = (Seen =:= undefined orelse length(Seen) < 3)
                                    andalso put({looked_up, M}, [Name | case Seen of
                                                                           undefined -> [];
                                                                           _ -> Seen
                                                                       end]),
                                put(looked, [[atom_to_binary(Name), M] | get_looked()]),
                                {lists:usort([M | P]), A, O};
                            ignore -> {P, A, O};
                            absent -> {P, [atom_to_binary(Name) | A], O};
                            odd -> {P, A, [Name | O]}
                        end
                end, {[], [], []}, [N || N <- Names, is_atom(N)]).

%% An application resource lookup counts for a member's application.
app_names({P, A, O}, Names, St) ->
    Apps = [App || {app, App} <- Names, is_map_key(App, St#e.members)
                                        orelse in_lib(App, St#e.lib)],
    {lists:usort(P ++ Apps), A, O}.

in_lib(App, Lib) when is_list(Lib) ->
    filelib:is_dir(filename:join(Lib, binary_to_list(App)));
in_lib(_App, _Lib) -> false.

resolve(Name, St) ->
    case erlang:module_loaded(Name) of
        true ->
            case owner(Name, St) of
                unknown -> odd;
                O -> O
            end;
        false ->
            case lists:member(Name, erlang:pre_loaded()) of
                true -> ignore;
                false -> beam_on_disk(Name, St)
            end
    end.

%% Not loaded: a beam of that name in a member's ebin is that member's, one
%% on the toolchain's code path is the toolchain's; anything else is absent.
beam_on_disk(Name, St) ->
    Beam = atom_to_list(Name) ++ ".beam",
    Members = [{member, App} || {Prefix, App} <- St#e.prefixes,
                                is_file(filename:join([Prefix, "ebin", Beam]))],
    case Members of
        [O | _] -> O;
        [] -> toolchain_beam(Beam)
    end.

toolchain_beam(Beam) ->
    Roots = get(roots),
    case lists:any(fun(Dir) ->
                           Norm = norm(Dir),
                           lists:any(fun(R) -> lists:prefix(R ++ "/", Norm) end, Roots)
                               andalso is_file(filename:join(Dir, Beam))
                   end, code:get_path()) of
        true -> ignore;
        false -> absent
    end.

is_file(Path) ->
    case prim_file:read_file_info(Path) of
        {ok, _} -> true;
        _ -> false
    end.

%% The loaded modules that are not the toolchain's or the tracer's, with
%% their md5.
loaded_modules(#e{owned = Owned}) ->
    maps:from_list([{M, Md5} || {M, _} <- code:all_loaded(), not lists:member(M, Owned),
                                (catch toolchain(M)) =/= true,
                                Md5 <- [md5(M)], Md5 =/= undefined]).

md5(M) -> try erlang:get_module_info(M, md5) catch _:_ -> undefined end.

toolchain(M) -> ncc_tracer:toolchain_module(M).

%% --- loud ------------------------------------------------------------------------

snapshot(St) ->
    #{modules => loaded_modules(St), procs => maps:from_keys(erlang:processes(), true),
      tables => public_tables(),
      ets => maps:from_keys(ets:all(), true), env => erlang:phash2(lists:sort(os:getenv())),
      pt => pt_hash(), registered => lists:sort(registered()),
      global => (catch lists:sort(global:registered_names())),
      logger => logger_digest(),
      compiler => compiler_options()}.

%% The logger's primary config and the handlers of non-toolchain modules:
%% an OTP application that starts adds its own handler (ssl's, when Hex
%% starts ssl while Mix loads the dependencies).
logger_digest() ->
    try
        #{primary := Primary, handlers := Handlers} = logger:get_config(),
        erlang:phash2({Primary, lists:sort([{Id, M} || #{id := Id, module := M} <- Handlers,
                                                       not toolchain(M)])})
    catch _:_ -> error
    end.

pt_hash() ->
    try maps:from_list([{K, erlang:phash2(V)} || {K, V} <- persistent_term:get(),
                                                not mix_cache(K), not toolchain_key(K)])
    catch _:_ -> error
    end.

%% Mix's own per-project caches (Mix.State.write_cache/2): the dependencies
%% Mix.Dep.cached/0 loaded for a project, and the project module a dep's
%% mix.exs defined, written for each dependency it compiles. Keyed by that
%% dependency's project, never read for another's.
mix_cache({'Elixir.Mix.State', {cached_deps, _Project}}) -> true;
mix_cache({'Elixir.Mix.State', {app, _App}}) -> true;
mix_cache(_Key) -> false.

%% A term keyed in a toolchain module's namespace (`{logger_config, Id}`,
%% `{logger_olp, Id}`, `{Mix.State, _}`, ...): the toolchain's own state,
%% as the spec's digest covers non-toolchain tables only (U6).
toolchain_key(K) when is_tuple(K), tuple_size(K) >= 2, is_atom(element(1, K)) ->
    M = element(1, K),
    erlang:module_loaded(M) andalso (catch toolchain(M)) =:= true;
toolchain_key(_K) -> false.

%% Every named ETS table any process can read, with a digest of its
%% contents: state a compile can leave for a later one. Bounded: a table
%% over 100 000 objects digests as `big`. Not the tables the toolchain
%% writes in every window itself (?TOOLCHAIN_TABLES): the application
%% controller's (app specs Mix loads, read back through the application
%% calls the edges count, and the env, whose writes the judge traces) and
%% Mix's task registry.
-define(TOOLCHAIN_TABLES, [ac_tab, 'Elixir.Mix.TasksServer']).
%% Written by Mix while it loads the project's dependencies, before the
%% first window (pre_changes/2).
-define(PRE_TABLES, ['Elixir.Mix.State']).

%% Which tables: every public one, and a protected one that package code
%% can write, the driver's (Mix's main process, where a mix.exs runs) or
%% one named since the start. A protected table of the toolchain's own
%% processes (the code server's) is written by that process alone.
public_tables() ->
    Driver = get(driver),
    Known = case get(initial_tables) of
                undefined -> #{};
                Ts -> Ts
            end,
    maps:from_list([{T, table_digest(T)}
                    || T <- ets:all(), is_atom(T), not lists:member(T, ?TOOLCHAIN_TABLES),
                       readable(T, Driver, Known), not toolchain_owner(T)]).

%% A table owned by a process of an application the toolchain installs
%% (OTP, Elixir, MIX_HOME: ssl's and inets' tables, which Hex starts): the
%% spec's digest covers non-toolchain tables only (U6). A process package
%% code started belongs to no such application.
%% By the code loaded for its modules (Mix prunes the code path in each
%% window, so code:lib_dir/1 may not find the application): one of them
%% loaded and the toolchain's, the verdict kept per application.
toolchain_owner(T) ->
    try
        Owner = ets:info(T, owner),
        {ok, App} = application:get_application(Owner),
        case get({toolchain_app, App}) of
            undefined ->
                {ok, Mods} = application:get_key(App, modules),
                V = case [M || M <- Mods, erlang:module_loaded(M)] of
                        [M | _] -> toolchain(M) =:= true;
                        [] -> false
                    end,
                put({toolchain_app, App}, V),
                V;
            V -> V
        end
    catch _:_ -> false
    end.

readable(T, Driver, Known) ->
    case catch ets:info(T, protection) of
        public -> true;
        protected -> (catch ets:info(T, owner)) =:= Driver orelse not is_map_key(T, Known);
        _ -> false
    end.

table_digest(T) ->
    try
        case ets:info(T, size) of
            N when is_integer(N), N =< 100000 -> erlang:phash2(lists:sort(ets:tab2list(T)));
            _ -> big
        end
    catch _:_ -> gone
    end.

compiler_options() ->
    try erlang:phash2('Elixir.Code':compiler_options()) catch _:_ -> none end.

%% What Mix's loading of the dependencies (every mix.exs evaluated, before
%% the first window) left that a window could read and no window owns: a
%% changed persistent term (not Mix's per-project caches, not the
%% tracer's), a new or changed readable named ETS table (not Mix.State,
%% which that loading writes), the logger's config or the compiler's
%% options. A process a package started there is the tracer's to see
%% (ncc_tracer edges_closure/2: user lineage); environment and
%% application-env writes there are the judge's (`:outside`).
pre_changes(none, _Now) -> [<<"no snapshot">>];
pre_changes(Before, Now) ->
    Tables = [T || {T, D} <- maps:to_list(maps:get(tables, Now)),
                   not lists:member(T, ?PRE_TABLES),
                   maps:get(T, maps:get(tables, Before), none) =/= D],
    PtB = maps:get(pt, Before),
    PtN = maps:get(pt, Now),
    Pts = case {PtB, PtN} of
              {B, N} when is_map(B), is_map(N) ->
                  [K || K <- lists:usort(maps:keys(B) ++ maps:keys(N)),
                        K =/= {ncc_tracer, collector},
                        maps:get(K, B, none) =/= maps:get(K, N, none)];
              _ -> [unreadable]
          end,
    [<<"ets: ", (detail(Tables))/binary>> || Tables =/= []]
        ++ [<<"persistent_term: ", (detail(Pts))/binary>> || Pts =/= []]
        ++ [K || {K, Key} <- [{<<"logger">>, logger}, {<<"compiler_options">>, compiler}],
                 maps:get(Key, Before) =/= maps:get(Key, Now)].

%% What a segment left for later ones: a process it started that is still
%% alive, a named ETS table it created, a changed OS environment, persistent
%% term, registered or global name, logger config or compiler option.
loud(none, _Now) -> [<<"no snapshot">>];
loud(Before, Now) ->
    Survivors = [P || P <- maps:keys(maps:get(procs, Now)),
                      not is_map_key(P, maps:get(procs, Before)), is_process_alive(P)],
    Tables = [T || T <- maps:keys(maps:get(ets, Now)), not is_map_key(T, maps:get(ets, Before)),
                   ets:info(T, named_table) =:= true],
    TablesBefore = maps:get(tables, Before),
    Changed = [T || {T, D} <- maps:to_list(maps:get(tables, Now)),
                    maps:get(T, TablesBefore, none) =/= D],
    [<<"public ets: ", (detail(Changed))/binary>> || Changed =/= []]
        ++ [<<"process: ", (detail(Survivors))/binary>> || Survivors =/= []]
        ++ [<<"ets: ", (detail(Tables))/binary>> || Tables =/= []]
        ++ [<<"persistent_term: ", (pt_detail(maps:get(pt, Before), maps:get(pt, Now)))/binary>>
            || maps:get(pt, Before) =/= maps:get(pt, Now)]
        ++ [K || {K, Key} <- [{<<"os_env">>, env}, {<<"registered">>, registered},
                              {<<"global">>, global}, {<<"logger">>, logger},
                              {<<"compiler_options">>, compiler}],
                 maps:get(Key, Before) =/= maps:get(Key, Now)].

pt_detail(Before, Now) when is_map(Before), is_map(Now) ->
    Changed = [K || K <- lists:usort(maps:keys(Before) ++ maps:keys(Now)),
                    maps:get(K, Before, none) =/= maps:get(K, Now, none)],
    detail(Changed);
pt_detail(_Before, _Now) -> <<"?">>.

%% A few of the things that changed, for whoever reads the line.
detail(Things) ->
    Shown = [case T of
                 P when is_pid(P) -> process_detail(P);
                 _ -> ncc_tracer_channels:term_bin(T)
             end || T <- lists:sublist(Things, 3)],
    iolist_to_binary(lists:join(<<", ">>, Shown)).

process_detail(P) ->
    case catch process_info(P, [registered_name, initial_call, current_function]) of
        Info when is_list(Info) -> ncc_tracer_channels:term_bin(Info);
        _ -> ncc_tracer_channels:term_bin(P)
    end.

%% --- patterns ----------------------------------------------------------------------

patterns_ok(#e{session = S, wanted = Wanted}) ->
    try lists:all(fun({{M, F, A} = MFA, Loaded}) ->
                          case erlang:module_loaded(M) of
                              false -> not Loaded;
                              true ->
                                  (not erlang:function_exported(M, F, A))
                                      orelse trace:info(S, MFA, traced) =:= {traced, global}
                          end
                  end, Wanted)
    catch _:_ -> false
    end.

%% --- helpers -------------------------------------------------------------------------

add_hit(Member, Why, Acc) ->
    maps:update_with(Member, fun(L) -> [Why | L] end, [Why], Acc).

add(X, L) ->
    case lists:member(X, L) of
        true -> L;
        false -> L ++ [X]
    end.

write(#e{fd = Fd}, Map) ->
    Line = try json:encode(Map) catch _:_ -> json:encode(#{kind => unencodable}) end,
    _ = file:write(Fd, [Line, $\n]),
    ok.

norm(Path) ->
    Abs = case filename:pathtype(Path) of
              absolute -> Path;
              _ -> filename:absname(Path)
          end,
    filename:join(lists:reverse(lists:foldl(fun norm_part/2, [], filename:split(Abs)))).

norm_part(".", Acc) -> Acc;
norm_part("..", ["/"] = Acc) -> Acc;
norm_part("..", [_ | Acc]) -> Acc;
norm_part(Part, Acc) -> [Part | Acc].

hex() ->
    try binary:encode_hex(crypto:strong_rand_bytes(8))
    catch _:_ -> integer_to_binary(rand:uniform(1 bsl 64), 16)
    end.

now_ns() -> erlang:monotonic_time(nanosecond).

bin(X) when is_binary(X) -> X;
bin(X) when is_atom(X) -> atom_to_binary(X);
bin(X) -> ncc_tracer_channels:chars(X).

to_list(X) when is_binary(X) -> unicode:characters_to_list(X);
to_list(X) when is_atom(X) -> atom_to_list(X);
to_list(X) when is_list(X) -> X.
