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

  defp reviewed, do: ReviewedHostReads.reviewed_apps(locked(), verified())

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
    test "lists every oban release from 2.15.4 to 2.22.1 but 2.16.0, each by its outer checksum" do
      releases = ReviewedHostReads.releases("oban")
      assert Enum.map(releases, & &1.version) == @versions

      for %{checksum: sum} <- releases, do: assert(sum =~ ~r/\A[0-9a-f]{64}\z/)
      assert length(Enum.uniq_by(releases, & &1.checksum)) == length(@versions)
      assert Map.keys(ReviewedHostReads.reviewed()) == ["oban"]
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

  describe "reviewed?/3" do
    test "holds for each of the four reads in oban's own window" do
      for event <- reads(), do: assert(ReviewedHostReads.reviewed?("oban", event, reviewed()))
    end

    test "holds in no other window, and for no unreviewed release" do
      for event <- reads() do
        refute ReviewedHostReads.reviewed?("pkg", event, reviewed())
        refute ReviewedHostReads.reviewed?(:outside, event, reviewed())
        refute ReviewedHostReads.reviewed?("oban", event, %{})
      end
    end

    test "holds only at the release's own lines" do
      # 2.17.0's lines on a 2.22.1 lock, and 2.22.1's lines swapped.
      for event <- reads(164, 173) ++ reads(194, 185),
          do: refute(ReviewedHostReads.reviewed?("oban", event, reviewed()))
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
        # A stack the tracer did not see whole.
        %{host | "extent" => "truncated"},
        %{env | "first_kind" => "toolchain"},
        Map.delete(config, "caller"),
        Map.delete(port, "user")
      ]

      for event <- changed,
          do: refute(ReviewedHostReads.reviewed?("oban", event, reviewed()), inspect(event))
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

    defp window(app, open, close),
      do: %{
        app: app,
        open: open,
        close: close,
        depth_ok: true,
        integrity_ok: true,
        delivered: true,
        libs: @libs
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
              "delivered" => true
            },
            @libs
          )
      }
    end

    defp at(events, ts), do: Enum.map(events, &Map.put(&1, "ts", ts))

    defp judge(proj, events, opts \\ []) do
      opts =
        Keyword.merge(
          [
            built_check: false,
            releases: locked(),
            hex_home: Path.join(Path.dirname(proj), "hex"),
            trees: verified()
          ],
          opts
        )

      Portability.judge(proj, "pkg", report(proj, events), [], opts)
    end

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
end
