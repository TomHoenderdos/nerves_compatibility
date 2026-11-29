defmodule NccWorker.Portability.DeclaredTest do
  use ExUnit.Case, async: true

  alias NccWorker.Portability.{Context, Declared}
  alias NccWorker.TracerFixtures

  @moduletag :tmp_dir

  defp req(name, optional \\ true),
    do: [
      {"name", name},
      {"app", name},
      {"optional", optional},
      {"requirement", "~> 0.1"},
      {"repository", "hexpm"}
    ]

  # pkg declares fx_opt (optional, absent from the build) and fx_dep
  # (present); fx_opt's tarball, any version, is in the run's Hex cache.
  defp ctx(dir, opts \\ []) do
    home = Path.join(dir, "hex")

    {_, pkg} =
      TracerFixtures.hex_release(home, "pkg", ["lib"], %{}, [
        {"requirements", Keyword.get(opts, :requirements, [req("fx_opt"), req("fx_dep", false)])}
      ])

    {_, dep} = TracerFixtures.hex_release(home, "fx_dep", ["lib"])

    if Keyword.get(opts, :cached, true) do
      TracerFixtures.hex_release(home, "fx_opt", ["lib", "src"], %{
        "lib/fx_opt.ex" => """
        defmodule FxOpt do
          defmodule Inner do
          end

          defimpl String.Chars do
            def to_string(_), do: "x"
          end
        end

        defprotocol FxOpt.Proto do
          def f(x)
        end

        defimpl FxOpt.Proto, for: [Integer, Atom] do
          def f(x), do: x
        end

        defmodule __MODULE__.Ignored do
        end
        """,
        "src/fx_opt_erl.erl" => "-module(fx_opt_erl).\n-export([f/0]).\nf() -> ok.\n"
      })
    end

    deps =
      Map.new(["pkg", "fx_dep"], fn app ->
        {app,
         %{build: nil, dest: nil, manager: "mix", children: [], native?: false, hex_files: nil}}
      end)

    deps = put_in(deps["pkg"].children, ["fx_dep"])
    %Context{package: "pkg", deps: deps, hex: {home, %{"pkg" => pkg, "fx_dep" => dep}}}
  end

  test "an absent declared dependency's modules and app, by the declarer", %{tmp_dir: dir} do
    index = Declared.index(ctx(dir))

    for m <- ~w(Elixir.FxOpt Elixir.FxOpt.Inner Elixir.String.Chars.FxOpt Elixir.FxOpt.Proto
                Elixir.FxOpt.Proto.Integer Elixir.FxOpt.Proto.Atom fx_opt_erl),
        do: assert(index.modules[m] == ["pkg"], m)

    assert index.apps["fx_opt"] == ["pkg"]
    # Present dependencies are the closure's, not declared-absent.
    refute Map.has_key?(index.apps, "fx_dep")
  end

  # S10 round 3, the declared-optional-dependency rule's review gate: the
  # modules fx_opt's own tarball defines in its own namespace, not as a
  # protocol's implementation. The protocol module itself passes; its
  # implementations (and String.Chars's, outside the namespace) do not.
  test "the gated modules of an absent declared dependency", %{tmp_dir: dir} do
    index = Declared.index(ctx(dir))

    assert index.gated == %{
             "Elixir.FxOpt" => ["fx_opt"],
             "Elixir.FxOpt.Inner" => ["fx_opt"],
             "Elixir.FxOpt.Proto" => ["fx_opt"],
             "fx_opt_erl" => ["fx_opt"]
           }
  end

  # Stream S12: Hex leaves a dependency declared `only:` without :prod out
  # of a release's requirements (nerves_motd's igniter, `only: [:dev,
  # :test]`), so it is no declared-absent one. Mix never makes it a child of
  # its declarer in a prod compile, for builder and user alike. The member's
  # own mix.exs (parsed, never evaluated) names it; its modules past the
  # review gate are `env_gated`, by the declarers.
  test "a dependency a member declares only for other envs, from its mix.exs", %{tmp_dir: dir} do
    home = Path.join(dir, "hex")

    mix_exs = """
    defmodule Pkg.MixProject do
      use Mix.Project
      def project, do: [app: :pkg, version: "0.1.0", deps: deps()]

      defp deps do
        [
          {:fx_dep, "~> 0.1"},
          {:fx_dev, "~> 0.5", only: [:dev, :test], optional: true, runtime: false},
          {:fx_docs, "~> 0.1", only: :docs},
          {:fx_prod, "~> 0.1", only: [:prod, :dev]},
          {:fx_odd, "~> 0.1", only: some_envs()}
        ]
      end
    end
    """

    {_, pkg} =
      TracerFixtures.hex_release(home, "pkg", ["lib", "mix.exs"], %{"mix.exs" => mix_exs}, [
        {"requirements", [req("fx_dep", false)]}
      ])

    {_, dep} = TracerFixtures.hex_release(home, "fx_dep", ["lib"])

    for name <- ~w(fx_dev fx_docs fx_prod fx_odd) do
      mod = Macro.camelize(name)
      file = %{"lib/#{name}.ex" => "defmodule #{mod} do\n  defmodule Sub do\n  end\nend\n"}
      TracerFixtures.hex_release(home, name, ["lib"], file)
    end

    deps =
      Map.new(["pkg", "fx_dep"], fn app ->
        {app,
         %{build: nil, dest: nil, manager: "mix", children: [], native?: false, hex_files: nil}}
      end)

    ctx = %Context{package: "pkg", deps: deps, hex: {home, %{"pkg" => pkg, "fx_dep" => dep}}}
    index = Declared.index(ctx)

    assert index.env_gated == %{
             "Elixir.FxDev" => ["fx_dev"],
             "Elixir.FxDev.Sub" => ["fx_dev"],
             "Elixir.FxDocs" => ["fx_docs"],
             "Elixir.FxDocs.Sub" => ["fx_docs"]
           }

    assert index.env_declarers == %{"fx_dev" => ["pkg"], "fx_docs" => ["pkg"]}
    # Not declared-absent: the declared-absent record path needs Mix's
    # optional-child rule, which an env-only dependency does not give.
    assert index.modules == %{}
    assert index.gated == %{}
    assert "fx_dev" in Declared.env_only_names(home, %{"pkg" => pkg, "fx_dep" => dep})
  end

  # Stream S15: websock_adapter declares plug_cowboy (optional, absent from
  # the build), which requires cowboy, whose `cowboy_websocket`
  # websock_adapter probes. cowboy is no declared dependency of any member,
  # so it is no declared-absent one; a package an absent declared
  # dependency requires, which the build lacks too, is `required_declarers`
  # (by the members that declare what requires it), with its modules past
  # the review gate (its own tarball, its namespace) in `required_gated`.
  test "what an absent declared dependency requires", %{tmp_dir: dir} do
    home = Path.join(dir, "hex")

    {_, pkg} =
      TracerFixtures.hex_release(home, "pkg", ["lib"], %{}, [
        {"requirements", [req("fx_pc"), req("fx_dep", false)]}
      ])

    {_, dep} = TracerFixtures.hex_release(home, "fx_dep", ["lib"])

    # fx_pc requires fx_cow (its application fx_cow_app) and fx_dep (locked)
    # and declares fx_extra optional: only fx_cow counts.
    cow = List.keyreplace(req("fx_cow", false), "app", 0, {"app", "fx_cow_app"})

    TracerFixtures.hex_release(home, "fx_pc", ["lib"], %{}, [
      {"requirements", [cow, req("fx_dep", false), req("fx_extra")]}
    ])

    TracerFixtures.hex_release(home, "fx_cow", ["src"], %{
      "src/fx_cow_app.erl" => "-module(fx_cow_app).\n",
      "src/fx_cow_app_websocket.erl" => "-module(fx_cow_app_websocket).\n",
      "src/other_erl.erl" => "-module(other_erl).\n"
    })

    TracerFixtures.hex_release(home, "fx_extra", ["src"], %{
      "src/fx_extra.erl" => "-module(fx_extra).\n"
    })

    deps =
      Map.new(["pkg", "fx_dep"], fn app ->
        {app,
         %{build: nil, dest: nil, manager: "mix", children: [], native?: false, hex_files: nil}}
      end)

    ctx = %Context{package: "pkg", deps: deps, hex: {home, %{"pkg" => pkg, "fx_dep" => dep}}}
    index = Declared.index(ctx)

    assert index.required_gated == %{
             "fx_cow_app" => ["fx_cow"],
             "fx_cow_app_websocket" => ["fx_cow"]
           }

    assert index.required_declarers == %{"fx_cow" => ["pkg"]}
    assert index.required_apps == %{"fx_cow" => "fx_cow_app"}
    # Not declared-absent: the record path needs Mix's optional-child rule,
    # and a user with fx_cow but not fx_pc has this build's closure.
    refute Map.has_key?(index.modules, "fx_cow_app_websocket")
    assert index.gated == %{}

    # A requirement the lock holds is the closure's own.
    releases = %{"pkg" => pkg, "fx_dep" => dep, "fx_cow_app" => dep}
    index = Declared.index(%{ctx | hex: {home, releases}})
    assert index.required_gated == %{}
    assert index.required_declarers == %{}
  end

  test "gate?/3: own tarball, own namespace, no implementation" do
    facts = %{
      modules: ~w(Elixir.Jason Elixir.Jason.Encoder Elixir.Jason.Encoder.Decimal jason_nif),
      protocols: ["Elixir.Jason.Encoder"],
      impls: ["Elixir.Jason.Encoder.Decimal"]
    }

    assert Declared.gate?("Elixir.Jason.Encoder", facts, "jason")
    assert Declared.gate?("Elixir.Jason", facts, "jason")
    assert Declared.gate?("jason_nif", facts, "jason")
    # An implementation, here or by a name under the protocol.
    refute Declared.gate?("Elixir.Jason.Encoder.Decimal", facts, "jason")

    refute Declared.gate?(
             "Elixir.Jason.Encoder.Money",
             %{facts | modules: facts.modules ++ ["Elixir.Jason.Encoder.Money"]},
             "jason"
           )

    # Not in its tarball, or not in its namespace.
    refute Declared.gate?("Elixir.Poison", facts, "jason")

    refute Declared.gate?(
             "Elixir.Other.Thing",
             %{facts | modules: ["Elixir.Other.Thing"]},
             "jason"
           )

    refute Declared.gate?("other_erl", %{facts | modules: ["other_erl"]}, "jason")
  end

  # Round 3, R2-3: only an optional declaration counts (a non-optional one
  # the build lacks is a `targets:` dependency, which Mix still makes a
  # child of its declarer), and only when the lock, not only the closure,
  # lacks the dependency.
  test "a non-optional declared dependency is not declared-absent", %{tmp_dir: dir} do
    index = Declared.index(ctx(dir, requirements: [req("fx_opt", false)]))
    assert index == Declared.empty()
  end

  test "a declared dependency the lock holds is not declared-absent", %{tmp_dir: dir} do
    c = ctx(dir)
    {home, releases} = c.hex
    {_, opt} = TracerFixtures.hex_release(home, "fx_opt", ["lib"])
    index = Declared.index(%{c | hex: {home, Map.put(releases, "fx_opt", opt)}})
    assert index == Declared.empty()
  end

  test "each module names the declared packages that define it", %{tmp_dir: dir} do
    index = Declared.index(ctx(dir))
    assert index.owners["Elixir.FxOpt.Inner"] == ["fx_opt"]
    assert index.owners["fx_opt_erl"] == ["fx_opt"]
    assert index.packages == %{"fx_opt" => "fx_opt"}
  end

  test "a declared dependency whose tarball is not cached holds no known module", %{tmp_dir: dir} do
    index = Declared.index(ctx(dir, cached: false))
    assert index.modules == %{}
    # Its application is known all the same: the declaration names it.
    assert index.apps["fx_opt"] == ["pkg"]
  end

  test "a declaration from another repository is not read", %{tmp_dir: dir} do
    other = List.keyreplace(req("fx_opt"), "repository", 0, {"repository", "acme"})
    index = Declared.index(ctx(dir, requirements: [other]))
    assert index == Declared.empty()
  end

  test "an unreadable declarer's tarball declares nothing", %{tmp_dir: dir} do
    c = ctx(dir)
    c = %{c | hex: {elem(c.hex, 0), %{}}}
    assert Declared.index(c) == Declared.empty()
  end
