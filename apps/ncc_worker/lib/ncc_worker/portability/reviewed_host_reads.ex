defmodule NccWorker.Portability.ReviewedHostReads do
  @moduledoc """
  Reviewed compile-time host reads of a closure dependency's own compile
  (judge revision 31): reads that refuse, or record a compile input no
  client matches, everywhere else, and that a review of each listed release
  showed decide nothing the compile writes.

  `reviewed_apps/2` names the apps whose locked release is a reviewed
  version with its reviewed outer checksum and whose source tree matched
  that verified tarball before the compile (`NccWorker.Portability.Trees`),
  as `NccWorker.Portability.ElixirVersion.reviewed_apps/2` does for the
  Elixir-version reads. `reviewed?/3` holds for an event of such an app's
  own window that is exactly one of its reviewed reads: the channel, the
  function and its argument, a whole stack (extent `frame`), the first
  frame and its kind, the caller, and the first user frame at the
  release's reviewed file, function, arity and line. `NccWorker.Portability`
  drops those events of the Mix VM before any rule sees them. Every other
  event of the window, and the same events in any other window, for an
  unlisted release or from a tree that differs, keep their decision.
  """

  # oban 2.15.4 and 2.16.1 to 2.22.1, every Hex release of that range but
  # 2.16.0, each tarball read whole: `Oban.Testing`'s body evaluates
  # `@conf_keys [] |> Config.new() |> Map.from_struct() |> Map.keys()`.
  # `Config.new/1` calls `normalize/1` and then `validate/1`, which
  # normalizes again; `normalize/1` calls `Keyword.put_new(opts, :node,
  # node_name())`. `node_name/0` is the default argument `System.get_env()`
  # (`os:env/0`, the first user frame `node_name/0` on the `def` line), and
  # `node_name/1` returns `to_string(node())` on a live node, the `DYNO`
  # variable when it is set, and otherwise the name `:inet.gethostname/0`
  # gives, which opens a UDP socket: `inet:udp_options/2` reads `{kernel,
  # inet_default_udp_options}` and `prim_inet:open/6` opens the `udp_inet`
  # port (the first user frame `node_name/1` on the line of that call).
  #
  # The value is only the `:node` option. `validate/1` checks it is a
  # binary that is not blank (2.15.4 to 2.16.3) or matches `~r/^\S+$/`
  # (2.17.0 on), and a failure raises, which fails the compile; it then
  # becomes the struct's `node` field. `struct!/2` takes no key the struct
  # lacks, so `Map.keys/1` gives the `defstruct` field names whatever the
  # host, its name, its environment or its node. A host whose value fails
  # that check (an empty `DYNO`, or from 2.17.0 a hostname or `DYNO` with
  # whitespace) cannot compile oban itself, and it gets the published
  # build: no different artifact, accepted. The branch `node_name/1` takes
  # also decides which modules it loads (`inet_udp` when no node is alive
  # and `DYNO` is unset); that difference is not recorded, as with any
  # untraced `Node.alive?` branch. No other code of the
  # tarball calls `Config.new/1`, `validate/1` or `node_name/1` at compile
  # time: `Oban.start_link/1`, `Oban.Testing.perform_job/3` and
  # `extract_conf/1` run at runtime, and the other modules name
  # `Oban.Config` in types only. 2.16.0's `@conf_keys` is the literal
  # `~w(log prefix repo)a`, 2.15.3 has none, and 2.23.0 takes the keys
  # from `%Config{}`: none of them reads the host here.
  @oban_file "lib/oban/config.ex"
  @oban_module "Elixir.Oban.Config"
  @get_env {"Elixir.System", "get_env", 0}
  @udp_options {"inet", "udp_options", 2}
  @udp_open {"prim_inet", "open", 6}

  # Each read: the event's own fields, the first and caller frames (`:user`
  # for the first user frame itself), and the first user frame's
  # `{function, arity, line}`, the line a release key.
  @oban_reads [
    %{
      fields: %{"channel" => "env", "mfa" => "os:env/0", "arg" => %{}, "first_kind" => "user"},
      first: :user,
      caller: @get_env,
      user: {"node_name", 0, :def_line}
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
      user: {"node_name", 1, :read_line}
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
      user: {"node_name", 1, :read_line}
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
      user: {"node_name", 1, :read_line}
    }
  ]

  # Per `{def_line, read_line}` of `node_name` in `lib/oban/config.ex`, the
  # releases and their outer checksums (the sha256 of the Hex tarball, as
  # the lock pins it).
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
    }
  }

  @doc "The reviewed apps, each with its file, module, reads and releases."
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
  release: the locked release in `releases` (`%{app => %{name, version,
  checksum}}`) is a reviewed version with its reviewed outer checksum, and
  the tree in `trees` (`NccWorker.Portability.Trees.snapshot/5`) matched
  that verified tarball before the compile. Anything else, none.
  """
  @spec reviewed_apps(map(), map()) :: %{String.t() => map()}
  def reviewed_apps(releases, trees) when is_map(releases) and is_map(trees) do
    for {app, %{releases: reviewed}} <- @reviewed,
        %{version: version, checksum: sum} = release <- reviewed,
        match?(%{name: ^app, version: ^version, checksum: ^sum}, releases[app]),
        match?({:ok, %{}}, trees[app]),
        into: %{},
        do: {app, release}
  end

  def reviewed_apps(_releases, _trees), do: %{}

  @doc """
  Whether `event`, in `owner`'s window, is one of the reviewed host reads of
  `owner`'s release in `reviewed` (`reviewed_apps/2`).
  """
  @spec reviewed?(term(), map(), %{String.t() => map()}) :: boolean()
  def reviewed?(owner, %{"extent" => "frame"} = event, reviewed)
      when is_binary(owner) and is_map(reviewed) do
    case {reviewed, @reviewed} do
      {%{^owner => release}, %{^owner => app}} ->
        Enum.any?(app.reads, &read?(event, &1, app, release))

      _ ->
        false
    end
  end

  def reviewed?(_owner, _event, _reviewed), do: false

  defp read?(event, read, app, release) do
    {function, arity, line_key} = read.user
    user = %{module: app.module, file: app.file, function: function, arity: arity}
    user_frame = event["user"]

    Map.take(event, Map.keys(read.fields)) == read.fields and
      user_frame?(user_frame, user, Map.fetch!(release, line_key)) and
      frame?(event["first"], read.first, user_frame) and
      frame?(event["caller"], read.caller, user_frame)
  end

  defp user_frame?(%{"line" => line} = frame, user, line),
    do:
      frame["module"] == user.module and frame["file"] == user.file and
        frame["function"] == user.function and frame["arity"] == user.arity

  defp user_frame?(_frame, _user, _line), do: false

  # `:user`: the first user frame itself; otherwise a toolchain function,
  # by module, function and arity (its line moves between OTP releases).
  defp frame?(frame, :user, user) when is_map(frame), do: frame == user

  defp frame?(%{"module" => m, "function" => f, "arity" => a}, {m, f, a}, _user), do: true
  defp frame?(_frame, _expected, _user), do: false
end
