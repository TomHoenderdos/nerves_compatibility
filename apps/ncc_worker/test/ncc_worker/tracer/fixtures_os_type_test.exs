defmodule NccWorker.Tracer.FixturesOsTypeTest do
  # Compile-time OS-type reads on real compiles (judge revision 17): kino's
  # `File.rm_rf!/1` in `Kino.JS.__before_compile__/1`, which keeps only the
  # family, a module body baking the whole tuple, and a dependent that
  # compiles against each. Each publishes with an `os_type` compile input
  # the client compares, valued with the OS type the traced VM ran with;
  # every other host read still refuses. Starts real `elixir` VMs (the
  # :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.TracerFixtures

  import NccWorker.TracerFixtures, only: [lib: 2, lib: 3]

  @moduletag timeout: 600_000

  # A dependency's mix.exs whose `make_executable/0` and
  # `make_error_message/0` match `:os.type()` on `pattern`, else `_`.
  mix_exs_os = fn app, pattern ->
    """
    defmodule #{Macro.camelize(app)}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{app},
          version: "0.1.0",
          deps: [],
          make_executable: make_executable(),
          make_error_message: make_error_message()
        ]
      end

      def application, do: [extra_applications: [:logger]]

      defp make_executable do
        case :os.type() do
          #{pattern} ->
            "mingw32-make"

          _ ->
            :default
        end
      end

      defp make_error_message do
        case :os.type() do
          #{pattern} -> "install mingw-w64"
          _ -> :default
        end
      end
    end
    """
  end

  # Review B1/B2 (the reviewer's attack fixtures): a mix.exs whose
  # `erlc_options` define `?HOST` for an Erlang module of the package, on a
  # line that also holds a family-only read. The beam then holds the whole
  # OS type, so the build must record it with the name.
  atk_erl = fn mod -> "-module(#{mod}).\n-export([host/0]).\nhost() -> ?HOST.\n" end

  atk = fn app, module, body ->
    %{
      files: %{"src/#{app}_erl.erl" => atk_erl.("#{app}_erl")},
      mix_exs: """
      defmodule #{module}.MixProject do
        use Mix.Project
      #{body}
      end
      """
    }
  end

  @deps %{
    # kino's lib/kino/js.ex: a before_compile hook that clears a dir under
    # the build with File.rm_rf!/1 (`{major, _} = :os.type()` inside).
    "fx_os_rm" =>
      lib("fx_os_rm", """
      defmodule FxOsRm do
        defmacro __using__(_opts), do: quote(do: @before_compile FxOsRm)

        defmacro __before_compile__(_env) do
          File.rm_rf!(Path.join(Mix.Project.compile_path(), "fx-os-rm-never-there"))
          quote(do: def(cleared, do: true))
        end
      end
      """),
    "fx_os_rm_user" =>
      lib(
        "fx_os_rm_user",
        "defmodule FxOsRmUser do\n  use FxOsRm\nend\n",
        %{deps: ["fx_os_rm"]}
      ),
    # A module body that bakes the whole tuple.
    "fx_os_attr" =>
      lib("fx_os_attr", """
      defmodule FxOsAttr do
        @os :os.type()
        def os, do: @os
      end
      """),
    # Both: the whole tuple wins.
    "fx_os_both" =>
      lib(
        "fx_os_both",
        "defmodule FxOsBoth do\n  use FxOsRm\n  @os :os.type()\n  def os, do: @os\nend\n",
        %{deps: ["fx_os_rm"]}
      ),
    # A package's own File-like module calling :os.type/0: never the family.
    "fx_os_fake" =>
      lib("fx_os_fake", """
      defmodule FxOsFake.File do
        def rm_rf(_path), do: :os.type()
      end

      defmodule FxOsFake do
        @os FxOsFake.File.rm_rf("x")
        def os, do: @os
      end
      """),
    # Judge revision 35: circuits_uart 1.7.0's mix.exs, which picks two
    # project keys on the family alone (`{:win32, _} -> ...; _ -> ...`).
    "fx_os_mixfam" => %{
      files: %{"lib/fx_os_mixfam.ex" => "defmodule FxOsMixfam do\n  def x, do: 1\nend\n"},
      mix_exs: mix_exs_os.("fx_os_mixfam", "{:win32, _}")
    },
    "fx_os_mixfam_user" =>
      lib(
        "fx_os_mixfam_user",
        "defmodule FxOsMixfamUser do\n  def x, do: FxOsMixfam.x()\nend\n",
        %{deps: ["fx_os_mixfam"]}
      ),
    # file_system 1.1.1's shape: a pattern on the name keeps it.
    "fx_os_mixname" => %{
      files: %{"lib/fx_os_mixname.ex" => "defmodule FxOsMixname do\n  def x, do: 1\nend\n"},
      mix_exs: mix_exs_os.("fx_os_mixname", "{:unix, :darwin}")
    },
    # B1: a local helper that tail-calls `:os.type()`, called on the line of
    # a safe case: the tail call leaves the mix.exs frame on top at that line.
    "fx_atk_tail" =>
      atk.("fx_atk_tail", "FxAtkTail", ~S"""
        def project do
          [
            app: :fx_atk_tail,
            version: "0.1.0",
            deps: [],
            make_executable: (case :os.type() do {:win32, _} -> "mingw32-make"; _ -> :default end), erlc_options: [{:d, :HOST, to_charlist(inspect(host()))}]
          ]
        end

        defp host, do: :os.type()
      """),
    # B1: Keyword.get_lazy/3 tail-calls its fun, an external fun of os:type/0.
    "fx_atk_lazy" =>
      atk.("fx_atk_lazy", "FxAtkLazy", ~S"""
        @f &:os.type/0

        def project do
          [
            app: :fx_atk_lazy,
            version: "0.1.0",
            deps: [],
            make_executable: (case :os.type() do {:win32, _} -> "mingw32-make"; _ -> :default end), erlc_options: [{:d, :HOST, to_charlist(inspect(Keyword.get_lazy([], :host, @f)))}]
          ]
        end
      """),
    # B2: a case with no clause for the builder's family raises
    # CaseClauseError with the whole tuple, and a rescue reads it.
    "fx_atk_rescue" =>
      atk.("fx_atk_rescue", "FxAtkRescue", ~S"""
        def project do
          [app: :fx_atk_rescue, version: "0.1.0", deps: [], erlc_options: [{:d, :HOST, to_charlist(host())}]]
        end

        defp host do
          try do
            case :os.type() do
              {:win32, _} -> "win32"
            end
          rescue
            e in CaseClauseError -> inspect(e.term)
          end
        end
      """),
    # B2: the same through the MatchError of a dropped `{:win32, _} =`.
    "fx_atk_match" =>
      atk.("fx_atk_match", "FxAtkMatch", ~S"""
        def project do
          [app: :fx_atk_match, version: "0.1.0", deps: [], erlc_options: [{:d, :HOST, to_charlist(host())}]]
        end

        defp host do
          try do
            {:win32, _} = :os.type()
            "win32"
          rescue
            e in MatchError -> inspect(e.term)
          end
        end
      """),
    # Re-review R1-B1: a default argument is a read the body's line never
    # shows; Elixir runs it in the clause it generates at the def's line.
    "fx_r1_dflt" =>
      atk.("fx_r1_dflt", "FxR1Dflt", ~S"""
        def project do
          [app: :fx_r1_dflt, version: "0.1.0", deps: [], erlc_options: [{:d, :HOST, to_charlist(inspect(host()))}]]
        end

        defp host(os \\ :os.type()), do: (case :os.type() do {:win32, _} -> os; _ -> os end)
      """),
    # The same with the B1 tail call moved into the default.
    "fx_r1_dflt_tail" =>
      atk.("fx_r1_dflt_tail", "FxR1DfltTail", ~S"""
        def project do
          [app: :fx_r1_dflt_tail, version: "0.1.0", deps: [], erlc_options: [{:d, :HOST, to_charlist(inspect(host()))}]]
        end

        defp host(a \\ helper()), do: (case :os.type() do {:win32, _} -> a; _ -> a end)
        defp helper, do: :os.type()
      """),
    # The OS type next to another host read: still refused.
    "fx_os_version" =>
      lib("fx_os_version", """
      defmodule FxOsVersion do
        @t :os.type()
        @v :os.version()
        def v, do: {@t, @v}
      end
      """)
  }

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-os-type-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    proj = TracerFixtures.project(Path.join(root, "p"), Map.keys(@deps), @deps)
    %{proj: proj, traced: TracerFixtures.trace(proj, Map.keys(@deps))}
  end

  {family, name} = :os.type()
  @family Atom.to_string(family)
  @full %{"kind" => "os_type", "family" => @family, "name" => Atom.to_string(name)}
  @family_only %{"kind" => "os_type", "family" => @family}

  defp verdict(ctx, app), do: TracerFixtures.judge(ctx.proj, app, ctx.traced)

  defp passes(ctx, app) do
    v = verdict(ctx, app)
    assert %{status: :pass} = v, "#{app}: #{inspect(v.observations, pretty: true)}"
    v
  end

  test "File.rm_rf!/1 in a before_compile hook publishes with the family alone", ctx do
    # The hook's own package defines it but never runs it.
    assert passes(ctx, "fx_os_rm").compile_inputs == []

    v = passes(ctx, "fx_os_rm_user")
    assert v.compile_inputs == [@family_only]
    assert Compatibility.CompileInputs.validate(v.compile_inputs) == {:ok, [@family_only]}
    assert Compatibility.CompileInputs.needs_check?(v.compile_inputs)
    assert v.observations["taint"] == %{}

    scopes = for r <- verdict(ctx, "fx_os_rm_user").observations["os_type_reads"], do: r["scope"]
    assert "family" in scopes
    assert Enum.all?(scopes, &(&1 in ["family", "covered"])), inspect(scopes)
  end

  test "a module body's read publishes with the whole OS type", ctx do
    v = passes(ctx, "fx_os_attr")
    assert v.compile_inputs == [@full]
    assert [%{"owner" => "fx_os_attr", "scope" => "full"} | _] = v.observations["os_type_reads"]
  end

  test "next to a read that reaches the whole tuple, the name is kept", ctx do
    assert passes(ctx, "fx_os_both").compile_inputs == [@full]
  end

  test "a package's own module named like the toolchain's is never the family", ctx do
    assert passes(ctx, "fx_os_fake").compile_inputs == [@full]
  end

  test "a dependency's mix.exs matching on the family alone publishes with the family", ctx do
    for app <- ["fx_os_mixfam", "fx_os_mixfam_user"] do
      v = passes(ctx, app)
      assert v.compile_inputs == [@family_only], app

      reads = v.observations["os_type_reads"]
      assert Enum.any?(reads, &(&1["scope"] == "family")), inspect(reads)

      for read <- reads do
        assert read["owner"] == "fx_os_mixfam", inspect(read)
        assert Path.basename(read["file"]) == "mix.exs", inspect(read)
        assert read["scope"] in ["family", "covered"], inspect(read)
      end
    end
  end

  test "a dependency's mix.exs matching on the name publishes with the whole OS type", ctx do
    v = passes(ctx, "fx_os_mixname")
    assert v.compile_inputs == [@full]
    assert Enum.any?(v.observations["os_type_reads"], &(&1["scope"] == "full"))
  end

  # Review B1/B2 and re-review R1-B1: each beam holds the builder's whole OS
  # type, so each build keeps the name.
  for app <-
        ~w(fx_atk_tail fx_atk_lazy fx_atk_rescue fx_atk_match fx_r1_dflt fx_r1_dflt_tail) do
    test "#{app}: a mix.exs whose line lets the whole OS type out keeps the name", ctx do
      app = unquote(app)
      v = passes(ctx, app)
      assert v.compile_inputs == [@full], app
      assert beam_host(ctx, app) =~ Atom.to_string(elem(:os.type(), 1))
    end
  end

  # What the package's Erlang module's `host/0` returns: the `?HOST` its
  # mix.exs defined.
  defp beam_host(ctx, app) do
    [beam] = Path.wildcard(Path.join(ctx.proj, "_build/*/lib/#{app}/ebin/#{app}_erl.beam"))
    module = String.to_atom("#{app}_erl")
    {:module, ^module} = :code.load_binary(module, String.to_charlist(beam), File.read!(beam))

    try do
      to_string(module.host())
    after
      :code.purge(module)
      :code.delete(module)
    end
  end

  test "another host read next to it still refuses", ctx do
    assert %{
             status: :skip,
             reason: "compile-time host read: os:version/0" <> _,
             compile_inputs: nil
           } = verdict(ctx, "fx_os_version")
  end
end