end

defmodule NccWorker.Portability.DeclaredFetchTest do
  use ExUnit.Case, async: true

  alias NccWorker.Portability.Declared
  alias NccWorker.TracerFixtures

  @moduletag :tmp_dir

  defp req(name),
    do: [
      {"name", name},
      {"app", name},
      {"optional", true},
      {"requirement", "~> 1.0"},
      {"repository", "hexpm"}
    ]

  # The locked releases declare jason (absent, not cached), decimal (absent,
  # cached) and telemetry (locked): only jason is fetched.
  test "fetches the absent declared dependencies the Hex cache lacks", %{tmp_dir: dir} do
    home = Path.join(dir, "hex")

    {_, pkg} =
      TracerFixtures.hex_release(home, "pkg", ["lib"], %{}, [
        {"requirements", [req("jason"), req("decimal"), req("telemetry")]}
      ])

    {_, tel} = TracerFixtures.hex_release(home, "telemetry", ["lib"])
    TracerFixtures.hex_release(home, "decimal", ["lib"])
    me = self()

    fetch = fn names, opts ->
      send(me, {:fetch, names, opts[:home]})
      {:ok, %{fetched: ["jason-1.4.5"], failed: []}}
    end

    releases = %{"pkg" => pkg, "telemetry" => tel}

    assert Declared.fetch(home, releases, [], fetch: fetch) ==
             {:ok, %{fetched: ["jason-1.4.5"], failed: []}}

    assert_received {:fetch, ["jason"], ^home}

    # No probe the index decides was traced (round 3, R2-5): no fetch.
    assert Declared.fetch(home, releases, [], fetch: fetch, relevant: false) ==
             {:ok, %{fetched: [], failed: []}}

    refute_received {:fetch, _, _}

    # Nothing missing: no fetch.
    TracerFixtures.hex_release(home, "jason", ["lib"])
    assert Declared.fetch(home, releases, [], fetch: fetch) == {:ok, %{fetched: [], failed: []}}
    refute_received {:fetch, _, _}
  end

  # Stream S15: the requirements of a declared-absent dependency (cached
  # before, or fetched by the first round) that the lock lacks are fetched
  # in a second round, so their modules can be read.
  test "fetches what an absent declared dependency requires", %{tmp_dir: dir} do
    home = Path.join(dir, "hex")

    {_, pkg} =
      TracerFixtures.hex_release(home, "pkg", ["lib"], %{}, [{"requirements", [req("fx_pc")]}])

    required = fn name -> List.keyreplace(req(name), "optional", 0, {"optional", false}) end
    me = self()

    fetch = fn names, opts ->
      send(me, {:fetch, names})

      case names do
        ["fx_pc"] ->
          TracerFixtures.hex_release(opts[:home], "fx_pc", ["lib"], %{}, [
            {"requirements", [required.("fx_cow"), required.("pkg"), req("fx_extra")]}
          ])

          {:ok, %{fetched: ["fx_pc-0.1.0"], failed: []}}

        ["fx_cow"] ->
          {:ok, %{fetched: [], failed: ["fx_cow"]}}
      end
    end

    assert Declared.fetch(home, %{"pkg" => pkg}, [], fetch: fetch) ==
             {:ok, %{fetched: ["fx_pc-0.1.0"], failed: ["fx_cow"]}}

    assert_received {:fetch, ["fx_pc"]}
    # Not fx_extra (optional) nor pkg (locked).
    assert_received {:fetch, ["fx_cow"]}

    # fx_pc cached now: only the second round runs.
    assert Declared.fetch(home, %{"pkg" => pkg}, [], fetch: fetch) ==
             {:ok, %{fetched: [], failed: ["fx_cow"]}}

    assert_received {:fetch, ["fx_cow"]}
    refute_received {:fetch, _}

    # A first round that errs is the answer.
    off = fn names, _opts ->
      send(me, {:fetch, names})
      {:error, :off}
    end

    File.rm!(Path.join(home, "packages/hexpm/fx_pc-0.1.0.tar"))
    assert Declared.fetch(home, %{"pkg" => pkg}, [], fetch: off) == {:error, :off}
    assert_received {:fetch, ["fx_pc"]}
    refute_received {:fetch, _}

    # No probe the index decides was traced: no fetch at all.
    assert Declared.fetch(home, %{"pkg" => pkg}, [], fetch: fetch, relevant: false) ==
             {:ok, %{fetched: [], failed: []}}

    refute_received {:fetch, _}
  end

  # Round 3, R2-5: only a package the script reported fetched, with the
  # tarball it named, goes into the run's Hex cache. A checksum error, a
  # crash or a kill mid-way leaves that package unknown, which refuses.
  test "only the packages the fetch reported go into the cache", %{tmp_dir: dir} do
    home = Path.join(dir, "hex")
    out = Path.join(dir, "out")
    File.mkdir_p!(Path.join(home, "packages/hexpm"))

    for {n, v} <- [{"jason", "1.4.5"}, {"decimal", "2.0.0"}, {"poison", "6.0.0"}] do
      File.mkdir_p!(Path.join(out, n))
      File.write!(Path.join([out, n, "#{n}-#{v}.tar"]), "tar")
    end

    output = """
    Downloading...
    NCC_FETCH ok jason jason-1.4.5.tar
    NCC_FETCH error decimal Mix.Error
    NCC_FETCH ok poison ../jason/jason-1.4.5.tar
    NCC_FETCH ok other other-1.0.0.tar
    """

    assert Declared.collect(output, ["jason", "decimal", "poison"], out, home) ==
             %{fetched: ["jason-1.4.5"], failed: ["decimal", "poison"]}

    assert File.ls!(Path.join(home, "packages/hexpm")) == ["jason-1.4.5.tar"]
  end

  test "the bounded run kills a command past its deadline", %{tmp_dir: dir} do
    started = System.monotonic_time(:millisecond)

    assert {:error, :timeout, _output} =
             Declared.run_bounded(System.find_executable("sleep"), ["30"], [], dir, 300)

    assert System.monotonic_time(:millisecond) - started < 5_000

    assert {:ok, "hi\n"} =
             Declared.run_bounded(System.find_executable("echo"), ["hi"], [], dir, 5_000)
  end

  test "a failed fetch is no error: those modules stay unknown", %{tmp_dir: dir} do
    home = Path.join(dir, "hex")

    {_, pkg} =
      TracerFixtures.hex_release(home, "pkg", ["lib"], %{}, [{"requirements", [req("jason")]}])

    assert Declared.fetch(home, %{"pkg" => pkg}, [], fetch: fn _, _ -> {:error, :timeout} end) ==
             {:error, :timeout}
  end

  test "the fetch script names only validated package names" do
    script = Declared.fetch_script(["jason", "sweet_xml"], "/out")
    assert script =~ ~s(["jason", "sweet_xml"])
    assert script =~ ~s("/out")
  end

  # Coverage drop 2026-11-22, F7: Hex's update check, which the first
  # `hex.package` task of the VM starts, can crash `Hex.Registry.Server`
  # after that task closed the registry (`:ets.insert(nil, {:last_update,
  # ...})`); a fetch in flight then exits with `:noproc`. The script tries a
  # failed name once more, so one crash costs no package.
  test "the fetch script tries a failed name once more, then reports it", %{tmp_dir: dir} do
    run = fn answers, out ->
      {:ok, agent} = Agent.start_link(fn -> answers end)

      stub = fn "hex.package", ["fetch", n, "--output", to] ->
        case Agent.get_and_update(agent, fn [a | rest] -> {a, rest} end) do
          :ok ->
            File.mkdir_p!(to)
            File.write!(Path.join(to, "#{n}-1.4.5.tar"), "tar")

          {:exit, why} ->
            exit(why)
        end
      end

      script =
        ["jason"]
        |> Declared.fetch_script(out)
        |> String.replace("Mix.Task.rerun(", "stub.(")
        |> String.replace("Process.sleep(", "nap.(")

      ExUnit.CaptureIO.capture_io(fn ->
        Code.eval_string(script, stub: stub, nap: fn _ -> :ok end)
      end)
    end

    assert run.([{:exit, :noproc}, :ok], Path.join(dir, "a")) ==
             "NCC_FETCH ok jason jason-1.4.5.tar\n"

    assert run.([{:exit, :noproc}, {:exit, :noproc}], Path.join(dir, "b")) ==
             "NCC_FETCH error jason exit\n"

    assert run.([:ok], Path.join(dir, "c")) == "NCC_FETCH ok jason jason-1.4.5.tar\n"
  end
end
