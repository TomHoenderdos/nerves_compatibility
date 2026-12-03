defmodule NccWorker.Portability.ReviewedHostReadsTest do
  use ExUnit.Case, async: true

  alias NccWorker.Portability
  alias NccWorker.Portability.ReviewedHostReads
  alias NccWorker.Tracer.Report

  # oban 2.22.1: `def node_name(env \\ System.get_env())` on line 185, its
  # `:inet.gethostname()` on line 194.
  @sum "af2508c156c5b0ec30b21b0883babf7e2716af35ed5d264095896103fe3cea37"
  @v2_16_0 "5bfd0c28d90fa824ddb27395f5f39636f61a4fcad8a0484d1900bb866d5b2547"

  @versions ~w(2.15.4 2.16.1 2.16.2 2.16.3 2.17.0 2.17.1 2.17.2 2.17.3 2.17.4 2.17.5
               2.17.6 2.17.7 2.17.8 2.17.9 2.17.10 2.17.11 2.17.12 2.18.0 2.18.1 2.18.2
               2.18.3 2.19.0 2.19.1 2.19.2 2.19.3 2.19.4 2.20.0 2.20.1 2.20.2 2.20.3
               2.21.0 2.21.1 2.22.0 2.22.1)

  defp locked(version \\ "2.22.1", sum \\ @sum),
    do: %{"oban" => %{name: "oban", version: version, checksum: sum}}

  defp verified, do: %{"oban" => {:ok, %{"lib/oban/config.ex" => "x"}}}

  defp reviewed,
    do: ReviewedHostReads.reviewed_apps(locked(), verified(), tampered?: fn _ -> false end)

  # S24 round 4: the bottom-most package frame of the real reads' stack,
  # `Oban.Testing`'s own module body (the tracer's `origin`).
  @testing_body %{
    "module" => "elixir_compiler_272",
    "function" => "__MODULE__",
    "arity" => 1,
    "file" => "lib/oban/testing.ex",
    "line" => 110
  }

  defp frame(function, arity, line),
    do: %{
      "module" => "Elixir.Oban.Config",
      "function" => function,
      "arity" => arity,
      "file" => "lib/oban/config.ex",
      "line" => line
    }

  defp otp(module, function, arity, line),
    do: %{
      "module" => module,
      "function" => function,
      "arity" => arity,
      "file" => nil,
      "line" => line
    }

  # The four events the real tracer writes for `Config.new([])` in oban's
  # window (`NccWorker.Tracer.FixturesConfigTest` pins them on the running
  # toolchain).
  def reads(def_line \\ 185, read_line \\ 194) do
    user = frame("node_name", 1, read_line)

    Enum.map(
      oban_events(def_line, read_line, user),
      &(&1 |> Map.put("ts", 15) |> Map.put("origin", @testing_body))
    )
  end

  defp oban_events(def_line, _read_line, user) do
    [
      %{
        "channel" => "env",
        "mfa" => "os:env/0",
        "arg" => %{},
        "extent" => "frame",
        "first_kind" => "user",
        "first" => frame("node_name", 0, def_line),
        "user" => frame("node_name", 0, def_line),
        "caller" => %{otp("Elixir.System", "get_env", 0, 652) | "file" => "lib/system.ex"}
      },
      %{
        "channel" => "network",
        "mfa" => "inet:gethostname/0",
        "arg" => %{},
        "extent" => "frame",
        "first_kind" => "user",
        "first" => user,
        "user" => user,
        "caller" => user
      },
      %{
        "channel" => "config",
        "mfa" => "application:get_env/2",
        "arg" => %{
          "app" => "kernel",
          "app_name" => "kernel",
          "atoms" => true,
          "key" => "inet_default_udp_options",
          "key_name" => "inet_default_udp_options"
        },
        "extent" => "frame",
        "first_kind" => "toolchain",
        "first" => %{otp("inet", "udp_options", 2, 3336) | "file" => "inet.erl"},
        "user" => user,
        "caller" => %{otp("inet", "udp_options", 2, 3336) | "file" => "inet.erl"}
      },
      %{
        "channel" => "programs",
        "mfa" => "erlang:open_port/2",
        "arg" => %{"port" => ~s({spawn_driver,"udp_inet"})},
        "extent" => "frame",
        "first_kind" => "toolchain",
        "first" => otp("prim_inet", "open", 6, nil),
        "user" => user,
        "caller" => otp("prim_inet", "open", 6, nil)
      }
    ]
  end

  describe "reviewed_apps/2" do
    # S24 round 4 (review R3-B1): every review, oban's too, holds only when
    # `tampered?:` says no for its app (package code that changed Mix or the
    # compiler, compiled, loaded or left code to run up to its window close).
    test "names oban only when tampered? says no for it" do
      assert %{"oban" => _} = reviewed()

      for opts <- [[tampered?: fn _ -> true end], [tampered?: fn _ -> nil end], []],
          do: assert(ReviewedHostReads.reviewed_apps(locked(), verified(), opts) == %{})
    end

    test "lists every oban release from 2.15.4 to 2.22.1 but 2.16.0, each by its outer checksum" do
      releases = ReviewedHostReads.releases("oban")
      assert Enum.map(releases, & &1.version) == @versions

      for %{checksum: sum} <- releases, do: assert(sum =~ ~r/\A[0-9a-f]{64}\z/)
      assert length(Enum.uniq_by(releases, & &1.checksum)) == length(@versions)
      assert Map.keys(ReviewedHostReads.reviewed()) == ["file_system", "oban"]
    end

    test "names oban when its locked release is reviewed and its tree is the tarball's" do
      assert %{"oban" => %{version: "2.22.1", checksum: @sum, def_line: 185, read_line: 194}} =
               reviewed()
    end

    test "names nothing for another checksum, version, name or tree" do
      zero = String.duplicate("0", 64)

      for {releases, trees} <- [
            {locked("2.22.1", zero), verified()},
            {locked("2.16.0", @v2_16_0), verified()},
            {locked("2.22.0", @sum), verified()},
            {%{"oban" => %{name: "oban_pro", version: "2.22.1", checksum: @sum}}, verified()},
            {locked(), %{"oban" => {:differs, "modified file lib/oban/config.ex"}}},
            {locked(), %{"oban" => {:unverified, "no verified tarball"}}},
            {locked(), %{}},
            {%{}, verified()}
          ] do
        assert ReviewedHostReads.reviewed_apps(releases, trees) == %{},
               inspect({releases, trees})
      end

      assert ReviewedHostReads.reviewed_apps(nil, nil) == %{}
    end
  end

  # The windows the reads are judged in: oban's 10 to 20, pkg's 30 to 40.
  defp windows_ctx do
    report = %Report{
      closure: %{"packages" => ["pkg"], "deps" => []},
      windows: [%{app: "oban", open: 10, close: 20}, %{app: "pkg", open: 30, close: 40}]
    }

    NccWorker.Portability.Context.build(System.tmp_dir!(), "pkg", report, [])
  end

  describe "reviewed?/4" do
    test "holds for each of the four reads in oban's own window" do
      for event <- reads(),
          do: assert(ReviewedHostReads.reviewed?("oban", event, reviewed(), windows_ctx()))
    end

    test "holds in no other window, and for no unreviewed release" do
      for event <- reads() do
        refute ReviewedHostReads.reviewed?("pkg", event, reviewed(), windows_ctx())
        refute ReviewedHostReads.reviewed?(:outside, event, reviewed(), windows_ctx())
        refute ReviewedHostReads.reviewed?("oban", event, %{}, windows_ctx())
      end
    end

    # Fix round 1 (B1): the owner is not enough, the event must fall in the
    # owner's own window; without a context nothing is reviewed.
    test "holds only for an event in the owner's own window, and never without a context" do
      for event <- reads(), ts <- [5, 25, 35, nil] do
        refute ReviewedHostReads.reviewed?(
                 "oban",
                 Map.put(event, "ts", ts),
                 reviewed(),
                 windows_ctx()
               ),
               inspect(ts)
      end

      for event <- reads(), do: refute(ReviewedHostReads.reviewed?("oban", event, reviewed()))
    end

    test "holds only at the release's own lines" do
      # 2.17.0's lines on a 2.22.1 lock, and 2.22.1's lines swapped.
      for event <- reads(164, 173) ++ reads(194, 185),
          do: refute(ReviewedHostReads.reviewed?("oban", event, reviewed(), windows_ctx()))
    end

    test "holds for no other frame, argument, function, extent or caller" do
      [env, host, config, port] = reads()
      other_module = &put_in(&1, ["user", "module"], "Elixir.Oban.Testing")

      changed = [
        # The env read from node_name/1, the others from node_name/0.
        put_in(env, ["user"], frame("node_name", 1, 185)),
        put_in(host, ["user"], frame("node_name", 0, 194)),
        # Another module, another first frame, another caller.
        other_module.(env),
        other_module.(host),
        other_module.(config),
        other_module.(port),
        put_in(host, ["first"], frame("new", 1, 194)),
        put_in(config, ["first", "function"], "connect_options"),
        put_in(port, ["first", "module"], "inet"),
        put_in(env, ["caller", "function"], "fetch_env!"),
        put_in(port, ["caller", "arity"], 5),
        # Another argument: a variable, a key, a port.
        put_in(env, ["arg"], %{"name" => "DYNO"}),
        put_in(config, ["arg", "key_name"], "inet_default_connect_options"),
        put_in(port, ["arg", "port"], ~s({spawn,"hostname"})),
        # Another function on the same frames.
        %{env | "mfa" => "os:getenv/0"},
        %{host | "mfa" => "inet:getifaddrs/0"},
        %{config | "mfa" => "application:get_env/3"},
        %{port | "mfa" => "erlang:open_port/1"},
        %{host | "channel" => "os_identity"},
        # S24 round 4: run by any code but Oban.Testing's own body (a
        # package's compiler tracer, handler or timer; a tail call from a
        # toolchain dispatcher leaves the read's own frame as the origin),
        # or from a stack cut before its bottom.
        Map.delete(host, "origin"),
        %{host | "origin" => nil},
        %{
          host
          | "origin" => %{@testing_body | "module" => "Elixir.AaHook", "function" => "trace"}
        },
        %{host | "origin" => %{@testing_body | "file" => "lib/oban/other.ex"}},
        %{env | "origin" => %{@testing_body | "module" => "Elixir.Oban.Testing"}},
        # A stack the tracer did not see whole.
        %{host | "extent" => "truncated"},
        %{env | "first_kind" => "toolchain"},
        Map.delete(config, "caller"),
        Map.delete(port, "user")
      ]

      for event <- changed,
          do:
            refute(
              ReviewedHostReads.reviewed?("oban", event, reviewed(), windows_ctx()),
              inspect(event)
            )
    end
  end

  describe "the judge" do
    @describetag :tmp_dir

    @libs %{"nif_check" => "ok", "mapped_libs" => ["/usr/lib/libc.so.6"]}

    # deps/<app> and _build/host/lib/<app>/ebin for oban and pkg, which
    # depends on it.
    setup %{tmp_dir: dir} do
      on_exit(fn -> File.rm_rf(dir) end)
      proj = Path.join(dir, "proj")

      for app <- ["oban", "pkg"] do
        File.mkdir_p!(Path.join([proj, "deps", app, "lib"]))
        File.mkdir_p!(Path.join([proj, "_build/host/lib", app, "ebin"]))
        File.write!(Path.join([proj, "deps", app, "mix.exs"]), "")
      end

      File.write!(Path.join(proj, "mix.exs"), "")
      %{proj: proj, dir: dir}
    end

    defp dep(proj, app, children),
      do: %{
        "app" => app,
        "dest" => Path.join([proj, "deps", app]),
        "build" => Path.join([proj, "_build/host/lib", app]),
        "manager" => "mix",
        "children" => children
      }

    @clean %{"compiler_hooks" => false, "package_processes" => 0, "handlers" => 0}

    defp window(app, open, close),
      do: %{
        app: app,
        open: open,
        close: close,
        depth_ok: true,
        integrity_ok: true,
        delivered: true,
        libs: @libs,
        facts: %{open: @clean, close: @clean}
      }

    # A trace made on Elixir 1.19.5: oban's window 10 to 20, pkg's 30 to 40.
    defp report(proj, events) do
      %Report{
        start: Map.merge(%{"otp_root" => "/nonexistent-otp", "elixir" => "1.19.5"}, @libs),
        closure: %{
          "packages" => ["pkg"],
          "deps" => [dep(proj, "oban", []), dep(proj, "pkg", ["oban"])]
        },
        windows: [window("oban", 10, 20), window("pkg", 30, 40)],
        sentinels: [
          %{app: "oban", ts: 11, integrity_ok: true, pid: "<0.95.0>"},
          %{app: "pkg", ts: 31, integrity_ok: true, pid: "<0.95.0>"}
        ],
        stats: %{"kind" => "stats", "calls" => 10, "unjudged" => 0},
        config_env: %{entries: %{}, truncated: false},
        events: events,
        ending:
          Map.merge(
            %{
              "status" => "ok",
              "depth_ok" => true,
              "final_sentinel" => true,
              "overflow" => false,
              "integrity_ok" => true,
              "delivered" => true,
              "foreign_loads" => [],
              "mix_state_table" => "same",
              "reloaded" => [],
              "reloaded_over" => false
            },
            @libs
          )
      }
    end

    defp at(events, ts), do: Enum.map(events, &Map.put(&1, "ts", ts))

    defp judge_opts(proj, opts \\ []) do
      Keyword.merge(
        [
          built_check: false,
          releases: locked(),
          hex_home: Path.join(Path.dirname(proj), "hex"),
          trees: verified()
        ],
        opts
      )
    end

    defp judge(proj, events, opts \\ []),
      do: Portability.judge(proj, "pkg", report(proj, events), [], judge_opts(proj, opts))

    defp refused?(v, text), do: Enum.any?(v.observations["refusals"], &(&1["reason"] =~ text))

    test "oban's own Config.new([]) on a reviewed release passes with no env_all input",
         %{proj: proj} do
      assert %{status: :pass, reason: nil, observations: obs} = v = judge(proj, at(reads(), 15))
      assert obs["refusals"] == [] and obs["problems"] == []
      assert obs["taint"] == %{}
      refute %{"kind" => "env_all"} in v.compile_inputs
      assert obs["env_reads"] in [nil, []]
      assert obs["config_unreviewed"] in [nil, []]
    end

    test "the same reads refuse on an unlisted checksum or a tree that differs",
         %{proj: proj} do
      zero = String.duplicate("0", 64)

      for opts <- [
            [releases: locked("2.22.1", zero)],
            [releases: locked("2.16.0", @v2_16_0)],
            [trees: %{"oban" => {:differs, "modified file lib/oban/config.ex"}}],
            [trees: %{}]
          ] do
        v = judge(proj, at(reads(), 15), opts)
        assert %{status: :skip} = v, inspect(opts)

        if opts[:trees] != %{"oban" => {:differs, "modified file lib/oban/config.ex"}} do
          assert refused?(v, "compile-time host read: inet:gethostname/0 in Oban.Config"),
                 inspect({opts, v.observations["refusals"]})

          assert refused?(v, "erlang:open_port/2 via prim_inet:open/6"), inspect(opts)
          assert refused?(v, "inet_default_udp_options is read by OTP's"), inspect(opts)
        end
      end
    end

    test "the reads refuse in a dependent's window and from another first frame",
         %{proj: proj} do
      v = judge(proj, at(reads(), 35))
      assert %{status: :skip} = v
      assert refused?(v, "compile-time host read: inet:gethostname/0 in Oban.Config")

      # `Oban.Testing`'s own body asking the host its name.
      [env, host, config, port] = reads()

      body = %{
        "module" => "Elixir.Oban.Testing",
        "function" => "__MODULE__",
        "arity" => 1,
        "file" => "lib/oban/testing.ex",
        "line" => 110
      }

      moved = [env, %{host | "first" => body, "user" => body, "caller" => body}, config, port]
      v = judge(proj, at(moved, 15))
      assert %{status: :skip} = v

      assert refused?(
               v,
               "compile-time host read: inet:gethostname/0 in Oban.Testing.__MODULE__/1"
             )
    end

    # S24 round 4 (review R3-B1, the same route as file_system's): package
    # code that changed Mix or the compiler, compiled, loaded or left code
    # to run up to oban's window close keeps every refusal, and so does a
    # read whose stack does not start in Oban.Testing's own body (a
    # dependency's compiler tracer calling `Config.new([])` in oban's window
    # and stashing the node name).
    test "a tamper up to oban's window, or a read not from Oban.Testing's body, refuses",
         %{proj: proj} do
      pkg_file = Path.join([proj, "deps", "pkg", "lib", "pkg.ex"])

      event = fn ts, channel, mfa, arg ->
        %{
          "ts" => ts,
          "channel" => channel,
          "mfa" => mfa,
          "arg" => arg,
          "extent" => "frame",
          "first_kind" => "user",
          "user" => %{
            "module" => "Elixir.X",
            "function" => "f",
            "arity" => 0,
            "file" => pkg_file,
            "line" => 1
          }
        }
      end

      clean = judge(proj, at(reads(), 15))
      assert %{status: :pass} = clean, inspect(clean.observations["refusals"])

      for extra <- [
            event.(5, "deferred", "timer:apply_after/4", %{}),
            event.(15, "deferred", "erlang:send_after/3", %{}),
            event.(5, "module_compile", "code:load_binary/3", %{"load" => true}),
            event.(5, "mix_state", "Mix.ProjectStack.post_config/1", %{"fun" => "write"}),
            event.(5, "mix_state", "GenServer.call/2", %{"fun" => "write"}),
            event.(5, "nested_compile", "Mix.ProjectStack.prepend_after_compiler/2", %{}),
            event.(5, "nested_compile", "Module.create/3", %{
              "module" => "Elixir.Oban.MixProject"
            })
          ] do
        v = judge(proj, at(reads(), 15) ++ [extra])
        assert %{status: :skip} = v, inspect(extra)
        assert refused?(v, "inet:gethostname/0"), inspect(extra)
      end

      # Round 5 (review R4-I1): a nested compile alone (postgrex's own
      # `Module.create/3`, compiled before oban in every Postgres closure)
      # keeps the drop; a module defined twice up to oban's close does not.
      for extra <- [
            event.(5, "nested_compile", "Elixir.Code:compile_string/2", %{}),
            event.(5, "nested_compile", "Module.create/3", %{
              "module" => "Elixir.Postgrex.DefaultTypes"
            })
          ] do
        assert %{status: :pass} = v = judge(proj, at(reads(), 15) ++ [extra]), inspect(extra)
        assert v.observations["trace_stats"]["reviewed_host_reads"] == ["oban"]
      end

      for {second, status} <- [{5, :skip}, {15, :skip}, {nil, :skip}, {25, :pass}] do
        r = report(proj, at(reads(), 15))
        reloaded = [%{"module" => "Elixir.Oban.Config", "second" => second}]
        r = %{r | ending: Map.put(r.ending, "reloaded", reloaded)}
        v = Portability.judge(proj, "pkg", r, [], judge_opts(proj))
        assert v.status == status, inspect(second)
      end

      v = judge(proj, at(reads(), 15) ++ [event.(25, "deferred", "timer:apply_after/4", %{})])
      assert %{status: :pass} = v

      hooked = %{"kind" => "compiler_option", "ts" => 5, "fun" => "insert", "hook" => true}
      plain = %{hooked | "hook" => false}

      for {lines, status} <- [
            {[hooked], :skip},
            {[plain], :pass},
            {[%{hooked | "ts" => 25}], :pass}
          ] do
        r = report(proj, at(reads(), 15))
        v = Portability.judge(proj, "pkg", %{r | compiler_options: lines}, [], judge_opts(proj))
        assert v.status == status, inspect(lines)
      end

      for {app, side} <- [{"oban", :open}, {"oban", :close}],
          facts <- [
            %{"compiler_hooks" => true, "package_processes" => 0},
            %{"compiler_hooks" => false, "package_processes" => 1},
            nil
          ] do
        r = report(proj, at(reads(), 15))

        windows =
          Enum.map(r.windows, fn
            %{app: ^app} = w -> put_in(w, [:facts, side], facts)
            w -> w
          end)

        v = Portability.judge(proj, "pkg", %{r | windows: windows}, [], judge_opts(proj))
        assert %{status: :skip} = v, inspect({app, side, facts})
      end

      # pkg's window comes after oban's: its facts do not count.
      r = report(proj, at(reads(), 15))

      windows =
        Enum.map(r.windows, fn
          %{app: "pkg"} = w -> put_in(w, [:facts, :open, "package_processes"], 3)
          w -> w
        end)

      v = Portability.judge(proj, "pkg", %{r | windows: windows}, [], judge_opts(proj))
      assert %{status: :pass} = v

      hook = %{@testing_body | "module" => "Elixir.AaHook", "function" => "trace", "arity" => 2}
      v = judge(proj, at(Enum.map(reads(), &Map.put(&1, "origin", hook)), 15))
      assert %{status: :skip} = v
      assert refused?(v, "inet:gethostname/0")
    end

    test "any other read of the window keeps its refusal", %{proj: proj} do
      [_env, host | _] = reads()

      for extra <- [
            %{host | "mfa" => "inet:getifaddrs/0"},
            %{
              host
              | "mfa" => "os:cmd/1",
                "channel" => "programs",
                "arg" => %{"cmd" => "hostname"}
            }
          ] do
        v = judge(proj, at(reads() ++ [extra], 15))
        assert %{status: :skip} = v, inspect(extra)
        assert refused?(v, extra["mfa"]), inspect(v.observations["refusals"])
        refute refused?(v, "inet:gethostname/0"), inspect(v.observations["refusals"])
      end
    end

    test "the env read records env_all unless it is the reviewed one", %{proj: proj} do
      [env | _] = reads()
      zero = String.duplicate("0", 64)

      assert %{status: :pass} = v = judge(proj, at([env], 15), releases: locked("2.22.1", zero))
      assert %{"kind" => "env_all"} in v.compile_inputs

      assert %{status: :pass} = v = judge(proj, at([env], 15))
      refute %{"kind" => "env_all"} in v.compile_inputs
    end
  end

  # Design S24 A7: file_system's `mix.exs` `compile.file_system` alias
  # reads `:os.type()` and only on darwin builds its own `priv/mac_listener`.
  # In a dependent's build (never file_system's own) the two events of that
  # read are dropped, for a reviewed release whose tree was its tarball's
  # before and after the compile and which the trace holds natively built.
  describe "file_system (S24 A7)" do
    @describetag :tmp_dir

    @fs [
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
    @fs_sum "7a15ff97dfe526aeefb090a7a9d3d03aa907e100e262a0f8f7746b78f8f87a5d"
    @members %{"mix.exs" => "sha"}

    setup %{tmp_dir: dir} do
      on_exit(fn -> File.rm_rf(dir) end)
      proj = Path.join(dir, "proj")

      for app <- ["file_system", "pkg", "other"] do
        File.mkdir_p!(Path.join([proj, "deps", app, "lib"]))
        File.mkdir_p!(Path.join([proj, "_build/host/lib", app, "ebin"]))
        File.write!(Path.join([proj, "deps", app, "mix.exs"]), "")
      end

      File.write!(Path.join(proj, "mix.exs"), "")

      dep = fn app, children ->
        %{
          "app" => app,
          "dest" => Path.join([proj, "deps", app]),
          "build" => Path.join([proj, "_build/host/lib", app]),
          "manager" => "mix",
          "children" => children
        }
      end

      report = %Report{
        closure: %{
          "packages" => ["pkg"],
          "deps" => [dep.("file_system", []), dep.("other", []), dep.("pkg", ["file_system"])]
        },
        windows: [
          %{app: "file_system", open: 10, close: 20},
          %{app: "other", open: 21, close: 29},
          %{app: "pkg", open: 30, close: 40}
        ]
      }

      ctx = NccWorker.Portability.Context.build(proj, "pkg", report, ["file_system"])
      %{proj: proj, ctx: ctx, mix_exs: Path.join([proj, "deps", "file_system", "mix.exs"])}
    end

    defp fs_locked(version \\ "1.1.1", sum \\ @fs_sum),
      do: %{"file_system" => %{name: "file_system", version: version, checksum: sum}}

    # The tracer's load history of file_system's mix.exs modules
    # (`project_modules` on its end line): one version, before every window.
    @loads %{
      "Elixir.FileSystem.MixProject" => [%{"first" => 3, "last" => 3}],
      "Elixir.FileSystem.Mixfile" => [%{"first" => 3, "last" => 3}]
    }

    defp fs_opts(overrides) do
      Keyword.merge(
        [
          package: "pkg",
          native_trees: %{"file_system" => {:ok, @members}},
          clean_tree: fn "file_system" -> @members end,
          native?: fn app -> app == "file_system" end,
          project_modules: @loads,
          first_window: 10,
          window_of: &window_of/1,
          tampered?: fn _ -> false end
        ],
        overrides
      )
    end

    # file_system's window 10 to 20, other's 21 to 29, pkg's 30 to 40.
    defp window_of(ts) when ts in 10..20, do: "file_system"
    defp window_of(ts) when ts in 21..29, do: "other"
    defp window_of(ts) when ts in 30..40, do: "pkg"
    defp window_of(_ts), do: :outside

    defp fs_reviewed(releases \\ fs_locked(), overrides \\ []),
      do: ReviewedHostReads.reviewed_apps(releases, %{}, fs_opts(overrides))

    # The two events the real tracer writes for file_system's
    # `case :os.type() do` in its own `mix.exs` (the dependent fixture in
    # `fixtures_reviewed_host_reads_test.exs` pins them).
    def fs_reads(file, module \\ "Elixir.FileSystem.MixProject", line \\ 47) do
      user = %{
        "module" => module,
        "function" => "file_system",
        "arity" => 1,
        "file" => file,
        "line" => line
      }

      os_type = %{
        "module" => "os",
        "function" => "type",
        "arity" => 0,
        "file" => "os.erl",
        "line" => 120
      }

      # S24 round 4: Mix's alias runner right under it (the tracer's `below`).
      runner = %{
        "module" => "Elixir.Mix.Task",
        "function" => "run_alias",
        "arity" => 6,
        "file" => "lib/mix/task.ex",
        "line" => 589
      }

      [
        %{
          "ts" => 15,
          "channel" => "os_identity",
          "mfa" => "os:type/0",
          "arg" => %{},
          "extent" => "frame",
          "first_kind" => "user",
          "first" => user,
          "user" => user,
          "caller" => user,
          "below" => runner
        },
        %{
          "ts" => 15,
          "channel" => "os_identity",
          "mfa" => "erlang:system_info/1",
          "arg" => %{"key" => "os_type"},
          "extent" => "frame",
          "first_kind" => "user",
          "first" => user,
          "user" => user,
          "caller" => os_type,
          "below" => runner
        }
      ]
    end

    test "lists the six reviewed releases by outer checksum, for a dependent only" do
      assert for(
               %{version: v, checksum: s, module: m, def_line: d, read_line: r} <-
                 ReviewedHostReads.releases("file_system"),
               do: {v, s, m, d, r}
             ) == @fs

      assert ReviewedHostReads.dependency_apps() == ["file_system"]
    end

    # Fix round 2 (R1-2): Mix compiles a Hex dependency's mix.exs only when
    # it compiles the dependency, inside its window (Elixir 1.20's
    # `Mix.Dep.Loader.mix_dep/3` leaves a remote converger's dependency
    # unloaded); a path dependency's before every window.
    test "one version loaded before every window or in file_system's own window" do
      for first <- [3, 10, 12, 20] do
        loads = %{"Elixir.FileSystem.MixProject" => [%{"first" => first, "last" => first}]}

        assert %{"file_system" => _} = fs_reviewed(fs_locked(), project_modules: loads),
               "#{first}"
      end
    end

    test "each reviewed release's two reads are dropped in file_system's window", ctx do
      for {version, sum, module, _def_line, line} <- @fs do
        reviewed = fs_reviewed(fs_locked(version, sum))
        assert %{"file_system" => %{version: ^version}} = reviewed

        for event <- fs_reads(ctx.mix_exs, module, line),
            do: assert(ReviewedHostReads.reviewed?("file_system", event, reviewed, ctx.ctx))
      end
    end

    test "no release is reviewed for file_system's own build, another checksum, or trees that differ" do
      zero = String.duplicate("0", 64)
      differs = {:differs, "modified file mix.exs"}

      for {releases, overrides} <- [
            {fs_locked(), [package: "file_system"]},
            {fs_locked("1.1.1", zero), []},
            {fs_locked("1.1.0", @fs_sum), []},
            # I2: the tree before the compile differs, the one after is clean.
            {fs_locked(), [native_trees: %{"file_system" => differs}]},
            {fs_locked(), [native_trees: %{"file_system" => {:unverified, "no time left"}}]},
            {fs_locked(), [native_trees: %{}]},
            # Clean before, not after (a darwin builder's mac_listener).
            {fs_locked(), [clean_tree: fn _ -> nil end]},
            {fs_locked(), [clean_tree: fn _ -> %{"mix.exs" => "other"} end]},
            # Not natively built in the trace: its priv and calls would not refuse.
            {fs_locked(), [native?: fn _ -> false end]},
            # Fix round 1 (I2): the mix.exs module that ran must be the one
            # Mix compiled from the file: one version, loaded before every
            # window. Another version, a load in or after a window, a
            # history past its cap or none at all is not.
            {fs_locked(),
             [
               project_modules: %{
                 "Elixir.FileSystem.MixProject" => [
                   %{"first" => 3, "last" => 3},
                   %{"first" => 12, "last" => 12}
                 ]
               }
             ]},
            # Fix round 2 (R1-2): in another window, or after every window.
            {fs_locked(),
             [
               project_modules: %{
                 "Elixir.FileSystem.MixProject" => [%{"first" => 25, "last" => 25}]
               }
             ]},
            {fs_locked(),
             [
               project_modules: %{
                 "Elixir.FileSystem.MixProject" => [%{"first" => 45, "last" => 45}]
               }
             ]},
            {fs_locked(), [project_modules: %{"Elixir.FileSystem.MixProject" => :overflow}]},
            {fs_locked(), [project_modules: %{"Elixir.FileSystem.Mixfile" => [%{"first" => 3}]}]},
            {fs_locked(), [project_modules: %{}]},
            {fs_locked(), [project_modules: nil]},
            {fs_locked(), [first_window: nil]}
          ] do
        assert fs_reviewed(releases, overrides) == %{}, inspect({releases, overrides})
      end

      # oban needs no dependent and no native tree.
      assert %{"oban" => _} =
               ReviewedHostReads.reviewed_apps(locked(), verified(),
                 package: "oban",
                 tampered?: fn _ -> false end
               )
    end

    test "holds for no other line, module, file, owner, extent or read", ctx do
      reviewed = fs_reviewed()
      [a, b] = fs_reads(ctx.mix_exs)
      other_mix_exs = Path.join(Path.dirname(Path.dirname(ctx.mix_exs)), "other/mix.exs")

      changed =
        [
          fs_reads(ctx.mix_exs, "Elixir.FileSystem.MixProject", 34),
          fs_reads(ctx.mix_exs, "Elixir.FileSystem.Mixfile", 47),
          fs_reads(other_mix_exs),
          fs_reads(Path.join(Path.dirname(ctx.mix_exs), "lib/file_system.ex")),
          fs_reads("mix.exs.bak")
        ]
        |> List.flatten()
        |> Kernel.++([
          %{a | "extent" => "truncated"},
          %{b | "extent" => "lineage"},
          %{a | "mfa" => "os:version/0"},
          %{b | "arg" => %{"key" => "system_architecture"}},
          put_in(a, ["user", "function"], "compile_mac"),
          put_in(b, ["caller", "function"], "version"),
          put_in(b, ["first", "line"], 48),
          %{a | "first_kind" => "toolchain"}
        ])

      for event <- changed,
          do:
            refute(
              ReviewedHostReads.reviewed?("file_system", event, reviewed, ctx.ctx),
              inspect(event)
            )

      for event <- [a, b] do
        refute ReviewedHostReads.reviewed?("pkg", event, reviewed, ctx.ctx)
        refute ReviewedHostReads.reviewed?(:outside, event, reviewed, ctx.ctx)
        # Without the context its mix.exs cannot be told apart: not reviewed.
        refute ReviewedHostReads.reviewed?("file_system", event, reviewed)
      end
    end

    # Fix round 1 (B1): `Context.owner/2` gives file_system any event whose
    # first user frame is in its `mix.exs`, whatever window it ran in, so a
    # dependent's module body calling file_system's alias fun is owned by
    # file_system. Only file_system's own window is the review's.
    test "holds only in file_system's own window", ctx do
      reviewed = fs_reviewed()

      for event <- fs_reads(ctx.mix_exs), ts <- [5, 25, 35, 45, nil] do
        refute ReviewedHostReads.reviewed?(
                 "file_system",
                 Map.put(event, "ts", ts),
                 reviewed,
                 ctx.ctx
               ),
               inspect(ts)
      end
    end
  end

  # Design S24 A7 through the judge, with the real file_system 1.1.1
  # release (`test/fixtures/hex`): its tree on disk is the tarball's.
  describe "file_system through the judge" do
    @describetag :tmp_dir

    @libs2 %{"nif_check" => "ok", "mapped_libs" => ["/usr/lib/libc.so.6"]}
    @tarball Path.expand("../../fixtures/hex/file_system-1.1.1.tar", __DIR__)

    setup %{tmp_dir: dir} do
      on_exit(fn -> File.rm_rf(dir) end)
      proj = Path.join(dir, "proj")
      home = Path.join(dir, "hex")
      File.mkdir_p!(Path.join(home, "packages/hexpm"))
      File.cp!(@tarball, Path.join(home, "packages/hexpm/file_system-1.1.1.tar"))

      # deps/file_system as `deps.get` leaves it: the tarball's files.
      {:ok, tar} = NccWorker.Portability.Rebar.contents_tar(File.read!(@tarball))

      :ok =
        :erl_tar.extract({:binary, tar},
          cwd: String.to_charlist(Path.join(proj, "deps/file_system"))
        )

      for app <- ["pkg", "other"] do
        File.mkdir_p!(Path.join([proj, "deps", app, "lib"]))
        File.write!(Path.join([proj, "deps", app, "mix.exs"]), "")
      end

      for app <- ["file_system", "pkg", "other"],
          do: File.mkdir_p!(Path.join([proj, "_build/host/lib", app, "ebin"]))

      File.write!(Path.join(proj, "mix.exs"), "")
      releases = %{"file_system" => %{name: "file_system", version: "1.1.1", checksum: @fs_sum}}

      trees =
        NccWorker.Portability.Trees.snapshot(proj, releases, home, ["file_system"],
          keep: ["file_system"]
        )

      assert {:ok, _} = trees["file_system"]
      %{proj: proj, opts: [built_check: false, releases: releases, hex_home: home, trees: trees]}
    end

    defp fs_dep(proj, app, children),
      do: %{
        "app" => app,
        "dest" => Path.join([proj, "deps", app]),
        "build" => Path.join([proj, "_build/host/lib", app]),
        "manager" => "mix",
        "children" => children
      }

    defp fs_window(app, open, close),
      do: %{
        app: app,
        open: open,
        close: close,
        depth_ok: true,
        integrity_ok: true,
        delivered: true,
        libs: @libs2,
        facts: %{
          open: %{"compiler_hooks" => false, "package_processes" => 0, "handlers" => 0},
          close: %{"compiler_hooks" => false, "package_processes" => 0, "handlers" => 0}
        }
      }

    # file_system's window 10 to 20, other's 21 to 29, pkg's 30 to 40, made
    # on Elixir 1.19.5 on Linux.
    defp fs_report(proj, package, events, children) do
      %Report{
        start:
          Map.merge(
            %{
              "otp_root" => "/nonexistent-otp",
              "elixir" => "1.19.5",
              "os_type" => ["unix", "linux"]
            },
            @libs2
          ),
        closure: %{
          "packages" => [package],
          "deps" => [
            fs_dep(proj, "file_system", []),
            fs_dep(proj, "other", []),
            fs_dep(proj, "pkg", ["file_system", "other"])
          ]
        },
        windows: [
          fs_window("file_system", 10, 20),
          fs_window("other", 21, 29),
          fs_window("pkg", 30, 40)
        ],
        sentinels: [
          %{app: "file_system", ts: 11, integrity_ok: true, pid: "<0.95.0>"},
          %{app: "other", ts: 22, integrity_ok: true, pid: "<0.95.0>"},
          %{app: "pkg", ts: 31, integrity_ok: true, pid: "<0.95.0>"}
        ],
        stats: %{"kind" => "stats", "calls" => 10, "unjudged" => 0},
        config_env: %{entries: %{}, truncated: false},
        events: events,
        children: children,
        ending:
          Map.merge(
            %{
              "status" => "ok",
              "depth_ok" => true,
              "final_sentinel" => true,
              "overflow" => false,
              "integrity_ok" => true,
              "delivered" => true
            },
            @libs2
          )
      }
    end

    # file_system's mix.exs module, loaded once while Mix loaded the
    # dependencies, before every window (10 is the first).
    @fs_loads [
      %{"module" => "Elixir.FileSystem.MixProject", "versions" => [%{"first" => 5, "last" => 5}]}
    ]

    defp fs_judge(proj, package, events, opts, children \\ %{}, loads \\ @fs_loads) do
      report = fs_report(proj, package, events, children)

      ending =
        Map.merge(
          %{
            "foreign_loads" => [],
            "mix_state_table" => "same",
            "reloaded" => [],
            "reloaded_over" => false
          },
          Map.merge(report.ending, %{"project_modules" => loads, "project_modules_over" => false})
        )

      Portability.judge(proj, package, %{report | ending: ending}, ["file_system"], opts)
    end

    defp fs_events(proj, ts) do
      mix_exs = Path.join([proj, "deps", "file_system", "mix.exs"])
      Enum.map(fs_reads_for(mix_exs), &Map.put(&1, "ts", ts))
    end

    defp fs_reads_for(file), do: NccWorker.Portability.ReviewedHostReadsTest.fs_reads(file)

    @linux %{"kind" => "os_type", "family" => "unix", "name" => "linux"}

    # Fix round 1 (I2): the end line's load history decides whose code ran.
    test "a second version of file_system's mix.exs module, or none, keeps the item", ctx do
      second = %{"first" => 25, "last" => 25}
      [loaded] = @fs_loads

      # Inside file_system's own window (a Hex dependency's load): dropped.
      inside = [%{loaded | "versions" => [%{"first" => 12, "last" => 12}]}]
      v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15), ctx.opts, %{}, inside)
      assert %{status: :pass, compile_inputs: []} = v, inspect(v.reason)

      for loads <- [
            [%{loaded | "versions" => loaded["versions"] ++ [second]}],
            [%{loaded | "versions" => [second]}],
            [%{"module" => "Elixir.FileSystem.MixProject", "overflow" => true}],
            []
          ] do
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15), ctx.opts, %{}, loads)
        assert %{status: :pass, compile_inputs: [@linux]} = v, inspect({loads, v.reason})
      end

      report = fs_report(ctx.proj, "pkg", fs_events(ctx.proj, 15), %{})

      cut =
        Map.merge(report.ending, %{"project_modules" => @fs_loads, "project_modules_over" => true})

      v = Portability.judge(ctx.proj, "pkg", %{report | ending: cut}, ["file_system"], ctx.opts)
      assert %{status: :pass, compile_inputs: [@linux]} = v
    end

    test "a dependent's build records no os_type item; trace_stats names the app", ctx do
      v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15), ctx.opts)
      assert %{status: :pass, compile_inputs: []} = v, inspect({v.reason, v.observations})
      assert v.observations["trace_stats"]["reviewed_host_reads"] == ["file_system"]

      # Without the review's conditions the same events keep the item.
      zero = String.duplicate("0", 64)
      locked = %{"file_system" => %{name: "file_system", version: "1.1.1", checksum: zero}}

      for opts <- [
            Keyword.put(ctx.opts, :trees, %{}),
            Keyword.put(ctx.opts, :releases, locked)
          ] do
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15), opts)
        assert %{status: :pass, compile_inputs: [@linux]} = v, inspect(v.reason)
        assert v.observations["trace_stats"]["reviewed_host_reads"] == []
      end
    end

    # Fix round 1 (B1): the same two events in pkg's own window (its module
    # body running file_system's alias fun) or in another dependency's are
    # owned by file_system too, and keep the item.
    test "the same reads outside file_system's own window keep the item", ctx do
      for ts <- [25, 35] do
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, ts), ctx.opts)
        assert %{status: :pass, compile_inputs: [@linux]} = v, inspect({ts, v.reason})
        assert v.observations["trace_stats"]["reviewed_host_reads"] == []
      end
    end

    # Fix round 2 (R1-I1): package code that wrote Mix's state (its project
    # cache: a forged mix.exs module Mix then takes as file_system's) or made
    # a nested compile, before file_system's window closed, keeps the item;
    # the same after it, or our own wrapper's, does not.
    test "a Mix state write or a nested compile up to file_system's window keeps the item",
         ctx do
      pkg_file = Path.join([ctx.proj, "deps", "pkg", "lib", "pkg.ex"])

      tamper = fn ts, channel, mfa, arg ->
        %{
          "ts" => ts,
          "channel" => channel,
          "mfa" => mfa,
          "arg" => arg,
          "extent" => "frame",
          "first_kind" => "user",
          "user" => %{
            "module" => "Elixir.X",
            "function" => "f",
            "arity" => 0,
            "file" => pkg_file,
            "line" => 1
          }
        }
      end

      write = &tamper.(&1, "mix_state", "Mix.State.write_cache/2", %{"fun" => "write"})
      nested = &tamper.(&1, "nested_compile", "Elixir.Code:compile_string/2", %{})

      for extra <- [write.(5), write.(15), Map.delete(write.(5), "ts")] do
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ [extra], ctx.opts)
        assert %{compile_inputs: [@linux]} = v, inspect({extra["ts"], extra["channel"], v.reason})
      end

      # Round 5 (review R4-I1): a nested compile alone defines nothing Mix
      # compiled again; the end line's `reloaded` says when one did.
      for extra <- [write.(25), write.(35), nested.(5), nested.(15), nested.(35)] do
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ [extra], ctx.opts)
        assert %{status: :pass, compile_inputs: []} = v, inspect({extra["ts"], v.reason})
      end

      wrapper = put_in(write.(5), ["user", "file"], Path.join(ctx.proj, "mix.exs"))
      v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ [wrapper], ctx.opts)
      assert %{status: :pass, compile_inputs: []} = v, inspect(v.reason)
    end

    # Round 3: a module package code loaded itself (S23's load recording:
    # `erlang:load_module/2`, `prepare_loading/2`, `code:load_binary/3`,
    # `code:load_abs/1,2`, any name) up to file_system's window keeps the
    # item, as does any other code loaded under a module the Elixir install
    # or OTP ships (`foreign_loads`, the whole trace) and a Mix state table
    # at the end that is not the one the trace patterned (`mix_state_table`).
    test "a module load up to file_system's window, a foreign load or another table",
         ctx do
      pkg_file = Path.join([ctx.proj, "deps", "pkg", "lib", "pkg.ex"])

      load = fn ts, arg ->
        %{
          "ts" => ts,
          "channel" => "module_compile",
          "mfa" => "code:load_binary/3",
          "arg" => Map.put(arg, "load", true),
          "extent" => "frame",
          "first_kind" => "user",
          "user" => %{
            "module" => "Elixir.X",
            "function" => "f",
            "arity" => 0,
            "file" => pkg_file,
            "line" => 1
          }
        }
      end

      forged = %{"module" => "Elixir.FileSystem.MixProject"}

      for extra <- [
            load.(5, forged),
            load.(15, %{"module" => "Elixir.Anything"}),
            load.(12, %{"file" => "/tmp/Elixir.FileSystem.MixProject.beam"}),
            Map.delete(load.(5, forged), "ts")
          ] do
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ [extra], ctx.opts)
        assert %{compile_inputs: [@linux]} = v, inspect({extra["ts"], extra["arg"], v.reason})
      end

      for extra <- [load.(25, forged), load.(35, forged)] do
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ [extra], ctx.opts)
        assert %{status: :pass, compile_inputs: []} = v, inspect({extra["ts"], v.reason})
      end

      report = fs_report(ctx.proj, "pkg", fs_events(ctx.proj, 15), %{})
      base = %{"project_modules" => @fs_loads, "project_modules_over" => false}

      for ending <- [
            %{"foreign_loads" => ["Elixir.Version"], "mix_state_table" => "same"},
            %{"foreign_loads" => [], "mix_state_table" => "changed"},
            %{"foreign_loads" => [], "mix_state_table" => "none"},
            %{"mix_state_table" => "same"},
            %{"foreign_loads" => []}
          ] do
        ending = report.ending |> Map.merge(base) |> Map.merge(ending)

        v =
          Portability.judge(
            ctx.proj,
            "pkg",
            %{report | ending: ending},
            ["file_system"],
            ctx.opts
          )

        assert %{status: :pass, compile_inputs: [@linux]} = v, inspect(ending)
      end
    end

    # Round 4 (review R3-B1): a dependency compiled before file_system that
    # left code to run later (a timer, a handler, a replaced process state),
    # a compiler hook written up to file_system's window close (a global
    # tracer, which Mix merges into file_system's own compile), a window up
    # to that close whose open or close saw a compiler hook or a package
    # process alive (or said neither), and a read Mix's alias runner did not
    # make keep the item; the same after the window does not.
    test "deferred code, a compiler hook, a live package process or another caller keeps the item",
         ctx do
      pkg_file = Path.join([ctx.proj, "deps", "pkg", "lib", "pkg.ex"])

      deferred = fn ts ->
        %{
          "ts" => ts,
          "channel" => "deferred",
          "mfa" => "timer:apply_after/4",
          "arg" => %{},
          "extent" => "frame",
          "first_kind" => "user",
          "user" => %{
            "module" => "Elixir.X",
            "function" => "f",
            "arity" => 0,
            "file" => pkg_file,
            "line" => 1
          }
        }
      end

      for ts <- [5, 15, nil] do
        extra = if ts, do: deferred.(ts), else: Map.delete(deferred.(5), "ts")
        v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ [extra], ctx.opts)
        assert %{compile_inputs: [@linux]} = v, inspect({ts, v.reason})
      end

      v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ [deferred.(25)], ctx.opts)
      assert %{status: :pass, compile_inputs: []} = v, inspect(v.reason)

      report = fs_report(ctx.proj, "pkg", fs_events(ctx.proj, 15), %{})

      ending =
        Map.merge(report.ending, %{
          "project_modules" => @fs_loads,
          "project_modules_over" => false,
          "foreign_loads" => [],
          "mix_state_table" => "same",
          "reloaded" => [],
          "reloaded_over" => false
        })

      judged = fn r ->
        Portability.judge(ctx.proj, "pkg", %{r | ending: ending}, ["file_system"], ctx.opts)
      end

      hook = %{"kind" => "compiler_option", "ts" => 5, "fun" => "insert", "hook" => true}

      for {lines, items} <- [
            {[hook], [@linux]},
            {[%{hook | "ts" => 15}], [@linux]},
            {[Map.delete(hook, "ts")], [@linux]},
            {[%{hook | "hook" => false}], []},
            {[%{hook | "ts" => 25}], []}
          ] do
        v = judged.(%{report | compiler_options: lines})
        assert %{status: :pass, compile_inputs: ^items} = v, inspect({lines, v.reason})
      end

      bad = [
        %{"compiler_hooks" => true, "package_processes" => 0},
        %{"compiler_hooks" => false, "package_processes" => 2},
        %{"package_processes" => 0},
        nil
      ]

      for side <- [:open, :close], facts <- bad do
        windows =
          Enum.map(report.windows, fn
            %{app: "file_system"} = w -> put_in(w, [:facts, side], facts)
            w -> w
          end)

        v = judged.(%{report | windows: windows})
        assert %{compile_inputs: [@linux]} = v, inspect({side, facts})
      end

      # "other"'s window comes after file_system's: its facts do not count.
      windows =
        Enum.map(report.windows, fn
          %{app: "other"} = w -> put_in(w, [:facts, :open, "compiler_hooks"], true)
          w -> w
        end)

      assert %{status: :pass, compile_inputs: []} = judged.(%{report | windows: windows})

      # Not Mix's alias runner right under file_system/1: a package's
      # compiler tracer, handler or timer called the alias fun (or the
      # tracer did not see it).
      for below <- [
            %{
              "module" => "Elixir.AaHook",
              "function" => "trace",
              "arity" => 2,
              "file" => "lib/aa_hook.ex",
              "line" => 3
            },
            %{
              "module" => "Elixir.Mix.Task",
              "function" => "run_task",
              "arity" => 5,
              "file" => "lib/mix/task.ex",
              "line" => 1
            },
            nil,
            :missing
          ] do
        events =
          Enum.map(fs_events(ctx.proj, 15), fn e ->
            if below == :missing, do: Map.delete(e, "below"), else: Map.put(e, "below", below)
          end)

        v = fs_judge(ctx.proj, "pkg", events, ctx.opts)
        assert %{compile_inputs: [@linux]} = v, inspect(below)
      end
    end

    # Round 5 (review R4-I1): a module defined twice up to file_system's
    # window close (whoever defined it again), or telemetry handlers attached
    # at a window open or close up to it, keep the item; a module defined
    # twice after it does not.
    test "a module defined twice or a telemetry handler up to file_system's window", ctx do
      report = fs_report(ctx.proj, "pkg", fs_events(ctx.proj, 15), %{})

      base = %{
        "project_modules" => @fs_loads,
        "project_modules_over" => false,
        "foreign_loads" => [],
        "mix_state_table" => "same",
        "reloaded" => [],
        "reloaded_over" => false
      }

      judged = fn r, extra ->
        r = %{r | ending: report.ending |> Map.merge(base) |> Map.merge(extra)}
        Portability.judge(ctx.proj, "pkg", r, ["file_system"], ctx.opts)
      end

      assert %{status: :pass, compile_inputs: []} = judged.(report, %{})

      for {extra, items} <- [
            {%{"reloaded" => [%{"module" => "Elixir.FileSystem", "second" => 15}]}, [@linux]},
            {%{"reloaded" => [%{"module" => "Elixir.FileSystem", "second" => 5}]}, [@linux]},
            {%{"reloaded" => [%{"module" => "Elixir.Other", "second" => nil}]}, [@linux]},
            {%{"reloaded_over" => true}, [@linux]},
            {%{"reloaded" => [%{"module" => "Elixir.FileSystem", "second" => 25}]}, []}
          ] do
        v = judged.(report, extra)
        assert %{status: :pass, compile_inputs: ^items} = v, inspect(extra)
      end

      windows =
        Enum.map(report.windows, fn
          %{app: "file_system"} = w -> put_in(w, [:facts, :close, "handlers"], 2)
          w -> w
        end)

      assert %{compile_inputs: [@linux]} = judged.(%{report | windows: windows}, %{})

      # A module of file_system's build first loaded before its window.
      for {early, items} <- [
            {[%{"module" => "Elixir.FileSystem", "first" => 5}], [@linux]},
            {:unknown, [@linux]},
            {[], []}
          ] do
        built = %{"file_system" => %{digest: "d", files: 1, error: nil, early: early}}
        v = judged.(%{report | built: built}, %{})
        assert %{status: :pass, compile_inputs: ^items} = v, inspect(early)
      end

      # The same module name in two closure apps' builds.
      [{mod, bin}] = Code.compile_string("defmodule NccS24Dup do\nend\n", "nofile")
      :code.purge(mod)
      :code.delete(mod)

      for app <- ["file_system", "other"] do
        ebin = Path.join([ctx.proj, "_build/host/lib", app, "ebin"])
        File.write!(Path.join(ebin, "Elixir.NccS24Dup.beam"), bin)
      end

      assert %{compile_inputs: [@linux]} = judged.(report, %{})
    end

    test "file_system's own build keeps its item with the name", ctx do
      v = fs_judge(ctx.proj, "file_system", fs_events(ctx.proj, 15), ctx.opts)
      assert %{status: :pass, compile_inputs: [@linux]} = v, inspect({v.reason, v.observations})
    end

    test "the tree after the compile must still be the tarball's", ctx do
      File.write!(Path.join([ctx.proj, "deps/file_system/priv/mac_listener"]), "Mach-O")
      v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15), ctx.opts)
      assert %{compile_inputs: [@linux]} = v, inspect({v.reason, v.observations["problems"]})
    end

    test "read A without B keeps the item; another reader keeps it too", ctx do
      [a, b] = fs_events(ctx.proj, 15)
      moved_b = put_in(b, ["user", "line"], 48)
      v = fs_judge(ctx.proj, "pkg", [a, moved_b], ctx.opts)
      assert %{status: :pass, compile_inputs: [@linux]} = v, inspect(v.reason)

      other = Path.join([ctx.proj, "deps", "other", "mix.exs"])

      third =
        for e <- fs_reads_for(other) do
          e
          |> Map.put("ts", 25)
          |> put_in(["user", "module"], "Elixir.Other.MixProject")
          |> put_in(["user", "function"], "project")
          |> put_in(["user", "arity"], 0)
        end

      third = [%{hd(third) | "first" => hd(third)["user"], "caller" => hd(third)["user"]}]
      v = fs_judge(ctx.proj, "pkg", fs_events(ctx.proj, 15) ++ third, ctx.opts)
      assert %{status: :pass, compile_inputs: [@linux]} = v, inspect(v.reason)
    end

    test "the same reads in a child VM are not dropped", ctx do
      child = %{
        start: Map.merge(@libs2, %{"app" => "file_system", "os_type" => ["unix", "linux"]}),
        sentinel?: true,
        compiles: [],
        problems: [],
        events: fs_events(ctx.proj, 15),
        libs: [Map.put(@libs2, "kind", "libs")]
      }

      v = fs_judge(ctx.proj, "pkg", [], ctx.opts, %{"file_system" => child})
      refute v.observations["trace_stats"]["reviewed_host_reads"] == ["file_system"]
      refute match?(%{status: :pass, compile_inputs: []}, v)
    end
  end
end
