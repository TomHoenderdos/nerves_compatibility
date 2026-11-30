defmodule NccWorker.Portability.Context do
  @moduledoc """
  What the judge (`NccWorker.Portability`) knows about one traced compile:
  the closure the driver compiled (each dependency's source dir, build dir,
  manager, Hex file list and whether it builds native code), the windows and
  quiet intervals, the roots R2 searches literals for, the modules the
  tracer loaded before anything compiled (`preloaded`), the windows
  package code started a nested compile in, each with every call that
  marked it (`nested`), the times at which Mix's Erlang compiler returned
  in each window after it loaded Task (`erlang_compiled`, the Mix VM's
  only, `erlang_compiled/2`), and, for the VM
  whose events are being decided, its `code:ensure_loaded/1` probes
  (`ensured`, `NccWorker.Portability.Probes.ensured/1`), the modules
  each closure dependency's build holds (`modules`, from its `ebin`), and
  the modules and applications of the dependencies the closure's members
  declare and the build lacks (`declared`, `NccWorker.Portability.Declared`).

  Every app here is an OTP app name, as the trace's closure line carries
  them. The `package` given to `build/4` may be a Hex name that is not its
  app's: the driver (`mix ncc.trace_compile`) resolved it through the
  dependency's `:hex` option, and `build/4` takes the app from the closure's
  `packages`. A package the closure does not name becomes `nil`, which is no
  dependency, so the judge refuses to judge.

  Paths are real paths: every component is checked for a symlink and
  followed, and `..` applies to the resolved directory, as the OS does it, so
  `/var` and `/private/var`, or `_build/<env>/lib/<d>/priv` and
  `deps/<d>/priv`, compare equal (spec R1, "resolved to its real path"). A
  path that does not exist is resolved as far as it exists: a read of a
  missing file is still a read of that path. A symlink loop resolves to
  `nil`, which is neither readable nor writable. Containment compares whole
  path segments, so `deps/foo-evil` is not under `deps/foo`, and compares
  them byte for byte: a case variant of an allowed path is refused even on
  a case-insensitive file system (the worker's is case-sensitive).

  Reads (spec R1 "Files") are allowed under the OTP root, the Elixir
  install, a non-native closure dependency's build dir, or a closure
  dependency's source dir when the file is in its Hex file list (a listed
  directory covers the files under it) and, for a native dependency, not
  under `priv`. Never the project's own files: they stand for the consumer
  project. A natively built dependency's `ebin` is not readable either; the
  judge decides a read of it (`native_ebin_app/2`), as it does a
  dependency's own compile reading a file in its own `priv` through Mix's
  link (`linked_priv/2`, judge revision 23). Writes are allowed only
  under the owning window's dependency's `ebin`, and, for the package's own
  compile, under its own build `priv` (`own_priv/2`, judge revision 21).

  The Hex file list is the `metadata.config` of the dependency's tarball in
  the run's Hex cache, used only when its outer checksum is the lock's
  (`NccWorker.Portability.HexFiles`); without one, no source file of that
  dependency is readable. A relative path resolves only inside a dependency
  window, against its source dir, and not at all in a window where user code
  changed the directory (`set_cwd`): never against this process's own
  directory.
  """

  alias NccWorker.{DepsLock, HexCache}
  alias NccWorker.Portability.{HexFiles, Trees}
  alias NccWorker.Tracer.Report

  defstruct [
    :project_dir,
    :deps_path,
    :package,
    :otp_root,
    :elixir_root,
    roots: [],
    deps: %{},
    windows: [],
    quiet: [],
    cd: MapSet.new(),
    hex: {nil, %{}},
    preloaded: %{},
    nested: %{},
    module_compiles: %{},
    forms_kept: false,
    elixir_compiled: %{},
    ensured: %{},
    erlang_compiled: %{},
    trees: %{},
    native_trees: %{},
    hook_scripts: %{},
    rebar_cache: nil,
    rebar_base: nil,
    moved_deps: [],
    drivers: %{},
    foreign_priv: nil,
    holders: %{},
    modules: %{},
    declared: %{modules: %{}, apps: %{}, owners: %{}, packages: %{}},
    differential: false
  ]

  @type dep :: %{
          dest: String.t() | nil,
          build: String.t() | nil,
          manager: String.t() | nil,
          children: [String.t()],
          native?: boolean(),
          hex_files: [[String.t()]] | nil
        }

  @type t :: %__MODULE__{
          project_dir: String.t() | nil,
          package: String.t() | nil,
          otp_root: String.t() | nil,
          elixir_root: String.t() | nil,
          roots: [String.t()],
          deps: %{String.t() => dep()},
          windows: [map()],
          quiet: [map()],
          cd: MapSet.t(),
          hex: {String.t() | nil, map()},
          preloaded: %{String.t() => String.t()},
          nested: %{(String.t() | atom()) => [String.t()]},
          module_compiles: %{(String.t() | atom()) => [String.t()]},
          forms_kept: boolean(),
          elixir_compiled: %{String.t() => MapSet.t(String.t())},
          ensured: %{{term(), String.t(), String.t()} => integer()},
          erlang_compiled: %{String.t() => [integer()]},
          trees: %{String.t() => Trees.tree()},
          native_trees: %{String.t() => Trees.tree()},
          hook_scripts: %{String.t() => String.t()},
          rebar_cache: String.t() | nil,
          rebar_base: String.t() | nil,
          moved_deps: [{String.t(), String.t()}],
          deps_path: String.t() | nil,
          drivers: %{String.t() => String.t()},
          foreign_priv: map() | nil,
          modules: %{String.t() => String.t()},
          declared: NccWorker.Portability.Declared.t(),
          differential: boolean()
        }

  @max_hops 40
  @link_cache {__MODULE__, :link_cache}

  @doc """
  The context of one traced compile of `project_dir`. Options:

    * `:hex_home`, the `HEX_HOME` whose `packages/hexpm/` holds the run's
      tarballs (default: this process's `HEX_HOME`);
    * `:releases`, `{:ok, %{app => %{name, version, checksum}}}` or a bare
      map, the locked Hex releases that verify them (default: the project's
      `mix.lock`, `NccWorker.DepsLock.hex_releases/1`);
    * `:trees`, the `NccWorker.Portability.Trees.snapshot/5` taken before
      the compile (item 5e); without it no tree is checked. A natively
      built app's tree (in `native`) is kept apart as `native_trees` (the
      snapshot's `keep:`, design S24), and `trees` holds it as
      `{:unverified, "native build"}`: the read re-check (`tree_check/3`)
      and the tree refusal never take a native app's tree;
    * `:hook_scripts`, `%{app => sha256}` of each reviewed rebar3 hook
      script on disk before the compile (`NccWorker.Portability.Rebar.reviewed_hooks/0`),
      taken only when the build env left its variable unset; without it no
      reviewed hook is let through;
    * `:deps_path`, the dir the compile read the dependencies from (default
      `<project_dir>/deps`; a firmware target's `deps_<target>`);
    * `:rebar_cache`, rebar3's cache dir of the compile, which holds the
      tarballs of the plugins it installed
      (`NccWorker.Portability.RebarPlugins`); without it no installed
      plugin can be judged;
    * `:rebar_base`, the compile's `REBAR_BASE_DIR`, which rebar3 builds
      every rebar3 app under instead of its config's `base_dir`
      (`NccWorker.Portability.Rebar.base_dirs/2`); unset, `nil`;
    * `:moved_deps`, the dirs the compile's deps dir was moved from before
      it ran (a firmware target's trace compiles the run's `deps/` renamed
      to `deps_<target>`, `NccWorker.FirmwareInputs`), each paired with the
      deps dir as `{from, deps_path}`, so a plugin link rebar3 wrote by its
      absolute path before the move is read where it moved to.

  A dependency whose tarball is missing or does not match its lock entry has
  no file list, so none of its source files is readable.
  """
  @spec build(String.t(), String.t(), Report.t(), [String.t()], keyword()) :: t()
  def build(project_dir, package, %Report{} = report, native, opts \\ []) do
    start = report.start || %{}
    closure = report.closure || %{}
    listed = for %{"app" => app} = dep when is_binary(app) <- list(closure["deps"]), do: dep
    hex = hex_source(project_dir, opts)

    ctx = %__MODULE__{
      project_dir: realpath(project_dir),
      package: package_app(package, closure["packages"]),
      deps: Map.new(listed, &{&1["app"], dep_info(&1, native, hex)}),
      windows: report.windows,
      quiet: report.quiet,
      otp_root: install_root(start["otp_root"]),
      elixir_root: install_root(start["elixir_root"]),
      roots: build_roots(project_dir, start),
      hex: hex,
      preloaded: preloaded(start["preloaded"]),
      trees: unless_native(trees(Keyword.get(opts, :trees)), native),
      native_trees: Map.take(trees(Keyword.get(opts, :trees)), native),
      hook_scripts: trees(Keyword.get(opts, :hook_scripts)),
      rebar_cache: rebar_cache(Keyword.get(opts, :rebar_cache)),
      rebar_base: rebar_cache(Keyword.get(opts, :rebar_base)),
      deps_path: install_root(Keyword.get(opts, :deps_path) || Path.join(project_dir, "deps")),
      drivers: drivers(report.sentinels),
      holders: holders(Keyword.get(opts, :holders)),
      modules: modules(listed)
    }

    %{
      ctx
      | cd: changed_dir(ctx, report),
        nested: nested(ctx, report),
        module_compiles: module_compiles(ctx, report),
        erlang_compiled: erlang_compiled(ctx, report.erlang_compiles),
        elixir_compiled: elixir_compiled(ctx, report.elixir_compiles),
        moved_deps: moved_deps(Keyword.get(opts, :moved_deps), ctx.deps_path)
    }
    |> then(&%{&1 | forms_kept: forms_kept(&1, report)})
  end

  # Every module a closure dependency's build holds, as #{module => app},
  # from the beams in its `ebin` once the compile is done.
  defp modules(listed) do
    for %{"app" => app} = dep <- listed,
        build = install_root(dep["build"]),
        is_binary(build),
        beam <- Path.wildcard(Path.join([build, "ebin", "*.beam"])),
        into: %{},
        do: {Path.basename(beam, ".beam"), app}
  end

  defp trees(trees) when is_map(trees), do: trees
  defp trees(_trees), do: %{}

  defp unless_native(trees, native),
    do:
      Map.new(trees, fn {app, tree} ->
        if app in native, do: {app, {:unverified, "native build"}}, else: {app, tree}
      end)

  @doc """
  The tree snapshot the context was built from (`trees` with the native
  apps' own trees back from `native_trees`), for a second traced build of
  the same closure judged on the same snapshot.
  """
  @spec snapshot_trees(t()) :: %{String.t() => Trees.tree()}
  def snapshot_trees(%__MODULE__{trees: trees, native_trees: native}),
    do: Map.merge(trees, native)

  # `%{app => MapSet of "<Module>.beam"}`.
  defp holders(holders) when is_list(holders) do
    Enum.reduce(holders, %{}, fn {app, module}, acc ->
      Map.update(
        acc,
        to_string(app),
        MapSet.new(["#{module}.beam"]),
        &MapSet.put(&1, "#{module}.beam")
      )
    end)
  end

  defp holders(_holders), do: %{}

  @doc """
  S4: the closure dependency whose holder module's beam `real` is, in a
  relocation's second build (`holders:` of `build/5`,
  `NccWorker.Portability.Relocate`), else `nil`. Reading it hands over the
  path its literals hold, as a call into it does
  (`NccWorker.Portability.Events`, `holder_calls`).
  """
  @spec holder_ebin_app(t(), String.t() | nil) :: String.t() | nil
  def holder_ebin_app(%__MODULE__{holders: holders} = ctx, real) when is_binary(real) do
    holders
    |> Enum.sort()
    |> Enum.find_value(fn {app, beams} ->
      ebin = ebin(ctx, app)
      if is_binary(ebin) and Path.dirname(real) == ebin and Path.basename(real) in beams, do: app
    end)
  end

  def holder_ebin_app(_ctx, _real), do: nil

  defp rebar_cache(dir) when is_binary(dir) and dir != "", do: dir
  defp rebar_cache(_dir), do: nil

  # Absolute dirs only, each once, never the deps dir itself.
  defp moved_deps(froms, deps) when is_list(froms) and is_binary(deps) do
    for from <- froms,
        is_binary(from) and Path.type(from) == :absolute,
        from = Path.expand(from),
        from != deps,
        uniq: true,
        do: {from, deps}
  end

  defp moved_deps(_froms, _deps), do: []

  # The process each window's sentinel fired in: the driver's, which
  # compiles every dependency in turn (`Mix.Tasks.Deps.Compile.compile_single/3`),
  # so the process Mix runs that dependency's tasks and aliases in. An app
  # with two sentinels, or one with no pid, has none.
  defp drivers(sentinels) when is_list(sentinels) do
    sentinels
    |> Enum.group_by(&Map.get(&1, :app), &Map.get(&1, :pid))
    |> Enum.flat_map(fn
      {app, [pid]} when is_binary(app) and is_binary(pid) -> [{app, pid}]
      _ -> []
    end)
    |> Map.new()
  end

  defp drivers(_sentinels), do: %{}

  @doc """
  The pid (as the trace writes it) of the process the driver compiled
  `app` in, the one its window's sentinel fired in; `nil` when there is no
  single one.
  """
  @spec driver(t(), term()) :: String.t() | nil
  def driver(%__MODULE__{drivers: drivers}, app), do: Map.get(drivers, app)

  # The windows a nested compile or diagnostics capture was started in
  # (channel `nested_compile`), each with every such call, in trace order
  # and each once, the Mix VM's before a child VM's: by owner for the Mix
  # VM's events (`:outside` too), by app for a child VM's. The first is the
  # one a reason names; a judge that lets a window through by its marks
  # (`NccWorker.Portability.ConfigReads`) needs every one.
  defp nested(ctx, report), do: marks(ctx, report, "nested_compile", &nested_mark?/3)

  # S23 review round 1 (B1): the windows a module was compiled in under an
  # Env no module body of that file made (`module_compile`:
  # `:elixir_module.compile/6` but the `defmodule` a module body nests,
  # `Module.eval_quoted/2,3,4`), by owner, each mark once: a module body
  # there can name any file and line. Only the patch-invariant version rule
  # reads them (`NccWorker.Portability.Events`); `nested` stays as it was.
  defp module_compiles(ctx, report),
    do: marks(ctx, report, "module_compile", &module_compile_mark?/3)

  # Each event of `channel` that `mark?` takes, by owner; `owner/2` runs
  # only for that channel's events.
  defp marks(ctx, report, channel, mark?) do
    main =
      for %{"channel" => ^channel} = e <- report.events,
          owner = owner(ctx, e),
          mark?.(ctx, e, owner),
          do: {owner, e["mfa"]}

    children =
      for {app, %{events: events}} <- report.children,
          %{"channel" => ^channel} = e <- events,
          mark?.(ctx, e, app),
          do: {app, e["mfa"]}

    (main ++ children)
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp nested_mark?(_ctx, %{"channel" => "nested_compile"}, _owner), do: true
  defp nested_mark?(_ctx, _event, _owner), do: false

  defp module_compile_mark?(ctx, %{"channel" => "module_compile"} = e, owner),
    do: not own_module_compile?(ctx, e, owner)

  defp module_compile_mark?(_ctx, _event, _owner), do: false

  # S23 review rounds 1 (F3) and 2 (B2, I3): what the patch-invariant
  # version rule needs to hold for the whole trace. The end line says every
  # module the Elixir install or OTP ships ran the install's code
  # (`:ncc_tracer.foreign_loads/2`: the forms' functions run untraced); no
  # closure dependency's ebin holds a module-body beam (`elixir_compiler_N`,
  # which the compiler never writes: a hand-made body under any file name);
  # and package code wrote nothing in the project's build path but a closure
  # dependency's ebin in the Mix VM, nor under any app's `.mix/` or the
  # consolidated dir in a child VM (the manifest `CompiledSources` reads, and
  # the consolidated protocols `foreign_loads` allows, live there; a write
  # it cannot place counts). Anything else, or no end line, is false. This
  # holds for the whole trace: one such write anywhere turns every mark off
  # (fail closed).
  defp forms_kept(ctx, %Report{ending: %{"foreign_loads" => []}} = report),
    do: not forged_body_beam?(ctx) and not build_written?(ctx, report)

  defp forms_kept(_ctx, _report), do: false

  defp forged_body_beam?(%__MODULE__{modules: modules}),
    do: Enum.any?(Map.keys(modules), &String.starts_with?(&1, "elixir_compiler_"))

  # Round 3 (Fable I4): the whole project build path counts, not only each
  # closure dependency's own dir: `_build/<env>` above every dependency's
  # build dir (the wrapper's own app dir and Mix's consolidated dir with it)
  # and `<project>/_build`. Only file writes are looked at, and their owner
  # is taken for those alone.
  defp build_written?(ctx, report) do
    builds =
      for app <- Map.keys(ctx.deps), build = build_dir(ctx, app), is_binary(build), do: build

    ebins = for app <- Map.keys(ctx.deps), ebin = ebin(ctx, app), is_binary(ebin), do: ebin

    roots =
      Enum.uniq(
        for(build <- builds, do: build |> Path.dirname() |> Path.dirname()) ++
          List.wrap(realpath(Path.join(ctx.project_dir || "", "_build")))
      )

    main? = fn real ->
      Enum.any?(roots, &at_or_under?(real, &1)) and not Enum.any?(ebins, &at_or_under?(real, &1))
    end

    child? = fn real -> Enum.any?(roots, &watched?(real, &1)) end

    Enum.any?(report.events, fn
      %{"channel" => "file_write"} = e -> build_write?(ctx, e, owner(ctx, e), main?)
      _ -> false
    end) or
      Enum.any?(report.children, fn {app, %{events: events}} ->
        Enum.any?(events, &build_write?(ctx, &1, app, child?))
      end)
  end

  defp build_write?(_ctx, %{"channel" => "file_write", "arg" => %{"ram" => true}}, _owner, _in?),
    do: false

  defp build_write?(ctx, %{"channel" => "file_write", "arg" => %{} = arg}, owner, in?) do
    targets = [arg["path"] | if(arg["from_kind"] == "write", do: [arg["from"]], else: [])]

    Enum.any?(targets, fn target ->
      case is_binary(target) && resolve(ctx, target, owner) do
        real when is_binary(real) -> in?.(real)
        _ -> true
      end
    end)
  end

  defp build_write?(_ctx, _event, _owner, _in?), do: false

  # What a child VM may not write under a build path: any app's `.mix` and
  # Mix's consolidated dir (`<root>/consolidated` in an umbrella, the app's
  # own `<root>/lib/<app>/consolidated` outside one).
  defp watched?(real, root) do
    case at_or_under?(real, root) && Path.relative_to(real, root) |> Path.split() do
      ["consolidated" | _] -> true
      ["lib", _app, dir | _] when dir in [".mix", "consolidated"] -> true
      _ -> false
    end
  end

  defp at_or_under?(path, root), do: path == root or under?(path, root)

  # The module body itself made the call (its `elixir_compiler_N` frame is
  # the caller, frame for frame), under an Env whose file is that body's
  # own: `defmodule` nested in a module body. Mix compiles a top-level
  # module from the compiler's own frames, so it is never recorded.
  defp own_module_compile?(ctx, %{"user" => %{} = user, "caller" => %{} = caller} = e, owner) do
    keys = ~w(module function arity file line)
    frame = Map.take(user, keys)

    with "user" <- e["caller_kind"],
         true <- map_size(frame) == 5 and frame == Map.take(caller, keys),
         "elixir_compiler_" <> n <- user["module"],
         true <- String.match?(n, ~r/\A[0-9]+\z/),
         file when is_binary(file) <- get_in(e, ["arg", "file"]),
         real when is_binary(real) <- resolve(ctx, file, owner) do
      real == resolve(ctx, user["file"], owner)
    else
      _ -> false
    end
  end

  defp own_module_compile?(_ctx, _event, _owner), do: false

  @doc """
  S19: the times of the Mix VM's `erlang_compile` lines (`Report`) by the
  closure dependency whose window both the call and its return fall in,
  each in trace order: only a return of `{:ok, _}` from a call with at
  least one stale mapping. Mix's `compile_entries/6` reaches that return
  only after its `Task.async_stream/3` (Elixir 1.19.1 to 1.20.5), which loads
  Task, so Task is loaded from that time on in the window
  (`NccWorker.Portability.Probes`). A child VM's clock means nothing here:
  its events are decided without it (`NccWorker.Portability`).
  """
  @spec erlang_compiled(t(), [map()]) :: %{String.t() => [integer()]}
  def erlang_compiled(ctx, lines) when is_list(lines) do
    for %{"call_ts" => call, "ts" => ts, "stale" => stale, "result" => "ok"} <- lines,
        is_integer(call) and is_integer(ts) and is_integer(stale),
        stale > 0 and call < ts,
        owner = by_time(ctx, ts),
        is_binary(owner) and dep?(ctx, owner) and by_time(ctx, call) == owner,
        reduce: %{} do
      acc -> Map.update(acc, owner, [ts], &(&1 ++ [ts]))
    end
  end

  def erlang_compiled(_ctx, _lines), do: %{}

  # S23 review round 2 (I3): the files Kernel.ParallelCompiler was handed in
  # each closure dependency's window (the `elixir_compile` lines of the Mix
  # VM, by the window their time falls in), as sets of the paths Mix passed
  # (relative to the dependency). Taken from the trace, so a manifest
  # rewritten on disk after the compile cannot add a file. A line that is
  # not a list of strings adds nothing.
  defp elixir_compiled(ctx, lines) when is_list(lines) do
    for %{"ts" => ts, "files" => files} <- lines,
        is_list(files),
        owner = by_time(ctx, ts),
        is_binary(owner) and dep?(ctx, owner),
        file <- files,
        is_binary(file),
        reduce: %{} do
      acc -> Map.update(acc, owner, MapSet.new([file]), &MapSet.put(&1, file))
    end
  end

  defp elixir_compiled(_ctx, _lines), do: %{}

  defp hex_source(project_dir, opts) do
    home = Keyword.get_lazy(opts, :hex_home, fn -> System.get_env("HEX_HOME") end)

    releases =
      case Keyword.get_lazy(opts, :releases, fn -> DepsLock.hex_releases(project_dir) end) do
        {:ok, map} when is_map(map) -> map
        map when is_map(map) -> map
        _ -> %{}
      end

    {home, releases}
  end

  # The apps a user-extent `set_cwd` ran for: by its owner and by the window
  # its timestamp falls in (a cd from the wrapper's `mix.exs` still moves
  # that window), and by app for a child VM's events.
  defp changed_dir(ctx, report) do
    main =
      for %{"channel" => "cwd"} = event <- report.events,
          app <- [owner(ctx, event), by_time(ctx, event["ts"])],
          is_binary(app),
          do: app

    children =
      for {app, %{events: events}} <- report.children,
          Enum.any?(events, &match?(%{"channel" => "cwd"}, &1)),
          do: app

    MapSet.new(main ++ children)
  end

  # The modules the Mix VM's tracer loaded before anything compiled, with
  # their applications (`NccWorker.Portability.Probes`).
  defp preloaded(map) when is_map(map),
    do: for({m, a} <- map, is_binary(m) and is_binary(a), into: %{}, do: {m, a})

  defp preloaded(_other), do: %{}

  defp list(value) when is_list(value), do: value
  defp list(_value), do: []

  # The package's OTP app: itself when the closure names it, else the one
  # app the driver resolved its Hex name to.
  defp package_app(package, packages) when is_list(packages) do
    cond do
      package in packages -> package
      match?([app] when is_binary(app), packages) -> hd(packages)
      true -> nil
    end
  end

  defp package_app(_package, _packages), do: nil

  @spec roots(t()) :: [String.t()]
  def roots(%__MODULE__{roots: roots}), do: roots

  @spec dep?(t(), term()) :: boolean()
  def dep?(%__MODULE__{deps: deps}, app), do: is_binary(app) and Map.has_key?(deps, app)

  @doc "A closure dependency's source dir (`deps/<d>`), real path."
  @spec dest(t(), term()) :: String.t() | nil
  def dest(ctx, app), do: if(dep?(ctx, app), do: ctx.deps[app].dest)

  @doc """
  The real path of the dir the compile read the dependencies from
  (`:deps_path`, default `deps/`), `nil` when there is none.
  """
  @spec deps_path(t()) :: String.t() | nil
  def deps_path(%__MODULE__{deps_path: deps}), do: deps

  @doc "A closure dependency's `_build/<env>/lib/<d>`, real path, `nil` for none."
  @spec build_dir(t(), term()) :: String.t() | nil
  def build_dir(ctx, app) do
    case dep?(ctx, app) && ctx.deps[app].build do
      build when is_binary(build) -> realpath(build)
      _ -> nil
    end
  end

  @doc "A closure dependency's `_build/<env>/lib/<d>/ebin`, real path."
  @spec ebin(t(), term()) :: String.t() | nil
  def ebin(ctx, app) do
    case dep?(ctx, app) && ctx.deps[app].build do
      build when is_binary(build) -> realpath(Path.join(build, "ebin"))
      _ -> nil
    end
  end

  @spec manager(t(), term()) :: String.t() | nil
  def manager(ctx, app), do: if(dep?(ctx, app), do: ctx.deps[app].manager)

  @doc "`app` and every closure dependency it reaches, sorted; `[]` for no dependency."
  @spec closure_of(t(), term()) :: [String.t()]
  def closure_of(ctx, app), do: [app] |> reach(ctx, MapSet.new()) |> Enum.sort()

  defp reach([], _ctx, seen), do: seen

  defp reach([app | rest], ctx, seen) do
    cond do
      MapSet.member?(seen, app) -> reach(rest, ctx, seen)
      dep?(ctx, app) -> reach(ctx.deps[app].children ++ rest, ctx, MapSet.put(seen, app))
      true -> reach(rest, ctx, seen)
    end
  end

  @doc """
  The working directory a relative path in `owner`'s window resolves
  against: Mix compiles a dependency inside its source dir. `nil`, so no
  relative path resolves, outside every dependency window and in a window
  where user code changed the directory (`set_cwd`, the `cwd` channel).
  """
  @spec cwd(t(), term()) :: String.t() | nil
  def cwd(ctx, owner) do
    if dep?(ctx, owner) and not MapSet.member?(ctx.cd, owner), do: dest(ctx, owner)
  end

  @doc "The real path a read or write of `path` in `owner`'s window touches."
  @spec resolve(t(), term(), term()) :: String.t() | nil
  def resolve(ctx, path, owner), do: realpath(path, cwd(ctx, owner))

  @spec readable?(t(), String.t() | nil) :: boolean()
  def readable?(_ctx, nil), do: false

  def readable?(ctx, real) when is_binary(real) do
    under?(real, ctx.otp_root) or under?(real, ctx.elixir_root) or
      Enum.any?(Map.values(ctx.deps), &dep_readable?(&1, real))
  end

  def readable?(_ctx, _real), do: false

  defp dep_readable?(%{native?: true} = dep, real) do
    under?(real, dep.dest) and not under_priv?(real, dep.dest) and hex_listed?(dep, real)
  end

  defp dep_readable?(dep, real),
    do: under?(real, dep.build) or (under?(real, dep.dest) and hex_listed?(dep, real))

  @doc """
  The natively built closure dependency whose `ebin` (its build dir's, real
  path) `real` is or lies under, else `nil`. Such a read is not readable
  (`readable?/2`): `NccWorker.Portability.Events` observes it as a
  `native_beam_reads` item, which the judge allows only when that
  dependency's own compile is shown clean (`NccWorker.Portability`, judge
  revision 15), and refuses otherwise.
  """
  @spec native_ebin_app(t(), String.t() | nil) :: String.t() | nil
  def native_ebin_app(ctx, real) when is_binary(real) do
    ctx.deps
    |> Enum.sort()
    |> Enum.find_value(fn {app, dep} ->
      ebin = if dep.native?, do: ebin(ctx, app)
      if is_binary(ebin) and under?(real, ebin), do: app
    end)
  end

  def native_ebin_app(_ctx, _real), do: nil

  @doc """
  Whether `real` lies under a closure dependency's `priv` (its source dir's,
  or its build dir's, which Mix links there or copies), compared
  case-insensitively, and does not exist on the builder. Such a path is
  where runtime or Mix-task data appears on a user's machine (ex_cldr's
  `priv/cldr/locales`), so a compile-time read of it is a host read in
  every window, whatever the Hex file list says: its absence here says
  nothing about the user's.
  """
  @spec missing_under_priv?(t(), String.t() | nil) :: boolean()
  def missing_under_priv?(ctx, real) when is_binary(real) do
    Enum.any?(Map.values(ctx.deps), fn dep ->
      under_priv?(real, dep.dest) or under_priv?(real, dep.build)
    end) and not exists?(real)
  end

  def missing_under_priv?(_ctx, _real), do: false

  # Without following a final link: a dangling link is there too.
  # sobelow_skip ["Traversal.FileModule"]
  defp exists?(real), do: match?({:ok, _}, File.lstat(real))

  # Case-insensitively, so no file system folds `Priv` into `priv` past it.
  defp under_priv?(real, dest) when is_binary(dest),
    do: under?(String.downcase(real), String.downcase(Path.join(dest, "priv")))

  defp under_priv?(_real, _dest), do: false

  # The source dir itself, a listed file or anything under a listed
  # directory, or a directory on the way to a listed entry.
  defp hex_listed?(%{dest: dest, hex_files: files}, real) do
    rel = Enum.drop(Path.split(real), length(Path.split(dest)))

    cond do
      rel == [] -> true
      is_nil(files) -> false
      true -> Enum.any?(files, &(List.starts_with?(rel, &1) or List.starts_with?(&1, rel)))
    end
  end

  @doc """
  Whether `real`, read while `app`'s own `mix.exs` was evaluated, is a path
  under `app`'s source dir that its verified tarball does not hold: `app`
  builds no native code, its tree matched the tarball before the compile
  (`Trees.snapshot/5`), and no member is the path or lies under it, case
  folded, outside `priv` and the root names the snapshot leaves out
  (`Trees.absent?/2`).

  The snapshot proved such a path absent before the compile, and the user's
  `deps/<d>` is unpacked from the same tarball, so reading it gives the same
  answer on both sides: nothing there. `tree_check/3` then decides the read
  as it does a listed one, so a path that is there at judge time cannot be
  judged. A path the tarball holds is left to the Hex file list. Only
  `mix.exs` evaluation: a read from compiled code keeps the Hex file list
  rule.
  """
  @spec absent_from_tree?(t(), term(), String.t() | nil) :: boolean()
  def absent_from_tree?(ctx, app, real) when is_binary(real) do
    with %{native?: false, dest: dest} when is_binary(dest) <- Map.get(ctx.deps, app),
         true <- under?(real, dest),
         {:ok, members} <- Map.get(ctx.trees, app) do
      rel = Path.split(real) |> Enum.drop(length(Path.split(dest)))
      rel != [] and Trees.absent?(Path.join(rel), members)
    else
      _ -> false
    end
  end

  def absent_from_tree?(_ctx, _app, _real), do: false

  @doc """
  Item 5e: the re-check of a read of `real` under the source dir of a
  closure dependency whose tree matched its tarball before the compile
  (`Trees.check_read/4`), `listing?` for a directory listing. `:ok` for any
  other path or dependency. Remembered per call of `with_link_cache/1`.
  """
  @spec tree_check(t(), String.t() | nil, boolean()) :: :ok | {:differs, String.t(), String.t()}
  def tree_check(_ctx, nil, _listing?), do: :ok

  def tree_check(ctx, real, listing?) when is_binary(real) do
    Enum.find_value(ctx.deps, :ok, fn {app, dep} ->
      with dest when is_binary(dest) <- dep.dest,
           true <- under?(real, dest),
           {:ok, members} <- Map.get(ctx.trees, app) do
        dep_tree_check(app, dest, real, members, listing?)
      else
        _ -> nil
      end
    end)
  end

  # nil when the read matches `app`'s tree, else `{:differs, app, detail}`.
  defp dep_tree_check(app, dest, real, members, listing?) do
    rel = Path.split(real) |> Enum.drop(length(Path.split(dest))) |> rel_path()

    case cached({:tree_check, app, rel, listing?}, fn ->
           Trees.check_read(dest, rel, members, listing?)
         end) do
      :ok -> nil
      {:differs, detail} -> {:differs, app, detail}
    end
  end

  defp rel_path([]), do: ""
  defp rel_path(parts), do: Path.join(parts)

  defp cached(key, fun) do
    case Process.get(@link_cache) do
      %{^key => value} ->
        value

      %{} = cache ->
        value = fun.()
        Process.put(@link_cache, Map.put(cache, key, value))
        value

      nil ->
        fun.()
    end
  end

  @spec writable?(t(), term(), term()) :: boolean()
  def writable?(ctx, path, owner) do
    is_binary(path) and dep?(ctx, owner) and under?(resolve(ctx, path, owner), ebin(ctx, owner))
  end

  @doc """
  The package's own build `priv` (`target_priv/2` of the package): `nil`
  for any other app. Judge revision 21: the package's own compile may write
  here (`NccWorker.Portability.Events`).
  """
  @spec own_priv(t(), term()) :: String.t() | nil
  def own_priv(%__MODULE__{package: package} = ctx, app) when is_binary(app) and app == package,
    do: target_priv(ctx, app)

  def own_priv(_ctx, _app), do: nil

  @doc """
  A closure app's build `priv` (`_build/<env>/lib/<app>/priv`), real path,
  when it is a directory of its own: `nil` when the build's `priv` is a link
  (Mix links it to `deps/<d>/priv` when the app ships one, so a write
  through it lands in a source tree) or lies under a dependency's source
  dir. A `priv` that is not there resolves to its own path. Foreign priv
  spec 3.1, gate 3, for kino; `own_priv/2` for the package.
  """
  @spec target_priv(t(), term()) :: String.t() | nil
  def target_priv(%__MODULE__{} = ctx, app) when is_binary(app) do
    with %{build: build} when is_binary(build) <- Map.get(ctx.deps, app),
         priv = Path.join(build, "priv"),
         ^priv <- realpath(priv) do
      if Enum.any?(Map.values(ctx.deps), &under?(priv, &1.dest)), do: nil, else: priv
    else
      _ -> nil
    end
  end

  def target_priv(_ctx, _app), do: nil

  @doc "The modules `app`'s built `.app` lists, as strings; none when it cannot be read."
  @spec app_modules(t(), term()) :: MapSet.t(String.t())
  # A `.app` this run's compile wrote, read in its disposable container:
  # its atoms can only fail the package's own run.
  # sobelow_skip ["Traversal.FileModule", "DOS.Consult"]
  def app_modules(ctx, app) do
    with ebin when is_binary(ebin) <- ebin(ctx, app),
         {:ok, [{:application, _name, props}]} <-
           :file.consult(String.to_charlist(Path.join(ebin, app <> ".app"))),
         modules when is_list(modules) <- props[:modules] do
      for m <- modules, is_atom(m), into: MapSet.new(), do: Atom.to_string(m)
    else
      _ -> MapSet.new()
    end
  end

  @doc """
  `path`, written in `owner`'s window, as a path relative to the package's
  own build `priv` (`own_priv/2`), `""` for `priv` itself; `nil` when it is
  not there or `owner` is not the package.
  """
  @spec own_priv_path(t(), term(), term()) :: String.t() | nil
  def own_priv_path(ctx, path, owner) when is_binary(path) do
    with priv when is_binary(priv) <- own_priv(ctx, owner),
         real when is_binary(real) <- resolve(ctx, path, owner),
         true <- under?(real, priv) do
      real |> Path.split() |> Enum.drop(length(Path.split(priv))) |> rel_path()
    else
      _ -> nil
    end
  end

  def own_priv_path(_ctx, _path, _owner), do: nil

  @doc """
  Whether `path`, named in `owner`'s window, is the package's own build dir
  or one of the directories above it, so above its own `priv`: where
  `File.mkdir_p/1` walks from `/` down to `priv` on Elixir 1.20. Every
  machine that builds the package has those directories, so whether one is
  a directory is answered the same everywhere; anything more a read could
  learn there is not. `false` for any other app and for `/`.
  """
  @spec above_own_priv?(t(), term(), term()) :: boolean()
  def above_own_priv?(ctx, path, owner) when is_binary(path) do
    with priv when is_binary(priv) <- own_priv(ctx, owner),
         real when is_binary(real) <- resolve(ctx, path, owner) do
      real != priv and under?(priv, real)
    else
      _ -> false
    end
  end

  def above_own_priv?(_ctx, _path, _owner), do: false

  @doc """
  A closure dependency's source `priv` (`deps/<d>/priv`), real path, when
  its build `priv` (`_build/<env>/lib/<d>/priv`) resolves to exactly that
  directory: the link Mix makes when the dependency's own tarball ships a
  `priv`. `nil` for any other app, and when the build `priv` is a directory
  of its own (`own_priv/2`), is missing, or resolves anywhere else (a
  source `priv` that is itself a link included). Judge revision 23
  (`NccWorker.Portability.Events`).
  """
  @spec linked_priv(t(), term()) :: String.t() | nil
  def linked_priv(ctx, app) do
    with true <- dep?(ctx, app),
         %{build: build, dest: dest} when is_binary(build) and is_binary(dest) <- ctx.deps[app],
         source = Path.join(dest, "priv"),
         ^source <- realpath(Path.join(build, "priv")) do
      source
    else
      _ -> nil
    end
  end

  @doc """
  `real`, a real path read in `owner`'s window, relative to `owner`'s source
  dir (`"priv/<path>"`), when it lies under `owner`'s `linked_priv/2` and is
  not that directory itself; else `nil`.
  """
  @spec linked_priv_file(t(), term(), String.t() | nil) :: String.t() | nil
  def linked_priv_file(ctx, owner, real) when is_binary(real) do
    with priv when is_binary(priv) <- linked_priv(ctx, owner),
         true <- real != priv and under?(real, priv) do
      real |> Path.split() |> Enum.drop(length(Path.split(dest(ctx, owner)))) |> rel_path()
    else
      _ -> nil
    end
  end

  def linked_priv_file(_ctx, _owner, _real), do: nil

  @doc """
  `path`, named in `owner`'s window, relative to `owner`'s source dir
  (`deps/<d>`) when it resolves, after every link, under that directory and
  is not the directory itself; `nil` otherwise, and for a natively built
  dependency, whose untraced build tool may write its tree. A write through
  Mix's link from the build `priv` lands here too. Judge revision 27
  (`NccWorker.Portability.Events`).
  """
  @spec own_tree_path(t(), term(), term()) :: String.t() | nil
  def own_tree_path(ctx, path, owner) when is_binary(path) do
    with %{native?: false, dest: dest} when is_binary(dest) <- Map.get(ctx.deps, owner),
         real when is_binary(real) <- resolve(ctx, path, owner),
         true <- real != dest and under?(real, dest) do
      real |> Path.split() |> Enum.drop(length(Path.split(dest))) |> rel_path()
    else
      _ -> nil
    end
  end

  def own_tree_path(_ctx, _path, _owner), do: nil

  @doc "An absolute path to a regular file in some closure dependency's source dir."
  @spec closure_file?(t(), term()) :: boolean()
  def closure_file?(ctx, string) when is_binary(string) do
    with :absolute <- Path.type(string),
         real when is_binary(real) <- realpath(string),
         true <- regular?(real) do
      Enum.any?(Map.values(ctx.deps), &under?(real, &1.dest))
    else
      _ -> false
    end
  end

  def closure_file?(_ctx, _string), do: false

  @doc "An absolute path to a directory in some closure dependency's source dir (not the dir itself)."
  @spec closure_dir?(t(), term()) :: boolean()
  def closure_dir?(ctx, string) when is_binary(string) do
    with :absolute <- Path.type(string),
         real when is_binary(real) <- realpath(string),
         true <- dir?(real) do
      Enum.any?(Map.values(ctx.deps), &(under?(real, &1.dest) and real != &1.dest))
    else
      _ -> false
    end
  end

  def closure_dir?(_ctx, _string), do: false

  # A path a beam literal named, checked, never opened.
  # sobelow_skip ["Traversal.FileModule"]
  defp dir?(real), do: File.dir?(real)

  # A path the trace or a beam literal named, checked, never opened.
  # sobelow_skip ["Traversal.FileModule"]
  defp regular?(real), do: File.regular?(real)

  @doc """
  Whom an event counts against: the dependency whose `mix.exs` its first user
  frame is in (spec R4), the wrapper project for our own `mix.exs`, else the
  window or quiet interval its timestamp falls in, else `:outside`.

  The `mix.exs` attribution holds wherever the code ran: any module body can
  call a closure dependency's `mix.exs` module (its alias funs included), so
  the owner is not the window. A rule that lets something through, or calls
  something the package's own, on the owner must also ask the window
  (`window_of/2`): `ReviewedHostReads.reviewed?/4` and `native_clean`'s
  build-path read do (design S24, fix round 1).
  """
  @spec owner(t(), map()) :: String.t() | :outside | :quiet | :wrapper
  def owner(ctx, event) do
    case mix_exs_owner(ctx, event) do
      nil -> by_time(ctx, event["ts"])
      owner -> owner
    end
  end

  @doc """
  The real path of the closure dependency's `mix.exs` the event's first user
  frame is in, else `nil`. A relative frame file counts only as `owner`'s
  own `mix.exs`.
  """
  @spec mix_exs(t(), map(), term()) :: String.t() | nil
  def mix_exs(ctx, %{"user" => %{"file" => file}}, owner) when is_binary(file) do
    cond do
      Path.basename(file) != "mix.exs" -> nil
      Path.type(file) == :absolute -> dep_mix_exs(ctx, realpath(file))
      dep?(ctx, owner) -> own_mix_exs(ctx, owner, resolve(ctx, file, owner))
      true -> nil
    end
  end

  def mix_exs(_ctx, _event, _owner), do: nil

  defp dep_mix_exs(ctx, real) do
    if mix_exs_app(ctx, real) in [nil, :wrapper], do: nil, else: real
  end

  defp own_mix_exs(ctx, owner, real) do
    if mix_exs_app(ctx, real) == owner, do: real
  end

  defp mix_exs_owner(ctx, %{"user" => %{"file" => file}}) when is_binary(file) do
    if Path.basename(file) == "mix.exs" and Path.type(file) == :absolute,
      do: mix_exs_app(ctx, realpath(file))
  end

  defp mix_exs_owner(_ctx, _event), do: nil

  defp mix_exs_app(_ctx, nil), do: nil

  defp mix_exs_app(ctx, real) do
    if ctx.project_dir && real == Path.join(ctx.project_dir, "mix.exs"),
      do: :wrapper,
      else: Enum.find_value(ctx.deps, &dep_mix_exs_app(&1, real))
  end

  defp dep_mix_exs_app({app, %{dest: dest}}, real) when is_binary(dest),
    do: if(real == Path.join(dest, "mix.exs"), do: app)

  defp dep_mix_exs_app(_dep, _real), do: nil

  @doc """
  The dependency whose window `ts` falls in, else `:quiet` or `:outside`:
  `owner/2` without its `mix.exs` attribution. Mix runs a dependency's
  tasks, and so its aliases, in its source dir, inside its window.
  """
  @spec window_of(t(), term()) :: String.t() | :outside | :quiet
  def window_of(ctx, ts), do: by_time(ctx, ts)

  defp by_time(_ctx, ts) when not is_integer(ts), do: :outside

  defp by_time(ctx, ts) do
    cond do
      Enum.any?(ctx.quiet, &within?(&1, ts)) -> :quiet
      window = Enum.find(ctx.windows, &within?(&1, ts)) -> window.app
      true -> :outside
    end
  end

  defp within?(%{open: open, close: close}, ts) when is_integer(open),
    do: ts >= open and (is_nil(close) or ts <= close)

  defp within?(_interval, _ts), do: false

  @doc """
  Whether `path` is `root` or below it, by whole path segments. Both must be
  absolute and free of `.` and `..` (pass real paths); the file system root
  is never a root here, so a broken install root allows nothing.
  """
  @spec under?(term(), term()) :: boolean()
  def under?(path, root) when is_binary(path) and is_binary(root) do
    case Process.get(@link_cache) do
      %{{:under, ^path, ^root} => under} ->
        under

      %{} = cache ->
        under = split_under?(path, root)
        Process.put(@link_cache, Map.put(cache, {:under, path, root}, under))
        under

      nil ->
        split_under?(path, root)
    end
  end

  def under?(_path, _root), do: false

  defp split_under?(path, root) do
    path_parts = Path.split(path)
    root_parts = Path.split(root)

    clean?(path_parts) and clean?(root_parts) and length(root_parts) > 1 and
      List.starts_with?(path_parts, root_parts)
  end

  defp clean?(["/" | rest]), do: not Enum.any?(rest, &(&1 in [".", ".."]))
  defp clean?(_parts), do: false

  @doc """
  The real path of an absolute `path`: symlinks followed component by
  component, `.` and `..` applied to the resolved directory. `nil` for a
  relative path (never this process's own directory), `nil`, `""` or a
  symlink loop.
  """
  @spec realpath(term()) :: String.t() | nil
  def realpath(path), do: realpath(path, nil)

  defp realpath(path, cwd) when is_binary(path) and path != "" do
    case {Path.type(path), cwd} do
      {:absolute, _cwd} -> walk(Path.split(path), [], 0)
      {_relative, cwd} when is_binary(cwd) -> relative(path, cwd)
      {_relative, nil} -> nil
    end
  end

  defp realpath(_path, _cwd), do: nil

  defp relative(path, cwd) do
    if Path.type(cwd) == :absolute,
      do: walk(Path.split(cwd) ++ Path.split(path), [], 0),
      else: nil
  end

  # `done` holds the resolved prefixes so far, the longest first, down to
  # "/": each one the path `Path.join/1` of its components gives.
  defp walk([], [path | _], _hops), do: path
  defp walk(["/" | rest], _done, hops), do: walk(rest, ["/"], hops)
  defp walk(["." | rest], done, hops), do: walk(rest, done, hops)
  defp walk([".." | rest], ["/"], hops), do: walk(rest, ["/"], hops)
  defp walk([".." | rest], [_last | done], hops), do: walk(rest, done, hops)

  defp walk([part | rest], done, hops) do
    path = join_part(done, part)

    case read_link(path) do
      {:ok, _target} when hops >= @max_hops -> nil
      {:ok, target} -> walk(Path.split(target) ++ rest, done, hops + 1)
      {:error, _reason} -> walk(rest, [path | done], hops)
    end
  end

  defp join_part(["/" | _], part), do: "/" <> part
  defp join_part([prefix | _], part), do: prefix <> "/" <> part

  @doc """
  Runs `fun` with every symlink read this module makes remembered per path
  for the length of the call, and every `under?/2` answer (a pure function
  of its two paths) per pair. The judge resolves the same directories for
  thousands of events, after the compile, when nothing writes the tree any
  more. Outside such a call every read goes to the file system.
  """
  @spec with_link_cache((-> result)) :: result when result: term()
  def with_link_cache(fun) do
    previous = Process.put(@link_cache, %{})

    try do
      fun.()
    after
      if previous, do: Process.put(@link_cache, previous), else: Process.delete(@link_cache)
    end
  end

  defp read_link(path) do
    case Process.get(@link_cache) do
      %{^path => result} ->
        result

      %{} = cache ->
        result = file_read_link(path)
        Process.put(@link_cache, Map.put(cache, path, result))
        result

      nil ->
        file_read_link(path)
    end
  end

  # Reads links only, of paths the traced compile itself reported.
  # sobelow_skip ["Traversal.FileModule"]
  defp file_read_link(path), do: File.read_link(path)

  defp install_root(path) do
    case realpath(path) do
      real when is_binary(real) -> if Path.type(path) == :absolute and real != "/", do: real
      nil -> nil
    end
  end

  defp dep_info(dep, native, hex) do
    dest = install_root(dep["dest"])

    %{
      dest: dest,
      build: install_root(dep["build"]),
      manager: dep["manager"],
      children: Enum.filter(list(dep["children"]), &is_binary/1),
      native?: dep["app"] in native,
      hex_files: hex_files(dep["app"], hex)
    }
  end

  # The file list of the dependency's Hex tarball, the one whose outer
  # checksum is the lock's: never `deps/<d>/hex_metadata.config`, which an
  # untraced build step can rewrite.
  defp hex_files(app, hex), do: app |> verified_tarball(hex) |> HexFiles.from_tarball()

  @doc """
  The bytes of `app`'s Hex tarball in the run's Hex cache, only when its
  outer checksum is the lock snapshot's; else `nil`.
  """
  @spec tarball(t(), term()) :: binary() | nil
  def tarball(%__MODULE__{hex: hex}, app), do: verified_tarball(app, hex)

  @doc """
  `tarball/2` before there is a context: `app`'s tarball in the Hex cache
  `home`, only when its outer checksum is the one `releases` (a
  `NccWorker.Portability.lock_snapshot/1`) gives; else `nil`.
  """
  @spec release_tarball(String.t() | nil, map(), String.t()) :: binary() | nil
  def release_tarball(home, releases, app), do: verified_tarball(app, {home, releases})

  defp verified_tarball(app, {home, releases}) when is_binary(home) and home != "" do
    case Map.get(releases, app) do
      %{name: name, version: version, checksum: sum}
      when is_binary(name) and is_binary(version) and is_binary(sum) ->
        HexCache.package_tarball(home, name, version, sum)

      _ ->
        nil
    end
  end

  defp verified_tarball(_app, _hex), do: nil

  @doc "The closure's rebar3-built dependencies that list `app` as a child, sorted."
  @spec rebar3_parents(t(), term()) :: [String.t()]
  def rebar3_parents(%__MODULE__{deps: deps}, app) do
    for {parent, %{manager: "rebar3", children: children}} <- deps,
        app in children,
        do: parent
  end

  @doc """
  The roots R2 searches a build's beams for (`NccWorker.Portability.BuildRoot`):
  `project_dir` and the `start` map's `"otp_root"`, `"elixir_root"`,
  `"home"`, `"mix_home"` and `"hex_home"`, each as given (expanded) and as
  its real path, without one shorter than 4 bytes. A traced compile takes
  `start` from the trace; a firmware build (`NccWorker.FirmwareBuildRoot`)
  from the worker's own VM and the target's env.
  """
  @spec build_roots(String.t(), map()) :: [String.t()]
  def build_roots(project_dir, start) do
    [project_dir | Enum.map(~w(otp_root elixir_root home mix_home hex_home), &start[&1])]
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&[Path.expand(&1), realpath(&1)])
    |> Enum.reject(&(is_nil(&1) or byte_size(&1) < 4))
    |> Enum.uniq()
  end
end
