defmodule NccWorker.Portability.ConfigReadsTest do
  use ExUnit.Case, async: true

  alias NccWorker.Portability.{ConfigReads, Context}

  @elixir "1.19.5"

  # Every owner's dependency tree, as `ConfigReads.trees/1` gives it.
  @trees %{
    "pkg" => ["dep", "fx", "phoenix_live_view", "pkg"],
    "dep" => ["dep", "phoenix_live_view"]
  }

  defp read(app, key, opts \\ []) do
    %{
      "mfa" => Keyword.get(opts, :mfa, "application:get_env/2"),
      "arg" => %{
        "app" => app,
        "key" => key,
        "app_name" => app,
        "key_name" => key,
        "atoms" => Keyword.get(opts, :atoms, true)
      },
      "module" => "Elixir.Pkg",
      "file" => "lib/pkg.ex",
      "line" => 3,
      "first" => Keyword.get(opts, :first, "Elixir.Pkg"),
      "first_kind" => Keyword.get(opts, :kind, "user"),
      "extent" => "frame",
      "returned" => Keyword.get(opts, :returned)
    }
  end

  defp obs(owner, item), do: {owner, {:observe, "config_reads", item}}
  defp snap(entries, truncated \\ false), do: %{entries: entries, truncated: truncated}

  defp enc(term),
    do: term |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)

  defp keys(result), do: Enum.map(result.items, &{&1.app, &1.path})
  defp judge(decided, snapshot), do: ConfigReads.judge(decided, @elixir, snapshot, @trees, %{})

  test "the closure's reads are recorded once, valued from the snapshot, :error when unset" do
    decided = [
      obs("pkg", read("fx", "k")),
      obs("dep", read("phoenix_live_view", "root_tag_attribute")),
      obs("pkg", read("fx", "k")),
      {"pkg", :ignore}
    ]

    result = judge(decided, snap(%{{"fx", "k"} => enc({:ok, 42})}))

    assert %{refusals: [], problems: [], unreviewed: []} = result

    assert result.items == [
             %{app: "fx", path: ["k"], value: enc({:ok, 42})},
             %{app: "phoenix_live_view", path: ["root_tag_attribute"], value: enc(:error)}
           ]

    assert ConfigReads.unset() == enc(:error)
  end

  test "a key the snapshot holds records its value, whoever reads it" do
    decided = [obs(:outside, read("other", "k")), obs("dep", read("fx", "k"))]
    entries = %{{"other", "k"} => enc({:ok, :set}), {"fx", "k"} => enc({:ok, 1})}

    assert %{problems: [], items: items} = judge(decided, snap(entries))

    assert items == [
             %{app: "fx", path: ["k"], value: enc({:ok, 1})},
             %{app: "other", path: ["k"], value: enc({:ok, :set})}
           ]
  end

  # The two-dependency closure that shows the compile-order dependence: `a`
  # sets `k` in its .app env, `r` reads `Application.get_env(:a, :k)` at
  # compile time. Mix loads a dependency's .app once it has compiled it, so
  # `r` sees the default when `a` is in its tree (always compiled first) and
  # otherwise only when the consumer's dependency graph happens to compile
  # `a` first.
  describe "a read of a key the project leaves unset" do
    defp ctx(r_children) do
      dep = %{dest: nil, build: nil, manager: "mix", native?: false, hex_files: nil}

      %Context{
        deps: %{
          "a" => Map.put(dep, :children, []),
          "r" => Map.put(dep, :children, r_children)
        }
      }
    end

    test "is unset when the app is in the reader's dependency tree" do
      trees = ConfigReads.trees(ctx(["a"]))
      assert trees == %{"a" => ["a"], "r" => ["a", "r"]}

      result = ConfigReads.judge([obs("r", read("a", "k"))], @elixir, snap(%{}), trees, %{})
      assert %{problems: [], items: [%{app: "a", path: ["k"], value: value}]} = result
      assert value == ConfigReads.unset()
    end

    test "is unset when the reader reads its own app" do
      trees = ConfigReads.trees(ctx([]))
      result = ConfigReads.judge([obs("r", read("r", "k"))], @elixir, snap(%{}), trees, %{})
      assert %{problems: [], items: [%{app: "r", value: value}]} = result
      assert value == ConfigReads.unset()
    end

    test "outside the reader's tree, a read becomes a config_order item" do
      decided = [obs("r", read("a", "k", returned: enc({:ok, 1})))]
      defaults = fn "a", "k" -> enc({:ok, 1}) end
      trees = ConfigReads.trees(ctx([]))

      assert %{items: [], problems: [], inputs: [item]} =
               ConfigReads.judge(decided, @elixir, snap(%{}), trees, %{}, defaults)

      assert item == %{
               "kind" => "config_order",
               "app" => "a",
               "path" => ["k"],
               "reader" => "r",
               "default" => enc({:ok, 1}),
               "seen" => enc({:ok, 1})
             }
    end

    test "seen is the reader's agreed capture; get_env/3's default always stands for unset" do
      trees = ConfigReads.trees(ctx([]))

      for {returns, default, seen} <- [
            {[enc(:error)], enc({:ok, 1}), enc(:error)},
            {[enc({:ok, 1}), enc({:ok, 2})], enc({:ok, 1}), "unrecordable"},
            {[nil], enc(:error), "unrecordable"},
            {["unrecordable"], enc(:error), "unrecordable"},
            {["default"], enc(:error), enc(:error)},
            {["default"], enc({:ok, 1}), enc(:error)},
            {["default"], "unrecordable", enc(:error)}
          ] do
        decided = for r <- returns, do: obs("r", read("a", "k", returned: r))

        assert %{inputs: [%{"default" => ^default, "seen" => ^seen}]} =
                 ConfigReads.judge(decided, @elixir, snap(%{}), trees, %{}, fn _, _ ->
                   default
                 end),
               inspect(returns)
      end
    end

    test "one item per ordered reader, each with its own captures; no defaults is unrecordable" do
      decided = [
        obs("r1", read("a", "k", returned: enc({:ok, 1}))),
        obs("r2", read("a", "k", returned: enc(:error)))
      ]

      trees = ConfigReads.trees(ctx([]))

      assert %{items: [], inputs: [i1, i2]} =
               ConfigReads.judge(decided, @elixir, snap(%{}), trees, %{})

      assert {i1["reader"], i1["seen"], i1["default"]} == {"r1", enc({:ok, 1}), "unrecordable"}
      assert {i2["reader"], i2["seen"]} == {"r2", enc(:error)}
    end

    # The shared compile_inputs cap leaves 96 config_order items.
    test "more than 96 config_order items record config_unrecorded instead" do
      trees = ConfigReads.trees(ctx([]))
      orders = fn n -> for i <- 1..n, do: obs("r#{i}", read("a", "k", returned: enc(:error))) end

      assert %{inputs: inputs} = ConfigReads.judge(orders.(96), @elixir, snap(%{}), trees, %{})
      assert length(inputs) == 96
      assert Enum.all?(inputs, &(&1["kind"] == "config_order"))

      assert %{items: [], inputs: [%{"kind" => "config_unrecorded"}]} =
               ConfigReads.judge(orders.(97), @elixir, snap(%{}), trees, %{})
    end

    # An atom name no compile_inputs item may carry (empty, with `=` or NUL,
    # over 256 bytes: `Compatibility.CompileInputs.name?/1`) would make the
    # portal reject the whole list, and the build would publish as plain.
    test "a config_order item with a name it cannot carry is config_unrecorded" do
      trees = ConfigReads.trees(ctx([]))
      long = String.duplicate("é", 200)

      for {app, key} <- [{"a=b", "k"}, {"", "k"}, {long, "k"}, {"a", "k=v"}, {"a", ""}] do
        decided = [
          obs("r", read(app, key, returned: enc(:error))),
          obs("q", read(app, key, returned: enc(:error))),
          obs(:outside, read("fx", "k"))
        ]

        assert %{inputs: [%{"kind" => "config_unrecorded"}]} =
                 ConfigReads.judge(decided, @elixir, snap(%{}), trees, %{}),
               inspect({app, key})
      end
    end

    test "outside every window there is no reader to order: config_unrecorded" do
      assert %{items: [], problems: [], inputs: [%{"kind" => "config_unrecorded"}]} =
               judge([obs(:outside, read("fx", "k"))], snap(%{}))
    end

    test "a reader in the tree keeps the unset item, one outside it gets a config_order item" do
      trees = ConfigReads.trees(ctx(["a"]))
      decided = [obs("r", read("a", "k")), obs("q", read("a", "k", returned: enc(:error)))]

      assert %{items: [%{app: "a", path: ["k"], value: value}], problems: [], inputs: [item]} =
               ConfigReads.judge(decided, @elixir, snap(%{}), trees, %{})

      assert value == ConfigReads.unset()
      assert %{"kind" => "config_order", "reader" => "q", "seen" => seen} = item
      assert seen == enc(:error)
    end

    test "is unset for an application Mix loads before every compile" do
      decided =
        for app <- ~w(elixir mix ex_unit iex logger),
            owner <- [:outside, "dep"],
            do: obs(owner, read(app, "unset_key"))

      result = judge(decided, snap(%{}))
      assert result.problems == []
      assert length(result.items) == 5
      assert Enum.all?(result.items, &(&1.value == ConfigReads.unset()))
    end
  end

  # Hex's config is the builder's: its API and mirror URLs, repos, proxies
  # and keys. A beam that depends on it is not portable, and its value must
  # never reach a public manifest, set or not.
  test "a read of Hex's config cannot be judged, from any frame" do
    entries = %{
      {"hex", "api_url"} => enc({:ok, "https://hex.example.invalid/api"}),
      {"hex", "mirror_url"} => enc({:ok, "https://mirror.example.invalid"})
    }

    for key <- ~w(api_url mirror_url repos http_proxy),
        {kind, first} <- [{"user", "Elixir.Pkg"}, {"toolchain", "Elixir.Mix.Project"}],
        owner <- [:outside, "pkg", "dep"] do
      result = judge([obs(owner, read("hex", key, kind: kind, first: first))], snap(entries))

      assert %{items: [], refusals: [], problems: [problem]} = result
      assert problem == "builder config read: hex #{key}"
      refute inspect(result) =~ "example.invalid"
    end

    # The rest of the closure's reads are judged as before, and only Hex's
    # hold the build back.
    decided = [obs("pkg", read("fx", "k")), obs("pkg", read("hex", "api_url"))]
    result = judge(decided, snap(Map.put(entries, {"fx", "k"}, enc({:ok, 1}))))
    assert keys(result) == [{"fx", ["k"]}]
    assert result.problems == ["builder config read: hex api_url"]
  end

  test "toolchain reads: reviewed ones recorded or dropped, any other one cannot be judged" do
    decided = [
      obs(
        "pkg",
        read("logger", "compile_time_purge_matching", kind: "toolchain", first: "Elixir.Logger")
      ),
      obs(
        "pkg",
        read("logger", "compile_time_purge_level", kind: "toolchain", first: "Elixir.Logger")
      ),
      obs(
        "pkg",
        read("elixir", "ansi_enabled", kind: "toolchain", first: "Elixir.Mix.Shell.IO")
      )
    ]

    result = judge(decided, snap(%{}))

    assert keys(result) == [
             {"logger", ["compile_time_purge_level"]},
             {"logger", ["compile_time_purge_matching"]}
           ]

    assert %{problems: [], unreviewed: [], dropped: 1} = result

    unknown = [
      obs(
        "dep",
        read("mix", "unknown_key",
          kind: "toolchain",
          first: "Elixir.Mix.Project",
          returned: enc({:ok, "builder"})
        )
      )
    ]

    assert %{items: [], problems: [problem], unreviewed: [flagged]} = judge(unknown, snap(%{}))
    assert problem == "unreviewed toolchain config read: mix unknown_key from Elixir.Mix.Project"
    assert %{"owner" => "dep", "arg" => %{"key_name" => "unknown_key"}} = flagged
    # The list is published for review: never with the value the read returned.
    refute Map.has_key?(flagged, "returned")
  end

  test "Mix's shell's and Logger's handler's :elixir ansi_enabled is never recorded, set or not" do
    decided =
      for first <- ["Elixir.Mix.Shell.IO", "logger_h_common"],
          do: obs("pkg", read("elixir", "ansi_enabled", kind: "toolchain", first: first))

    entries = %{{"elixir", "ansi_enabled"} => enc({:ok, true})}

    assert %{items: [], problems: [], dropped: 2} = judge(decided, snap(entries))
  end

  # DateTime's functions take the time zone database the key names as the
  # default of their last argument, and `dbg/2` expands through the callback
  # the key names: both values can change what a compile produces, so each
  # is a match condition, valued from the snapshot like any other key.
  # Elixir's own .app sets both, so a VM that loaded :elixir always holds
  # them, and a client's lookup compares the same {:ok, value}.
  test "Elixir's :time_zone_database and :dbg_callback are recorded, from any frame" do
    reads = [
      {"Elixir.DateTime", "time_zone_database"},
      {"Elixir.Kernel", "dbg_callback"}
    ]

    for elixir <- ["1.19.5", "1.20.4"], {_first, key} <- reads do
      reviewed = ConfigReads.reviewed(elixir)
      assert {"elixir", key} in reviewed.record, "#{elixir} #{key}"
      refute Enum.any?(reviewed.drop ++ reviewed.refuse, &match?({_, "elixir", ^key}, &1))
    end

    defaults = %{
      {"elixir", "time_zone_database"} => enc({:ok, Calendar.UTCOnlyTimeZoneDatabase}),
      {"elixir", "dbg_callback"} => enc({:ok, {Macro, :dbg, []}})
    }

    configured = %{
      {"elixir", "time_zone_database"} => enc({:ok, Tz.TimeZoneDatabase}),
      {"elixir", "dbg_callback"} => enc({:ok, {IEx.Pry, :dbg, []}})
    }

    for elixir <- ["1.19.5", "1.20.4"],
        entries <- [defaults, configured],
        owner <- ["pkg", "dep", :outside],
        first <- [
          "Elixir.DateTime",
          "Elixir.Kernel",
          "Elixir.Mix.Compilers.Elixir",
          "Elixir.Calendar",
          "Elixir.Pkg"
        ] do
      decided =
        for {_first, key} <- reads,
            do: obs(owner, read("elixir", key, kind: "toolchain", first: first))

      result = ConfigReads.judge(decided, elixir, snap(entries), @trees, %{})

      assert %{problems: [], unreviewed: [], refusals: [], dropped: 0, inputs: []} = result

      assert result.items == [
               %{
                 app: "elixir",
                 path: ["dbg_callback"],
                 value: entries[{"elixir", "dbg_callback"}]
               },
               %{
                 app: "elixir",
                 path: ["time_zone_database"],
                 value: entries[{"elixir", "time_zone_database"}]
               }
             ]
    end

    # Package code reading either key itself records it, as before.
    for {_first, key} <- reads do
      assert keys(judge([obs("pkg", read("elixir", key))], snap(defaults))) ==
               [{"elixir", [key]}]
    end

    # A snapshot cut short before the key records config_unrecorded, never
    # an item a client could match.
    decided = [obs("pkg", read("elixir", "time_zone_database", kind: "toolchain"))]

    assert %{items: [], problems: [], inputs: [%{"kind" => "config_unrecorded"}]} =
             judge(decided, snap(%{}, true))
  end

  # rebar3 runs in a child VM the tracer follows, from Mix's own rebar3
  # escript: its logger state and cf's colour flag only shape its console
  # output. Each is dropped from the one frame that reads it.
  test "rebar3's own log state and colour flag reads are dropped, from those frames only" do
    reads = [{"rebar_log", "rebar", "log"}, {"cf", "cf", "colour_term"}]

    for elixir <- ["1.19.5", "1.20.4"],
        read <- reads,
        do: assert(read in ConfigReads.reviewed(elixir).drop)

    decided =
      for {first, app, key} <- reads,
          do: obs("dep", read(app, key, kind: "toolchain", first: first))

    nested = %{"dep" => ["Code.with_diagnostics/2"]}

    assert %{items: [], problems: [], unreviewed: [], refusals: [], dropped: 2} =
             ConfigReads.judge(decided, "1.19.5", snap(%{}), @trees, nested)

    # Another rebar3 key, or the same key from another frame, stays unreviewed.
    for {first, app, key} <- [
          {"rebar_log", "rebar", "log_level"},
          {"rebar_log", "rebar", "color_intensity"},
          {"rebar3", "rebar", "log"},
          {"ec_cmd_log", "cf", "colour_term"}
        ] do
      decided = [obs("dep", read(app, key, kind: "toolchain", first: first))]

      assert %{items: [], dropped: 0, problems: [problem]} = judge(decided, snap(%{}))
      assert problem == "unreviewed toolchain config read: #{app} #{key} from #{first}"
    end

    # Package code reading either key itself records it, and the tracer
    # classifies both frames afresh on every event.
    set = snap(%{{"cf", "colour_term"} => enc({:ok, true})})
    assert keys(judge([obs("dep", read("cf", "colour_term"))], set)) == [{"cf", ["colour_term"]}]

    for {first, _app, _key} <- reads,
        do: assert(String.to_atom(first) in :ncc_tracer_stack.uncached(), first)
  end

  # The type checker's coloured text only reaches its diagnostics, which go
  # to Mix unless package code compiled something itself, or captured
  # diagnostics, in the same window: then the text can reach the package.
  describe "the type checker's :elixir ansi_enabled read" do
    defp types_obs(owner),
      do:
        obs(
          owner,
          read("elixir", "ansi_enabled", kind: "toolchain", first: "Elixir.Module.Types.Apply")
        )

    test "is dropped in a window where package code compiled nothing itself" do
      entries = %{{"elixir", "ansi_enabled"} => enc({:ok, true})}
      nested = %{"other" => ["Code.compile_string/2"]}

      assert %{items: [], problems: [], unreviewed: [], dropped: 1} =
               ConfigReads.judge([types_obs("pkg")], "1.20.4", snap(entries), @trees, nested)
    end

    test "cannot be judged in a window with a nested compile or a diagnostics capture" do
      nested = %{"pkg" => ["Code.with_diagnostics/2"]}

      assert %{items: [], dropped: 0, unreviewed: [], problems: [problem]} =
               ConfigReads.judge([types_obs("pkg")], "1.20.4", snap(%{}), @trees, nested)

      assert problem ==
               "toolchain config read in a window with a nested compile (Code.with_diagnostics/2):" <>
                 " elixir ansi_enabled from Elixir.Module.Types.Apply"
    end

    # postgrex 0.14-0.15's top-level `Postgrex.Types.define/3` (judge
    # revision 31): `Module.create/3` is `defmodule` as a function, and its
    # checker reports to the compile around it, not to its caller.
    test "is dropped in a window whose every mark is Module.create/3" do
      for owner <- ["pkg", :outside] do
        nested = %{owner => ["Module.create/3"]}

        assert %{items: [], problems: [], unreviewed: [], refusals: [], dropped: 1} =
                 ConfigReads.judge([types_obs(owner)], "1.20.4", snap(%{}), @trees, nested)

        assert %{problems: [], dropped: 1} =
                 ConfigReads.judge([types_obs(owner)], "1.19.5", snap(%{}), @trees, nested)
      end
    end

    # Any other mark can hand the warning back: the read cannot be judged,
    # whichever mark comes first, and the reason names the one that holds it.
    test "cannot be judged when Module.create/3 shares its window with any other mark" do
      others = [
        "Code.with_diagnostics/2",
        "Code.with_diagnostics/1",
        "Code.eval_string/3",
        "Code.eval_quoted/3",
        "Code.compile_string/2",
        "Code.require_file/2",
        "Code.load_file/2",
        "Kernel.ParallelCompiler.compile/2",
        "Mix.Task.run/2",
        "Mix.Task.rerun/2",
        "Mix.ProjectStack.prepend_after_compiler/2",
        "Module.ParallelChecker.verify/1",
        "elixir_compiler:string/3"
      ]

      for other <- others,
          marks <- [[other], ["Module.create/3", other], [other, "Module.create/3"]] do
        nested = %{"pkg" => marks}

        assert %{items: [], dropped: 0, unreviewed: [], problems: [problem]} =
                 ConfigReads.judge([types_obs("pkg")], "1.20.4", snap(%{}), @trees, nested)

        assert problem ==
                 "toolchain config read in a window with a nested compile (#{other}):" <>
                   " elixir ansi_enabled from Elixir.Module.Types.Apply",
               inspect(marks)
      end
    end

    # The allowance is the type checker's own: it formats its warnings in
    # the checker process, which reports to the compile around the caller.
    # Another diagnostic drop (text formatted in the caller's process, as
    # the Erlang compiler's inline warnings are) has no silent mark.
    test "only the type checker's drop keeps its allowance in a Module.create/3 window" do
      types = {"Elixir.Module.Types.Apply", "elixir", "ansi_enabled"}
      other = {"elixir_errors", "elixir", "ansi_enabled"}

      assert ConfigReads.window_drop(types, ["Module.create/3"]) == :drop
      assert ConfigReads.window_drop(other, []) == :drop

      assert ConfigReads.window_drop(other, ["Module.create/3"]) ==
               {:unjudged,
                "toolchain config read in a window with a nested compile (Module.create/3): " <>
                  "elixir ansi_enabled from elixir_errors"}

      assert {:unjudged, _} =
               ConfigReads.window_drop(types, ["Module.create/3", "Code.eval_string/3"])
    end

    test "a Module.create/3 mark in another window changes nothing here" do
      nested = %{"other" => ["Module.create/3"], "pkg" => ["Code.eval_string/3"]}

      assert %{dropped: 0, problems: [_]} =
               ConfigReads.judge([types_obs("pkg")], "1.20.4", snap(%{}), @trees, nested)
    end

    test "a mark outside every window counts for reads outside every window" do
      nested = %{outside: ["Kernel.ParallelCompiler.compile/2"]}

      assert %{dropped: 0, problems: [_]} =
               ConfigReads.judge([types_obs(:outside)], "1.20.4", snap(%{}), @trees, nested)
    end

    test "the other output-only drops do not depend on the window" do
      decided =
        for first <- ["Elixir.Mix.Shell.IO", "logger_h_common", "elixir_errors"],
            do: obs("pkg", read("elixir", "ansi_enabled", kind: "toolchain", first: first))

      nested = %{"pkg" => ["Code.with_diagnostics/2"]}

      assert %{problems: [], dropped: 3} =
               ConfigReads.judge(decided, "1.20.4", snap(%{}), @trees, nested)
    end

    # Why a `Module.create/3` mark keeps the drop, on the Elixir running the
    # tests wherever the drop is reviewed: inside a compile it returns the
    # new module and its body's result, no diagnostics, and the type
    # checker's warning on the new module goes to the
    # `Kernel.ParallelCompiler` around it (the checker the calling process
    # names is the compiler's own process, here the test's), which returns
    # it to its caller, Mix in a real build, with the compile's warnings.
    # When `Module.create/3` returns, the caller's mailbox is empty and
    # nothing is collected for a `Code.with_diagnostics/2` around it; the
    # checker reports only at the end of the compile, after the calling
    # process is gone, so the real pins are the checker owner and
    # `runtime_warnings`. An Elixir that changes the return value, the
    # owner or where the warning goes fails here. It runs on the Elixir the
    # suite runs on: CI runs 1.20 only, so 1.19 is pinned by a run on 1.19.
    @tag :tmp_dir
    @tag skip: is_nil(ConfigReads.reviewed(System.version())) && "no reviewed toolchain reads"
    test "Module.create/3 in a compile hands its checker warning to the compiler, not its caller",
         %{tmp_dir: dir} do
      module = NccWorker.Portability.ConfigReadsTest.Created
      file = Path.join(dir, "created.ex")

      File.write!(file, """
      created =
        Module.create(
          #{inspect(module)},
          quote do
            def f, do: Integer.to_string(:not_an_integer)
          end,
          Macro.Env.location(__ENV__)
        )

      {checker_owner, _cache} = Process.get(:elixir_checker_info)
      {:messages, messages} = Process.info(self(), :messages)
      diagnostics = Process.get(:elixir_code_diagnostics)
      send(:erlang.list_to_pid(#{inspect(:erlang.pid_to_list(self()))}), {:created, created, self(), checker_owner, messages, diagnostics})
      """)

      on_exit(fn ->
        :code.purge(module)
        :code.delete(module)
      end)

      {result, stderr} =
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Kernel.ParallelCompiler.compile([file], return_diagnostics: true)
        end)

      assert {:ok, [^module], %{runtime_warnings: runtime}} = result
      assert_received {:created, created, caller, checker_owner, messages, diagnostics}
      assert {:module, ^module, binary, {:f, 0}} = created
      assert is_binary(binary)
      assert checker_owner == self()
      refute caller == self()

      # Nothing reached the caller: no message, and nothing where
      # `Code.with_diagnostics/2` collects (`:elixir_code_diagnostics`).
      assert messages == []
      assert diagnostics == nil

      assert [warning] = for(w <- runtime, w.message =~ "Integer.to_string", do: w)
      assert warning.file == file
      assert warning.severity == :warning
      assert stderr =~ "Integer.to_string"
    end
  end

  # IO.ANSI.format/1,2, format_fragment/1,2 and Logger.Formatter.format/2
  # bake escape codes, or none, by the same key: only the reads made for
  # Mix's shell and Logger's handler are reviewed as dropped, each matched
  # on that first frame only.
  test "another toolchain frame's :elixir ansi_enabled read cannot be judged" do
    for first <- ["Elixir.IO.ANSI", "Elixir.IO", "Elixir.Logger.Formatter", "logger_std_h"] do
      decided = [obs("pkg", read("elixir", "ansi_enabled", kind: "toolchain", first: first))]

      assert %{items: [], dropped: 0, problems: [problem]} = judge(decided, snap(%{}))
      assert problem == "unreviewed toolchain config read: elixir ansi_enabled from #{first}"
    end
  end

  # OTP's certificate store, TLS version table and socket options read
  # their own application env only on the way to the host's CA store, its
  # crypto library or the network: the compile reached the host.
  test "OTP's certificate, TLS and socket config reads refuse, from those frames only" do
    reads = [
      {"pubkey_os_cacerts", "public_key", "cacerts_path"},
      {"tls_record", "ssl", "protocol_version"},
      {"dtls_record", "ssl", "dtls_protocol_version"},
      {"inet", "kernel", "inet_default_connect_options"},
      {"inet", "kernel", "inet_default_udp_options"}
    ]

    for elixir <- ["1.19.5", "1.20.4"],
        do: assert(Enum.sort(ConfigReads.reviewed(elixir).refuse) == Enum.sort(reads))

    for {first, app, key} <- reads do
      decided = [obs("dep", read(app, key, kind: "toolchain", first: first))]

      assert %{items: [], problems: [], unreviewed: [], refusals: [{"dep", {:refuse, why}}]} =
               judge(decided, snap(%{}))

      assert why ==
               "compile-time host read: application:get_env/2 (#{app}) #{key} " <>
                 "is read by OTP's certificate, TLS or socket code (#{first}): " <>
                 "the compile reached the host's CA store, crypto or network in Pkg (lib/pkg.ex:3)"

      # A host read, even one surfaced through config_reads, is R1 and
      # withdraws an earlier `pure_elixir` publication.
      assert Compatibility.Portability.withdraws?(why)

      # Package code reading the same key itself records it, and another
      # toolchain frame's read stays unreviewed.
      set = snap(%{{app, key} => enc({:ok, 1})})
      assert keys(judge([obs("dep", read(app, key))], set)) == [{app, [key]}]

      other = [obs("dep", read(app, key, kind: "toolchain", first: "ssl_config"))]
      assert %{refusals: [], problems: [_]} = judge(other, snap(%{}))
    end
  end

  test "a read reached through glue, or with no first frame, is the package's own" do
    decided = [
      obs("pkg", read("elixir", "ansi_enabled", kind: "glue", first: "Elixir.Enum")),
      obs("pkg", read("fx", "y", kind: "none"))
    ]

    assert keys(judge(decided, snap(%{}))) == [{"elixir", ["ansi_enabled"]}, {"fx", ["y"]}]
  end

  test "a toolchain read on a toolchain with no reviewed lists cannot be judged" do
    decided = [
      obs(
        "pkg",
        read("logger", "compile_time_purge_level", kind: "toolchain", first: "Elixir.Logger")
      )
    ]

    assert %{items: [], problems: ["no reviewed config reads for Elixir 1.99"]} =
             ConfigReads.judge(decided, "1.99.0", snap(%{}), @trees, %{})

    assert ConfigReads.reviewed("1.99.0") == nil
    assert ConfigReads.reviewed(nil) == nil

    output = [
      {"Elixir.Mix.Shell.IO", "elixir", "ansi_enabled"},
      {"logger_h_common", "elixir", "ansi_enabled"},
      {"elixir_errors", "elixir", "ansi_enabled"},
      {"Elixir.Module.Types.Apply", "elixir", "ansi_enabled"},
      {"rebar_log", "rebar", "log"},
      {"cf", "cf", "colour_term"}
    ]

    record = [
      {"logger", "always_evaluate_messages"},
      {"logger", "compile_time_application"},
      {"logger", "compile_time_purge_level"},
      {"logger", "compile_time_purge_matching"},
      {"elixir", "time_zone_database"},
      {"elixir", "dbg_callback"}
    ]

    for {elixir, drop} <- [{"1.19.5", output}, {"1.20.4", output}] do
      assert %{record: ^record, drop: ^drop} = ConfigReads.reviewed(elixir)
    end
  end

  test "get_all_env refuses from package code outside its tree, cannot be judged from the toolchain's; get_env/1 is ignored" do
    all = fn kind ->
      %{
        read("phoenix", nil, kind: kind, mfa: "application:get_all_env/1")
        | "arg" => %{"app" => "phoenix", "app_name" => "phoenix", "all" => true}
      }
    end

    assert %{refusals: [{"pkg", {:refuse, reason}}], items: []} =
             judge([obs("pkg", all.("user"))], snap(%{}))

    assert reason ==
             "compile-time config read: application:get_all_env/1 (phoenix) has no key to match on" <>
               " in Pkg (lib/pkg.ex:3)"

    assert %{refusals: [], items: [], unreviewed: [_], problems: [problem]} =
             judge([obs("pkg", all.("toolchain"))], snap(%{}))

    assert problem ==
             "unreviewed toolchain config read: application:get_all_env/1 (phoenix) from Elixir.Pkg"

    one = %{
      read(nil, "k", mfa: "application:get_env/1")
      | "arg" => %{"app" => nil, "key_name" => "k", "atoms" => false}
    }

    assert %{items: [], refusals: []} = judge([obs("pkg", one)], snap(%{}))
  end

  describe "a read of an application's whole env (get_all_env/1)" do
    defp all(app, opts \\ []) do
      %{
        read(app, nil, Keyword.put(opts, :mfa, "application:get_all_env/1"))
        | "arg" => %{"app" => app, "app_name" => app, "all" => true}
      }
    end

    defp config_all(app, entries),
      do: %{"kind" => "config_all", "app" => app, "entries" => entries}

    test "of the reader's own app, one in its tree or one Mix preloads, is one input" do
      decided = [
        obs("pkg", all("pkg")),
        obs("pkg", all("dep")),
        obs("dep", all("dep")),
        obs("pkg", all("logger"))
      ]

      entries = %{
        {"dep", "b"} => enc({:ok, 2}),
        {"dep", "a"} => enc({:ok, 1}),
        {"logger", "level"} => enc({:ok, :info}),
        {"other", "x"} => enc({:ok, :x})
      }

      result = judge(decided, snap(entries))
      assert %{refusals: [], problems: [], items: [], unreviewed: []} = result

      assert result.inputs == [
               config_all("dep", [
                 %{"key" => "a", "value" => enc({:ok, 1})},
                 %{"key" => "b", "value" => enc({:ok, 2})}
               ]),
               config_all("logger", [%{"key" => "level", "value" => enc({:ok, :info})}]),
               config_all("pkg", [])
             ]

      assert {:ok, _} = Compatibility.CompileInputs.validate(result.inputs)
    end

    test "keeps the keyed reads of the same app as items" do
      decided = [obs("pkg", all("pkg")), obs("pkg", read("pkg", "k"))]
      result = judge(decided, snap(%{{"pkg", "k"} => enc({:ok, 1})}))

      assert result.items == [%{app: "pkg", path: ["k"], value: enc({:ok, 1})}]

      assert result.inputs == [
               config_all("pkg", [%{"key" => "k", "value" => enc({:ok, 1})}])
             ]
    end

    test "an oversize value matches nothing; a truncated snapshot or too many keys records none" do
      oversize = judge([obs("pkg", all("pkg"))], snap(%{{"pkg", "big"} => :oversize}))

      assert oversize.inputs == [
               config_all("pkg", [%{"key" => "big", "value" => "unrecordable"}])
             ]

      truncated = judge([obs("pkg", all("pkg"))], snap(%{}, true))
      assert truncated.inputs == [%{"kind" => "config_unrecorded"}]
      assert truncated.refusals == []

      many = Map.new(1..129, &{{"pkg", "k#{1000 + &1}"}, enc({:ok, &1})})

      assert judge([obs("pkg", all("pkg"))], snap(many)).inputs == [
               %{"kind" => "config_unrecorded"}
             ]
    end

    test "without a snapshot cannot be judged" do
      assert %{problems: ["no config snapshot"], inputs: []} =
               judge([obs("pkg", all("pkg"))], nil)
    end

    test "of an app outside the reader's tree, or outside every window, still refuses" do
      for {owner, app} <- [{"dep", "pkg"}, {:outside, "pkg"}, {"pkg", "phoenix"}] do
        result = judge([obs(owner, all(app))], snap(%{}))
        assert [{^owner, {:refuse, reason}}] = result.refusals
        assert reason =~ "application:get_all_env/1 (#{app}) has no key to match on"
        assert result.inputs == []
      end
    end

    test "a reader out of its tree refuses that reader alone" do
      result = judge([obs("pkg", all("dep")), obs("dep", all("pkg"))], snap(%{}))
      assert [{"dep", {:refuse, _}}] = result.refusals
      assert result.inputs == [config_all("dep", [])]
    end

    test "of a non-atom application refuses" do
      item = %{all("fx") | "arg" => %{"app" => "fx", "app_name" => nil, "all" => true}}

      assert %{refusals: [{"pkg", {:refuse, _}}], inputs: []} =
               judge([obs("pkg", item)], snap(%{}))
    end
  end

  test "a non-atom application or key refuses" do
    assert %{refusals: [{"pkg", {:refuse, "compile-time config read: " <> _}}]} =
             judge([obs("pkg", read("fx", "k", atoms: false))], snap(%{}))
  end

  test "values the snapshot cannot give are recorded, never a problem" do
    decided = [obs("pkg", read("fx", "k"))]

    assert %{items: [], problems: ["no config snapshot"]} = judge(decided, nil)
    assert %{problems: ["no config snapshot"]} = judge(decided, :error)

    assert %{items: [], problems: [], inputs: [%{"kind" => "config_unrecorded"}]} =
             judge(decided, snap(%{}, true))

    assert %{items: [%{value: "unrecordable"}], problems: [], inputs: []} =
             judge(decided, snap(%{{"fx", "k"} => :oversize}))

    assert %{items: [], problems: [], inputs: []} = judge([], nil)
  end

  test "a snapshot value that is not plain, small ETF cannot be recorded" do
    decided = [obs("pkg", read("fx", "k"))]

    compressed =
      {:ok, List.duplicate(:ok, 2000)}
      |> :erlang.term_to_binary(compressed: 9)
      |> Base.url_encode64(padding: false)

    assert %{items: [%{app: "fx", path: ["k"], value: "unrecordable"}], problems: []} =
             judge(decided, snap(%{{"fx", "k"} => compressed}))

    fun =
      {:ok, &Enum.map/2}
      |> :erlang.term_to_binary([:deterministic])
      |> Base.url_encode64(padding: false)

    assert %{items: [%{app: "fx", path: ["k"], value: "unrecordable"}], problems: []} =
             judge(decided, snap(%{{"fx", "k"} => fun}))
  end

  test "a snapshot value naming an atom absent from this VM's atom table is still recordable" do
    decided = [obs("pkg", read("fx", "k"))]

    # Hand-built ETF for {:ok, :zz_config_reads_absent_atom}: acceptability
    # must not depend on whether this escript VM happens to have that atom
    # loaded (fix round 1 — a stock VM's `binary_to_term` would raise here).
    absent_atom =
      <<131, 104, 2, 119, 2, "ok", 119, 27, "zz_config_reads_absent_atom">>
      |> Base.url_encode64(padding: false)

    assert %{items: [%{app: "fx", path: ["k"], value: ^absent_atom}], problems: []} =
             judge(decided, snap(%{{"fx", "k"} => absent_atom}))
  end

  test "more than 500 distinct reads record none and say so" do
    decided = for i <- 1..501, do: obs("pkg", read("fx", "k#{i}"))

    assert %{items: [], problems: [], inputs: [%{"kind" => "config_unrecorded"}]} =
             judge(decided, snap(%{}))
  end

  test "merge/2 keeps the .app's items first and never repeats a path" do
    app = [%{app: "fx", path: ["k"], value: "A"}, %{app: "fx", path: ["k", "sub"], value: "B"}]
    r5 = [%{app: "fx", path: ["k"], value: "C"}, %{app: "lv", path: ["x"], value: "D"}]

    assert ConfigReads.merge(app, r5) == app ++ [%{app: "lv", path: ["x"], value: "D"}]
    assert ConfigReads.merge([], r5) == r5
    assert ConfigReads.merge(nil, r5) == nil
  end

  # The reviewed `record` list pins Logger's compile-time reads: every
  # Application.get_env/fetch_env/compile_env of a literal :logger key that
  # Logger's macros run while they expand (their bodies and the module's
  # functions they call, outside `quote` but inside `unquote`), read from the
  # running Elixir's own Logger source. The `drop` list pins Mix's shell:
  # IO.ANSI's only read of `:elixir, :ansi_enabled` is `enabled?/0`, and every
  # IO.ANSI call in `Mix.Shell.IO` hands its result straight to IO.puts/write,
  # so the value reaches the terminal and never code.
  describe "the reviewed list for the running Elixir" do
    test "records exactly what Logger's macros read while they expand" do
      source = Path.join(:code.lib_dir(:logger), "lib/logger.ex")
      assert File.regular?(source), "no Logger source at #{source}"

      read = source |> File.read!() |> Code.string_to_quoted!() |> macro_reads()
      assert read != []

      %{record: record} = ConfigReads.reviewed(System.version())

      assert Enum.sort(for {"logger", _key} = k <- record, do: k) == Enum.sort(read)
    end

    # Calendar reads :time_zone_database in get_time_zone_database/0 only,
    # and DateTime calls that only as the default of a database argument,
    # in the functions the record list's comment names; Kernel reads
    # :dbg_callback in dbg/2's expansion only. Both keys are Elixir's .app
    # env, so a VM that loaded :elixir holds them.
    test "records Elixir's time_zone_database and dbg_callback, read where reviewed" do
      %{record: record} = ConfigReads.reviewed(System.version())
      elixir = for {"elixir", _key} = k <- record, do: k
      assert elixir == [{"elixir", "time_zone_database"}, {"elixir", "dbg_callback"}]

      assert app_reads(source(:elixir, "lib/calendar.ex")) ==
               [{:elixir, :time_zone_database, :get_time_zone_database}]

      datetime = source(:elixir, "lib/calendar/datetime.ex")
      assert app_reads(datetime) == []
      {defaults, calls} = database_defaults(datetime)
      assert length(calls) == length(defaults)

      assert defaults |> Enum.uniq() |> Enum.sort() ==
               [:add, :from_naive, :from_naive!, :new, :new!, :now, :now!] ++
                 [:shift, :shift_zone, :shift_zone!]

      kernel = source(:elixir, "lib/kernel.ex")

      assert Enum.filter(app_reads(kernel), &match?({:elixir, _, _}, &1)) ==
               [{:elixir, :dbg_callback, :dbg}]

      {:ok, app_env} = :application.get_key(:elixir, :env)
      assert Keyword.has_key?(app_env, :time_zone_database)
      assert Keyword.has_key?(app_env, :dbg_callback)
    end

    test "drops only Mix's shell's ansi_enabled read, whose value only reaches output" do
      ansi = source(:elixir, "lib/io/ansi.ex")
      shell = source(:mix, "lib/mix/shell/io.ex")

      assert app_reads(ansi) == [
               {:elixir, :ansi_enabled, :enabled?},
               {:elixir, :ansi_syntax_colors, :syntax_colors}
             ]

      assert app_reads(shell) == []
      assert ansi_enabled_refs(shell) == []

      {direct, all} = ansi_calls(shell)
      assert all != []
      assert direct == all

      assert {"Elixir.Mix.Shell.IO", "elixir", "ansi_enabled"} in ConfigReads.reviewed(
               System.version()
             ).drop
    end

    # Logger.Formatter reads :ansi_enabled only through the `&IO.ANSI.enabled?/0`
    # colouring default, and OTP's handler code calls a formatter only from
    # `try_format/3`, whose text `log_to_binary/2` returns for the handler
    # to write. Every drop key's module is classified afresh on each event.
    test "drops Logger's handler's ansi_enabled read, whose value only reaches output" do
      formatter = source(:logger, "lib/logger/formatter.ex")

      assert app_reads(formatter) == [
               {:logger, :translator_inspect_opts, :translator_inspect_opts},
               {:logger, :truncate, :new},
               {:logger, :utc_log, :new}
             ]

      assert ansi_enabled_refs(formatter) == [:colors]

      forms = handler_forms()

      assert formatter_callers(forms) == [:try_format]
      assert callers(forms, :try_format) == [:do_log_to_binary, :try_format]
      assert callers(forms, :do_log_to_binary) == [:log_to_binary]
      # Within the handler code, the text goes to the handler's process or
      # device: `log/2` loads it into the handler, `log_handler_info/4`
      # writes it. Callers in other modules are not pinned.
      assert callers(forms, :log_to_binary) == [:log, :log_handler_info]

      for {first, _app, _key} <- ConfigReads.reviewed(System.version()).drop,
          do: assert(String.to_atom(first) in :ncc_tracer_stack.uncached(), first)

      assert {"logger_h_common", "elixir", "ansi_enabled"} in ConfigReads.reviewed(
               System.version()
             ).drop
    end

    # The compiler's diagnostics module reads :ansi_enabled in one function,
    # reached only through `format_snippet/6`. The functions that call it
    # write the text to standard error; the tracer keeps the module first
    # only while one of them is on the stack (`printers/0`), and classifies
    # it afresh on every event. Elixir installs often ship no `src`, so the
    # forms come from the beam's abstract code then.
    test "drops the compiler diagnostics printer's ansi_enabled read, whose value only reaches output" do
      source = Path.join(:code.lib_dir(:elixir), "src/elixir_errors.erl")
      forms = module_forms(:elixir_errors, source)

      assert key_readers(forms, :ansi_enabled) == [:highlight]

      assert Enum.sort(callers(forms, :highlight)) ==
               [:highlight_at_position, :highlight_below_line, :prefix]

      for via <- [:highlight_at_position, :highlight_below_line, :prefix],
          do: assert(callers(forms, via) == [:format_snippet], inspect(via))

      assert [{:elixir_errors, printers}] = :ncc_tracer_stack.printers()
      assert Enum.sort(callers(forms, :format_snippet)) == Enum.sort(printers)

      for printer <- printers do
        assert writes_stderr?(forms, printer), inspect(printer)
        # What a printer returns is the write's result or the diagnostic it
        # was given, never the formatted text.
        assert returns_no_text?(forms, printer), inspect(printer)
      end

      assert :elixir_errors in :ncc_tracer_stack.uncached()

      assert {"elixir_errors", "elixir", "ansi_enabled"} in ConfigReads.reviewed(System.version()).drop
    end

    # The type checker asks IO.ANSI.enabled?/0 in one function of
    # Module.Types.Apply, whose text only ever becomes part of a diagnostic:
    # format_diagnostic/1, which no toolchain module calls except
    # Module.ParallelChecker's grouping function. That function is called
    # only by the one that checks a module, which hands the diagnostics to
    # the function that prints them and returns them to the compiler. The
    # forms are the beam's abstract code; the test below compares them with
    # the source where the install ships it.
    test "drops the type checker's ansi_enabled read, whose value only reaches diagnostics" do
      forms = beam_forms(Module.Types.Apply, "")

      assert remote_callers(forms, IO.ANSI, :enabled?) == [:ansi_red]
      assert callers(forms, :ansi_red) == [:args_to_quoted_string]
      assert callers(forms, :args_to_quoted_string) == [:format_diagnostic]

      checker = beam_forms(Module.ParallelChecker, "")

      assert [{Module.Types.Apply, :ansi_red, Module.ParallelChecker, groupers}] =
               :ncc_tracer_stack.diagnosers()

      assert [grouper] = Enum.filter(groupers, &defined?(checker, &1))
      assert dynamic_callers(checker, :format_diagnostic) == [grouper]
      assert remote_callers(checker, Module.Types.Apply, :format_diagnostic) == []
      # Its result goes only to the function that checks a module, which
      # pipes it into the one that prints and returns the diagnostics.
      assert callers(checker, grouper) == [:check_module]
      assert [emit] = callers_of_result(checker, :check_module, grouper)
      assert emit in [:emit_diagnostics, :emit_warnings]
      assert prints?(checker, emit)

      # No other module of the toolchain calls a format_diagnostic/1 of a
      # module it does not name, or Apply's by name.
      for module <- toolchain_modules(), module != Module.ParallelChecker do
        forms = beam_forms(module, "")
        assert dynamic_callers(forms, :format_diagnostic) == [], inspect(module)

        assert remote_callers(forms, Module.Types.Apply, :format_diagnostic) == [],
               inspect(module)
      end

      assert Module.Types.Apply in :ncc_tracer_stack.uncached()

      assert {"Elixir.Module.Types.Apply", "elixir", "ansi_enabled"} in ConfigReads.reviewed(
               System.version()
             ).drop
    end

    # The type checker's pin above runs on the beam's abstract code. Where
    # the install ships the Elixir source, its call graph must agree.
    test "the type checker's abstract code gives the same call graph as its source" do
      apply_src = Path.join(:code.lib_dir(:elixir), "lib/module/types/apply.ex")
      checker_src = Path.join(:code.lib_dir(:elixir), "lib/module/parallel_checker.ex")
      [{_, _, _, groupers}] = :ncc_tracer_stack.diagnosers()

      if File.regular?(apply_src) and File.regular?(checker_src) do
        apply_ast = apply_src |> File.read!() |> Code.string_to_quoted!()
        apply_forms = beam_forms(Module.Types.Apply, apply_src)

        assert ansi_enabled_refs(apply_ast) ==
                 Enum.sort(remote_callers(apply_forms, IO.ANSI, :enabled?))

        for target <- [:ansi_red, :args_to_quoted_string],
            do: assert(ex_callers(apply_ast, target) == Enum.sort(callers(apply_forms, target)))

        checker_ast = checker_src |> File.read!() |> Code.string_to_quoted!()
        checker_forms = beam_forms(Module.ParallelChecker, checker_src)

        assert ex_dynamic_callers(checker_ast, :format_diagnostic) ==
                 Enum.sort(dynamic_callers(checker_forms, :format_diagnostic))

        for grouper <- groupers,
            defined?(checker_forms, grouper),
            do:
              assert(
                ex_callers(checker_ast, grouper) == Enum.sort(callers(checker_forms, grouper))
              )
      else
        refute File.exists?(apply_src) and File.exists?(checker_src)

        for name <- [:ansi_red, :args_to_quoted_string, :format_diagnostic],
            do: assert(defined?(beam_forms(Module.Types.Apply, ""), name), inspect(name))
      end
    end

    # The pins above read a module's source when the install ships `src` and
    # its beam's abstract code otherwise. Where `src` exists, the two must
    # give the same call graph. Where it does not, both sides would come from
    # the beam and a comparison would be trivial, so the test says so and
    # instead requires the functions each pin is scoped to to exist, with
    # clauses, in the beam's abstract code.
    test "a module's beam abstract code gives the same call graph as its source" do
      for {module, app, rel, scoped, targets} <- [
            {:logger_h_common, :kernel, "src/logger_h_common.erl",
             [:try_format, :do_log_to_binary, :log_to_binary],
             [:try_format, :do_log_to_binary, :log_to_binary]},
            {:elixir_errors, :elixir, "src/elixir_errors.erl",
             [:highlight, :format_snippet | printer_names()],
             [:highlight, :highlight_at_position, :highlight_below_line, :prefix, :format_snippet]}
          ] do
        source = Path.join(:code.lib_dir(app), rel)
        from_beam = beam_forms(module, source)

        for name <- scoped,
            do: assert(defined?(from_beam, name), "#{module}.#{name} not in the abstract code")

        if File.regular?(source) do
          {:ok, from_source} = :epp.parse_file(String.to_charlist(source), [])

          for target <- targets,
              do:
                assert(
                  callers(from_beam, target) == callers(from_source, target),
                  inspect(target)
                )
        else
          # No `src` in this install: the pins ran on the beam's abstract
          # code, which the scoped functions above are checked to be in.
          refute File.exists?(source)
        end
      end
    end
  end

  # Each refused read's key is read in one function of its module, on the
  # way to the host: `pubkey_os_cacerts:get/0` loads the host's CA store,
  # the TLS and DTLS version tables check this host's crypto library for
  # each version, `inet:connect_options/2` builds a connection's socket
  # options, and `inet:udp_options/2` a UDP socket's (`:inet.gethostname/0`
  # opens one to ask the host its name).
  test "the refused reads are each read in the one function that reaches the host" do
    for {module, app, key, reader} <- [
          {:pubkey_os_cacerts, :public_key, :cacerts_path, :get},
          {:tls_record, :ssl, :protocol_version, :supported_protocol_versions},
          {:dtls_record, :ssl, :dtls_protocol_version, :supported_protocol_versions},
          {:inet, :kernel, :inet_default_connect_options, :connect_options},
          {:inet, :kernel, :inet_default_udp_options, :udp_options}
        ] do
      forms = module_forms(module, Path.join(:code.lib_dir(app), "src/#{module}.erl"))
      assert env_readers(forms, app, key) == [reader], inspect(module)

      assert {"#{module}", "#{app}", "#{key}"} in ConfigReads.reviewed(System.version()).refuse
    end

    cacerts_src = Path.join(:code.lib_dir(:public_key), "src/pubkey_os_cacerts.erl")
    assert :get in callers(module_forms(:pubkey_os_cacerts, cacerts_src), :load)

    for {module, check} <- [
          tls_record: :sufficient_support,
          dtls_record: :sufficient_dtlsv1_2_crypto_support
        ] do
      forms = module_forms(module, Path.join(:code.lib_dir(:ssl), "src/#{module}.erl"))
      assert :supported_protocol_versions in callers(forms, check), inspect(module)
    end
  end

  # OTP's `logger_h_common` forms.
  defp handler_forms,
    do:
      module_forms(:logger_h_common, Path.join(:code.lib_dir(:kernel), "src/logger_h_common.erl"))

  # A toolchain module's forms: from its source when the install carries
  # `src`, otherwise from the beam's own abstract code (OTP and Elixir
  # compile their beams with debug_info). An install with neither fails the
  # pin.
  defp module_forms(module, source) do
    if File.regular?(source) do
      {:ok, forms} = :epp.parse_file(String.to_charlist(source), [])
      forms
    else
      beam_forms(module, source)
    end
  end

  # The functions that call `application:get_env(app, key)`, or any
  # `application` env read of `app` whose key is not that literal (fail
  # closed: a computed key could be `key`).
  defp env_readers(forms, app, key) do
    for {:function, _, name, _, clauses} <- forms,
        has_call?(clauses, fn
          {:call, _, {:remote, _, {:atom, _, :application}, {:atom, _, f}},
           [{:atom, _, ^app}, k | _]}
          when f in [:get_env, :fetch_env, :get_all_env] ->
            not match?({:atom, _, other} when other != key, k)

          _ ->
            false
        end),
        uniq: true,
        do: name
  end

  # The functions that mention `key` as an atom.
  defp key_readers(forms, key) do
    for {:function, _, name, _, clauses} <- forms,
        has_call?(clauses, fn
          {:atom, _, ^key} -> true
          _ -> false
        end),
        uniq: true,
        do: name
  end

  defp printer_names do
    [{:elixir_errors, printers}] = :ncc_tracer_stack.printers()
    printers
  end

  defp defined?(forms, name),
    do: Enum.any?(forms, &match?({:function, _, ^name, _, [_ | _]}, &1))

  # Every clause of `name` ends in an `io:put_chars/2` call or in a variable
  # bound in the clause head (an argument handed back unchanged).
  defp returns_no_text?(forms, name) do
    clauses = for {:function, _, ^name, _, clauses} <- forms, clause <- clauses, do: clause

    clauses != [] and
      Enum.all?(clauses, fn {:clause, _, head, _guards, body} ->
        case List.last(body) do
          {:call, _, {:remote, _, {:atom, _, :io}, {:atom, _, :put_chars}}, [_, _]} -> true
          {:var, _, var} -> head_var?(head, var)
          _ -> false
        end
      end)
  end

  defp head_var?(head, var),
    do:
      has_call?(head, fn
        {:var, _, ^var} -> true
        _ -> false
      end)

  defp writes_stderr?(forms, name) do
    Enum.any?(
      for({:function, _, ^name, _, clauses} <- forms, do: clauses),
      &has_call?(&1, fn
        {:call, _, {:remote, _, {:atom, _, :io}, {:atom, _, :put_chars}},
         [{:atom, _, :standard_error} | _]} ->
          true

        _ ->
          false
      end)
    )
  end

  defp beam_forms(module, source) do
    beam = :code.which(module)

    case :beam_lib.chunks(beam, [:abstract_code]) do
      {:ok, {^module, [abstract_code: {:raw_abstract_v1, forms}]}} ->
        forms

      other ->
        flunk(
          "no source at #{source} and no abstract code in #{beam}: #{inspect(other, limit: 5)}"
        )
    end
  end

  # The functions holding a reference to IO.ANSI.enabled?/0 (a call or a capture).
  defp ansi_enabled_refs(ast) do
    {_ast, {_fun, refs}} =
      Macro.prewalk(ast, {nil, []}, fn
        {kind, _, [head | _]} = node, {_fun, acc} when kind in [:def, :defp] ->
          {node, {fun_name(head), acc}}

        {{:., _, [{:__aliases__, _, [:IO, :ANSI]}, :enabled?]}, _, _} = node, {fun, acc} ->
          {node, {fun, [fun | acc]}}

        node, acc ->
          {node, acc}
      end)

    refs |> Enum.uniq() |> Enum.sort()
  end

  # Erlang functions making a `Var:format(...)` call (a formatter callback).
  defp formatter_callers(forms) do
    for {:function, _, name, _, clauses} <- forms,
        has_call?(clauses, fn
          {:call, _, {:remote, _, {:var, _, _}, {:atom, _, :format}}, _} -> true
          _ -> false
        end),
        uniq: true,
        do: name
  end

  defp callers(forms, target) do
    for {:function, _, name, _, clauses} <- forms,
        has_call?(clauses, fn
          {:call, _, {:atom, _, ^target}, _} -> true
          _ -> false
        end),
        uniq: true,
        do: name
  end

  # The functions calling `mod:fun` by name.
  defp remote_callers(forms, mod, fun) do
    for {:function, _, name, _, clauses} <- forms,
        has_call?(clauses, fn
          {:call, _, {:remote, _, {:atom, _, ^mod}, {:atom, _, ^fun}}, _} -> true
          _ -> false
        end),
        uniq: true,
        do: name
  end

  # The functions calling `fun` on a module that is not a literal.
  defp dynamic_callers(forms, fun) do
    for {:function, _, name, _, clauses} <- forms,
        has_call?(clauses, fn
          {:call, _, {:remote, _, {:atom, _, _}, _}, _} -> false
          {:call, _, {:remote, _, _module, {:atom, _, ^fun}}, _} -> true
          _ -> false
        end),
        uniq: true,
        do: name
  end

  # The local functions `inner`'s result is handed to, inside `outer`
  # (`inner(...) |> next(...)` compiles to `next(inner(...), ...)`).
  defp callers_of_result(forms, outer, inner) do
    clauses = for {:function, _, ^outer, _, clauses} <- forms, do: clauses

    clauses
    |> walk([], fn
      {:call, _, {:atom, _, next}, [{:call, _, {:atom, _, ^inner}, _} | _]}, found ->
        [next | found]

      _, found ->
        found
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp walk(term, acc, fun) do
    acc = fun.(term, acc)

    case term do
      t when is_tuple(t) -> t |> Tuple.to_list() |> walk(acc, fun)
      l when is_list(l) -> Enum.reduce(l, acc, &walk(&1, &2, fun))
      _ -> acc
    end
  end

  # Every clause of `name` calls a local function that prints through one
  # of `:elixir_errors`' printing functions.
  defp prints?(forms, name) do
    clauses = for {:function, _, ^name, _, clauses} <- forms, clause <- clauses, do: clause
    printers = printer_names()

    printing? = fn local ->
      Enum.any?(
        for({:function, _, ^local, _, cs} <- forms, do: cs),
        &has_call?(&1, fn
          {:call, _, {:remote, _, {:atom, _, :elixir_errors}, {:atom, _, p}}, _} -> p in printers
          _ -> false
        end)
      )
    end

    clauses != [] and Enum.all?(clauses, &Enum.any?(local_calls(&1), printing?))
  end

  defp local_calls(clause) do
    clause
    |> walk([], fn
      {:call, _, {:atom, _, f}, _}, acc -> [f | acc]
      _, acc -> acc
    end)
    |> Enum.uniq()
  end

  # The installed toolchain's modules: Elixir's and those of the
  # applications that ship with it.
  defp toolchain_modules do
    for app <- [:elixir, :mix, :logger, :eex, :ex_unit, :iex],
        :ok == ensure_loaded_app(app),
        module <- Application.spec(app, :modules) || [],
        do: module
  end

  defp ensure_loaded_app(app) do
    case Application.load(app) do
      :ok -> :ok
      {:error, {:already_loaded, ^app}} -> :ok
      other -> other
    end
  end

  # Elixir source: the def/defp names whose body calls local `target`.
  defp ex_callers(ast, target) do
    ast
    |> ex_functions()
    |> Enum.filter(fn {_name, body} ->
      has_call?(body, fn
        {^target, _, args} when is_list(args) -> true
        _ -> false
      end)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Elixir source: the def/defp names whose body calls `fun` on a variable.
  defp ex_dynamic_callers(ast, fun) do
    ast
    |> ex_functions()
    |> Enum.filter(fn {_name, body} ->
      has_call?(body, fn
        {{:., _, [{var, _, ctx}, ^fun]}, _, args}
        when is_atom(var) and is_atom(ctx) and is_list(args) ->
          true

        _ ->
          false
      end)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp ex_functions(ast) do
    {_ast, acc} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, body]} = node, acc when kind in [:def, :defp] ->
          {node, [{fun_name(head), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp has_call?(term, match?) do
    match?.(term) or
      case term do
        t when is_tuple(t) -> t |> Tuple.to_list() |> has_call?(match?)
        l when is_list(l) -> Enum.any?(l, &has_call?(&1, match?))
        _ -> false
      end
  end

  defp source(app, rel) do
    path = Path.join(:code.lib_dir(app), rel)
    assert File.regular?(path), "no source at #{path}"
    path |> File.read!() |> Code.string_to_quoted!()
  end

  # Every Application read of a literal app and key, with the function or
  # macro it is in. A macro's read through its caller's env
  # (`compile_env!(__CALLER__, app, key)`) names the app and key after it.
  defp app_reads(ast) do
    {_ast, {_fun, reads}} =
      Macro.traverse(
        ast,
        {nil, []},
        fn
          {kind, _, [head | _]} = node, {_fun, acc}
          when kind in [:def, :defp, :defmacro, :defmacrop] ->
            {node, {fun_name(head), acc}}

          {{:., _, [{:__aliases__, _, [:Application]}, f]}, _,
           [{:__CALLER__, _, ctx}, app, key | _]} =
              node,
          {fun, acc}
          when f in [:compile_env, :compile_env!] and is_atom(ctx) ->
            {node, {fun, [{app, key, fun} | acc]}}

          {{:., _, [{:__aliases__, _, [:Application]}, f]}, _, [app, key | _]} = node, {fun, acc}
          when f in [:get_env, :fetch_env, :fetch_env!, :compile_env, :compile_env!] ->
            {node, {fun, [{app, key, fun} | acc]}}

          node, acc ->
            {node, acc}
        end,
        fn node, acc -> {node, acc} end
      )

    Enum.sort(reads)
  end

  defp fun_name({:when, _, [head | _]}), do: fun_name(head)
  defp fun_name({name, _, _}), do: name

  # DateTime's calls of `Calendar.get_time_zone_database/0`, each as the
  # function it is in: `{those that are an argument's default, all}`.
  defp database_defaults(ast) do
    {_ast, {_fun, defaults, calls}} =
      Macro.prewalk(ast, {nil, [], []}, fn
        {kind, _, [head | _]} = node, {_fun, d, c} when kind in [:def, :defp] ->
          {node, {fun_name(head), d, c}}

        {:\\, _, [_arg, default]} = node, {fun, d, c} ->
          if database_call?(default), do: {node, {fun, [fun | d], c}}, else: {node, {fun, d, c}}

        node, {fun, d, c} ->
          if database_call?(node), do: {node, {fun, d, [fun | c]}}, else: {node, {fun, d, c}}
      end)

    {defaults, calls}
  end

  defp database_call?(
         {{:., _, [{:__aliases__, _, [:Calendar]}, :get_time_zone_database]}, _, []}
       ),
       do: true

  defp database_call?(_node), do: false

  # IO.ANSI calls that can depend on the key (format/1,2, format_fragment/1,2),
  # all of them and those passed straight to IO.puts/IO.write.
  defp ansi_calls(ast) do
    {_ast, {direct, all}} =
      Macro.prewalk(ast, {[], []}, fn
        {{:., _, [{:__aliases__, _, [:IO]}, f]}, _, args} = node, {direct, all}
        when f in [:puts, :write] ->
          {node, {Enum.filter(args, &ansi_format?/1) ++ direct, all}}

        node, {direct, all} ->
          if ansi_format?(node), do: {node, {direct, [node | all]}}, else: {node, {direct, all}}
      end)

    {Enum.sort(direct), Enum.sort(all)}
  end

  defp ansi_format?({{:., _, [{:__aliases__, _, [:IO, :ANSI]}, f]}, _, _})
       when f in [:format, :format_fragment],
       do: true

  defp ansi_format?(_node), do: false

  defp macro_reads(ast) do
    {_ast, defs} =
      Macro.prewalk(ast, %{}, fn
        {kind, _, [head, [do: body]]} = node, acc when kind in [:def, :defp, :defmacro] ->
          {node, Map.update(acc, def_name(kind, head), [body], &[body | &1])}

        node, acc ->
          {node, acc}
      end)

    roots = for {{:defmacro, _} = key, _} <- defs, do: key
    funs = Map.new(defs, fn {{_kind, name}, bodies} -> {name, bodies} end)

    roots
    |> Enum.flat_map(&Map.fetch!(defs, &1))
    |> expand(funs, MapSet.new(), MapSet.new())
    |> Enum.sort()
  end

  defp def_name(kind, {:when, _, [head | _]}), do: def_name(kind, head)
  defp def_name(kind, {{:unquote, _, _}, _, _}), do: {kind, :unquote}
  defp def_name(kind, {name, _, _}), do: {kind, name}

  defp expand([], _funs, _seen, reads), do: reads

  defp expand([body | rest], funs, seen, reads) do
    {calls, found} = scan(body, {[], []})
    reads = Enum.into(found, reads)
    new = Enum.reject(Enum.uniq(calls), &(MapSet.member?(seen, &1) or not Map.has_key?(funs, &1)))
    seen = Enum.into(new, seen)
    expand(Enum.flat_map(new, &Map.fetch!(funs, &1)) ++ rest, funs, seen, reads)
  end

  # Expansion-time code only: inside `quote`, just what `unquote` runs.
  defp scan({:quote, _, args}, acc), do: unquotes(args, acc)

  defp scan({{:., _, [{:__aliases__, _, [:Application]}, fun]}, _, [app, key | _]}, acc)
       when fun in [:get_env, :fetch_env, :fetch_env!, :compile_env, :compile_env!] and
              is_atom(app) and is_atom(key) do
    {calls, found} = acc
    {calls, [{Atom.to_string(app), Atom.to_string(key)} | found]}
  end

  defp scan({name, _, args}, acc) when is_atom(name) and is_list(args) do
    {calls, found} = Enum.reduce(args, acc, &scan/2)
    {[name | calls], found}
  end

  defp scan({left, _, args}, acc) when is_list(args),
    do: Enum.reduce(args, scan(left, acc), &scan/2)

  defp scan({left, right}, acc), do: scan(right, scan(left, acc))
  defp scan(list, acc) when is_list(list), do: Enum.reduce(list, acc, &scan/2)
  defp scan(_leaf, acc), do: acc

  defp unquotes(ast, acc) do
    {_ast, acc} =
      Macro.prewalk(ast, acc, fn
        {:unquote, _, args} = node, acc -> {node, scan(args, acc)}
        node, acc -> {node, acc}
      end)

    acc
  end

  describe "app_defaults/1" do
    @describetag :tmp_dir

    defp app_ctx(dir, app_term) do
      build = Path.join([dir, "_build", "dev", "lib", "a"])
      File.mkdir_p!(Path.join(build, "ebin"))

      case app_term do
        nil -> :ok
        {:raw, bytes} -> File.write!(Path.join([build, "ebin", "a.app"]), bytes)
        term -> File.write!(Path.join([build, "ebin", "a.app"]), :io_lib.format("~tp.~n", [term]))
      end

      dep = %{
        dest: nil,
        build: build,
        manager: "mix",
        native?: false,
        hex_files: nil,
        children: []
      }

      %Context{deps: %{"a" => dep}}
    end

    test "the .app's env default of a key, :error when it declares none", %{tmp_dir: dir} do
      defaults =
        dir
        |> app_ctx({:application, :a, [vsn: ~c"1.0.0", env: [k: 1]]})
        |> ConfigReads.app_defaults()

      assert defaults.("a", "k") == enc({:ok, 1})
      assert defaults.("a", "j") == enc(:error)
    end

    test "an app outside the closure, a missing .app or one over 1 MiB is unrecordable",
         %{tmp_dir: dir} do
      assert ConfigReads.app_defaults(app_ctx(dir, nil)).("a", "k") == "unrecordable"

      ctx = app_ctx(dir, {:application, :a, [env: [k: 1]]})
      assert ConfigReads.app_defaults(ctx).("other", "k") == "unrecordable"

      padding = "%" <> String.duplicate("x", 1_048_576) <> "\n"
      big = app_ctx(dir, {:raw, padding <> "{application, a, [{env, [{k, 1}]}]}.\n"})
      assert ConfigReads.app_defaults(big).("a", "k") == "unrecordable"
    end
  end
end
