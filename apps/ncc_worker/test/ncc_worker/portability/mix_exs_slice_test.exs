defmodule NccWorker.Portability.MixExsSliceTest do
  use ExUnit.Case, async: true

  alias NccWorker.Portability.MixExsSlice

  # The observation is on the line marked `# <-`.
  defp judge(source) do
    line =
      source
      |> String.split("\n")
      |> Enum.find_index(&String.contains?(&1, "# <-"))
      |> Kernel.+(1)

    MixExsSlice.judge(source, line)
  end

  test "a read used only for deps is allowed (the dashboard's LIVE_VIEW_PATH)" do
    assert :ok =
             judge("""
             defmodule D.MixProject do
               use Mix.Project
               def project, do: [app: :d, version: "0.8.7", deps: deps()]
               defp deps, do: [{:phoenix_live_view, live_view_opts()}]
               defp live_view_opts do
                 if path = System.get_env("LIVE_VIEW_PATH") do # <-
                   [path: path]
                 else
                   "~> 1.0"
                 end
               end
             end
             """)
  end

  test "a read in test_paths is allowed (sentry's SENTRY_INTEGRATION)" do
    assert :ok =
             judge("""
             defmodule S.MixProject do
               use Mix.Project
               def project do
                 [
                   app: :sentry,
                   version: "14.0.1",
                   test_paths: if(System.get_env("SENTRY_INTEGRATION"), do: ["i"], else: ["test"]), # <-
                   deps: []
                 ]
               end
             end
             """)
  end

  test "a module-body conditional choosing a dependency's version is allowed (plug)" do
    assert :ok =
             judge("""
             defmodule P.MixProject do
               use Mix.Project
               if System.get_env("PLUG_CRYPTO_2_0", "true") == "true" do # <-
                 defp plug_crypto_version, do: "~> 2.0"
               else
                 defp plug_crypto_version, do: "~> 1.1"
               end
               def project, do: [app: :plug, version: "1.0.0", deps: deps()]
               defp deps, do: [{:plug_crypto, plug_crypto_version()}]
             end
             """)
  end

  test "a read in elixirc_options refuses" do
    assert {:refuse, "sets elixirc_options"} =
             judge("""
             defmodule E.MixProject do
               use Mix.Project
               def project do
                 [app: :e, version: "1.0.0", elixirc_options: [debug_info: System.get_env("D") == "1"]] # <-
               end
             end
             """)
  end

  test "erlc_options chosen by :os.type() refuses through a module attribute" do
    assert {:refuse, "sets erlc_options"} =
             judge("""
             defmodule W.MixProject do
               use Mix.Project
               @defines if match?({:win32, _}, :os.type()), do: [{:d, :WIN}], else: [] # <-
               def project, do: [app: :w, version: "1.0.0", erlc_options: @defines]
             end
             """)
  end

  test "a version derived from git refuses through a helper" do
    assert {:refuse, "sets version"} =
             judge("""
             defmodule G.MixProject do
               use Mix.Project
               def project, do: [app: :g, version: version()]
               defp version do
                 {v, 0} = System.cmd("git", ["describe"]) # <-
                 String.trim(v)
               end
             end
             """)
  end

  test "a read that reaches application/0 refuses" do
    assert {:refuse, "reaches application/0"} =
             judge("""
             defmodule A.MixProject do
               use Mix.Project
               def project, do: [app: :a, version: "1.0.0"]
               def application, do: [env: [host: System.get_env("HOST")]] # <-
             end
             """)
  end

  test "a compile alias makes aliases compile-relevant; others are not" do
    assert {:refuse, "sets aliases"} =
             judge("""
             defmodule C.MixProject do
               use Mix.Project
               def project, do: [app: :c, version: "1.0.0", aliases: [compile: [System.get_env("X")]]] # <-
             end
             """)

    assert :ok =
             judge("""
             defmodule C.MixProject do
               use Mix.Project
               def project, do: [app: :c, version: "1.0.0", aliases: [docs: [System.get_env("X")]]] # <-
             end
             """)
  end

  test "keyword literals joined with ++ local calls are followed" do
    assert {:refuse, "sets compilers"} =
             judge("""
             defmodule J.MixProject do
               use Mix.Project
               def project, do: [app: :j, version: "1.0.0"] ++ extra()
               defp extra, do: [compilers: [System.get_env("C")]] # <-
             end
             """)
  end

  test "a project/0 that is not a keyword literal refuses whatever the read" do
    assert {:refuse, "project/0 is not a keyword list literal"} =
             judge("""
             defmodule K.MixProject do
               use Mix.Project
               def project, do: Keyword.merge(base(), deps: deps())
               defp base, do: [app: :k, version: "1.0.0"]
               defp deps, do: [{:x, System.get_env("V")}] # <-
             end
             """)
  end

  test "an unparsable file refuses" do
    assert {:refuse, "mix.exs does not parse"} = MixExsSlice.judge("defmodule (", 1)
  end

  describe "fail closed" do
    test "a defp defined twice under a host conditional taints its callers" do
      assert {:refuse, "sets erlc_options"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 case :os.type() do # <-
                   {:win32, _} -> defp defines, do: [{:d, :WIN}]
                   _ -> defp defines, do: []
                 end
                 def project, do: [app: :t, version: "1.0.0", erlc_options: defines()]
               end
               """)
    end

    test "an attribute assigned inside a host conditional is tainted" do
      assert {:refuse, "sets erlc_options"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 if match?({:win32, _}, :os.type()) do # <-
                   @defines [{:d, :WIN}]
                 else
                   @defines []
                 end
                 def project, do: [app: :t, version: "1.0.0", erlc_options: @defines]
               end
               """)
    end

    test "default arguments and captures do not hide a tainted helper" do
      assert {:refuse, "sets version"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: version()]
                 defp version(prefix \\\\ "") do
                   prefix <> System.get_env("V") # <-
                 end
               end
               """)

      assert {:refuse, "sets compilers"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: "1.0.0", compilers: Enum.map([:a], &pick/1)]
                 defp pick(c), do: if(System.get_env("C"), do: c, else: :b) # <-
               end
               """)
    end

    test "a self-qualified call is followed like a local one" do
      assert {:refuse, "sets version"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: __MODULE__.version()]
                 def version, do: System.get_env("V") # <-
               end
               """)
    end

    test "an observation outside every definition refuses" do
      assert {:refuse, "observation outside every definition"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 Process.put(:v, System.get_env("V")) # <-
                 def project, do: [app: :t, version: "1.0.0", deps: []]
               end
               """)

      assert {:refuse, "observation outside every definition"} =
               judge("""
               v = System.get_env("V") # <-
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: "1.0.0", deps: []]
               end
               """)
    end

    test "a line the file does not have refuses" do
      source = """
      defmodule T.MixProject do
        use Mix.Project
        def project, do: [app: :t, version: "1.0.0"]
      end
      """

      assert {:refuse, "observation outside every definition"} = MixExsSlice.judge(source, 99)
    end

    test "a store read back in a compile-relevant key refuses" do
      assert {:refuse, "sets version"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: Process.get(:v), deps: deps()]
                 defp deps do
                   Process.put(:v, System.get_env("V")) # <-
                   []
                 end
               end
               """)

      assert {:refuse, "sets version"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: :persistent_term.get(:v), deps: deps()]
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)
    end

    test "an unknown local or remote call in a compile-relevant key refuses" do
      assert {:refuse, "sets version"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 import Helper
                 def project, do: [app: :t, version: helper_version(), deps: deps()]
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)

      assert {:refuse, "reaches application/0"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: "1.0.0", deps: deps()]
                 def application, do: [env: Helper.env()]
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)
    end

    test "a tainted value handed to a module-body statement refuses" do
      assert {:refuse, "reaches a module-body statement"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 defp v, do: System.get_env("V") # <-
                 System.put_env("W", v())
                 def project, do: [app: :t, version: "1.0.0", deps: []]
               end
               """)
    end

    test "dynamic evaluation anywhere in mix.exs refuses" do
      for snippet <- [
            ~s|@version Code.eval_string("1")|,
            ~s|Module.register_attribute(__MODULE__, :x, accumulate: true)|,
            ~s|defmacro m, do: quote(do: 1)|,
            ~s|@cfg Mix.Project.config()|
          ] do
        assert {:refuse, "mix.exs evaluates code dynamically"} =
                 judge("""
                 defmodule T.MixProject do
                   use Mix.Project
                   #{snippet}
                   def project, do: [app: :t, version: "1.0.0", deps: deps()]
                   defp deps, do: [{:x, System.get_env("V")}] # <-
                 end
                 """)
      end
    end

    test "a typical mix.exs with ordinary helpers stays allowed" do
      assert :ok =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 @version "1.2.3"
                 @source_url "https://example.com/t"
                 def project do
                   [
                     app: :t,
                     version: @version,
                     elixir: "~> 1.14",
                     elixirc_paths: elixirc_paths(Mix.env()),
                     compilers: Mix.compilers(),
                     start_permanent: Mix.env() == :prod,
                     deps: deps(),
                     docs: [source_url: @source_url]
                   ]
                 end
                 def application, do: [extra_applications: [:logger], mod: {T.Application, []}]
                 defp elixirc_paths(:test), do: ["lib", "test/support"]
                 defp elixirc_paths(_), do: ["lib"]
                 defp deps do
                   [{:jason, System.get_env("JASON_VERSION", "~> 1.0")}] # <-
                 end
               end
               """)
    end

    test "a project/0 defined twice refuses" do
      assert {:refuse, "project/0 is not one plain definition"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 if System.get_env("X") do # <-
                   def project, do: [app: :t, version: "1.0.0"]
                 else
                   def project, do: [app: :t, version: "2.0.0"]
                 end
               end
               """)
    end
  end

  describe "what the slice cannot read" do
    test "a definition the slice cannot name refuses instead of raising" do
      assert {:refuse, "mix.exs defines a function the slice cannot name"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def Foo.bar, do: 1
                 def project, do: [app: :t, version: "1.0.0", deps: deps()]
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)
    end

    test "an unexpected failure inside the analysis refuses, never raises" do
      assert {:refuse, "mix.exs could not be analysed"} =
               MixExsSlice.judge(%MixExsSlice{index: :garbage}, 1)
    end

    test "the module that uses Mix.Project is the one judged" do
      assert :ok =
               judge("""
               defmodule Helper do
                 def project, do: :not_this_one
               end
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: "1.0.0", deps: deps()]
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)

      assert {:refuse, "observation outside every definition"} =
               judge("""
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: Helper.v()]
               end
               defmodule Helper do
                 def v, do: System.get_env("V") # <-
               end
               """)
    end

    test "no or several Mix.Project modules refuse" do
      assert {:refuse, "mix.exs defines no Mix.Project module"} =
               judge("""
               defmodule T.MixProject do
                 def project, do: [app: :t, version: "1.0.0", deps: deps()]
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)

      assert {:refuse, "mix.exs defines several Mix.Project modules"} =
               judge("""
               defmodule A.MixProject do
                 use Mix.Project
                 def project, do: [app: :a, version: "1.0.0"]
               end
               defmodule T.MixProject do
                 use Mix.Project
                 def project, do: [app: :t, version: "1.0.0", deps: deps()]
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)
    end

    test "Application reads in a compile-relevant key do not refuse an unrelated observation" do
      assert :ok =
               judge("""
               defmodule E.MixProject do
                 use Mix.Project
                 def project do
                   [app: :e, version: "1.0.0", make_force_build: Application.get_env(:e, :force, false), deps: deps()]
                 end
                 defp deps, do: [{:x, System.get_env("V")}] # <-
               end
               """)
    end

    test "an oversized source refuses" do
      source =
        "defmodule T.MixProject do\n  use Mix.Project\n  def project, do: [app: :t]\nend\n" <>
          String.duplicate("# padding\n", 30_000)

      assert {:refuse, "mix.exs is too large"} = MixExsSlice.judge(source, 3)
    end

    test "a too deeply nested source refuses" do
      nested = String.duplicate("[", 400) <> String.duplicate("]", 400)

      source = """
      defmodule T.MixProject do
        use Mix.Project
        def project, do: [app: :t, version: "1.0.0", deps: deps()]
        defp deps, do: #{nested}
      end
      """

      assert {:refuse, "mix.exs is too deeply nested"} = MixExsSlice.judge(source, 4)
    end

    test "one analysis judges many observations" do
      source = """
      defmodule T.MixProject do
        use Mix.Project
        def project, do: [app: :t, version: version(), deps: deps()]
        defp version, do: System.get_env("V")
        defp deps, do: [{:x, System.get_env("X")}]
      end
      """

      assert {:ok, %MixExsSlice{} = analysis} = MixExsSlice.analyse(source)
      assert {:refuse, "sets version"} = MixExsSlice.judge(analysis, 4)
      assert :ok = MixExsSlice.judge(analysis, 5)
      assert {:refuse, "mix.exs does not parse"} = MixExsSlice.analyse("defmodule (")
    end
  end

  describe "direct_version_line?/3" do
    # Credo's shape: a module-body conditional on the Elixir version that
    # picks which helper project/0 joins, so the slice itself refuses.
    @credo """
    defmodule C.MixProject do
      use Mix.Project
      def project, do: [app: :c, version: "1.0.0", deps: []] ++ cli_entry()
      if Version.match?(System.version(), ">= 1.19.0-dev") do
        defp cli_entry, do: []
      else
        defp cli_entry, do: [preferred_cli_env: []]
      end
      defp opts do
        if Version.compare(System.version(), "1.20.0-dev") == :lt, do: [a: 1], else: []
      end
      defp multi do
        Version.match?(
          System.version(),
          "~> 1.15"
        )
      end
      defp other, do: System.version() |> String.split(".")
      defp both, do: Version.match?(System.version(), ">= 1.0.0") and System.version() > "1"
      defp req, do: Version.match?(System.version(), @req)
      defp three, do: Version.match?(System.version(), "~> 1.0", allow_pre: false)
      defp info, do: Version.match?(System.version(), "~> 1.0") and System.build_info()
    end
    """

    defp direct?(source, line, mfa) do
      {:ok, analysis} = MixExsSlice.analyse(source)
      MixExsSlice.direct_version_line?(analysis, line, mfa)
    end

    test "System.version() as a direct argument of a literal Version.match?/compare" do
      assert {:refuse, _} = MixExsSlice.judge(@credo, 4)

      for line <- [4, 10] do
        assert direct?(@credo, line, "System.version/0")
      end

      assert direct?(@credo, 4, "Version.match?/2")
      assert direct?(@credo, 10, "Version.compare/2")
      refute direct?(@credo, 4, "Version.compare/2")
      refute direct?(@credo, 10, "Version.match?/2")
      refute direct?(@credo, 4, "System.build_info/0")
      refute direct?(@credo, 4, "Version.match?/3")

      # Over several lines: the read's line and the call's line each pass.
      assert direct?(@credo, 13, "Version.match?/2")
      assert direct?(@credo, 14, "System.version/0")
      refute direct?(@credo, 15, "System.version/0")
    end

    test "any other use of the version on the line refuses" do
      for line <- 19..22 do
        for mfa <- ["System.version/0", "Version.match?/2"] do
          refute direct?(@credo, line, mfa), "line #{line} #{mfa}"
        end
      end

      refute direct?(@credo, 18, "System.version/0")
      refute direct?(@credo, 3, "System.version/0")
      refute direct?(@credo, 999, "System.version/0")
    end

    test "a file that can rename Version or System refuses" do
      for header <- [
            "alias Foo.Version",
            "alias Foo.Bar, as: System",
            "import Version",
            "alias Foo.{Version, Bar}",
            "defmodule Version do\n  def match?(_, _), do: true\nend"
          ] do
        source = String.replace(@credo, "  use Mix.Project\n", "  use Mix.Project\n  #{header}\n")
        line = @credo |> String.split("\n") |> Enum.find_index(&(&1 =~ "1.19.0-dev"))
        shift = header |> String.split("\n") |> length()

        refute direct?(source, line + 1 + shift, "System.version/0"), header
      end

      # An unrelated alias does not.
      source =
        String.replace(@credo, "  use Mix.Project\n", "  use Mix.Project\n  alias Foo.Bar\n")

      assert direct?(source, 5, "System.version/0")
    end

    test "a qualified Elixir.Version or a capture is no direct call" do
      source = """
      defmodule C.MixProject do
        use Mix.Project
        def project, do: [app: :c, version: "1.0.0", deps: []]
        defp a, do: Elixir.Version.match?(System.version(), "~> 1.0")
        defp b, do: Enum.map([System.version()], &Version.match?(&1, "~> 1.0"))
        defp c, do: Version.match?(System.version(), ~S"~> 1.0")
      end
      """

      for line <- 4..6, mfa <- ["System.version/0", "Version.match?/2"] do
        refute direct?(source, line, mfa), "line #{line} #{mfa}"
      end
    end
  end

  describe "os_family_line?/2" do
    # Judge revision 35: a dependency's `mix.exs` reading `:os.type()` only to
    # pick on its family, so its build records the family alone.
    @fixtures Path.expand("../../fixtures/mix_exs", __DIR__)
    @circuits_uart File.read!(Path.join(@fixtures, "circuits_uart-1.7.0.mix_exs"))
    @file_system File.read!(Path.join(@fixtures, "file_system-1.1.1.mix_exs"))
    @circuits_i2c File.read!(Path.join(@fixtures, "circuits_i2c-2.1.1.mix_exs"))

    defp family_line?(source, line) do
      assert {:ok, analysis} = MixExsSlice.analyse(source)
      MixExsSlice.os_family_line?(analysis, line)
    end

    # A mix.exs whose line 5 is `defp x, do: (<body>)`, after `header` on line 3.
    defp os_line(body, header \\ "alias Foo.Bar") do
      """
      defmodule O.MixProject do
        use Mix.Project
        #{header}
        def project, do: [app: :o, version: "1.0.0", deps: [], make_executable: x()]
        defp x, do: (#{body})
      end
      """
    end

    test "circuits_uart 1.7.0's make_executable/0 and make_error_message/0 reach the family" do
      assert family_line?(@circuits_uart, 88)
      assert family_line?(@circuits_uart, 109)

      # The rest of the file: the case's own lines, the project keys that
      # call them, a line the file does not have.
      for line <- [18, 20, 87, 89, 90, 92, 93, 108, 110, 111, 999] do
        refute family_line?(@circuits_uart, line), "line #{line}"
      end
    end

    test "a read matched on the name keeps it: file_system 1.1.1 and circuits_i2c 2.1.1" do
      # `{:unix, :darwin} -> compile_mac()`: on darwin the alias builds priv/mac_listener.
      refute family_line?(@file_system, 47)
      # `{:unix, :linux} -> Circuits.I2C.I2CDev`: the default backend.
      refute family_line?(@circuits_i2c, 93)
    end

    test "a case on the read whose every clause is _, {atom, _} or {_, _}, unguarded" do
      for body <- [
            ~S|case :os.type() do {:win32, _} -> "mingw32-make"; _ -> :default end|,
            ~S|case :os.type() do {_, _} -> 1 end|,
            ~S|case :os.type() do _ -> 1 end|,
            ~S|case :os.type() do {nil, _} -> 1; {true, _} -> 2; _ -> 3 end|,
            ~S|case :os.type() do {:win32, _} -> (case :os.type() do {:nt, _} -> 1; _ -> 2 end); _ -> 3 end|
          ] do
        assert family_line?(os_line(body), 5), body
      end
    end

    test "match?/2 with a family pattern, and a match whose value is dropped" do
      for body <- [
            ~S|match?({:win32, _}, :os.type())|,
            ~S|match?({_, _}, :os.type()) and match?({:unix, _}, :os.type())|,
            ~S|if match?({:win32, _}, :os.type()), do: "a", else: "b"|,
            ~S|({family, _} = :os.type(); family)|,
            ~S|({_fam, _} = :os.type(); :ok)|,
            ~S|({_, _} = :os.type(); :ok)|
          ] do
        assert family_line?(os_line(body), 5), body
      end
    end

    # Review B2: a failed match carries the whole tuple (CaseClauseError,
    # MatchError), which a rescue can read. Only a case that ends in a
    # catch-all and a match that every 2-tuple meets pass.
    test "a case or a match that can fail on a unix host, and so raise with the tuple" do
      for body <- [
            ~S|case :os.type() do {:win32, _} -> 1 end|,
            ~S|case :os.type() do {:win32, _} -> 1; {:unix, _} -> 2 end|,
            ~S|case :os.type() do _ -> 1; {:win32, _} -> 2 end|,
            ~S|({:win32, _} = :os.type(); :ok)|,
            ~S|({:unix, _} = :os.type(); :ok)|,
            ~S|({__MODULE__, _} = :os.type(); :ok)|,
            ~S|try do (case :os.type() do {:win32, _} -> 1 end) rescue e -> e end|,
            ~S|try do (case :os.type() do {:win32, _} -> 1; _ -> 2 end) rescue e -> e end|,
            ~S|try do ({:win32, _} = :os.type(); 1) rescue e -> e end|
          ] do
        refute family_line?(os_line(body), 5), body
      end
    end

    # Review B1: a call on the read's line whose callee tail-calls
    # `:os.type()` (or a fun of it) leaves the mix.exs frame on top at that
    # line, so every call there but the reads fails the line.
    test "any other call on the line fails it: a helper, a lazy fun, a capture, a macro" do
      safe = ~S|(case :os.type() do {:win32, _} -> "mingw32-make"; _ -> :default end)|
      header = "@f &:os.type/0"

      for other <- [
            "host()",
            "to_charlist(inspect(host()))",
            "Keyword.get_lazy([], :host, @f)",
            "Map.get_lazy(%{}, :k, @f)",
            "Enum.map([1], fn _ -> 1 end)",
            "inspect(1)",
            "to_string(1)",
            ~S|"a#{1}"|,
            ~S|~c"x"|,
            "@f",
            "self()",
            "Kernel.node()",
            "raise \"x\"",
            "1 + 2",
            "[1] ++ [2]",
            "1 in [1]"
          ] do
        source =
          "{#{safe}, #{other}}"
          |> os_line(header)
          |> String.replace("  defp x, do:", "  defp host, do: :os.type()\n  defp x, do:")

        # An attribute read calls nothing; everything else here is a call.
        assert family_line?(source, 6) == (other == "@f"), other
      end

      for body <- [
            ~S|%{"HOST" => if(match?({:win32, _}, :os.type()), do: "win", else: inspect(host()))}|,
            ~S|{case :os.type() do {:win32, _} -> 1; _ -> host() end, 1}|,
            ~S|(with {:unix, _} <- :os.type(), do: 1)|,
            ~S|(cond do match?({:win32, _}, :os.type()) -> 1; true -> 2 end)|,
            ~S|(fn -> case :os.type() do _ -> 1 end end)|
          ] do
        refute family_line?(os_line(body), 5), body
      end

      # Data, a one-line def's plain head and its `do:` call nothing; a def
      # with an implicit try (`rescue:`) is no plain body.
      assert family_line?(os_line("{#{safe}, [a: 1, b: %{c: {2, 3}}], :ok, nil, Foo.Bar}"), 5)
      refute family_line?(os_line("#{safe}), rescue: (_ -> 1"), 5)
    end

    test "a bound value, a pattern on the name, a guard, a pin, an argument or a pipe" do
      for body <- [
            ~S|case :os.type() do {:unix, name} -> name; _ -> nil end|,
            ~S|case :os.type() do {:unix, n} when n in [:freebsd, :openbsd] -> "gmake"; _ -> "make" end|,
            ~S|case :os.type() do os -> os end|,
            ~S|case :os.type() do {:unix, :darwin} -> :mac; _ -> :ok end|,
            ~S|case :os.type() do {:win32, _n} -> 1; _ -> 2 end|,
            ~S|case :os.type() do {:win32, _} = os -> os; _ -> 2 end|,
            ~S|case :os.type() do {^fam, _} -> 1; _ -> 2 end|,
            ~S|case :os.type() do {:a, _, _} -> 1; _ -> 2 end|,
            ~S|case :os.type() do _ when true -> 1 end|,
            ~S|case :os.type() do {:win32, _} -> 1; _ -> :os.type() end|,
            ~S|case elem(:os.type(), 1) do :linux -> 1; _ -> 2 end|,
            ~S|elem(:os.type(), 0)|,
            ~S|f(:os.type())|,
            ~S/:os.type() |> elem(0)/,
            ~S/:os.type() |> case do {:win32, _} -> 1; _ -> 2 end/,
            ~S|:os.type()|,
            ~S|:os.type(:x)|,
            ~S|{f, _} = :os.type()|,
            ~S|(os = :os.type(); elem(os, 0))|,
            ~S|({_, name} = :os.type(); name)|,
            ~S|(x = {f, _} = :os.type(); {x, f})|,
            ~S|({^fam, _} = :os.type(); :ok)|,
            ~S|match?(_, :os.type())|,
            ~S|({:unix, _} = :os.type(); :ok)|,
            ~S|match?({:win32, n} when n != :x, :os.type())|,
            ~S|match?({:unix, :darwin}, :os.type())|
          ] do
        refute family_line?(os_line(body), 5), body
      end
    end

    test "anything else on the line that could call os:type/0 keeps the name" do
      safe = ~S|case :os.type() do {:win32, _} -> 1; _ -> 2 end|

      for other <- [
            "f.()",
            "Os.type()",
            "mod.type()",
            "type()",
            "&:os.type/0",
            "Function.capture(:os, :type, 0)",
            "elem(:os.type(), 1)",
            ":os.getenv(\"X\")"
          ] do
        refute family_line?(os_line("{#{safe}, #{other}}"), 5), other
      end

      # With nothing else, the same line passes.
      assert family_line?(os_line("{#{safe}, 3}"), 5)
    end

    # Re-review R1-B1: a default argument runs in the clause Elixir generates
    # for it, at the default's line (the def's own on one line), so a read or a
    # call there leaves the mix.exs frame on top at that line. Any head that is
    # not plain (variables, `_`, literals, data patterns) fails the lines it
    # spans.
    test "a def head with a default, a guard or a non-plain pattern fails its lines" do
      def_line = fn line5, header ->
        """
        defmodule O.MixProject do
          use Mix.Project
          #{header}
          def project, do: [app: :o, version: "1.0.0", deps: [], make_executable: x()]
          #{line5}
          defp host, do: :os.type()
        end
        """
      end

      safe = ~S|(case :os.type() do {:win32, _} -> os; _ -> os end)|

      for line5 <- [
            "defp x(os \\\\ :os.type()), do: #{safe}",
            "defp x(os \\\\ host()), do: #{safe}",
            "defp x(os \\\\ Keyword.get_lazy([], :k, @f)), do: #{safe}",
            "defp x(os \\\\ 1), do: #{safe}",
            "defp x(a, os \\\\ nil), do: #{safe}",
            "defp x(os \\\\ :os.type()) do #{safe} end",
            "defp x(os) when os == 1, do: #{safe}",
            "defp x(os) when is_atom(os), do: #{safe}",
            "defp x(%{} = os), do: #{safe}",
            "defp x(\"a\" <> os), do: #{safe}",
            "defp x(<<os::8>>), do: #{safe}",
            "defp x(%URI{} = os), do: #{safe}",
            "defp x(@f), do: #{safe}",
            "defp x(^os), do: #{safe}"
          ] do
        refute family_line?(def_line.(line5, "@f &:os.type/0"), 5), line5
      end

      # A head that spans lines: every line of it fails.
      multi = def_line.("defp x(\n    os \\\\ :os.type()), do: #{safe}", "")
      refute family_line?(multi, 6)

      # A plain head calls nothing: variables, `_`, literals, data patterns.
      for line5 <- [
            "defp x, do: #{safe}",
            "defp x(), do: #{safe}",
            "defp x(os, _, :lit, 1, \"s\", {a, [b | c]}, %{k: d}, [e: f], {:{}, g, h}, Foo), do: #{safe}",
            "defp x(os) do #{safe} end"
          ] do
        assert family_line?(def_line.(line5, ""), 5), line5
      end
    end

    test "a line with no read, a file that can expand a macro, a match?/2 of its own" do
      for body <- [~S|System.get_env("X")|, ~S|"no read"|] do
        refute family_line?(os_line(body), 5), body
      end

      # A macro the file brings in could expand to a read the line cannot show.
      for header <- ["import Bitwise", "require Logger", "use Foo", "use Mix.Project.Other"],
          body <- [~S|case :os.type() do _ -> 1 end|, ~S|match?({:win32, _}, :os.type())|] do
        refute family_line?(os_line(body, header), 5), "#{header}: #{body}"
      end

      source =
        String.replace(
          @circuits_uart,
          "  use Mix.Project\n",
          "  use Mix.Project\n  require Logger\n"
        )

      refute family_line?(source, 89)

      # A match?/2 of its own is not Kernel's; a case cannot be renamed.
      header = "defp match?(_a, _b), do: true"
      refute family_line?(os_line(~S|match?({:win32, _}, :os.type())|, header), 5)
      assert family_line?(os_line(~S|case :os.type() do _ -> 1 end|, header), 5)
    end

    # Review N2: the frame's module must be one the analysed file defines.
    test "defined_module?/2 names the file's own modules, nested ones by their full name" do
      source = """
      defmodule Outer.MixProject do
        use Mix.Project
        def project, do: [app: :o, version: "1.0.0", deps: []]

        defmodule Inner do
          def x, do: 1
        end
      end

      defmodule :plain_erl_name do
      end
      """

      assert {:ok, analysis} = MixExsSlice.analyse(source)

      for module <- ["Elixir.Outer.MixProject", "Elixir.Outer.MixProject.Inner", "plain_erl_name"] do
        assert MixExsSlice.defined_module?(analysis, module), module
      end

      for module <- [
            "Elixir.Outer",
            "Elixir.Inner",
            "Elixir.Pkg.MixProject",
            "Outer.MixProject",
            nil,
            1
          ] do
        refute MixExsSlice.defined_module?(analysis, module), inspect(module)
      end

      {:ok, cu} = MixExsSlice.analyse(@circuits_uart)
      assert MixExsSlice.defined_module?(cu, "Elixir.Circuits.UART.MixProject")

      refute MixExsSlice.defined_module?(
               %MixExsSlice{index: %{}},
               "Elixir.Circuits.UART.MixProject"
             )
    end

    test "a mix.exs the slice refuses is false" do
      source = os_line(~S|case :os.type() do _ -> 1 end|, ~S|Code.eval_string("1")|)
      assert {:refuse, _} = analysis = MixExsSlice.analyse(source)
      refute MixExsSlice.os_family_line?(analysis, 5)
      refute MixExsSlice.os_family_line?(%MixExsSlice{index: %{}}, 5)
    end
  end
end
