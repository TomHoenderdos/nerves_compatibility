defmodule NccWorker.Portability.PatchInvariantTest do
  # Judge revision 37: a module-body `System.version/0` read whose every use
  # on its line reduces the version to its major and minor. The shapes below
  # are cut from the packages they name (lines and surrounding code kept
  # where they matter: what precedes the read, and what shares its line).
  use ExUnit.Case, async: true

  alias NccWorker.Portability.PatchInvariant

  # The line of the first line in `source` holding `marker`.
  defp line_of(source, marker) do
    index = source |> String.split("\n") |> Enum.find_index(&String.contains?(&1, marker))
    assert index, "no line with #{inspect(marker)}"
    index + 1
  end

  defp site(source, marker), do: PatchInvariant.site(source, line_of(source, marker))

  defp forms(source, marker) do
    assert {:ok, %{"forms" => forms}} = site(source, marker), source
    forms
  end

  defp refused(source, marker), do: assert(site(source, marker) == :error, source)

  # dialyxir 1.4.8 and 1.4.9, lib/dialyxir/project.ex: the header, a
  # function reading the version at runtime, and the module-body `if` at 467.
  @dialyxir """
  defmodule Dialyxir.Project do
    @moduledoc false
    import Dialyxir.Output

    alias Dialyxir.FilterMap
    alias Dialyxir.Formatter.Short
    alias Dialyxir.Formatter.Utils

    # Maximum depth in the dependency tree to traverse before giving up.
    @max_dep_traversal_depth 100

    def plts_list(deps, include_project \\\\ true, exclude_core \\\\ false) do
      global_plt("erlang-\#{otp_vsn()}_elixir-\#{System.version()}") ++ deps
    end

    @spec load_apps([atom()]) :: :ok
    def load_apps(apps), do: Enum.each(apps, &Application.load/1)

    if System.version() |> Version.parse!() |> (&(&1.major >= 1 and &1.minor >= 15)).() do
      defp app_dep_specs(app) do
        dependencies = Application.spec(app, :applications) || []
        {dependencies, Application.spec(app, :optional_applications) || []}
      end
    else
      defp app_dep_specs(app) do
        {Application.spec(app, :applications) || [], []}
      end
    end
  end
  """

  # mimic 2.5.0, lib/mimic/module.ex: the attribute at 4, its one use at 129.
  @mimic """
  defmodule Mimic.Module do
    alias Mimic.{Cover, Server}

    @elixir_version System.version() |> Float.parse() |> elem(0)
    @moduledoc false

    @spec original(module) :: module
    def original(module), do: "\#{module}.Mimic.Original.Module" |> String.to_atom()

    if @elixir_version >= 1.18 do
      defp generate_mimic_struct(module), do: Map.from_struct(module.__struct__())
    else
      defp generate_mimic_struct(module), do: module.__info__(:struct)
    end
  end
  """

  # path_glob 0.2.0, lib/path_glob.ex: the read at 10, an imported macro at 30.
  @path_glob """
  defmodule PathGlob do
    @moduledoc \"\"\"
    Implements glob matching using the same semantics as `Path.wildcard/2`, but
    without any filesystem interaction.
    \"\"\"

    import PathGlob.Parser
    import NimbleParsec, only: [defparsecp: 3]

    if System.version() >= "1.11" && Code.ensure_loaded?(Mix) && Mix.env() == :test do
      require Logger
      Logger.put_module_level(__MODULE__, :none)

      defmacrop debug(message) do
        quote do
          require Logger
          Logger.debug("PathGlob: " <> unquote(message))
        end
      end
    else
      defmacrop debug(message) do
        quote do
          _ = fn -> unquote(message) end
          :ok
        end
      end
    end

    defparsecp(:parse, glob(), inline: true)
  end
  """

  describe "the three production shapes" do
    test "dialyxir's capture of the parsed struct reads major and minor only" do
      assert [%{"form" => "capture"}] = forms(@dialyxir, "if System.version()")
      assert {:ok, %{"reads" => 1}} = site(@dialyxir, "if System.version()")
    end

    test "mimic's Float.parse |> elem(0) keeps major.minor" do
      assert [%{"form" => "float"}] = forms(@mimic, "@elixir_version System")
    end

    test "path_glob's binary compare against a two-part literal" do
      assert [%{"form" => "compare", "op" => ">=", "literal" => "1.11", "side" => "right"}] =
               forms(@path_glob, "if System.version()")
    end

    test "a runtime read in a def body is not a module-body site" do
      refused(@dialyxir, "global_plt(")
    end
  end

  # A module whose body holds `body` after a plain header.
  defp mod(body), do: "defmodule Pkg do\n  @moduledoc false\n" <> body <> "\nend\n"

  describe "forms" do
    test "a field of Version.parse!/1, piped or not" do
      for body <- [
            "@m Version.parse!(System.version()).minor",
            "@m (System.version() |> Version.parse!()).major",
            "@arg if Version.parse!(System.version()).minor >= 13, do: :eof, else: :all"
          ] do
        assert [%{"form" => "field"}] = forms(mod(body), "System.version()"), body
      end
    end

    test "Float.parse/1 then elem 0, piped or not" do
      for body <- [
            "@v elem(Float.parse(System.version()), 0)",
            "@v System.version() |> Float.parse() |> elem(0)",
            "@v elem(System.version() |> Float.parse(), 0)"
          ] do
        assert [%{"form" => "float"}] = forms(mod(body), "System.version()"), body
      end
    end

    test "a case on Version.parse/1 whose clauses read major and minor only" do
      body = """
        @new (case Version.parse(System.version()) do
          {:ok, v} -> {v.major, v.minor} >= {1, 15}
          :error -> false
        end)
      """

      assert [%{"form" => "case"}] = forms(mod(body), "Version.parse(System")

      piped = """
        @new (System.version() |> Version.parse() |> case do
          {:ok, _} -> true
          _ -> false
        end)
      """

      assert [%{"form" => "case"}] = forms(mod(piped), "System.version()")
    end

    test "every comparison operator, either side, against a two-part literal" do
      for op <- ~w(< > <= >= == != === !==) do
        assert [%{"form" => "compare", "op" => ^op, "side" => "right"}] =
                 forms(mod("@a System.version() #{op} \"1.11\""), "System")

        assert [%{"form" => "compare", "op" => ^op, "side" => "left"}] =
                 forms(mod("@a \"1.11\" #{op} System.version()"), "System")
      end
    end

    test "an unless condition, not and !, a nested module" do
      assert [_] = forms(mod("unless System.version() < \"1.15\", do: @x(1)"), "System")
      assert [_] = forms(mod("@n not (System.version() >= \"1.11\")"), "System")
      assert [_] = forms(mod("@n !(System.version() >= \"1.11\")"), "System")

      nested = mod("defmodule Inner do\n  @v System.version() >= \"1.11\"\nend")
      assert [_] = forms(nested, "System")
    end

    test "two unconditional reads on one line count two" do
      body = "@b System.version() >= \"1.11\" == (Version.parse!(System.version()).minor >= 15)"
      assert {:ok, %{"reads" => 2, "forms" => [_, _]}} = site(mod(body), "System")
    end
  end

  describe "the value escapes: refused" do
    test "bound to a variable, stored whole, part of data (croma, serum, spandex_datadog)" do
      for body <- [
            "v = System.version()\n  @v v",
            "elixir_version = Version.parse!(System.version())",
            "@elixir_version Version.parse!(System.version())",
            "@v System.version()",
            "@headers [{\"Datadog-Meta-Lang-Version\", System.version()}]",
            "{:ok, v} = Version.parse(System.version())",
            "@v {System.version() >= \"1.11\", 1}"
          ] do
        refused(mod(body), "System.version()")
      end
    end

    test "baked into a function (version_tasks)" do
      source = """
      defmodule VersionTasks do
        def version(), do: unquote(Mix.Project.config()[:version])
        def elixir_version(), do: unquote(System.version())
      end
      """

      refused(source, "System.version()")
    end

    test "patch, pre and build, or the whole struct" do
      for body <- [
            "@p Version.parse!(System.version()).patch",
            "@p Version.parse!(System.version()).pre",
            "@p Version.parse!(System.version()).build",
            "@p Version.parse!(System.version())",
            "@p Map.get(Version.parse!(System.version()), :minor)"
          ] do
        refused(mod(body), "System.version()")
      end
    end

    test "a capture that sees more than major and minor" do
      for capture <- [
            "(&(&1)).()",
            "(&(&1.patch >= 1)).()",
            "(&inspect(&1.minor)).()",
            "(&(&1.minor >= 15 and &2)).()",
            "(&(&1.minor >= x)).()",
            "(&(&1.minor >= 15)).(1)",
            "(fn v -> v.minor end).()"
          ] do
        refused(mod("@c System.version() |> Version.parse!() |> #{capture}"), "System")
      end
    end

    test "Float.parse/1 without elem 0" do
      for body <- [
            "@f Float.parse(System.version())",
            "@f elem(Float.parse(System.version()), 1)",
            "@f System.version() |> Float.parse() |> elem(1)",
            "@f elem(Float.parse(System.version()), 0, 1)"
          ] do
        refused(mod(body), "System.version()")
      end
    end

    test "a case that binds or matches more than {:ok, v}" do
      for clauses <- [
            "{:ok, v} -> v",
            "{:ok, v} -> v.patch",
            "{:ok, v} -> inspect(v.minor)",
            "{:ok, v} when v.minor > 1 -> true",
            "{:ok, %Version{minor: m}} -> m",
            "{:ok, v} -> v.minor\n  {:ok, w} -> w",
            "x -> x",
            ":error -> false"
          ] do
        body = "@c (case Version.parse(System.version()) do\n  #{clauses}\n  end)"
        refused(mod(body), "System.version()")
      end
    end

    test "a literal with a patch, one part, an escape, or not a literal" do
      for right <- [
            ~s("1.20.3"),
            ~s("1.2.0"),
            ~s("1"),
            ~s("1.11\\n"),
            ~s("v1.11"),
            ~s("1.x"),
            ~s("\#{1}.11"),
            "@min",
            "1.11",
            ~s(~s"1.11")
          ] do
        refused(mod("@a System.version() >= #{right}"), "System.version()")
      end
    end

    test "to_string, inspect, split, interpolation" do
      for body <- [
            "@s to_string(System.version())",
            "@s inspect(System.version())",
            "@s System.version() |> String.split(\".\") |> hd()",
            "@s \"v\#{System.version()}\""
          ] do
        refused(mod(body), "System.version()")
      end
    end
  end

  describe "the read must run exactly once per module body" do
    test "a branch, a right operand, a quote, a fn, a comprehension, a def" do
      for body <- [
            "if c(), do: @x(System.version() >= \"1.11\")",
            "@x true && System.version() >= \"1.11\"",
            "@x false || System.version() >= \"1.11\"",
            "@x true and System.version() >= \"1.11\"",
            "@q quote(do: System.version() >= \"1.11\")",
            "@f fn -> System.version() >= \"1.11\" end",
            "for _ <- [1, 2], do: @x(System.version() >= \"1.11\")",
            "def f, do: System.version() >= \"1.11\"",
            "if true do\n  @x System.version() >= \"1.11\"\n  end",
            "case 1 do\n  _ -> @x(System.version() >= \"1.11\")\n  end"
          ] do
        refused(mod(body), "System.version()")
      end
    end

    test "a read at a file's top level, outside every module" do
      refused("@x System.version() >= \"1.11\"\n", "System")
      refused("if System.version() >= \"1.11\" do\n  defmodule A, do: nil\nend\n", "System")
    end

    test "a capture of System.version/0 or another read-shaped call on the line" do
      refused(mod("@a System.version() >= \"1.11\" && (&System.version/0)"), "System")
      refused(mod("@a Elixir.System.version() >= \"1.11\""), "System")
      refused(mod("@a :\"Elixir.System\".version() >= \"1.11\""), "System")
    end

    test "every read on the line must be a form on the path, safe code or not" do
      # Each line below is all safe code: only the count of forms against
      # reads refuses it.
      for body <- [
            "@a System.version() >= \"1.11\" && System.version() >= \"1.12\"",
            "@a System.version() >= \"1.11\"; def f, do: System.version()",
            "@a System.version() >= \"1.11\" == (:\"Elixir.System\".version() >= \"1.11\")",
            "@a System.version() >= \"1.11\" == (Elixir.System.version() >= \"1.11\")",
            "@a System.version() >= \"1.11\"; def f, do: Elixir.System.version()",
            "@a System.version() >= \"1.11\"; def f, do: :\"Elixir.System\".version()"
          ] do
        refused(mod(body), "System.version()")
      end
    end

    test "a form in a def's unquote fragment does not run on the path" do
      refused(mod("def f, do: unquote(System.version() >= \"1.11\")"), "System.version()")
    end

    test "a line with no read, or a line the file does not have" do
      refused(mod("@a 1"), "@a")
      assert PatchInvariant.site(mod("@a System.version() >= \"1.11\""), 999) == :error
    end
  end

  describe "the names in a form must be Elixir's" do
    @site "@a System.version() >= \"1.11\""

    # Review round 1 (F1): Kernel renamed, then imported over by its new name.
    test "an alias or a require as: of Kernel, then an import of the new name" do
      for header <- [
            "alias Kernel, as: K\n  import K, except: [elem: 2]\n  import Evil",
            "require Kernel, as: K\n  import K, except: [elem: 2]\n  import Evil",
            "alias Kernel, as: K\n  import K, except: [>=: 2]\n  import Evil",
            "alias Kernel.SpecialForms, as: K",
            "defmodule Kernel.Evil do\nend"
          ] do
        refused(mod(header <> "\n" <> @site), "System.version()")

        refused(
          mod(header <> "\n  @v System.version() |> Float.parse() |> elem(0)"),
          "System.version()"
        )
      end
    end

    # Review round 1 (F2): a macro call where the walk took a literal.
    test "a macro call as the target of alias, import or require, or in their options" do
      for header <- [
            "require Evil2\n  alias Evil2.v()",
            "require Evil\n  import Evil.k(), except: [elem: 2]\n  import Evil",
            "require Evil\n  alias Foo, as: Evil.v()",
            "require Evil\n  import Foo, only: Evil.names()",
            "require Evil\n  require Evil.target()",
            "require Evil\n  alias Foo.{A, Evil.x()}",
            "require Evil\n  import Foo, evil: Evil.k()",
            "require Evil\n  alias Foo, warn: Evil.k()",
            "alias unquote(x)"
          ] do
        refused(
          mod(header <> "\n  @v System.version() |> Float.parse() |> elem(0)"),
          "System.version()"
        )
      end
    end

    test "a macro call as a module's name, top level or nested" do
      top = """
      require EvilName

      defmodule EvilName.wrap(N1) do
        @v System.version() |> Float.parse() |> elem(0)
        def v, do: @v
      end
      """

      refused(top, "System.version()")

      nested = mod("defmodule EvilName.wrap(N1) do\n  @v System.version() >= \"1.11\"\n  end")
      refused(nested, "System.version()")
    end

    test "a macro call in defdelegate's options" do
      header = "require EvilTo\n  defdelegate count(x), to: EvilTo.target()"

      refused(
        mod(header <> "\n  @v System.version() |> Float.parse() |> elem(0)"),
        "System.version()"
      )

      refused(
        mod("defdelegate count(x), to: Enum, as: EvilTo.name()\n" <> @site),
        "System.version()"
      )
    end

    test "literal targets and data options still pass" do
      header = """
        alias __MODULE__
        alias __MODULE__.Inner
        alias Foo.{A, B}
        alias Foo, as: Bar, warn: false
        import :lists, only: [reverse: 1]
        import Foo, only: :macros
        import Foo, except: [a: 1], warn: false
        require Logger
        require Foo, as: Baz
        defdelegate count(x), to: Enum, as: :count
        defdelegate first(x), to: __MODULE__.Inner
        defmodule Inner do
          def x, do: 1
        end
      """

      assert [_] = forms(mod(header <> @site), "@a System.version()")
    end

    test "an alias, a require as: or a module naming System, Version, Float, Code or Mix" do
      for header <- [
            "alias Foo.Version",
            "alias Foo, as: Float",
            "alias Foo.{Bar, System}",
            "alias :\"Elixir.Version\", as: V",
            "require Foo, as: Version",
            "defmodule Code do\nend",
            "defmodule Foo.Mix do\nend"
          ] do
        refused(mod(header <> "\n" <> @site), "System.version()")
      end

      # Anywhere in the file, before or after the read.
      refused(mod(@site <> "\nalias Foo.Version"), "System.version()")
    end

    test "import Kernel, in any form, anywhere in the file" do
      for line <- ["import Kernel, except: [>=: 2]", "import Kernel, only: []", "import Kernel"] do
        refused(mod(line <> "\n" <> @site), "System.version()")
        refused(mod(@site <> "\n" <> line), "System.version()")
      end
    end

    test "a macro or call before the read that could change the env" do
      for header <- [
            "use GenServer",
            "defparsecp(:parse, glob(), inline: true)",
            "Logger.put_module_level(__MODULE__, :none)",
            "@external_resource Path.join(__DIR__, \"x\")",
            "@doc \"v\#{1}\"",
            "@doc ~s\"v\#{1}\"",
            "@x quote(do: 1)",
            "x = 1",
            "if Code.ensure_loaded?(Jason) do\n  use Foo\nend"
          ] do
        refused(mod(header <> "\n" <> @site), "System.version()")
      end
    end

    test "after the read, the same calls change nothing at it" do
      for footer <- ["use GenServer", "defparsecp(:parse, glob(), inline: true)", "x = 1"] do
        assert [_] = forms(mod(@site <> "\n" <> footer), "System.version()"), footer
      end
    end

    test "what may precede the read" do
      header = """
        import Foo
        require Logger
        alias Foo.Bar
        @behaviour Bar
        @impl true
        @doc since: "1.0.0"
        @moduledoc ~S\"\"\"
        Docs.
        \"\"\"
        @spec f(t) :: Foo.t()
        @type t :: %__MODULE__{}
        defstruct [:a, b: 1]
        def f(x \\\\ Bar.default()), do: x
        defmacrop m(x), do: quote(do: unquote(x))
        @old System.version() |> Float.parse() |> elem(0)
        if Code.ensure_loaded?(Jason) and Mix.env() == :prod do
          def g, do: :ok
        end
      """

      assert [_] = forms(mod(header <> @site), "@a System.version()")
    end

    test "a def's unquote fragment runs at module level" do
      refused(mod("def unquote(:f)(), do: unquote(evil())\n" <> @site), "@a System")
      assert [_] = forms(mod("def f, do: quote(do: unquote(x))\n" <> @site), "@a System")
    end

    test "on the read's line, anything but the safe set" do
      for line <- [
            "if System.version() >= \"1.11\" && helper() do\n  @x 1\n  end",
            "if System.version() >= \"1.11\" && Code.ensure_loaded?(x) do\n  @x 1\n  end",
            "if System.version() >= \"1.11\" && Mix.env(:x) do\n  @x 1\n  end",
            "@a System.version() >= \"1.11\"; Foo.bar()",
            "@a System.version() >= \"1.11\" && apply(System, :version, [])"
          ] do
        refused(mod(line), "System.version()")
      end
    end
  end

  describe "the source" do
    # S23 final check (Fable M8): `defimpl` and `defprotocol` are macros
    # outside the safe set, so a read after one in its file is not a site.
    test "a defimpl or defprotocol before the read" do
      read = "defmodule A do\n  @a System.version() >= \"1.11\"\nend\n"
      assert {:ok, _} = PatchInvariant.site(read, 2)

      for before <- [
            "defimpl String.Chars, for: Version do\n  def to_string(v), do: v.major\nend\n",
            "defprotocol P do\n  def f(x)\nend\n"
          ] do
        assert PatchInvariant.site(before <> read, 5) == :error, before
      end
    end

    test "one that does not parse, or is too large" do
      assert PatchInvariant.site("defmodule A do\n  @a System.version() >= \"1.11\"\n", 2) ==
               :error

      big = mod("@a System.version() >= \"1.11\"\n" <> String.duplicate("# x\n", 70_000))
      assert PatchInvariant.site(big, 3) == :error
    end
  end

  describe "evaluate/2" do
    test "each form's value over a minor's versions" do
      versions = ["1.20.3", "1.20.0-rc.1", "1.20.0-dev", "1.20.99", "1.20.10+build"]

      for form <- [
            %{"form" => "float"},
            %{"form" => "field", "field" => "minor"},
            %{"form" => "capture"},
            %{"form" => "case"},
            %{"form" => "compare", "op" => ">=", "literal" => "1.11", "side" => "right"},
            %{"form" => "compare", "op" => "<", "literal" => "1.2", "side" => "left"}
          ] do
        values = for v <- versions, do: PatchInvariant.evaluate(form, v)
        assert [{:ok, _}] = Enum.uniq(values), inspect(form)
      end

      assert PatchInvariant.evaluate(%{"form" => "float"}, "1.20.3") == {:ok, 1.2}
      assert PatchInvariant.evaluate(%{"form" => "field", "field" => "patch"}, "1.20.3") == :error
      assert PatchInvariant.evaluate(%{"form" => "compare", "op" => "<>"}, "1.20.3") == :error
      assert PatchInvariant.evaluate(%{"form" => "other"}, "1.20.3") == :error
    end
  end
end
