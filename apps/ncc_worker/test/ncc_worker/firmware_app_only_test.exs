defmodule NccWorker.FirmwareAppOnlyTest do
  use ExUnit.Case, async: true

  alias NccWorker.FirmwareAppOnly

  # nerves_pack 0.7.2's own mix.exs (CC0-1.0), as its Hex tarball holds it.
  @nerves_pack File.read!(Path.expand("../fixtures/mix_exs/nerves_pack-0.7.2.mix_exs", __DIR__))

  test "nerves_pack 0.7.2's mix.exs runs no dependency code" do
    assert FirmwareAppOnly.runs_no_dependency_code?(@nerves_pack)
  end

  test "a call into another module, by alias, atom or name, or a compiler or alias key, may" do
    for {from, to} <- [
          {"def application do\n    []", "def application do\n    [x: [m: NervesMotd.f()]]"},
          {"def application do\n    []", "def application do\n    [x: [m: :motd.f()]]"},
          {"def application do\n    []",
           ~s|def application do\n    [x: [m: String.to_atom("x")]]|},
          {"def application do\n    []", "def application do\n    [x: [m: apply(M, :f, [])]]"},
          {"def application do\n    []",
           "def application do\n    [x: [m: Code.eval_string(\"1\")]]"},
          {"deps: deps(),", "deps: deps(),\n      compilers: [:x] ++ Mix.compilers(),"},
          {"deps: deps(),", "deps: deps(),\n      aliases: [compile: [\"x\"]],"},
          {"deps: deps(),", "deps: deps(),\n      elixirc_paths: [\"other\"],"},
          {"deps: deps(),", "deps: deps(),\n      erlc_paths: [\"other\"],"}
        ] do
      changed = String.replace(@nerves_pack, from, to)
      assert changed != @nerves_pack, to
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), to
    end

    refute FirmwareAppOnly.runs_no_dependency_code?("defmodule X do")
  end

  # S12 fix round 1, review W2: the file may run nothing but `use Mix.Project`
  # and `Mix.env/0`. Each body below reaches a dependency's code through a
  # call that takes a term as a module, a protocol, a project switch, a
  # command, the build output, an alias, an import, a nested module, or atom
  # construction (the reviewer's `appcheck.exs`).
  @application "def application do\n    []"
  @reaching [
    "[x: [m: struct(:\"Elixir.NervesMotd.S\", [])]]",
    "[x: [m: Enum.sort([1, 2], :\"Elixir.NervesMotd.Cmp\")]]",
    "[x: [m: Enum.sort([1, 2], :nerves_motd_cmp)]]",
    "[x: [m: \"\#{%{__struct__: :\"Elixir.NervesMotd.S\"}}\"]]",
    "[x: [m: get_in(%{__struct__: :\"Elixir.NervesMotd.S\"}, [:k])]]",
    "[x: [m: Mix.Project.in_project(:nerves_motd, \"deps/nerves_motd\", fn _ -> 1 end)]]",
    "[x: [m: System.cmd(\"mix\", [\"run\", \"-e\", \"NervesMotd.f()\"])]]",
    "[x: [m: length(Path.wildcard(Mix.Project.build_path() <> \"/lib/x/ebin/*.beam\"))]]",
    "[x: [m: List.to_atom(~c\"x\")]]",
    "(\n    alias :\"Elixir.NervesMotd\", as: Keyword\n    [x: [m: Keyword.f()]])",
    "(\n    import :nerves_motd_erl\n    [x: [m: f()]])",
    "[x: [m: Mix.Project.config()[:version]]]",
    "[x: [m: inspect(%{__struct__: :\"Elixir.NervesMotd.S\"})]]",
    "[x: [m: :\"Elixir.\#{\"NervesMotd\"}\"]]",
    "[x: [m: %{__struct__: :\"Elixir.NervesMotd.S\"}]]",
    "[x: [m: \"\#{Mix.env()}\"]]",
    "[x: [m: Map.get(%{}, :k)]]"
  ]

  test "any call but use Mix.Project and Mix.env/0 may run a dependency's code" do
    for body <- @reaching do
      changed = String.replace(@nerves_pack, @application, "def application do\n    " <> body)
      assert changed != @nerves_pack, body
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), body
    end

    nested =
      @nerves_pack
      |> String.replace(
        "defmodule NervesPack.MixProject do",
        "defmodule Helper do\n  defmodule NervesMotd do\n  end\nend\n\ndefmodule NervesPack.MixProject do"
      )
      |> String.replace(@application, "def application do\n    [x: [m: NervesMotd.f()]]")

    refute FirmwareAppOnly.runs_no_dependency_code?(nested)

    inner =
      String.replace(
        @nerves_pack,
        "  use Mix.Project\n",
        "  use Mix.Project\n  defmodule NervesMotd do\n  end\n"
      )

    refute FirmwareAppOnly.runs_no_dependency_code?(inner)

    for {from, to} <- [
          {"  use Mix.Project\n", "  use Mix.Project\n  require Logger\n"},
          {"  use Mix.Project\n", "  use Mix.Project, x: 1\n"},
          {"  use Mix.Project\n", "  use Mix.Project\n  use NervesMotd\n"},
          {"def application do", "def application(_x) do"}
        ] do
      changed = String.replace(@nerves_pack, from, to)
      assert changed != @nerves_pack, to
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), to
    end
  end

  # S12 fix round 2, review G1: Mix reads a project key by its atom, so a
  # key or tuple head that evaluates to a denied one (`compilers:` runs a
  # dependency's Mix compiler, `elixirc_paths:` compiles another directory)
  # must not get past a check of literal keys only.
  @project "    [\n      app: :nerves_pack,"
  @deps "  defp deps do"

  defp with_entry(extra, entry) do
    @nerves_pack
    |> String.replace(@project, "    [\n      " <> entry <> ",\n      app: :nerves_pack,")
    |> String.replace(@deps, "  " <> extra <> "\n\n" <> @deps)
  end

  test "a key or tuple head that is no literal, or a denied atom anywhere, may reach Mix" do
    assert FirmwareAppOnly.runs_no_dependency_code?(with_entry("defp j, do: :x", "{:k, j()}"))

    for {extra, entry} <- [
          {"@c :compilers", "{@c, [:elixir_make, :app]}"},
          {"", "{true && :compilers, [:elixir_make, :app]}"},
          {"defp k, do: :aliases", "{k(), [compile: [\"x\"]]}"},
          {"@p :elixirc_paths", "{@p, [\"lib2\"]}"},
          {"@k :other", "{@k, 1}"},
          {"defp j, do: :x", "{j(), 1}"},
          {"", "{Mix.env(), 1}"},
          {"", "{@version <> \"\", 1, 2}"},
          {"@k :other", "{@k, 1, 2}"},
          {"@k :other", "x: %{@k => 1}"},
          {"defp j, do: :x", "x: %{j() => 1}"},
          {"", "x: [y: :compilers]"},
          {"", "x: %{\"a\" => :aliases}"},
          {"", "x: {:erlc_paths}"},
          {"", "x: [:apps_path, :listeners, :elixirc_options, :erlc_options]"},
          {"", "x: :test_paths"},
          {"", "x: [{:nerves_motd, \"> 0.0.0\", manager: :make}]"}
        ] do
      changed = with_entry(extra, entry)
      assert changed != @nerves_pack, entry
      assert {:ok, _} = Code.string_to_quoted(changed), entry
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), entry
    end

    for name <- [:apps_path, :apps, :listeners, :elixirc_options, :erlc_options, :compile] do
      changed = String.replace(@nerves_pack, "deps: deps(),", "deps: deps(),\n      #{name}: 1,")
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), "#{name}"
    end
  end

  # S12 fix round 2, review G2: Mix writes `to_charlist(description)` into
  # the `.app`, and `List.Chars` on a tuple or a map dispatches to an
  # implementation any closure dependency may define. A value Mix
  # stringifies or takes as a path is a literal, a list of literals or an
  # attribute every definition of which is one.
  #
  # nerves_pack 0.7.1's mix.exs (Apache-2.0), rebuilt from 0.7.2's: the file
  # its Hex tarball holds has the sha256 the test checks.
  @nerves_pack_071 @nerves_pack
                   |> String.replace(~s|@version "0.7.2"|, ~s|@version "0.7.1"|)
                   |> String.replace(~s|elixir: "~> 1.15"|, ~s|elixir: "~> 1.10"|)
                   |> String.replace("Common dependencies for", "Initialization setup for")
                   |> String.replace(~s|"LICENSES/*"|, ~s|"LICENSE"|)
                   |> String.replace(~s|"README.md",\n        "REUSE.toml"|, ~s|"README.md"|)
                   |> String.replace(
                     ~r/licenses: \["CC0-1.0"\],\n      links: %\{.*?\n      \}/s,
                     ~s|licenses: ["Apache-2.0"],\n      links: %{"GitHub" => @source_url}|
                   )
  @description ~s|description: "Common dependencies for Nerves devices",|

  test "a value Mix stringifies or takes as a path is a literal" do
    assert Base.encode16(:crypto.hash(:sha256, @nerves_pack_071), case: :lower) ==
             "a4494ce6af11ca6ade8bd32f82bb71a4dee833900e6e6884ddac9104930e9247"

    assert FirmwareAppOnly.runs_no_dependency_code?(@nerves_pack_071)

    for {extra, entry} <- [
          {"@d \"x\"", "description: @d,"},
          {"", "description: [\"a\", \"b\"],"},
          {"", "description: nil,"},
          {"@d [\"a\", 1]", "description: @d,"}
        ] do
      changed = with_entry(extra, "x: 1") |> String.replace(@description, entry)
      assert changed =~ entry
      assert FirmwareAppOnly.runs_no_dependency_code?(changed), entry
    end

    for {extra, entry} <- [
          {"", ~s|description: {"a", "b"},|},
          {"", ~s|description: %{"a" => "b"},|},
          {"", ~s|description: ["a", {"b"}],|},
          {"", ~s|description: [["a"]],|},
          {"@d {\"a\", \"b\"}", "description: @d,"},
          {"@d \"a\"\n  @d %{}", "description: @d,"},
          {"@d [{\"a\"}]", "description: @d,"},
          {"", "description: @undefined,"},
          {"defp d, do: \"a\"", "description: d(),"},
          {"", "description: Mix.env() == :prod && \"a\","},
          {"", "description: \"a\#{1}\","},
          {"", ~s|description: "a", version: {"0", "7"},|},
          {"", ~s|description: "a", app: %{},|},
          {"", ~s|description: "a", erlc_include_path: {"include"},|},
          {"", ~s|description: "a", build_path: {"_build"},|},
          {"", ~s|description: "a", elixir: {"~> 1.15"},|}
        ] do
      changed = with_entry(extra, "x: 1") |> String.replace(@description, entry)
      assert changed =~ entry
      assert {:ok, _} = Code.string_to_quoted(changed), entry
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), entry
    end

    assert FirmwareAppOnly.runs_no_dependency_code?(
             String.replace(
               @nerves_pack,
               @application,
               "def application do\n    [extra_applications: [:logger], mod: [], env: []]"
             )
           )

    for body <- [
          "[env: [k: 1]]",
          "[env: [k: {1, 2}]]",
          "[mod: {:\"Elixir.NervesMotd\", []}]",
          "[extra_applications: [{:logger, :optional}]]",
          "[registered: [%{}]]",
          "[description: {[97]}]",
          "[vsn: %{}]",
          "[start_phases: [go: []]]"
        ] do
      changed = String.replace(@nerves_pack, @application, "def application do\n    " <> body)
      assert changed != @nerves_pack, body
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), body
    end
  end

  # S12 fix round 3, review N1: Hex calls `to_string/1` on these options of
  # every dependency spec when Mix converges, and `String.Chars` on a tuple
  # or a map dispatches to an implementation any closure dependency may
  # define.
  test "a dependency's hex, repo and organization options are a literal atom or string" do
    motd = ~s|{:nerves_motd, "> 0.0.0"}|
    with_opts = &String.replace(@nerves_pack, motd, ~s|{:nerves_motd, "> 0.0.0", #{&1}}|)

    for opts <- [
          "hex: :nerves_motd",
          ~s|hex: "nerves_motd"|,
          "repo: :hexpm",
          ~s|repo: "hexpm"|,
          ~s|organization: "acme"|
        ] do
      changed = with_opts.(opts)
      assert changed =~ opts
      assert FirmwareAppOnly.runs_no_dependency_code?(changed), opts
    end

    for opts <- [
          ~s|hex: {"nerves_motd", "x"}|,
          "hex: %{}",
          ~s|repo: {"hexpm"}|,
          ~s|repo: ["hexpm"]|,
          "organization: %{a: 1}",
          "organization: 1",
          "hex: @version"
        ] do
      changed = with_opts.(opts)
      assert changed =~ opts
      assert {:ok, _} = Code.string_to_quoted(changed), opts
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), opts
    end
  end

  # S12 fix round 3, review N3: Nerves reads `nerves_package:` from every
  # dependency and calls the modules it names. A package that declares it
  # is a Nerves system or toolchain, never an .app-only library.
  test "a nerves_package key is Nerves tooling" do
    assert FirmwareAppOnly.runs_no_dependency_code?(@nerves_pack)
    assert FirmwareAppOnly.runs_no_dependency_code?(@nerves_pack_071)

    for entry <- [
          "nerves_package: [type: :system]",
          "nerves_package: [type: :system, platform: :\"Elixir.NervesMotd\"]",
          "nerves_package: []",
          "x: [{:nerves_package, []}]"
        ] do
      changed = with_entry("", entry)
      assert changed =~ entry
      assert {:ok, _} = Code.string_to_quoted(changed), entry
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), entry
    end
  end

  # S12 fix round 2, review G3: the compiler calls the modules some reserved
  # attributes name while it compiles mix.exs. That no dependency is on the
  # code path then is Mix's load order, not this check.
  test "a reserved module attribute but @moduledoc and @doc may run a module" do
    for extra <- ["@moduledoc false", "@moduledoc \"x\"", "@doc false\n  defp d, do: 1"] do
      assert FirmwareAppOnly.runs_no_dependency_code?(with_entry(extra, "x: 1")), extra
    end

    for extra <- [
          "@before_compile :\"Elixir.NervesMotd\"",
          "@after_compile :\"Elixir.NervesMotd\"",
          "@after_verify :\"Elixir.NervesMotd\"",
          "@on_definition :\"Elixir.NervesMotd\"",
          "@on_load :f",
          "@compile {:parse_transform, :nerves_motd_pt}",
          "@behaviour :\"Elixir.NervesMotd\"",
          "@derive [:\"Elixir.NervesMotd\"]",
          "@external_resource \"x\"",
          "@dialyzer :no_return",
          "@impl true",
          "@vsn \"1\"",
          "@file \"x\"",
          "@enforce_keys [:a]",
          "@deprecated \"x\"",
          "@typedoc \"x\"",
          "@fallback_to_any true",
          "@optional_callbacks []",
          "@nifs []"
        ] do
      changed = with_entry(extra, "x: 1")
      assert changed =~ extra
      assert {:ok, _} = Code.string_to_quoted(changed), extra
      refute FirmwareAppOnly.runs_no_dependency_code?(changed), extra
    end
  end

  test "attributes, interpolation of literals and attributes, Mix.env/0 and data are clean" do
    changed =
      String.replace(
        @nerves_pack,
        @application,
        "def application do\n    [x: [a: \"v\#{@version}-\#{1}\", b: {1, 2, 3}, c: Mix.env() != :test and true, d: %{\"k\" => [1.5, nil]}]]"
      )

    assert changed != @nerves_pack
    assert FirmwareAppOnly.runs_no_dependency_code?(changed)
  end

  test "only a manifest of one ebin .app, with no priv, is .app-only", %{} do
    file = &%{"path" => &1, "sha256" => String.duplicate("a", 64), "size" => 1, "mode" => 420}

    scan = fn ebin, priv ->
      %{
        beam_scan: %{
          "footprint" => %{
            "file_manifest" => %{"ebin" => Enum.map(ebin, file), "priv" => Enum.map(priv, file)}
          }
        }
      }
    end

    dir = Path.join(System.tmp_dir!(), "fw-app-only-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "mix.exs"), @nerves_pack)

    try do
      assert FirmwareAppOnly.app_only?(scan.(["ebin/nerves_pack.app"], []), dir)
      refute FirmwareAppOnly.app_only?(scan.([], []), dir)

      refute FirmwareAppOnly.app_only?(
               scan.(["ebin/nerves_pack.app", "ebin/Elixir.X.beam"], []),
               dir
             )

      refute FirmwareAppOnly.app_only?(scan.(["ebin/nerves_pack.app"], ["priv/x"]), dir)
      refute FirmwareAppOnly.app_only?(scan.(["ebin/x/nerves_pack.app"], []), dir)
      refute FirmwareAppOnly.app_only?(%{beam_scan: %{"footprint" => %{}}}, dir)

      refute FirmwareAppOnly.app_only?(
               scan.(["ebin/nerves_pack.app"], []),
               Path.join(dir, "none")
             )

      # Review W1: a package with source to compile is not proven to compile
      # no module; the builder's compile only gave none.
      for source <- ["lib", "src"] do
        File.mkdir_p!(Path.join(dir, source))
        File.write!(Path.join([dir, source, "x.ex"]), "")
        refute FirmwareAppOnly.app_only?(scan.(["ebin/nerves_pack.app"], []), dir), source
        File.rm_rf!(Path.join(dir, source))
      end

      File.write!(Path.join(dir, "lib"), "")
      refute FirmwareAppOnly.app_only?(scan.(["ebin/nerves_pack.app"], []), dir)
      File.rm!(Path.join(dir, "lib"))
      assert FirmwareAppOnly.app_only?(scan.(["ebin/nerves_pack.app"], []), dir)
    after
      File.rm_rf!(dir)
    end
  end
end
