defmodule NccWorker.Portability.Probes do
  @moduledoc """
  Judges compile-time probes whose answer the trace or the code path can
  change. The tracer loads every module it patterns or calls before anything
  compiles, so a package asking about one can get another answer than in an
  untraced compile, and its beam differs. The tracer reports those modules
  (`preloaded`, or `app` for a child VM) and traces probes of exactly those
  (`:ncc_tracer_channels.probe_mfas/0`). Called by
  `NccWorker.Portability.Events`; an event it cannot read is unjudged.

  Modules the tracer loaded:

    * Path probes (`code:ensure_loaded/1`, `which/1`, `get_object_code/1`)
      answer the same when the module's application is on the prober's
      path: `kernel`, `stdlib`, `elixir`, the owner's closure, and what their
      `.app` files list, transitively.
    * Loaded-now probes (`is_loaded`, `module_status`, `module_loaded`,
      `function_exported`) never answer the same, except
      `function_exported/3` after the same process (`pid`, strictly earlier
      `ts`) ensure-loaded the module for the same owner by a same-answer
      probe. Deleting the module in between attacks the trace and is out of
      scope.
    * The tracer's own modules exist in no untraced compile: a probe of one
      is unjudged, except the application controller's lookup, which answers
      `undefined` either way. Modules Mix loads in every compile
      (`:ncc_tracer.loaded_by_mix/0`) are left out of `preloaded`.
    * A probe the code server makes inside another probe is ignored; the
      outer one is judged.
    * Type checker probes reach only its warnings and are dropped, unless
      package code started a nested compile or a diagnostics capture in the
      same window (`Context.nested`). Then they are judged, except
      `function_exported/3` and `cache_module/2`'s `module_loaded/1` of a
      module on the owner's path (pinned by `CheckerLookupsTest`).
    * A call into a module of an application not on every path (`app_call`)
      is allowed when the owner lists the application, or the calling
      installed OTP application's own `.app` lists it directly.
    * Listing the loaded modules is never judged.

  Code path. Mix prunes a dependency's code path to its closure and
  Mix.install does not, so a probe whose answer depends on pruning compiles
  different code in the two (vega_lite's `VegaLite.WxViewer`):

    * A probe of an installed OTP or Elixir application (`otp_app`) or of an
      application (`app_probe`) passes on every path, on the owner's path,
      or (`app_probe`) when loaded before the tracer started; else it
      refuses. Off every path, one from a dependency's `mix.exs` always
      refuses: that runs on whatever path Mix left. Firmware traces are
      judged the same.
    * A package's probe of a module no installed application holds and the
      tracer did not load is judged against the modules the owner's closure
      builds. Outside the closure it refuses, unless a closure member
      declares a dependency the build lacks that defines it, or the module
      is under the namespace of a closure package whose locked release lacks
      it. The client serves a build only to a project with the same closure,
      so both are recorded as `declared_absent` for the portal's
      module-index gate. From a `mix.exs` it always refuses.
    * A package's loaded-now probe of a module on the owner's path refuses:
      whether other code loaded it first is the user's project or the
      parallel compiler's schedule, the owner's own modules included.
      Exceptions: an earlier `ensured` load, a reviewed direct call site
      (`@reviewed_direct_calls`), a reviewed warnings-only site
      (`@reviewed_warning_sites`), and Task after an Erlang compile (below).
    * `@behaviour` lookups and the toolchain's own lookups reach only errors
      and warnings and are no concern.

  **Task after the owner's Erlang compile (judge revision 33).**
  `function_exported/3` or `module_loaded/1` of `Elixir.Task` is allowed for
  a dependency Mix builds, outside its `mix.exs`, strictly after a return of
  its own `Mix.Compilers.Erlang.compile_entries/6`
  (`Context.erlang_compiled/2`), which loads Task through
  `Task.async_stream/3` before `lib/` compiles in every fresh compile. The
  client takes a build only where Mix compiles the dependency fresh (README,
  "Revision 33"). Residual: a user on a newer Elixir patch than the
  builder's. Release watch: diff Mix's `compilers/erlang.ex` on every Elixir
  patch release; when `compile_entries/6`'s use of `Task.async_stream/3`
  changes, bump the judge revision or refuse.

  **Recorded, not refused.** For a closure dependency's probe (never from a
  `mix.exs`) the builder answered "absent", the refusal becomes
  `{:observe, "probe_inputs", item}`, a `probe` compile input the client
  checks against the user's project:

    * a module no build application defines and no declaration covers
      (`"of" => "module"`); one another build application defines outside
      the owner's closure still refuses (Mix's compile order decides it);
    * an application that is no package of the build (`"app"`);
    * an installed OTP or Elixir application no closure application lists
      (`"otp_app"`).

  The item keeps its `refusal`, which a firmware target's trace still
  applies: no client can check a device's project.
  """

  alias Compatibility.Portability, as: Reasons
  alias NccWorker.AppFile
  alias NccWorker.Portability.Context

  @base ~w(kernel stdlib elixir)
  @tracer_app "ncc_tracer"
  @path_probes ~w(code:ensure_loaded/1 code:which/1 code:get_object_code/1 code:where_is_file/1
                  code:load_file/1 application_controller:get_application_module/1)
  @probe_functions ~w(ensure_loaded is_loaded which module_status get_object_code load_file
                      where_is_file)
  @always ~w(kernel stdlib elixir compiler logger)
  # On the path of every dependency compile Mix makes: Mix.AppLoader's extra
  # applications, what they list, erts, and logger.
  @every_path ~w(kernel stdlib compiler erts elixir mix iex ex_unit logger)
  @elixir_wrappers ~w(Code Kernel Application)
  # Call sites that call a module directly right before asking whether it
  # exports a function, so it is loaded either way: plug's
  # `init_module_plug/4` (`plug.init(opts)`, then `:call/2`) and LiveView's
  # tag engine (`classify_type/1` on every tag, then `annotate_caller/3`).
  # A release past the reviewed range refuses until someone reads it and
  # raises the ceiling.
  @reviewed_direct_calls [
    {"Elixir.Plug.Builder", "init_module_plug", 4, "plug", {"1.5.0", "1.20.5"}},
    {"Elixir.Phoenix.LiveView.TagEngine.Compiler", "maybe_anno_caller", 5, "phoenix_live_view",
     {"1.2.0", "1.2.16"}}
  ]
  # Call sites whose loaded-now answer reaches only a warning, in the type
  # checker's process, which runs `@after_verify` after the beam is written.
  # LiveView's `__global__?/3` only filters "undefined attribute" warnings.
  # The pin sees only the caller and bottom frames, so it trusts any caller
  # of `__global__?/3` in that process; none can reach a beam from there.
  @reviewed_warning_sites [
    {"Elixir.Phoenix.Component.Declarative", "__global__?", 3, "phoenix_live_view",
     {"0.20.0", "1.2.16"}}
  ]
  @checker_process "Elixir.Module.ParallelChecker"
  # Loaded by Mix's Erlang compiler before it returns (see moduledoc).
  @task "Elixir.Task"
  @loaded_by_erlang_compile ~w(erlang:function_exported/3 erlang:module_loaded/1)
  @extents ~w(frame dispatcher truncated lineage)

  @doc """
  The application and the reviewed release range (oldest, newest) of every
  reviewed call site (`@reviewed_direct_calls`, `@reviewed_warning_sites`):
  a build that locks a newer release of the application refuses at the
  site until someone reads that release and raises the ceiling.
  """
  @spec reviewed_releases() :: [{String.t(), {String.t(), String.t()}}]
  def reviewed_releases do
    for {_m, _f, _a, app, range} <- @reviewed_direct_calls ++ @reviewed_warning_sites,
        do: {app, range}
  end

  @doc """
  `:ignore`, `{:unjudged, why}` for a probe whose answer may differ
  under the trace, or `{:refuse, why}` for one whose answer differs
  between Mix's pruned code path and Mix.install's, for `owner`
  (`Context.owner/2`, or a child VM's app).
  """
  @spec decide(map(), Context.t(), term()) ::
          :ignore
          | {:unjudged, String.t()}
          | {:refuse, String.t()}
          | {:observe, String.t(), map()}
  def decide(%{"channel" => "loaded_modules", "mfa" => mfa}, _ctx, _owner) when is_binary(mfa),
    do: {:unjudged, "compile-time list of the loaded modules: " <> mfa}

  def decide(%{"arg" => %{"checker" => true}} = event, %Context{} = ctx, owner) do
    case Map.fetch(ctx.nested, owner) do
      :error ->
        :ignore

      {:ok, [nested | _]} ->
        if loaded_lookup_on_path?(event, ctx, owner),
          do: :ignore,
          else: in_nested(event, ctx, owner, nested)
    end
  end

  def decide(
        %{"channel" => "app_call", "mfa" => mfa, "arg" => %{"module" => m, "app" => app}} =
          event,
        %Context{} = ctx,
        owner
      )
      when is_binary(mfa) and is_binary(m) and is_binary(app) do
    if app in @always or app_call_same?(event, app, ctx, owner),
      do: :ignore,
      else: {:unjudged, "compile-time call into a module the trace loaded: #{mfa} (#{app})"}
  end

  def decide(
        %{"channel" => "probe", "arg" => %{"module" => module} = arg} = event,
        %Context{} = ctx,
        owner
      )
      when is_binary(module) do
    case app(arg, module, ctx) do
      nil -> outside(event, arg, ctx, owner)
      app -> decide(event, module, app, ctx, owner)
    end
  end

  def decide(%{"channel" => "app_probe", "arg" => %{"app" => app} = arg} = event, ctx, owner)
      when is_binary(app) do
    cond do
      app in @every_path or arg["loaded_before"] == true ->
        :ignore

      is_binary(Context.mix_exs(ctx, event, owner)) ->
        {:refuse, app_probe(app, arg, event) <> " in mix.exs"}

      Context.dep?(ctx, owner) and app in path_of(ctx, owner) ->
        :ignore

      declared?(ctx.declared.apps, app, ctx, owner) ->
        :ignore

      absent_app?(app, arg, ctx, owner) ->
        {:observe, "probe_inputs", app_input(app, arg, event, app_probe(app, arg, event))}

      true ->
        {:refuse, app_probe(app, arg, event)}
    end
  end

  def decide(event, _ctx, _owner),
    do: {:unjudged, "unreadable probe event: #{inspect(event["mfa"])}"}

  @doc """
  Whether an event is one `NccWorker.Portability.Declared` may decide: a
  package's probe of a module the trace did not load and no installed
  application holds, or an application probe.
  """
  @spec declared_relevant?(map()) :: boolean()
  def declared_relevant?(%{"channel" => "app_probe"}), do: true

  def declared_relevant?(%{"channel" => "probe", "arg" => %{"by_package" => true} = arg}),
    do: arg["otp_app"] in [nil, false] and arg["app"] in [nil, false]

  def declared_relevant?(_event), do: false

  @doc """
  The `code:ensure_loaded/1` probes among one VM's `{owner, event}` pairs,
  by `{owner, pid, module}`, each with the earliest time it was made. Only
  a probe on a stack the tracer judged, not the type checker's, with a pid
  and a time.
  """
  @spec ensured([{term(), map()}]) :: %{{term(), String.t(), String.t()} => integer()}
  def ensured(owned_events) do
    for {owner, event} <- owned_events, key = ensure_key(owner, event), key != nil, reduce: %{} do
      acc -> Map.update(acc, key, event["ts"], &min(&1, event["ts"]))
    end
  end

  defp ensure_key(owner, %{
         "channel" => "probe",
         "mfa" => "code:ensure_loaded/1",
         "arg" => %{"module" => module} = arg,
         "pid" => pid,
         "ts" => ts,
         "extent" => extent
       })
       when is_binary(module) and is_binary(pid) and is_integer(ts) and extent in @extents do
    if arg["checker"] in [nil, false], do: {owner, pid, module}
  end

  defp ensure_key(_owner, _event), do: nil

  defp decide(event, module, app, ctx, owner) do
    cond do
      nested?(event) -> :ignore
      event["mfa"] in @path_probes -> on_path(module, app, ctx, owner, event["mfa"])
      ensured_before?(event, module, app, ctx, owner) -> :ignore
      true -> {:unjudged, "#{why(module, app)} by #{event["mfa"]}"}
    end
  end

  defp ensured_before?(
         %{"mfa" => "erlang:function_exported/3", "pid" => pid, "ts" => ts},
         module,
         app,
         ctx,
         owner
       )
       when is_binary(pid) and is_integer(ts) do
    case Map.fetch(ctx.ensured, {owner, pid, module}) do
      {:ok, first} when first < ts ->
        Context.dep?(ctx, owner) and on_path(module, app, ctx, owner) == :ignore

      _ ->
        false
    end
  end

  defp ensured_before?(_event, _module, _app, _ctx, _owner), do: false

  # A child VM's probe names its own VM's application for the module.
  defp app(%{"app" => app}, _module, _ctx) when is_binary(app), do: app
  defp app(_arg, module, ctx), do: Map.get(ctx.preloaded, module)

  defp nested?(%{"caller" => %{"module" => "code", "function" => function}}),
    do: function in @probe_functions

  defp nested?(_event), do: false

  # No loaded application lists a tracer module, so this lookup answers
  # `undefined` traced and untraced.
  defp on_path(
         _module,
         @tracer_app,
         _ctx,
         _owner,
         "application_controller:get_application_module/1"
       ),
       do: :ignore

  defp on_path(module, app, ctx, owner, _mfa), do: on_path(module, app, ctx, owner)

  defp on_path(module, app, ctx, owner) do
    cond do
      app == @tracer_app -> {:unjudged, why(module, app)}
      app in @base -> :ignore
      Context.dep?(ctx, owner) and app in path_of(ctx, owner) -> :ignore
      true -> {:unjudged, why(module, app)}
    end
  end

  defp in_nested(event, ctx, owner, nested) do
    suffix = ", in a window with a nested compile (#{nested})"

    case decide(put_in(event, ["arg", "checker"], false), ctx, owner) do
      {:observe, "probe_inputs", item} ->
        {:observe, "probe_inputs", Map.update!(item, "refusal", &(&1 <> suffix))}

      {:observe, _kind, _item} = observed ->
        observed

      {kind, why} ->
        {kind, why <> suffix}

      :ignore ->
        :ignore
    end
  end

  defp outside(event, arg, ctx, owner) do
    cond do
      nested?(event) or attribute_lookup?(event) -> :ignore
      is_binary(arg["otp_app"]) -> installed_probe(event, arg["otp_app"], ctx, owner)
      arg["by_package"] == true -> dependency_probe(event, arg["module"], ctx, owner)
      true -> :ignore
    end
  end

  defp installed_probe(event, app, ctx, owner) do
    cond do
      app in @every_path ->
        found_or_ensured(event, ctx, owner)

      is_binary(Context.mix_exs(ctx, event, owner)) ->
        {:refuse, otp_probe(app, event) <> " in mix.exs"}

      Context.dep?(ctx, owner) and app in path_of(ctx, owner) ->
        found_or_ensured(event, ctx, owner)

      Context.dep?(ctx, owner) and off_every_path?(app, ctx) ->
        {:observe, "probe_inputs",
         app_input(app, %{"otp_app" => app}, event, otp_probe(app, event))}

      true ->
        {:refuse, otp_probe(app, event)}
    end
  end

  defp dependency_probe(event, module, ctx, owner) do
    cond do
      is_binary(Context.mix_exs(ctx, event, owner)) ->
        {:refuse, dependency(module, event) <> " in mix.exs"}

      Context.dep?(ctx, owner) and Map.get(ctx.modules, module) in Context.closure_of(ctx, owner) ->
        found_or_ensured(event, ctx, owner)

      # Outside the owner's closure: Mix's compile order decides whether it
      # is found, so no declaration or namespace makes it the same.
      Map.has_key?(ctx.modules, module) ->
        {:refuse, dependency(module, event)}

      declared?(ctx.declared.modules, module, ctx, owner) ->
        {:observe, "declared_absent", absent(module, ctx, event)}

      app = namespace_owner(module, ctx, owner) ->
        {:observe, "declared_absent", namespaced(module, app, event)}

      # Nothing in the build defines it; the client checks the user's project.
      Context.dep?(ctx, owner) ->
        {:observe, "probe_inputs", module_input(module, ctx, event, owner)}

      true ->
        {:refuse, dependency(module, event)}
    end
  end

  # The client matches `deps` by version and checksum, so every user has the
  # locked release; its verified tarball must define the nearest enclosing
  # module and not the probed one. Blind spots: `HexModules` sees only
  # literal `defmodule`/`defprotocol`/`defimpl`, and other packages define
  # impls under a protocol's namespace by design.
  defp namespace_owner("Elixir." <> rest = module, ctx, owner) do
    parts = String.split(rest, ".")

    with true <- length(parts) >= 2 and Context.dep?(ctx, owner),
         {prefix, app} <- nearest_built(parts, ctx),
         true <- app in Context.closure_of(ctx, owner),
         {:ok, %{modules: modules}} <-
           Compatibility.HexModules.read(Context.tarball(ctx, app)),
         true <- prefix in modules and module not in modules do
      app
    else
      _ -> nil
    end
  end

  defp namespace_owner(_module, _ctx, _owner), do: nil

  defp nearest_built(parts, ctx) do
    (length(parts) - 1)..1//-1
    |> Enum.map(&("Elixir." <> Enum.join(Enum.take(parts, &1), ".")))
    |> Enum.find_value(fn prefix ->
      case Map.fetch(ctx.modules, prefix) do
        {:ok, app} -> {prefix, app}
        :error -> nil
      end
    end)
  end

  defp namespaced(module, app, event) do
    %{
      "kind" => "module_absent",
      "module" => module,
      "declared" => [],
      "declared_apps" => [],
      "namespace" => app,
      "via" => via(event)
    }
  end

  # The definers the worker knows; the portal adds the module index's at
  # ingest. Observations never publish `refusal`.
  defp module_input(module, ctx, event, owner) do
    declared = Map.get(ctx.declared.owners, module, [])
    apps = Enum.map(declared, &Map.get(Map.get(ctx.declared, :packages, %{}), &1, &1))
    env_only = env_declared(module, ctx, owner)
    required = required_declared(module, ctx, owner)

    required_apps =
      Enum.map(required, &Map.get(Map.get(ctx.declared, :required_apps, %{}), &1, &1))

    declared_of = Enum.uniq(env_only ++ required) |> Enum.sort()

    item = %{
      "of" => "module",
      "name" => module,
      "definers" =>
        (declared ++ apps ++ env_only ++ required ++ required_apps) |> Enum.uniq() |> Enum.sort(),
      "via" => via(event),
      "refusal" => dependency(module, event)
    }

    if declared_of == [], do: item, else: Map.put(item, "declared_of", declared_of)
  end

  # Packages a closure member declares only for other envs that define the
  # module (`Declared`'s `env_gated`); the client checks them.
  defp env_declared(module, ctx, owner) do
    declarers = Map.get(ctx.declared, :env_declarers, %{})
    closure = Context.closure_of(ctx, owner)

    for package <- ctx.declared |> Map.get(:env_gated, %{}) |> Map.get(module, []),
        Enum.any?(Map.get(declarers, package, []), &(&1 in closure)),
        do: package
  end

  # Packages a declared-absent dependency requires that define the module
  # (`Declared`'s `required_gated`); decided as the env-only ones are.
  defp required_declared(module, ctx, owner) do
    declarers = Map.get(ctx.declared, :required_declarers, %{})
    closure = Context.closure_of(ctx, owner)

    for package <- ctx.declared |> Map.get(:required_gated, %{}) |> Map.get(module, []),
        Enum.any?(Map.get(declarers, package, []), &(&1 in closure)),
        do: package
  end

  defp app_input(app, arg, event, refusal) do
    of = if arg["otp_app"] == app, do: "otp_app", else: "app"
    %{"of" => of, "name" => app, "via" => via(event), "refusal" => refusal}
  end

  defp absent_app?(app, arg, ctx, owner) do
    Context.dep?(ctx, owner) and not Context.dep?(ctx, app) and off_every_path?(app, ctx) and
      (arg["otp_app"] in [nil, false] or arg["otp_app"] == app)
  end

  # Never an Elixir application: installed wherever Elixir is.
  defp off_every_path?(app, ctx),
    do: app not in path_of(ctx, ctx.package) and not elixir_app?(app)

  defp elixir_app?(app) do
    with dir when is_list(dir) <- :code.lib_dir(String.to_existing_atom(app)),
         elixir when is_list(elixir) <- :code.lib_dir(:elixir) do
      String.starts_with?(List.to_string(dir), Path.dirname(List.to_string(elixir)) <> "/")
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  # Recorded: another package may define the same module. The portal
  # refuses the build at ingest when a package with at least 1,000 recent
  # downloads that neither the lock nor a declaration names defines it.
  defp absent(module, ctx, event) do
    declared = Map.get(ctx.declared.owners, module, [])

    %{
      "kind" => "module_absent",
      "module" => module,
      "declared" => declared,
      # Mix's app-name clash keeps a user with another package of the same
      # app off the build.
      "declared_apps" =>
        declared
        |> Enum.map(&Map.get(Map.get(ctx.declared, :packages, %{}), &1, &1))
        |> Enum.uniq(),
      # Declared packages past `Declared.gate?/3`, whose presence alone
      # decides it for the client.
      "optional_of" => Map.get(Map.get(ctx.declared, :gated, %{}), module, []),
      "via" => via(event)
    }
  end

  defp declared?(index, key, ctx, owner) do
    case Map.fetch(index, key) do
      {:ok, members} ->
        Context.dep?(ctx, owner) and
          Enum.any?(members, &(&1 in Context.closure_of(ctx, owner)))

      :error ->
        false
    end
  end

  # The owner's own module is no exception: whether another file called into
  # it first is the parallel compiler's schedule (2 vs 4 schedulers differ).
  defp found_or_ensured(event, ctx, owner) do
    module = event["arg"]["module"]

    if event["mfa"] in @path_probes or event["arg"]["by_package"] != true or
         ensured?(event, ctx, owner) or reviewed_direct_call?(event, ctx, owner) or
         reviewed_warning_site?(event, ctx, owner) or erlang_compiled?(event, ctx, owner),
       do: :ignore,
       else: {:refuse, Reasons.loaded_probe() <> "#{module} via #{via(event)}"}
  end

  defp erlang_compiled?(
         %{"mfa" => mfa, "ts" => ts, "arg" => %{"module" => @task, "otp_app" => "elixir"}} =
           event,
         ctx,
         owner
       )
       when mfa in @loaded_by_erlang_compile and is_integer(ts) do
    Context.dep?(ctx, owner) and Context.manager(ctx, owner) == "mix" and
      not Map.has_key?(ctx.modules, @task) and is_nil(Context.mix_exs(ctx, event, owner)) and
      Enum.any?(Map.get(ctx.erlang_compiled, owner, []), &(&1 < ts))
  end

  defp erlang_compiled?(_event, _ctx, _owner), do: false

  defp reviewed_direct_call?(
         %{
           "mfa" => "erlang:function_exported/3",
           "caller" => %{"module" => m, "function" => f, "arity" => a}
         },
         ctx,
         owner
       ) do
    Enum.any?(@reviewed_direct_calls, fn {rm, rf, ra, app, range} ->
      {m, f, a} == {rm, rf, ra} and Map.get(ctx.modules, m) == app and
        app in Context.closure_of(ctx, owner) and reviewed_release?(ctx, app, range)
    end)
  end

  defp reviewed_direct_call?(_event, _ctx, _owner), do: false

  defp reviewed_warning_site?(
         %{
           "mfa" => "erlang:function_exported/3",
           "caller" => %{"module" => m, "function" => f, "arity" => a},
           "bottom" => %{"module" => @checker_process}
         },
         ctx,
         owner
       ) do
    Enum.any?(@reviewed_warning_sites, fn {rm, rf, ra, app, range} ->
      {m, f, a} == {rm, rf, ra} and Map.get(ctx.modules, m) == app and
        app in Context.closure_of(ctx, owner) and reviewed_release?(ctx, app, range)
    end)
  end

  defp reviewed_warning_site?(_event, _ctx, _owner), do: false

  defp reviewed_release?(%Context{hex: {_home, releases}}, app, {oldest, newest}) do
    with %{version: v} when is_binary(v) <- Map.get(releases, app),
         {:ok, version} <- Version.parse(v) do
      Version.compare(version, oldest) != :lt and Version.compare(version, newest) != :gt
    else
      _ -> false
    end
  end

  defp ensured?(%{"pid" => pid, "ts" => ts, "arg" => %{"module" => module}}, ctx, owner)
       when is_binary(pid) and is_integer(ts) do
    case Map.fetch(ctx.ensured, {owner, pid, module}) do
      {:ok, first} -> first < ts
      :error -> false
    end
  end

  defp ensured?(_event, _ctx, _owner), do: false

  defp dependency(module, event),
    do: Reasons.dependency_probe() <> "#{module} via #{via(event)}"

  # Elixir drops the answer of `@behaviour m`'s own lookup.
  defp attribute_lookup?(%{"mfa" => "code:ensure_loaded/1", "arg" => %{"attribute" => true}}),
    do: true

  defp attribute_lookup?(_event), do: false

  defp otp_probe(app, event), do: Reasons.otp_probe() <> "#{app} via #{via(event)}"

  defp app_probe(app, %{"otp_app" => app}, event), do: otp_probe(app, event)
  defp app_probe(app, _arg, event), do: Reasons.dependency_probe() <> "#{app} via #{via(event)}"

  defp via(%{"caller" => %{"module" => "Elixir." <> m, "function" => f, "arity" => a}})
       when m in @elixir_wrappers and is_binary(f) and is_integer(a),
       do: "#{m}.#{f}/#{a}"

  defp via(event), do: event["mfa"]

  # The checker calls function_exported/3 only on a module it loaded (pinned
  # by CheckerLookupsTest); untraced, one on the owner's path loads the same.
  defp loaded_lookup_on_path?(%{"mfa" => "erlang:function_exported/3"} = event, ctx, owner) do
    app = app(event["arg"], event["arg"]["module"], ctx)

    is_binary(app) and app != @tracer_app and Context.dep?(ctx, owner) and
      app in path_of(ctx, owner)
  end

  # For an Erlang module (no checker chunk) on the path, both branches of
  # cache_module/2 cache the same entries (pinned by CheckerLookupsTest).
  defp loaded_lookup_on_path?(
         %{
           "mfa" => "erlang:module_loaded/1",
           "first_kind" => "toolchain",
           "first" => %{"module" => "Elixir.Module.ParallelChecker", "function" => fun}
         } = event,
         ctx,
         owner
       )
       when is_binary(fun) do
    module = event["arg"]["module"]
    app = app(event["arg"], module, ctx)

    cache_module?(fun) and erlang_module?(module) and is_binary(app) and app != @tracer_app and
      Context.dep?(ctx, owner) and app in path_of(ctx, owner)
  end

  defp loaded_lookup_on_path?(_event, _ctx, _owner), do: false

  defp cache_module?(fun),
    do: fun == "cache_module" or String.starts_with?(fun, "-cache_module/2-")

  # The worker runs the toolchain the build ran, so its object code counts.
  defp erlang_module?("Elixir." <> _), do: false

  defp erlang_module?(module) when is_binary(module) do
    with {_, binary, _} <- module |> String.to_existing_atom() |> :code.get_object_code(),
         {:error, :beam_lib, {:missing_chunk, _, _}} <- :beam_lib.chunks(binary, [~c"ExCk"]) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp why(module, app), do: "compile-time probe of a module the trace loaded: #{module} (#{app})"

  defp app_call_same?(_event, @tracer_app, _ctx, _owner), do: false

  defp app_call_same?(event, app, ctx, owner) do
    (Context.dep?(ctx, owner) and app in path_of(ctx, owner)) or
      otp_caller_lists?(caller_app(event), app)
  end

  defp caller_app(%{"arg" => %{"caller_app" => caller}}) when is_binary(caller), do: caller
  defp caller_app(_event), do: nil

  # Only a direct `applications` entry: not included, not transitive.
  defp otp_caller_lists?(nil, _app), do: false

  defp otp_caller_lists?(caller, app) do
    atom = String.to_existing_atom(caller)

    if otp_installed?(atom) do
      _ = :application.load(atom)
      app in Enum.map(Application.spec(atom, :applications) || [], &Atom.to_string/1)
    else
      false
    end
  rescue
    _ -> false
  end

  defp otp_installed?(atom) do
    case :code.lib_dir(atom) do
      dir when is_list(dir) -> String.starts_with?(List.to_string(dir), "#{:code.lib_dir()}/")
      _ -> false
    end
  end

  defp path_of(ctx, owner) do
    closure = Context.closure_of(ctx, owner)
    listed = Enum.flat_map(closure, &listed(ctx, &1))
    expand(@base ++ listed, ctx, MapSet.new(closure))
  end

  defp listed(ctx, dep) do
    with %{build: build} when is_binary(build) <- Map.get(ctx.deps, dep),
         {:ok, apps} <- AppFile.read_listed_applications(Path.join([build, "ebin", "#{dep}.app"])) do
      apps
    else
      _ -> []
    end
  end

  defp expand([], _ctx, seen), do: MapSet.to_list(seen)

  defp expand([app | rest], ctx, seen) do
    cond do
      MapSet.member?(seen, app) -> expand(rest, ctx, seen)
      Context.dep?(ctx, app) -> expand(listed(ctx, app) ++ rest, ctx, MapSet.put(seen, app))
      true -> expand(installed(app) ++ rest, ctx, MapSet.put(seen, app))
    end
  end

  # Only under OTP's or Elixir's root: this VM's own deps are not the build's.
  defp installed(app) do
    atom = String.to_existing_atom(app)

    if installed?(atom) do
      _ = :application.load(atom)

      for key <- [:applications, :included_applications],
          a <- Application.spec(atom, key) || [],
          do: Atom.to_string(a)
    else
      []
    end
  rescue
    _ -> []
  end

  defp installed?(atom) do
    case :code.lib_dir(atom) do
      dir when is_list(dir) ->
        dir = List.to_string(dir)
        Enum.any?(install_roots(), &String.starts_with?(dir, &1 <> "/"))

      _ ->
        false
    end
  end

  defp install_roots do
    elixir =
      case :code.lib_dir(:elixir) do
        dir when is_list(dir) -> [dir |> List.to_string() |> Path.dirname()]
        _ -> []
      end

    [List.to_string(:code.root_dir()) | elixir]
  end
end
