defmodule NccWorker.Tracer.FixturesVersionForeignTest do
  # Judge revision 37, S23 review rounds 1 (F3) and 2 (B2): the forms a
  # patch-invariant version read may take call Float.parse/1,
  # Version.parse!/1 and the like untraced, and those reach other modules
  # (Version.parse!/1 parses in Version.Parser). A closure dependency
  # compiled earlier loads its own code under such a name; a dependency
  # compiled after it takes a passing line and bakes what the fake hands
  # back. The tracer's end line names the foreign load, no read is marked,
  # and the revision 37 refusal is the only one: so a guard that missed the
  # load would show as a pass, never hidden by another rule. Starts real
  # `elixir` VMs: the :real_vm group.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.Portability.Trees
  alias NccWorker.TracerFixtures

  @moduletag timeout: 900_000

  @refusal "compile-time Elixir patch dependence: System.version/0 read without a patch-invariant Version comparison"

  # A dependency's module body that compiles `forms` (Erlang abstract
  # format) and loads the result over the module of that name.
  defp loader(module, forms) do
    %{
      "lib/fx_loader.ex" => """
      defmodule FxLoader do
        forms = #{inspect(forms, limit: :infinity)}
        {:ok, #{inspect(module)}, bin} = :compile.forms(forms, [:binary])
        {:module, #{inspect(module)}} = :erlang.load_module(#{inspect(module)}, bin)

        def ok, do: :ok
      end
      """
    }
  end

  # Float.parse/1 handing back the whole version (round 1, F3).
  @fake_float [
    {:attribute, 1, :module, Float},
    {:attribute, 1, :export, [parse: 1]},
    {:function, 1, :parse, 1,
     [{:clause, 1, [{:var, 1, :S}], [], [{:tuple, 1, [{:var, 1, :S}, {:bin, 1, []}]}]}]}
  ]

  # Fable's B2: Version.Parser.parse_version/2 swapping major and patch, so
  # `Version.parse!(System.version()).major` is the patch.
  @fake_parser [
    {:attribute, 1, :module, Version.Parser},
    {:attribute, 1, :export, [parse_version: 1, parse_version: 2]},
    {:function, 1, :parse_version, 1,
     [
       {:clause, 1, [{:var, 1, :S}], [],
        [{:call, 1, {:atom, 1, :parse_version}, [{:var, 1, :S}, {:atom, 1, false}]}]}
     ]},
    {:function, 1, :parse_version, 2,
     [
       {:clause, 1, [{:var, 1, :S}, {:var, 1, :_A}], [],
        [
          {:match, 1,
           {:cons, 1, {:var, 1, :Ma},
            {:cons, 1, {:var, 1, :Mi}, {:cons, 1, {:var, 1, :P}, {nil, 1}}}},
           {:call, 1, {:remote, 1, {:atom, 1, :binary}, {:atom, 1, :split}},
            [
              {:var, 1, :S},
              {:bin, 1, [{:bin_element, 1, {:string, 1, ~c"."}, :default, :default}]},
              {:cons, 1, {:atom, 1, :global}, {nil, 1}}
            ]}},
          {:tuple, 1,
           [
             {:atom, 1, :ok},
             {:tuple, 1,
              [
                {:call, 1, {:remote, 1, {:atom, 1, :erlang}, {:atom, 1, :binary_to_integer}},
                 [{:var, 1, :P}]},
                {:call, 1, {:remote, 1, {:atom, 1, :erlang}, {:atom, 1, :binary_to_integer}},
                 [{:var, 1, :Mi}]},
                {:call, 1, {:remote, 1, {:atom, 1, :erlang}, {:atom, 1, :binary_to_integer}},
                 [{:var, 1, :Ma}]},
                {nil, 1},
                {nil, 1}
              ]}
           ]}
        ]}
     ]}
  ]

  # Any module OTP ships, other code under its name.
  @fake_otp [
    {:attribute, 1, :module, :erl_tar},
    {:attribute, 1, :export, [table: 1]},
    {:function, 1, :table, 1, [{:clause, 1, [{:var, 1, :_F}], [], [{nil, 1}]}]}
  ]

  @float_user """
  defmodule FxUser do
    @elixir_version System.version() |> Float.parse() |> elem(0)

    def elixir_version, do: @elixir_version
  end
  """

  @major_user """
  defmodule FxUser do
    @major Version.parse!(System.version()).major

    def major, do: @major
  end
  """

  @cases %{
    "float" => {Float, @fake_float, @float_user, ["Elixir.Float"]},
    "parser" => {Version.Parser, @fake_parser, @major_user, ["Elixir.Version.Parser"]},
    "otp" => {:erl_tar, @fake_otp, @float_user, ["erl_tar"]}
  }

  defp mix_exs(name, deps) do
    """
    defmodule #{Macro.camelize(name)}.MixProject do
      use Mix.Project
      def project, do: [app: :#{name}, version: "0.1.0", deps: #{deps}]
    end
    """
  end

  setup_all do
    root =
      Path.join(System.tmp_dir!(), "ncc-fixtures-vforeign-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(root) end)

    runs =
      @cases
      |> Task.async_stream(
        fn {name, {module, forms, user, _loads}} ->
          dir = Path.join(root, name)
          hex_home = Path.join(dir, "hex")

          specs = %{
            "fx_loader" => {loader(module, forms), mix_exs("fx_loader", "[]")},
            "fx_user" =>
              {%{"lib/fx_user.ex" => user},
               mix_exs("fx_user", ~s([{:fx_loader, path: "../fx_loader"}]))}
          }

          releases =
            Map.new(specs, fn {app, {files, mix}} ->
              contents = Map.put(files, "mix.exs", mix)
              TracerFixtures.hex_release(hex_home, app, Map.keys(contents), contents)
            end)

          deps =
            Map.new(specs, fn {app, {files, mix}} -> {app, %{mix_exs: mix, files: files}} end)

          proj = TracerFixtures.project(dir, ["fx_user"], deps)
          trees = Trees.snapshot(proj, releases, hex_home, [])
          traced = TracerFixtures.trace(proj, ["fx_user"])

          {name,
           %{
             proj: proj,
             traced: traced,
             trees: trees,
             opts: [releases: releases, hex_home: hex_home, trees: trees]
           }}
        end,
        timeout: :infinity,
        ordered: false
      )
      |> Map.new(fn {:ok, run} -> run end)

    %{runs: runs}
  end

  for {name, {_module, _forms, _user, loads}} <- @cases do
    test "#{name}: a dependency's own code under an install module's name: listed, nothing marked",
         ctx do
      run = ctx.runs[unquote(name)]
      assert {:ok, 0} = run.traced.result, run.traced.log
      assert %{"fx_loader" => {:ok, _}, "fx_user" => {:ok, _}} = run.trees
      assert run.traced.report.ending["foreign_loads"] == unquote(loads)

      v = TracerFixtures.judge(run.proj, "fx_user", run.traced, [], run.opts)
      assert %{status: :skip} = v

      reads =
        for %{"mfa" => "System.version/0", "file" => "lib/fx_user.ex"} = item <-
              v.observations["elixir_version"] || [],
            do: item

      assert [%{"line" => 2} = read] = reads, inspect(v.observations["elixir_version"])
      refute Map.has_key?(read, "invariant")

      # The revision 37 refusal, and nothing else: the loader is refused by
      # no other rule.
      assert [{"fx_user", reason}] =
               for(%{"owner" => o, "reason" => r} <- v.observations["refusals"] || [], do: {o, r})

      assert String.starts_with?(reason, @refusal), reason
      assert reason =~ "(lib/fx_user.ex:2)"
    end
  end
end
