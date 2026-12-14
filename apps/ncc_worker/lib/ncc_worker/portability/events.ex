defmodule NccWorker.Portability.Events do
  @moduledoc """
  Stage 2 of the compile-time trace: decides what one user-extent event means
  for the window it fell in. Each event is ignored, observed (kept for a later
  judge), refused, or could not be judged. Called by `NccWorker.Portability`.

  Fail closed: an event whose stack the tracer could not judge (extent
  `unjudged`), whose extent or channel is unknown, or whose shape is not an
  event's could not be judged, never allowed. That check runs before every
  rule, including the `:wrapper` owner's (our generated `mix.exs`, otherwise
  ignored).

  Rules by channel; an event no rule allows refuses:

    * Config and Elixir-version reads are observed for `ConfigReads` and
      `ElixirVersion`. In a closure dependency's `mix.exs` an Elixir-version
      read goes to `MixExsSlice`: one that can reach a compile-relevant key
      refuses, unless its line holds only direct literal comparisons. A
      module-body `System.version/0` read from verified, compiled source
      carries `"invariant"` when `PatchInvariant.site/2` passes.
    * OS identity: `otp_release` and keys constant within an OTP major are
      allowed. Ignored: path internals' own OS reads
      (`:ncc_tracer_channels.path_os_frames/0`, never a function that runs a
      fun it was given), epp's predefined macros, OTP's big-integer
      `wordsize` read, `pubkey_os_cacerts:on_load/0`, and the type checker
      sizing its pool. `endian` and other OS-type reads are compile inputs
      (`endian_reads`, `os_type_reads` with a `scope`). Every other key
      refuses, naming the key and the calling function (`via`).
    * OTP code loading: `erl_prim_loader`'s link reads, flagged
      `code_loading` by the tracer on a pinned stack, are ignored; the beam
      read after them is judged as a read.
    * Environment reads are compile inputs (`env_reads`); env and config
      writes are observed. Init arguments, programs, network, crypto and
      native loading refuse.
    * Integrity (trace API, `system_flag`, another process's state,
      unsticking a module, the tracer's API) refuses everywhere, `mix.exs`
      included.
    * Install locations: only `lib_dir`/`priv_dir` of a closure app or an
      OTP/Elixir app.
    * Reads: `Context.readable?/2` of the real path; relative paths against
      `Context.cwd/2`. In a dependency whose tree matched its tarball, the
      read must still see the tarball's bytes (`Context.tree_check/3`), or
      it cannot be judged. Reads of a natively built dependency's `ebin`
      (`native_beam_reads`) and of a dependency's own source `priv` through
      Mix's link (`own_priv_reads`) are observed with the refusal they would
      be, for `NccWorker.Portability` to settle.
    * Writes: only under the window's own `ebin`. Any link refuses, even
      there: the judge resolves paths after the build. The package's own
      writes into its own build `priv` (`priv_writes`, `priv_probes`) and a
      dependency's Mix alias copying a file of its own tree
      (`own_tree_copies`) are observed with their refusal for the judge.
    * Foreign priv: reviewed `Kino.JS` calls are observed (`ForeignPriv`);
      any other access to kino's asset archives refuses.
    * Differential builds: host reads a variant build changes (scheduler
      count, HOME, a `rebar.config.script`'s plain arguments) are observed
      as `varied_reads`; a stat of `""` is ignored.
    * A user `set_cwd` refuses: it changes what every later relative path
      names.
    * A call into a natively built dependency or a relocation holder module
      refuses in the package's window and outside every window; in another
      dependency's window it is observed (`native_calls`, `holder_calls`)
      and the judge taints that dependency.
    * A host read from a closure dependency's `mix.exs` goes to
      `MixExsSlice` (`mix_exs_allowed` when allowed). Integrity, writes,
      links, `set_cwd`, native loading and running a program never do: a
      slice cannot follow them. Looking a program up does.
    * Probes of modules the tracer loaded, and of installed OTP or Elixir
      applications, go to `NccWorker.Portability.Probes`.
    * Mix state: a target read refuses everywhere. `Mix.Project` path reads
      (`mix_project_paths`) and writes to Mix's state (`mix_state_writes`)
      are observed; any other Mix state access cannot be judged.
    * Deferred code (timers, handlers, a replaced process state) is
      observed as `deferred_calls`.
  """

  alias Compatibility.Portability, as: Reasons

  alias NccWorker.Portability.{
    CompiledSources,
    Context,
    ForeignPriv,
    MixExsSlice,
    PatchInvariant,
    Probes
  }

  # Shared with the tracer's drop of path-handling reads: both must name the
  # same first frames.
  @path_frames :ncc_tracer_channels.path_os_frames()
  @host_channels ~w(env programs network crypto native)
  @probe_channels ~w(probe app_probe app_call loaded_modules)
  # Host reads R4 may allow in a dependency's mix.exs. Of `programs` only the
  # lookup: running a program does things the trace cannot follow.
  @slice_channels ~w(os_identity env network crypto install file_read)
  @slice_programs ~w(os:find_executable/1 os:find_executable/2)
  @extents ~w(frame dispatcher truncated lineage)
  @links ~w(file:make_symlink/2 file:make_link/2 prim_file:make_symlink/2 prim_file:make_link/2)
  @epp_server ~w(server init_server)
  @max_mix_exs_bytes 1024 * 1024
  @mix_paths ~w(build_path app_path compile_path manifest_path consolidation_path deps_config
                config)
  # `File.mkdir_p/1`'s probes above the package's own `priv`, and writes
  # that set no file's bytes.
  @mkdir_p {"Elixir.File", "do_mkdir_p", 1}
  @type_probe {"elixir_utils", "read_file_type", 2}
  # Reads that return a file's bytes and nothing else about the file.
  @content_reads ~w(file:read_file/1 file:read_file/2 prim_file:read_file/1
                    prim_file:read_file/2 file:open/2 prim_file:open/2 file:consult/1
                    erl_prim_loader:get_file/1)
  @not_content ~w(file:make_dir/1 prim_file:make_dir/1 file:del_dir/1 file:del_dir_r/1
                  prim_file:del_dir/1 file:delete/1 prim_file:delete/1 file:write_file_info/2
                  file:write_file_info/3 prim_file:write_file_info/2 prim_file:write_file_info/3
                  file:change_mode/2 file:change_time/2 file:change_time/3)
  # `File.cp/3`'s whole-file copies and mode write, as `File.do_cp_file/4`
  # makes them; Mix's alias runner frame; the bottom frame of the process
  # `elixir -S mix` runs tasks in (Elixir 1.17 to 1.20).
  @copies ~w(file:copy/2 file:copy/3)
  @copy_modes ~w(file:write_file_info/3)
  @cp_file {"Elixir.File", "do_cp_file", 4}
  @run_alias {"Elixir.Mix.Task", "run_alias", 6}
  @mix_main {"Elixir.Kernel.CLI", "-exec_fun/2-fun-0-"}

  # Env reads are build inputs, never refused. os:getenv/2's read is the
  # os:getenv/1 event it makes.
  @env_reads ~w(os:getenv/1)
  @env_all ~w(os:getenv/0 os:env/0)

  # Constant within an OTP major on every supported platform; the client
  # checks the major. Exact atom keys only.
  @same_within_major ~w(machine smp_support threads heap_type)
  # The `system_info` keys a differential build's `+S` changes.
  @varied_schedulers ~w(schedulers_online schedulers)
  @host_read_prefix "compile-time host read: "
  # A stat of the empty path is `enoent` on every host.
  @empty_path_stats ~w(file:read_file_info/1 file:read_file_info/2 file:read_link_info/1
                       file:read_link_info/2 prim_file:read_file_info/1
                       prim_file:read_file_info/2 prim_file:read_link_info/1
                       prim_file:read_link_info/2)
  # Elixir's type checker sizing its verification pool (shared with the
  # tracer), in a process proc_lib started.
  @checker_pool_frames :ncc_tracer_channels.checker_pool_frames()
  @proc_lib_init %{"module" => "proc_lib", "function" => "init_p_do_apply", "arity" => 3}
  # Toolchain functions that keep only the OS family and run no package
  # code. Shared with the tracer; pinned by `OsFamilyCallersTest`.
  @os_family_callers :ncc_tracer_channels.os_family_callers()

  @type decision ::
          :ignore
          | {:observe, String.t(), map()}
          | {:refuse, String.t()}
          | {:unjudged, String.t()}

  @typedoc """
  Per `mix.exs` real path, its `MixExsSlice.analyse/1` result; per
  `{:patch_invariant, real path}` of a source file a module-body
  `System.version/0` read names, its `PatchInvariant.analyse/1` result.
  """
  @type slices :: %{
          (String.t() | {:patch_invariant, String.t()}) =>
            {:ok, MixExsSlice.t()} | {:refuse, String.t()} | {:ok, PatchInvariant.t()} | :error
        }

  @doc false
  @spec os_family_callers() :: [{String.t(), String.t(), non_neg_integer()}]
  def os_family_callers, do: @os_family_callers

  @doc """
  Decides one event for `owner` (`Context.owner/2`, or a child VM's app).
  `slices` holds `mix_exs_slices/2`'s analyses; a `mix.exs` missing from it
  is read and analysed here.
  """
  @spec decide(term(), Context.t(), term(), slices()) :: decision()
  def decide(event, ctx, owner, slices \\ %{}) do
    case shape(event) do
      :ok -> owned(event, ctx, owner, slices)
      {:unjudged, _why} = unjudged -> unjudged
    end
  end

  @doc """
  The R4 analyses of every closure dependency's `mix.exs` that one of
  `owned_events` (`{owner, event}`) has its first user frame in, and the
  `PatchInvariant` analyses of every source file a module-body
  `System.version/0` read of theirs names (judge revision 37), each file
  read and analysed once.
  """
  @spec mix_exs_slices(Context.t(), [{term(), map()}]) :: slices()
  def mix_exs_slices(ctx, owned_events) do
    mix_exs =
      owned_events
      |> Enum.map(fn {owner, event} -> Context.mix_exs(ctx, event, owner) end)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Map.new(&{&1, analyse(&1)})

    candidates =
      for {owner, event} <- owned_events,
          {real, sha} <- List.wrap(version_source(event, ctx, owner)),
          uniq: true,
          do: {owner, real, sha}

    sources =
      Map.new(candidates, fn {_owner, real, sha} ->
        {{:patch_invariant, real}, invariant_analysis(real, sha)}
      end)

    compiled =
      for {owner, _real, _sha} <- candidates,
          into: %{},
          do: {{:compiled_sources, owner}, compiled_sources(ctx, owner)}

    mix_exs |> Map.merge(sources) |> Map.merge(compiled)
  end

  defp shape(%{"channel" => channel, "mfa" => mfa, "arg" => arg, "extent" => extent})
       when is_binary(channel) and is_binary(mfa) and is_map(arg) do
    cond do
      extent == "unjudged" -> unjudged("unjudged stack: #{mfa}")
      extent not in @extents -> unjudged("unknown stack extent #{inspect(extent)}: #{mfa}")
      true -> :ok
    end
  end

  defp shape(%{"mfa" => mfa}) when is_binary(mfa), do: unjudged("malformed event: #{mfa}")
  defp shape(_event), do: unjudged("malformed event")

  defp unjudged(why), do: {:unjudged, "#{Reasons.could_not_judge()} (#{why})"}

  defp owned(_event, _ctx, :wrapper, _slices), do: :ignore

  defp owned(%{"channel" => "env", "mfa" => mfa} = event, ctx, owner, slices)
       when mfa in @env_reads,
       do: {:observe, "env_reads", env_read(event, ctx, owner, slices)}

  defp owned(%{"channel" => "env", "mfa" => "os:getenv/2"}, _ctx, _owner, _slices), do: :ignore

  defp owned(%{"channel" => "env", "mfa" => mfa} = event, _ctx, _owner, _slices)
       when mfa in @env_all,
       do:
         {:observe, "env_reads", Map.merge(summary(event), %{"ts" => event["ts"], "all" => true})}

  defp owned(%{"channel" => "elixir_version"} = event, ctx, owner, slices) do
    case Context.mix_exs(ctx, event, owner) do
      path when is_binary(path) ->
        version_in_mix_exs(event, path, slices)

      _ ->
        {:observe, "elixir_version", invariant(traced_summary(event), event, ctx, owner, slices)}
    end
  end

  defp owned(%{"channel" => channel, "mfa" => mfa} = event, ctx, owner, slices) do
    case channel(channel, event, ctx, owner) do
      {:refuse, _} = refusal when channel in @slice_channels ->
        in_mix_exs(event, ctx, owner, slices, refusal)

      {:refuse, _} = refusal when channel == "programs" and mfa in @slice_programs ->
        in_mix_exs(event, ctx, owner, slices, refusal)

      other ->
        other
    end
    |> os_family(event, ctx, owner, slices)
    |> varied(event, ctx, owner)
  end

  # A dependency's `mix.exs` reading `:os.type()` itself on a line that keeps
  # only the family narrows to "family". The line may hold no other call:
  # the frame cannot tell a read on it from a callee's tail call.
  defp os_family(
         {:observe, "os_type_reads", %{"scope" => "full"} = read},
         %{"mfa" => "os:type/0"} = event,
         ctx,
         owner,
         slices
       ) do
    if mix_exs_family?(event, ctx, owner, slices),
      do: {:observe, "os_type_reads", %{read | "scope" => "family"}},
      else: {:observe, "os_type_reads", read}
  end

  defp os_family(decision, _event, _ctx, _owner, _slices), do: decision

  defp mix_exs_family?(%{"user" => user, "caller" => caller} = event, ctx, owner, slices) do
    with true <- own_frame?(user, caller, event["caller_kind"]),
         path when is_binary(path) <- Context.mix_exs(ctx, event, owner),
         {:ok, analysis} <- Map.get_lazy(slices, path, fn -> analyse(path) end),
         true <- MixExsSlice.defined_module?(analysis, user["module"]) do
      MixExsSlice.os_family_line?(analysis, user["line"])
    else
      _ -> false
    end
  end

  defp mix_exs_family?(_event, _ctx, _owner, _slices), do: false

  # The user frame made the call itself, on the line it names.
  defp own_frame?(%{"line" => line} = user, %{} = caller, "user")
       when is_integer(line) and line > 0 do
    keys = ~w(module function arity file line)
    frame = Map.take(user, keys)
    map_size(frame) == 5 and frame == Map.take(caller, keys)
  end

  defp own_frame?(_user, _caller, _kind), do: false

  # The plain arguments only outside every window: a compile or a mix.exs
  # helper can test them against a literal no variant guesses.
  defp varied({:refuse, @host_read_prefix <> _ = reason} = refusal, event, ctx, owner) do
    case ctx.differential && varied_read(event, owner) do
      read when is_binary(read) ->
        {:observe, "varied_reads",
         Map.merge(summary(event), %{"read" => read, "refusal" => reason})}

      _ ->
        refusal
    end
  end

  defp varied(decision, _event, _ctx, _owner), do: decision

  defp varied_read(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => key}}, _owner)
       when key in @varied_schedulers,
       do: "schedulers"

  defp varied_read(%{"mfa" => "init:get_argument/1", "arg" => %{"name" => "home"}}, _owner),
    do: "home"

  # Only the shape of Mix evaluating a rebar3 dependency's rebar.config.script.
  defp varied_read(
         %{
           "mfa" => "init:get_plain_arguments/0",
           "extent" => "dispatcher",
           "user" => nil,
           "first" => %{"module" => "erl_eval"},
           "arg" => %{"rebar_script" => true}
         },
         :outside
       ),
       do: "plain_args"

  defp varied_read(_event, _owner), do: nil

  defp channel("os_identity", event, _ctx, _owner) do
    if epp_predef?(event), do: :ignore, else: os_identity(event)
  end

  defp channel(channel, event, _ctx, _owner) when channel in @host_channels,
    do: {:refuse, host_read(event, event["arg"]["path"])}

  defp channel("integrity", event, _ctx, _owner),
    do: {:refuse, "compile-time tracing or system flag: " <> event["mfa"]}

  defp channel("cwd", event, _ctx, _owner), do: {:refuse, host_read(event, event["arg"]["path"])}

  defp channel("config", event, _ctx, _owner),
    do: {:observe, "config_reads", Map.put(traced_summary(event), "returned", event["returned"])}

  # Writing changes nothing outside the compile, so it never refuses.
  defp channel("env_write", event, _ctx, _owner), do: {:observe, "env_writes", env_write(event)}

  defp channel("config_write", event, _ctx, _owner),
    do: {:observe, "config_writes", summary(event)}

  # No `mix.exs` exemption for the target: a literal `Mix.target` there is
  # native by the static scan already, so one would only help hidden reads.
  defp channel("mix_state", %{"arg" => %{"fun" => "target"}} = event, _ctx, _owner),
    do: {:refuse, host_read(event)}

  defp channel("mix_state", %{"arg" => %{"fun" => fun}} = event, _ctx, _owner)
       when fun in @mix_paths,
       do: {:observe, "mix_project_paths", summary(event)}

  # Observed only: `NccWorker.Portability` refuses drop and clearance after one.
  defp channel("mix_state", %{"arg" => %{"fun" => "write"}} = event, _ctx, _owner),
    do: {:observe, "mix_state_writes", summary(event)}

  defp channel("deferred", event, _ctx, _owner),
    do: {:observe, "deferred_calls", summary(event)}

  defp channel("install", event, ctx, owner), do: install(event, ctx, owner)
  defp channel("file_read", event, ctx, owner), do: file_read(event, ctx, owner)
  defp channel("file_write", event, ctx, owner), do: file_write(event, ctx, owner)
  defp channel("native_closure", event, ctx, owner), do: native_closure(event, ctx, owner)
  defp channel("root_holder", event, ctx, owner), do: root_holder(event, ctx, owner)

  # Marks its window (`Context.nested`); refuses nothing by itself.
  defp channel("nested_compile", _event, _ctx, _owner), do: :ignore

  # `Context.module_compiles` keeps it; refuses nothing by itself.
  defp channel("module_compile", _event, _ctx, _owner), do: :ignore

  defp channel(channel, event, ctx, owner) when channel in @probe_channels,
    do: Probes.decide(event, ctx, owner)

  defp channel(other, event, _ctx, _owner),
    do: unjudged("unknown channel #{other}: #{event["mfa"]}")

  # epp's predefined macros (`?MACHINE`, `?OTP_RELEASE`, the OS family), only
  # with no user frame on a whole stack down to epp's server loop.
  defp epp_predef?(%{"extent" => "lineage", "user" => nil, "bottom" => bottom} = event) do
    match?(%{"module" => "epp", "function" => f} when f in @epp_server, bottom) and
      epp_read?(event)
  end

  defp epp_predef?(_event), do: false

  defp epp_read?(%{"mfa" => "os:type/0"}), do: true

  defp epp_read?(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => key}}),
    do: key in ["machine", "otp_release"]

  defp epp_read?(_event), do: false

  # The byte order is a compile input the client compares with its own,
  # never a refusal.
  defp os_identity(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => "endian"}} = e),
    do: {:observe, "endian_reads", summary(e)}

  # OTP's big-integer conversion sizes chunks by word size; never in the result.
  defp os_identity(%{
         "mfa" => "erlang:system_info/1",
         "arg" => %{"key" => "wordsize"},
         "caller" => %{"module" => "erlang", "function" => "big_binary_to_int", "arity" => 2}
       }),
       do: :ignore

  # Defence in depth: pathtype's own read already passes as path handling;
  # this clause matters only if that frame list ever loses it.
  defp os_identity(%{
         "mfa" => "erlang:system_info/1",
         "arg" => %{"key" => "os_type", "code_loading" => true}
       }),
       do: :ignore

  defp os_identity(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => "otp_release"}}),
    do: :ignore

  defp os_identity(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => "os_type"}} = e),
    do: path_handling(e, &os_type_read/1)

  defp os_identity(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => key}})
       when key in @same_within_major,
       do: :ignore

  # `Module.ParallelChecker` sizes its pool by the scheduler count, which
  # caps concurrency only and reaches no beam (pinned by `CheckerPoolTest`).
  # The same read from any other frame refuses.
  defp os_identity(
         %{
           "mfa" => "erlang:system_info/1",
           "arg" => %{"key" => "schedulers_online"},
           "extent" => "lineage",
           "user" => nil,
           "first_kind" => "toolchain",
           "caller_kind" => "toolchain",
           "first" => %{"module" => m, "function" => f, "arity" => a},
           "caller" => %{"module" => m, "function" => f, "arity" => a},
           "bottom" => %{"module" => _, "function" => _, "arity" => _} = bottom
         } = e
       ) do
    if {m, f, a} in @checker_pool_frames and
         Map.take(bottom, ~w(module function arity)) == @proc_lib_init,
       do: :ignore,
       else: {:refuse, host_read(e)}
  end

  # OTP's `pubkey_os_cacerts:on_load/0` only picks whether to load its
  # Windows NIF. `caller_kind` can read "user" while code_server holds the
  # load pending, so only `first_kind` counts.
  defp os_identity(%{
         "mfa" => "os:type/0",
         "first_kind" => "toolchain",
         "first" => %{"module" => "pubkey_os_cacerts", "function" => "on_load", "arity" => 0},
         "caller" => %{"module" => "pubkey_os_cacerts", "function" => "on_load", "arity" => 0},
         "bottom" => %{"module" => "code_server"}
       }),
       do: :ignore

  defp os_identity(%{"mfa" => "erlang:system_info/1"} = e), do: {:refuse, host_read(e)}
  defp os_identity(%{"mfa" => "os:type/0"} = e), do: path_handling(e, &os_type_read/1)
  defp os_identity(e), do: path_handling(e, &{:refuse, host_read(&1)})

  defp path_handling(%{"first" => %{"module" => m, "function" => f, "arity" => a}} = e, otherwise) do
    if {m, f, a} in @path_frames, do: :ignore, else: otherwise.(e)
  end

  defp path_handling(e, otherwise), do: otherwise.(e)

  # The OS type is a compile input the client compares with its own, never a
  # refusal.
  defp os_type_read(e),
    do: {:observe, "os_type_reads", Map.put(summary(e), "scope", os_type_scope(e))}

  # `covered`: OTP's `os:type/0` reading `system_info(os_type)`, whose own
  # traced event says who got the value. `caller_kind` keeps a package's own
  # `File` from passing as the toolchain's.
  defp os_type_scope(%{"mfa" => "os:type/0", "caller_kind" => "toolchain"} = e) do
    if Enum.any?(@os_family_callers, &caller?(e, &1)), do: "family", else: "full"
  end

  defp os_type_scope(%{"mfa" => "erlang:system_info/1", "caller_kind" => "toolchain"} = e) do
    if caller?(e, {"os", "type", 0}), do: "covered", else: "full"
  end

  defp os_type_scope(_e), do: "full"

  defp caller?(%{"caller" => %{"module" => m, "function" => f, "arity" => a}}, {m, f, a}),
    do: true

  defp caller?(_e, _mfa), do: false

  defp install(%{"arg" => %{"what" => what, "app" => app} = arg} = e, ctx, _owner)
       when what in ["lib_dir", "priv_dir"] and is_binary(app) do
    if arg["toolchain_app"] == true or Context.dep?(ctx, app),
      do: :ignore,
      else: {:refuse, host_read(e)}
  end

  # `Record.extract/2`'s `from:` lookup; the read that follows is judged.
  defp install(
         %{
           "arg" => %{"what" => "where_is_file"},
           "first" => %{
             "module" => "Elixir.Record.Extractor",
             "function" => "from_file",
             "arity" => 1
           },
           "first_kind" => "toolchain"
         },
         _ctx,
         _owner
       ),
       do: :ignore

  # The type checker's undefined-module hint reaches only its warnings,
  # unless the window holds a nested compile.
  defp install(%{"arg" => %{"what" => "all_available", "checker" => true}} = e, ctx, owner) do
    case Map.fetch(ctx.nested, owner) do
      :error ->
        :ignore

      {:ok, [nested | _]} ->
        {:refuse, host_read(e) <> ", in a window with a nested compile (#{nested})"}
    end
  end

  defp install(e, _ctx, _owner), do: {:refuse, host_read(e)}

  # OTP's code loading resolving a beam path; get_cwd is never flagged.
  defp file_read(%{"mfa" => "prim_file:read_link/1", "arg" => %{"code_loading" => true}}, _, _),
    do: :ignore

  defp file_read(%{"mfa" => mfa, "arg" => %{"path" => ""}}, %{differential: true}, _owner)
       when mfa in @empty_path_stats,
       do: :ignore

  defp file_read(%{"arg" => %{"cwd" => true}} = e, ctx, owner) do
    case Context.cwd(ctx, owner) do
      nil -> {:refuse, host_read(e)}
      cwd -> readable(e, ctx, cwd, owner)
    end
  end

  defp file_read(%{"arg" => %{"path" => path}} = e, ctx, owner) when is_binary(path) do
    case ForeignPriv.decide(e, ctx, owner) do
      :pass -> readable(e, ctx, path, owner)
      decision -> foreign(decision, e, host_read(e, path))
    end
  end

  defp file_read(e, _ctx, _owner), do: {:refuse, host_read(e)}

  # A tree changed since its tarball check cannot be judged; it was the
  # tarball's when checked. A path the tarball lacks, read by that
  # dependency's own mix.exs, is absent on the user's side too.
  defp readable(e, ctx, path, owner) do
    real = Context.resolve(ctx, path, owner)

    case Context.holder_ebin_app(ctx, real) do
      holder when holder != nil and holder != owner -> root_holder(e, ctx, owner)
      _ -> readable_real(e, ctx, path, owner, real)
    end
  end

  defp readable_real(e, ctx, path, owner, real) do
    cond do
      Context.missing_under_priv?(ctx, real) ->
        {:refuse, host_read(e, path)}

      Context.readable?(ctx, real) or absent_in_mix_exs?(e, ctx, owner, real) ->
        tree_read(e, ctx, real)

      app = Context.native_ebin_app(ctx, real) ->
        {:observe, "native_beam_reads", native_beam_read(e, app, host_read(e, path))}

      file = own_priv_read(e, ctx, owner, real) ->
        {:observe, "own_priv_reads",
         Map.merge(summary(e), %{
           "app" => owner,
           "source" => file,
           "ts" => e["ts"],
           "refusal" => host_read(e, path)
         })}

      type_probe?(e, ctx, owner, path) ->
        {:observe, "priv_probes", Map.put(summary(e), "refusal", host_read(e, path))}

      true ->
        {:refuse, host_read(e, path)}
    end
  end

  # Content reads only: the judge allows one only when the dependency's
  # source tree is still its verified tarball's and holds the file.
  defp own_priv_read(%{"mfa" => mfa, "arg" => arg} = e, ctx, owner, real)
       when mfa in @content_reads and is_map(arg) do
    if arg["listing"] != true and Context.dep?(ctx, owner) and
         Context.mix_exs(ctx, e, owner) == nil,
       do: Context.linked_priv_file(ctx, owner, real)
  end

  defp own_priv_read(_e, _ctx, _owner, _real), do: nil

  # `File.mkdir_p/1`'s type check returns the file type alone. Allowed only
  # with the second build, whose build dir lacks these directories.
  defp type_probe?(%{"mfa" => "file:read_file_info/2"} = e, ctx, owner, path) do
    own_compile?(e, ctx, owner) and toolchain_caller?(e, @type_probe) and
      Context.above_own_priv?(ctx, path, owner)
  end

  defp type_probe?(_e, _ctx, _owner, _path), do: false

  # The judge decides once it knows whether that dependency's compile was
  # clean; anything short of that gives the refusal carried here.
  defp native_beam_read(e, app, refusal),
    do: Map.merge(summary(e), %{"app" => app, "ts" => e["ts"], "refusal" => refusal})

  defp tree_read(e, ctx, real) do
    case Context.tree_check(ctx, real, e["arg"]["listing"] == true) do
      :ok ->
        :ignore

      {:differs, app, detail} ->
        unjudged("dependency tree changed after the check: #{app} (#{detail})")
    end
  end

  defp absent_in_mix_exs?(e, ctx, owner, real) do
    case Context.mix_exs(ctx, e, owner) do
      path when is_binary(path) ->
        app = Enum.find(Map.keys(ctx.deps), &(Context.dest(ctx, &1) == Path.dirname(path)))
        Context.absent_from_tree?(ctx, app, real)

      _ ->
        false
    end
  end

  defp file_write(%{"mfa" => mfa, "arg" => arg}, _ctx, _owner) when mfa in @links,
    do: {:refuse, "compile-time write outside ebin: #{mfa} #{show(arg["path"])} (a link)"}

  defp file_write(%{"arg" => arg} = e, ctx, owner) do
    case ForeignPriv.decide(e, ctx, owner) do
      :pass -> write_as_today(e, arg, ctx, owner)
      decision -> foreign(decision, e, outside_ebin(e, [arg["path"]]))
    end
  end

  defp foreign({:accept, item}, e, refusal),
    do:
      {:observe, "foreign_priv", e |> summary() |> Map.merge(item) |> Map.put("refusal", refusal)}

  defp foreign(:refuse_read, e, _refusal),
    do:
      {:refuse,
       Reasons.foreign_priv_read() <> e["mfa"] <> path_part(e["arg"]["path"]) <> where(e)}

  defp foreign(:refuse_write, _e, refusal), do: {:refuse, refusal}

  defp write_as_today(e, arg, ctx, owner) do
    targets = [arg["path"] | if(arg["from_kind"] == "write", do: [arg["from"]], else: [])]
    own = own_compile?(e, ctx, owner)

    # Filtered, not found: a missing (`nil`) target is itself the bad one.
    case Enum.reject(targets, &Context.writable?(ctx, &1, owner)) do
      [] ->
        copy_source(e, ctx, owner)

      outside ->
        cond do
          own and mkdir_p_probe?(e, ctx, owner) ->
            {:observe, "priv_probes", Map.put(summary(e), "refusal", outside_ebin(e, outside))}

          own and Enum.all?(outside, &Context.own_priv_path(ctx, &1, owner)) ->
            own_priv_write(e, ctx, owner, outside)

          true ->
            own_tree_copy(e, ctx, owner, outside)
        end
    end
  end

  # The judge allows a copy only when the tarball holds both files with the
  # same bytes and the tree is unchanged after the compile. Only as
  # `File.do_cp_file/4` makes it: the trace keeps no byte count or open
  # modes, so a package's own copy could truncate or append unseen.
  defp own_tree_copy(%{"mfa" => mfa} = e, ctx, owner, [target])
       when mfa in @copies or mfa in @copy_modes do
    with true <- toolchain_caller?(e, @cp_file),
         true <- mix_alias?(e, ctx, owner),
         path when is_binary(path) <- Context.own_tree_path(ctx, target, owner),
         {:ok, source} <- copied_from(e, ctx, owner) do
      {:observe, "own_tree_copies",
       Map.merge(summary(e), %{
         "app" => owner,
         "path" => path,
         "source" => source,
         "ts" => e["ts"],
         "refusal" => outside_ebin(e, [target])
       })}
    else
      _ -> {:refuse, outside_ebin(e, [target])}
    end
  end

  defp own_tree_copy(e, _ctx, _owner, outside), do: {:refuse, outside_ebin(e, outside)}

  # Never onto itself: through Mix's `priv` link `File.cp/3` can copy a file
  # onto itself, which empties it.
  defp copied_from(
         %{"mfa" => mfa, "arg" => %{"from_kind" => "read", "from" => from, "path" => to}} = e,
         ctx,
         owner
       )
       when mfa in @copies do
    with source when is_binary(source) <- Context.own_tree_path(ctx, from, owner),
         true <- source != Context.own_tree_path(ctx, to, owner),
         :ignore <- copy_source(e, ctx, owner),
         do: {:ok, source}
  end

  defp copied_from(%{"mfa" => mfa}, _ctx, _owner) when mfa in @copy_modes, do: {:ok, nil}

  defp copied_from(_e, _ctx, _owner), do: nil

  # The very driver process (`Context.driver/2`): `Kernel.CLI.run/1` is
  # public, so the bottom frame alone proves nothing. Only in the owner's
  # own window, so relative paths resolve in its own tree.
  defp mix_alias?(%{"bottom" => %{"module" => m, "function" => f}} = e, ctx, owner)
       when {m, f} == @mix_main,
       do:
         Context.dep?(ctx, owner) and Context.window_of(ctx, e["ts"]) == owner and
           is_binary(e["pid"]) and e["pid"] == Context.driver(ctx, owner) and
           (alias_runner?(e) or own_mix_exs?(e, ctx, owner))

  defp mix_alias?(_e, _ctx, _owner), do: false

  defp alias_runner?(%{"extent" => "dispatcher", "user" => nil, "first" => first})
       when is_map(first),
       do: {first["module"], first["function"], first["arity"]} == @run_alias

  defp alias_runner?(_e), do: false

  defp own_mix_exs?(%{"extent" => "frame"} = e, ctx, owner) do
    case Context.mix_exs(ctx, e, owner) do
      path when is_binary(path) -> Path.dirname(path) == Context.dest(ctx, owner)
      _ -> false
    end
  end

  defp own_mix_exs?(_e, _ctx, _owner), do: false

  defp outside_ebin(%{"arg" => %{"ram" => true}} = e, _outside),
    do: "compile-time write outside ebin: #{e["mfa"]} (an in-memory file)"

  defp outside_ebin(e, [bad | _]), do: "compile-time write outside ebin: #{e["mfa"]} #{show(bad)}"

  # The judge allows it only when a second build reproduces that `priv`
  # byte for byte.
  defp own_priv_write(e, ctx, owner, outside) do
    case copy_source(e, ctx, owner) do
      :ignore ->
        paths = for t <- outside, do: Context.own_priv_path(ctx, t, owner)
        written = if e["mfa"] in @not_content, do: nil, else: own_target(e, ctx, owner)

        {:observe, "priv_writes",
         Map.merge(summary(e), %{
           "paths" => paths,
           "written" => written,
           "refusal" => outside_ebin(e, outside)
         })}

      other ->
        other
    end
  end

  defp own_target(%{"arg" => %{"path" => path}}, ctx, owner),
    do: Context.own_priv_path(ctx, path, owner)

  # Never its `mix.exs`: Mix evaluates that outside any compile.
  defp own_compile?(e, ctx, owner),
    do: owner == ctx.package and Context.mix_exs(ctx, e, owner) == nil

  # `File.mkdir_p/1` (Elixir 1.20) tries `make_dir` from `/` down; above the
  # own `priv` it creates nothing and only learns the directory exists.
  defp mkdir_p_probe?(%{"mfa" => "file:make_dir/1", "arg" => %{"path" => path}} = e, ctx, owner),
    do: toolchain_caller?(e, @mkdir_p) and Context.above_own_priv?(ctx, path, owner)

  defp mkdir_p_probe?(_e, _ctx, _owner), do: false

  defp toolchain_caller?(%{"caller_kind" => "toolchain"} = e, mfa), do: caller?(e, mfa)
  defp toolchain_caller?(_e, _mfa), do: false

  defp copy_source(%{"arg" => %{"from_kind" => "read", "from" => from}} = e, ctx, owner),
    do: file_read(%{e | "arg" => %{"path" => from}}, ctx, owner)

  defp copy_source(%{"arg" => %{"from_kind" => kind}} = e, _ctx, _owner)
       when kind not in [nil, "write"],
       do: unjudged("unknown write source #{inspect(kind)}: #{e["mfa"]}")

  defp copy_source(_event, _ctx, _owner), do: :ignore

  defp native_closure(event, ctx, owner) do
    if is_binary(owner) and owner != ctx.package,
      do: {:observe, "native_calls", summary(event)},
      else: {:refuse, "calls natively built dependency at compile time: " <> event["mfa"]}
  end

  # A holder module's beams hold its build's paths (`Portability.Relocate`).
  defp root_holder(event, ctx, owner) do
    if is_binary(owner) and owner != ctx.package,
      do: {:observe, "holder_calls", summary(event)},
      else: {:refuse, "calls a build-path holder at compile time: " <> event["mfa"]}
  end

  defp in_mix_exs(event, ctx, owner, slices, refusal) do
    with path when is_binary(path) <- Context.mix_exs(ctx, event, owner),
         line when is_integer(line) and line > 0 <- get_in(event, ["user", "line"]) do
      slice = Map.get_lazy(slices, path, fn -> analyse(path) end)
      sliced(event, path, line, slice)
    else
      _ -> refusal
    end
  end

  defp sliced(event, path, line, {:ok, analysis}) do
    case MixExsSlice.judge(analysis, line) do
      :ok -> {:observe, "mix_exs_allowed", summary(event)}
      {:refuse, why} -> sliced(event, path, line, {:refuse, why})
    end
  end

  defp sliced(event, path, line, {:refuse, why}),
    do: {:refuse, "compile-time host read in mix.exs: #{event["mfa"]} #{why} (#{path}:#{line})"}

  # `"series"`: the result must be the same over the build's whole minor.
  defp version_in_mix_exs(event, path, slices) do
    line = get_in(event, ["user", "line"])

    {verdict, analysis} =
      if is_integer(line) and line > 0 do
        analysis = Map.get_lazy(slices, path, fn -> analyse(path) end)
        {slice_judge(analysis, line), analysis}
      else
        {{:refuse, "has no line"}, nil}
      end

    cond do
      verdict == :ok ->
        :ignore

      direct_version?(analysis, line, event["mfa"]) ->
        {:observe, "elixir_version", Map.put(traced_summary(event), "series", true)}

      true ->
        {:refuse, why} = verdict

        {:refuse,
         "compile-time Elixir patch dependence: #{event["mfa"]} #{why} (#{path}:#{line})"}
    end
  end

  # Only when the analysed source is provably the compiled one: a module
  # body's file comes from a forgeable Env, so the trace and the manifest
  # must both name it and its bytes must be the verified tarball's.
  defp invariant(summary, event, ctx, owner, slices) do
    with {real, sha} <- version_source(event, ctx, owner),
         {:ok, compiled} <-
           Map.get_lazy(slices, {:compiled_sources, owner}, fn ->
             compiled_sources(ctx, owner)
           end),
         true <- MapSet.member?(compiled, event["user"]["file"]),
         true <-
           MapSet.member?(
             Map.get(ctx.elixir_compiled, owner, MapSet.new()),
             event["user"]["file"]
           ),
         {:ok, analysis} <-
           Map.get_lazy(slices, {:patch_invariant, real}, fn -> invariant_analysis(real, sha) end),
         {:ok, site} <- PatchInvariant.site(analysis, event["user"]["line"]) do
      Map.put(summary, "invariant", site)
    else
      _ -> summary
    end
  end

  defp version_source(
         %{"mfa" => "System.version/0", "user" => %{} = user, "caller" => caller} = event,
         ctx,
         owner
       ) do
    with true <- ctx.forms_kept,
         true <- own_frame?(user, caller, event["caller_kind"]),
         "user" <- event["first_kind"],
         %{"module" => "elixir_compiler_" <> n, "file" => file} when n != "" <- user,
         true <- String.match?(n, ~r/\A[0-9]+\z/),
         [] <- Map.get(ctx.nested, owner, []),
         [] <- Map.get(ctx.module_compiles, owner, []),
         dir when is_binary(dir) <- Context.cwd(ctx, owner),
         {:ok, members} <- Map.get(ctx.trees, owner),
         sha when is_binary(sha) <- Map.get(members, file) do
      {Path.join(dir, file), sha}
    else
      _ -> nil
    end
  end

  defp version_source(_event, _ctx, _owner), do: nil

  # A module body under any other `file` came from a compile that named it,
  # whose own line never ran.
  defp compiled_sources(ctx, owner) do
    case Context.build_dir(ctx, owner) do
      build when is_binary(build) -> CompiledSources.read(build)
      _ -> :error
    end
  end

  # Path from a verified tarball member; no link on the way, bytes re-checked.
  # sobelow_skip ["Traversal.FileModule"]
  defp invariant_analysis(real, sha) do
    with ^real <- Context.realpath(real),
         {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_mix_exs_bytes <-
           File.lstat(real),
         {:ok, source} <- File.read(real),
         ^sha <- :crypto.hash(:sha256, source) |> Base.encode16(case: :lower) do
      PatchInvariant.analyse(source)
    else
      _ -> :error
    end
  end

  defp direct_version?({:ok, analysis}, line, mfa),
    do: MixExsSlice.direct_version_line?(analysis, line, mfa)

  defp direct_version?(_analysis, _line, _mfa), do: false

  defp slice_judge({:ok, analysis}, line), do: MixExsSlice.judge(analysis, line)
  defp slice_judge({:refuse, _why} = refusal, _line), do: refusal

  defp analyse(path) do
    case read_bounded(path) do
      {:ok, source} -> MixExsSlice.analyse(source)
      {:error, reason} -> {:refuse, "mix.exs unreadable (#{inspect(reason)})"}
    end
  end

  # A closure dependency's mix.exs at a real path the Context resolved.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_bounded(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @max_mix_exs_bytes)) do
      {:ok, source} when is_binary(source) -> {:ok, source}
      {:ok, :eof} -> {:ok, ""}
      {:ok, other} -> {:error, other}
      {:error, reason} -> {:error, reason}
    end
  end

  # The prefix stays exact: the portal withdraws on it.
  defp host_read(event, path \\ nil) do
    "compile-time host read: " <>
      event["mfa"] <> detail(event) <> path_part(path) <> via(event) <> where(event)
  end

  defp detail(%{"mfa" => "erlang:system_info/1", "arg" => %{"key" => key}}) when is_binary(key),
    do: " (#{key})"

  defp detail(%{"channel" => "env", "arg" => %{"name" => name}}) when is_binary(name),
    do: " (#{name})"

  # A RAM file has no path, only contents; a reviewed tool's unpack is set
  # apart earlier (`NccWorker.Portability`, `@reviewed_unpacks`).
  defp detail(%{"channel" => "file_read", "arg" => %{"ram" => true}}),
    do: " (an in-memory file)"

  defp detail(_event), do: ""

  defp via(%{"first" => %{"module" => m, "function" => f, "arity" => a}, "user" => user})
       when is_binary(m) and is_binary(f) and is_integer(a) and is_map(user) do
    if user["module"] == m and user["function"] == f and user["arity"] == a,
      do: "",
      else: " via #{frame_text(m, f, a)}"
  end

  defp via(_event), do: ""

  defp frame_text("Elixir." <> name, f, a), do: "#{name}.#{f}/#{a}"
  defp frame_text(m, f, a), do: "#{m}:#{f}/#{a}"

  defp path_part(nil), do: ""
  defp path_part(path), do: " " <> show(path)

  defp show(path) when is_binary(path), do: path
  defp show(path), do: inspect(path)

  defp where(%{"user" => %{"module" => module, "function" => fun, "arity" => arity} = user})
       when is_binary(module),
       do: " in #{display(module)}.#{fun}/#{arity} (#{user["file"]}:#{user["line"]})"

  defp where(event),
    do: " (#{event["extent"]} stack, first frame #{first_module(event)})"

  defp first_module(%{"first" => %{"module" => module}}), do: module
  defp first_module(_event), do: "none"

  defp display("Elixir." <> name), do: name
  defp display(name), do: name

  defp env_read(event, ctx, owner, slices) do
    Map.merge(summary(event), %{
      "name" => event["arg"]["name"],
      "returned" => event["returned"],
      "ts" => event["ts"],
      "all" => false,
      "slice_allowed" => slice_allowed?(event, ctx, owner, slices)
    })
  end

  # A mix.exs read that reaches no compile-relevant key is no input by itself.
  defp slice_allowed?(event, ctx, owner, slices),
    do: match?({:observe, "mix_exs_allowed", _}, in_mix_exs(event, ctx, owner, slices, :none))

  defp env_write(event) do
    event
    |> summary()
    |> Map.merge(%{
      "name" => event["arg"]["name"],
      "value" => event["arg"]["value"],
      "ts" => event["ts"]
    })
  end

  defp summary(event) do
    user = if is_map(event["user"]), do: event["user"], else: %{}

    %{
      "mfa" => event["mfa"],
      "arg" => event["arg"],
      "module" => user["module"],
      "file" => user["file"],
      "line" => user["line"]
    }
  end

  # What R5 and the Elixir-version rule judge a read by: who made it.
  defp traced_summary(event) do
    first = if is_map(event["first"]), do: event["first"]["module"]

    event
    |> summary()
    |> Map.merge(%{
      "first" => first,
      "first_kind" => event["first_kind"],
      "extent" => event["extent"]
    })
  end
end
