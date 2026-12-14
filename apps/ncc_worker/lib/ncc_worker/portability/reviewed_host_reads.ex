defmodule NccWorker.Portability.ReviewedHostReads do
  @moduledoc """
  Reviewed compile-time host reads of a closure dependency's own compile:
  reads that refuse (or record an input no client matches) everywhere else,
  and that a review of each listed release showed decide nothing the
  package under test's compile can see.

  `reviewed_apps/3` names the apps whose locked release has a reviewed
  version and outer checksum and whose tree matched the verified tarball
  before the compile (`NccWorker.Portability.Trees`), as
  `ElixirVersion.reviewed_apps/2` does. `reviewed?/4` holds for an event in
  that app's own window that is exactly a reviewed read: channel, function,
  argument, whole stack (`frame` extent), first frame and kind, caller, and
  the first user frame's file, module, function, arity and line.
  `NccWorker.Portability` drops those events before any rule sees them;
  every other event keeps its decision.

  Scopes:

    * oban (`:any`) holds in every build with oban in its closure: its reads
      decide nothing oban's own files hold.
    * file_system (`:dependency`) holds only in a dependent's build: its
      `mix.exs` alias decides whether its own `priv/mac_listener` is built,
      so in file_system's own build the read keeps its `os_type` item. It
      also needs file_system natively built (a dependent cannot read its
      `priv`) and its tree exactly the verified tarball's before and after
      the compile (`dependency_apps/0`, `native_trees`).

  A `mix.exs` review holds only in the app's own window and only for the
  `mix.exs` module Mix compiled (`compiled_once?/4`).

  Every review holds only when no package code changed Mix or the compiler,
  compiled, loaded or left code to run before the app's window closed
  (`tampered?:`, judged in `NccWorker.Portability`), and only for a read made
  by the reviewed code path: oban's with `Oban.Testing`'s module body as its
  `origin`, file_system's with Mix's alias runner right under `file_system/1`
  (`below`). A dependency's compiler tracer armed from a timer can run in the
  reviewed window, call the reviewed code and stash the result; it fails
  these checks. A nested compile alone is no tamper (postgrex's own
  `Module.create/3` precedes oban in every Postgres closure).
  """

  alias NccWorker.Portability.Context

  # oban 2.15.4 and 2.16.1 to 2.22.1 (not 2.16.0), each tarball read whole:
  # `Oban.Testing`'s `@conf_keys` builds a `Config` whose `node_name/0,1`
  # reads `System.get_env()`, `DYNO` and `:inet.gethostname/0` (a UDP
  # socket). The value only fills `:node`, and `Map.keys/1` of the struct is
  # the field names whatever the host. A host whose value fails `validate/1`
  # cannot compile oban and gets the published build: accepted.
  @oban_file "lib/oban/config.ex"
  @oban_module "Elixir.Oban.Config"
  @get_env {"Elixir.System", "get_env", 0}
  @udp_options {"inet", "udp_options", 2}
  @udp_open {"prim_inet", "open", 6}

  # The bottom-most package frame must be `Oban.Testing`'s module body: a
  # dependency's tracer, handler or timer that called `Config.new/1` and
  # stashed the node name is that origin instead.
  @oban_origin {:module_body, "lib/oban/testing.ex"}

  @oban_reads [
    %{
      fields: %{"channel" => "env", "mfa" => "os:env/0", "arg" => %{}, "first_kind" => "user"},
      first: :user,
      caller: @get_env,
      user: {"node_name", 0, :def_line},
      origin: @oban_origin
    },
    %{
      fields: %{
        "channel" => "network",
        "mfa" => "inet:gethostname/0",
        "arg" => %{},
        "first_kind" => "user"
      },
      first: :user,
      caller: :user,
      user: {"node_name", 1, :read_line},
      origin: @oban_origin
    },
    %{
      fields: %{
        "channel" => "config",
        "mfa" => "application:get_env/2",
        "arg" => %{
          "app" => "kernel",
          "app_name" => "kernel",
          "atoms" => true,
          "key" => "inet_default_udp_options",
          "key_name" => "inet_default_udp_options"
        },
        "first_kind" => "toolchain"
      },
      first: @udp_options,
      caller: @udp_options,
      user: {"node_name", 1, :read_line},
      origin: @oban_origin
    },
    %{
      fields: %{
        "channel" => "programs",
        "mfa" => "erlang:open_port/2",
        "arg" => %{"port" => ~s({spawn_driver,"udp_inet"})},
        "first_kind" => "toolchain"
      },
      first: @udp_open,
      caller: @udp_open,
      user: {"node_name", 1, :read_line},
      origin: @oban_origin
    }
  ]

  # `{def_line, read_line}` of `node_name` => `{version, outer checksum}`.
  @oban_releases [
    {{143, 152},
     [
       {"2.15.4", "5fce611fdfffb13e9148df883116e5201adf1e731eb302cc88cde0588510079c"},
       {"2.16.1", "3dc78588bedaf7589c2619f9cee5c2e681a9af9e296ef0f9fc4671513243334b"},
       {"2.16.2", "3d343c80948676abf9652da1e793ab6140ba64e9de7c8d6630eb5bb4aa8fea79"},
       {"2.16.3", "4d8a7fb62f63cf2f2080c78954425f5fd8916ef57196b7f79b5bc657abb2ac5f"}
     ]},
    {{164, 173},
     [
       {"2.17.0", "ab9565ae8123f6bf726b3dbd474873f0dc1a4ba511a9d55de37fae202361359f"},
       {"2.17.1", "c02686ada7979b00e259c0efbafeae2749f8209747b3460001fe695c5bdbeee6"},
       {"2.17.2", "de90489c05c039a6d942fa54d8fa13b858db315da2178e4e2c35c82c0a3ab556"},
       {"2.17.3", "452eada8bfe0d0fefd0740ab5fa8cf3ef6c375df0b4a3c3805d179022a04738a"},
       {"2.17.4", "71a804abea3bb7e104782a5b5337cbab76c1a56b9689a6d5159a3873c93898b6"},
       {"2.17.5", "fd3ccbbfdbb2bc77107c8790946f9821a831ed0720688485ee6adcd7863886cf"},
       {"2.17.6", "623f3554212e9a776e015156c47f076d66c7b74115ac47a7d3acba0294e65acb"},
       {"2.17.7", "ef50bdba093a85ec248eb13fa263461eefb982a658da305a309a1b8fd2b1a1f9"},
       {"2.17.8", "a2165bf93843b7bcb68182c82725ddd4cb43c0c3719f114e7aa3b6c99c4b6129"}
     ]},
    {{174, 183},
     [
       {"2.17.9", "f4fa9e962d85a6d875641a9b644ed16567023f0915dc057107420f8dd3ad7bc9"},
       {"2.17.10", "4afd027b8e2bc3c399b54318b4f46ee8c40251fb55a285cb4e38b5363f0ee7c4"}
     ]},
    {{175, 184},
     [
       {"2.17.11", "c445c488151939d64265a5efea51973fa0b42ee4ebbb31aa83fac26543b8ac6d"},
       {"2.17.12", "7a647d6cd6bb300073db17faabce22d80ae135da3baf3180a064fa7c4fa046e3"},
       {"2.18.0", "aace1eff6f8227ae38d4274af967d96f051c2f0a5152f2ef9809dd1f97866745"},
       {"2.18.1", "f998b755a856757c86761bc718b84ce0474b1b68abb9248f690e761a90b9186a"},
       {"2.18.2", "9dd25fd35883a91ed995e9fe516e479344d3a8623dfe2b8c3fc8e5be0228ec3a"},
       {"2.18.3", "36ca6ca84ef6518f9c2c759ea88efd438a3c81d667ba23b02b062a0aa785475e"}
     ]},
    {{183, 192},
     [
       {"2.19.0", "aa3eb7cfa2aea8ecc4df4787b92ddb61ad5a598f07560937d1dd5dbb1ed225e2"},
       {"2.19.1", "5f27ba9e79b9af623dacd79d597504176e8a7d24f3f8b5570ead2f6cedd3c5ec"},
       {"2.19.2", "de8314b00b31d17f98fd2c76781f80c1cfc8621122b41830c0834486c44e1087"},
       {"2.19.3", "4e4e32debfeb5460e98f26b61dda44636c77048dc6485c52be73c2d246afee0f"},
       {"2.19.4", "5fcc6219e6464525b808d97add17896e724131f498444a292071bf8991c99f97"},
       {"2.20.0", "39ce1ee346ca21638cebb0228fe8e531f34b0608a4635cd7bbda7d949025a828"},
       {"2.20.1", "17a45277dbeb41a455040b41dd8c467163fad685d1366f2f59207def3bcdd1d8"},
       {"2.20.2", "523365ef0217781c061d15f496e3200a5f1b43e08b1a27c34799ef8bfe95815f"}
     ]},
    {{185, 194},
     [
       {"2.20.3", "075ffbf1279a96bec495bc63d647b08929837d70bcc0427249ffe4d1dddaec33"},
       {"2.21.0", "3209e3d008a2dc46085ed9dce2f9cf0b4e1c58d1ab32615cf64ac1830bdb90bf"},
       {"2.21.1", "8162a160924cf4a25905fed2a9242e7787d88e320e3b5b0dcf324eb17c51c4e6"},
       {"2.22.0", "6675164c11eadd82044732dd7b6e448aa6d6f429a41a1e7d6dbf5fd358f52f26"},
       {"2.22.1", "af2508c156c5b0ec30b21b0883babf7e2716af35ed5d264095896103fe3cea37"}
     ]}
  ]

  # file_system, each tarball read whole: `project/0` runs the
  # `compile.file_system` alias first, which on darwin only builds
  # `priv/mac_listener` with `clang`. The read decides only whether that file
  # exists; every OS read in `lib/` is in a function body. On a darwin
  # builder the `clang` refuses anyway.
  # `os:type/0` and its `system_info(os_type)` must both go, or the second
  # alone records the item.
  @os_type {"os", "type", 0}
  # `Mix.Task.run_alias/6` (Elixir 1.17 to 1.20, not a tail call): any other
  # frame under `file_system/1` means someone else called the alias fun.
  @alias_runner {"Elixir.Mix.Task", "run_alias", 6}

  @file_system_reads [
    %{
      fields: %{
        "channel" => "os_identity",
        "mfa" => "os:type/0",
        "arg" => %{},
        "first_kind" => "user"
      },
      first: :user,
      caller: :user,
      user: {"file_system", 1, :read_line},
      below: @alias_runner
    },
    %{
      fields: %{
        "channel" => "os_identity",
        "mfa" => "erlang:system_info/1",
        "arg" => %{"key" => "os_type"},
        "first_kind" => "user"
      },
      first: :user,
      caller: @os_type,
      user: {"file_system", 1, :read_line},
      below: @alias_runner
    }
  ]

  # `{version, outer checksum, mix.exs module, def_line, read_line}`.
  @file_system_releases [
    {"0.1.5", "918a58459be8d26c4a12f0bb932b903b8b11ad8aa93933b2916bac1b49e956ea",
     "Elixir.FileSystem.Mixfile", 33, 34},
    {"0.2.10", "41195edbfb562a593726eda3b3e8b103a309b733ad25f3d642ba49696bf715dc",
     "Elixir.FileSystem.Mixfile", 33, 34},
    {"1.0.0", "6752092d66aec5a10e662aefeed8ddb9531d79db0bc145bb8c40325ca1d8536d",
     "Elixir.FileSystem.MixProject", 46, 47},
    {"1.0.1", "4414d1f38863ddf9120720cd976fce5bdde8e91d8283353f0e31850fa89feb9e",
     "Elixir.FileSystem.MixProject", 46, 47},
    {"1.1.0", "bfcf81244f416871f2a2e15c1b515287faa5db9c6bcf290222206d120b3d43f6",
     "Elixir.FileSystem.MixProject", 46, 47},
    {"1.1.1", "7a15ff97dfe526aeefb090a7a9d3d03aa907e100e262a0f8f7746b78f8f87a5d",
     "Elixir.FileSystem.MixProject", 46, 47}
  ]

  @reviewed %{
    "oban" => %{
      scope: :any,
      file: @oban_file,
      module: @oban_module,
      reads: @oban_reads,
      releases:
        for(
          {{def_line, read_line}, releases} <- @oban_releases,
          {version, checksum} <- releases,
          do: %{version: version, checksum: checksum, def_line: def_line, read_line: read_line}
        )
    },
    "file_system" => %{
      scope: :dependency,
      file: :mix_exs,
      reads: @file_system_reads,
      releases:
        for(
          {version, checksum, module, def_line, read_line} <- @file_system_releases,
          do: %{
            version: version,
            checksum: checksum,
            module: module,
            def_line: def_line,
            read_line: read_line
          }
        )
    }
  }

  @doc "The reviewed apps, each with its scope, file, module, reads and releases."
  @spec reviewed() :: %{String.t() => map()}
  def reviewed, do: @reviewed

  @doc """
  The apps whose review holds only in a dependent's compile (`scope:
  :dependency`): their tree snapshot is taken before the compile even when
  natively built (`NccWorker.Portability.tree_snapshot/2`'s `keep:`).
  """
  @spec dependency_apps() :: [String.t()]
  def dependency_apps,
    do: for({app, %{scope: :dependency}} <- @reviewed, do: app) |> Enum.sort()

  @doc "The reviewed releases of `app`, in version order."
  @spec releases(String.t()) :: [map()]
  def releases(app), do: get_in(@reviewed, [app, :releases]) || []

  @doc """
  The apps whose reviewed host reads may be dropped, each with its reviewed
  release (and `:entry`, its review): the locked release in `releases`
  (`%{app => %{name, version, checksum}}`) is a reviewed version with its
  reviewed outer checksum, and

    * scope `:any` (oban): the tree in `trees`
      (`NccWorker.Portability.Trees.snapshot/5`) matched that verified
      tarball before the compile;
    * scope `:dependency` (file_system): the app is not `package:` (the
      package under test), `native?:` (a fun) says the trace holds it
      natively built, its tree in `native_trees:` (the snapshot's kept
      native trees, `Context`'s `native_trees`) was `{:ok, members}`
      before the compile, and `clean_tree:` (a fun giving the tree's
      members now, or nil) gives the same members after it.

  A review of a `mix.exs` read (`file: :mix_exs`) also needs the module
  that ran to be the one Mix compiled from that file (fix round 1, I2):
  `project_modules:` (the tracer's end line, `%{module => versions}`) holds
  exactly one version of the release's module, first prepared before every
  window (`first_window:`, the first window's open time) or inside the
  app's own window (`window_of:`, a fun from a time to its window). Mix
  compiles a path dependency's `mix.exs` while it loads the dependencies,
  before any window, and a Hex dependency's only when it compiles that
  dependency, inside its window (Elixir 1.20's `Mix.Dep.Loader.mix_dep/3`
  leaves a remote converger's dependency unloaded; fix round 2, R1-2). Any
  other code loaded under that name (`:code.load_binary/3`, a `defmodule`
  in a module body) is a second version, and a single forged version is
  prepared in the forger's window, not the app's, unless Mix's project
  cache was written. Every review (round 4): `tampered?:` (a fun from the
  app to whether package code changed Mix or the compiler, compiled,
  loaded or left code to run before its window closed, or the trace as a
  whole failed `foreign_loads` or `mix_state_table`; fix round 2, R1-I1,
  rounds 3 and 4) must say exactly `false`; without it, none. A history past its cap, a list
  the tracer cut or no version at all is not one version.

  `table:` replaces the reviews (tests). Anything else, none.
  """
  @spec reviewed_apps(map(), map(), keyword()) :: %{String.t() => map()}
  def reviewed_apps(releases, trees, opts \\ [])

  def reviewed_apps(releases, trees, opts) when is_map(releases) and is_map(trees) do
    for {app, %{releases: reviewed} = entry} <- Keyword.get(opts, :table, @reviewed),
        %{version: version, checksum: sum} = release <- reviewed,
        match?(%{name: ^app, version: ^version, checksum: ^sum}, releases[app]),
        in_scope?(Map.get(entry, :scope, :any), app, trees, opts),
        call(opts, :tampered?, app) == false,
        compiled_once?(Map.get(entry, :file), release, app, opts),
        into: %{},
        do: {app, Map.put(release, :entry, Map.delete(entry, :releases))}
  end

  def reviewed_apps(_releases, _trees, _opts), do: %{}

  defp in_scope?(:any, app, trees, _opts), do: match?({:ok, %{}}, trees[app])

  defp in_scope?(:dependency, app, _trees, opts) do
    with false <- app == Keyword.get(opts, :package),
         true <- call(opts, :native?, app) == true,
         {:ok, %{} = members} <- Map.get(Keyword.get(opts, :native_trees, %{}), app) do
      call(opts, :clean_tree, app) == members
    else
      _ -> false
    end
  end

  defp in_scope?(_scope, _app, _trees, _opts), do: false

  @doc false
  # Public for `ReviewedNative`: the same identity rule for its mix.exs.
  @spec compiled_once?(term(), map(), String.t(), keyword()) :: boolean()
  def compiled_once?(:mix_exs, %{module: module}, app, opts) when is_binary(module) do
    with false <- Keyword.has_key?(opts, :tampered?) and call(opts, :tampered?, app) != false,
         %{} = loads <- Keyword.get(opts, :project_modules),
         [%{"first" => first}] when is_integer(first) <- Map.get(loads, module) do
      before_windows?(first, Keyword.get(opts, :first_window)) or
        call(opts, :window_of, first) == app
    else
      _ -> false
    end
  end

  def compiled_once?(:mix_exs, _release, _app, _opts), do: false
  def compiled_once?(_file, _release, _app, _opts), do: true

  defp before_windows?(first, open) when is_integer(open), do: first < open
  defp before_windows?(_first, _open), do: false

  defp call(opts, key, app) do
    case Keyword.get(opts, key) do
      fun when is_function(fun, 1) -> fun.(app)
      _ -> nil
    end
  end

  @doc """
  Whether `event`, owned by `owner` and in `owner`'s own window of `ctx`
  (`Context.window_of/2`), is one of the reviewed host reads of `owner`'s
  release in `reviewed` (`reviewed_apps/3`). Never without `ctx`. A review
  whose file is `:mix_exs` also needs the first user frame in `owner`'s
  own `mix.exs` (`Context.mix_exs/3`).
  """
  @spec reviewed?(term(), map(), %{String.t() => map()}, Context.t() | nil) :: boolean()
  def reviewed?(owner, event, reviewed, ctx \\ nil)

  # The owner's own window too: `Context.owner/2` gives a dependency every
  # event from its `mix.exs`, and any module body can call that module.
  def reviewed?(owner, %{"extent" => "frame"} = event, reviewed, %Context{} = ctx)
      when is_binary(owner) and is_map(reviewed) do
    with %{^owner => release} <- reviewed,
         true <- Context.window_of(ctx, event["ts"]) == owner,
         %{reads: reads} = app <- Map.get(release, :entry) || Map.get(@reviewed, owner) do
      Enum.any?(reads, &read?(event, &1, app, release, {owner, ctx}))
    else
      _ -> false
    end
  end

  def reviewed?(_owner, _event, _reviewed, _ctx), do: false

  defp read?(event, read, app, release, where) do
    {function, arity, line_key} = read.user
    module = Map.get(release, :module) || app.module
    user = %{module: module, file: app.file, function: function, arity: arity}
    user_frame = event["user"]

    Map.take(event, Map.keys(read.fields)) == read.fields and
      user_frame?(user_frame, user, Map.fetch!(release, line_key), event, where) and
      frame?(event["first"], read.first, user_frame) and
      frame?(event["caller"], read.caller, user_frame) and
      origin?(event, Map.get(read, :origin)) and below?(event, Map.get(read, :below))
  end

  defp origin?(_event, nil), do: true

  defp origin?(%{"origin" => %{"module" => "elixir_compiler_" <> n, "file" => file}}, {
         :module_body,
         file
       })
       when n != "",
       do: String.match?(n, ~r/\A[0-9]+\z/)

  defp origin?(_event, _expected), do: false

  defp below?(_event, nil), do: true

  defp below?(%{"below" => %{"module" => m, "function" => f, "arity" => a}}, {m, f, a}),
    do: true

  defp below?(_event, _expected), do: false

  defp user_frame?(%{"line" => line} = frame, user, line, event, where),
    do:
      frame["module"] == user.module and file?(frame["file"], user.file, event, where) and
        frame["function"] == user.function and frame["arity"] == user.arity

  defp user_frame?(_frame, _user, _line, _event, _where), do: false

  defp file?(file, :mix_exs, event, {owner, %Context{} = ctx}) do
    dest = Context.dest(ctx, owner)

    is_binary(file) and is_binary(dest) and
      Context.mix_exs(ctx, event, owner) == Path.join(dest, "mix.exs")
  end

  defp file?(_file, :mix_exs, _event, _where), do: false
  defp file?(file, expected, _event, _where), do: file == expected

  # Toolchain frames match without a line: it moves between OTP releases.
  defp frame?(frame, :user, user) when is_map(frame), do: frame == user

  defp frame?(%{"module" => m, "function" => f, "arity" => a}, {m, f, a}, _user), do: true
  defp frame?(_frame, _expected, _user), do: false
end
