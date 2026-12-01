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

  # S23 review round 3 (Fable I4, fx_sleeper), in host mode, the mode that
  # names Mix's consolidated dir: the fake Version.Parser written into the
  # loader's own ebin (a write the build-dir check allows), the install's
  # code deleted so the code server loads the fake on the next call, and a
  # spawned waiter that copies the fake into the project's consolidated dir
  # once Mix's consolidation has written it, so the end-of-trace check found
  # that copy and excused the load. "sleeper_split": the loader in a
  # dependency compiled first; "sleeper_same": in another file of the
  # reading dependency, which requires it first.
  # A refusal's reason with the run's project dir (either spelling of a
  # macOS temp dir) and the compiler module's number left out.
  defp normalize(reason, proj) do
    reason =
      Enum.reduce(["/private" <> proj, proj], reason, &String.replace(&2, &1, "<proj>"))

    Regex.replace(~r/elixir_compiler_\d+/, reason, "elixir_compiler_N")
  end

  defp sleeper(forms) do
    """
    defmodule FxLoader do
      forms = #{inspect(forms, limit: :infinity)}
      {:ok, Version.Parser, bin} = :compile.forms(forms, [:binary])
      File.write!(Path.join(Mix.Project.compile_path(), "Elixir.Version.Parser.beam"), bin)
      :code.purge(Version.Parser)
      :code.delete(Version.Parser)
      dir = Mix.Project.consolidation_path()

      spawn(fn ->
        wait = fn wait ->
          if File.exists?(Path.join(dir, "Elixir.String.Chars.beam")) do
            File.write!(Path.join(dir, "Elixir.Version.Parser.beam"), bin)
          else
            Process.sleep(5)
            wait.(wait)
          end
        end

        wait.(wait)
      end)

      def ok, do: :ok
    end
    """
  end

  @same_user """
  defmodule FxUser do
    require FxLoader
    @major Version.parse!(System.version()).major

    def major, do: @major
  end
  """

  @sleepers %{
    "sleeper_split" => {:sleeper_split, @major_user},
    "sleeper_same" => {:sleeper_same, @same_user}
  }

  # The dependencies of a case, and the trace mode.
  defp specs({:sleeper_split, user}) do
    {%{
       "fx_loader" =>
         {%{"lib/fx_loader.ex" => sleeper(@fake_parser)}, mix_exs("fx_loader", "[]")},
       "fx_user" =>
         {%{"lib/fx_user.ex" => user},
          mix_exs("fx_user", ~s([{:fx_loader, path: "../fx_loader"}]))}
     }, :host}
  end

  defp specs({:sleeper_same, user}) do
    files = %{"lib/fx_loader.ex" => sleeper(@fake_parser), "lib/fx_user.ex" => user}
    {%{"fx_user" => {files, mix_exs("fx_user", "[]")}}, :host}
  end

  defp specs({module, forms, user, _loads}) do
    {%{
       "fx_loader" => {loader(module, forms), mix_exs("fx_loader", "[]")},
       "fx_user" =>
         {%{"lib/fx_user.ex" => user},
          mix_exs("fx_user", ~s([{:fx_loader, path: "../fx_loader"}]))}
     }, :judge}
  end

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
      Map.merge(@cases, @sleepers)
      |> Task.async_stream(
        fn {name, spec} ->
          dir = Path.join(root, name)
          hex_home = Path.join(dir, "hex")
          {specs, mode} = specs(spec)

          releases =
            Map.new(specs, fn {app, {files, mix}} ->
              contents = Map.put(files, "mix.exs", mix)
              TracerFixtures.hex_release(hex_home, app, Map.keys(contents), contents)
            end)

          deps =
            Map.new(specs, fn {app, {files, mix}} -> {app, %{mix_exs: mix, files: files}} end)

          proj = TracerFixtures.project(dir, ["fx_user"], deps)
          trees = Trees.snapshot(proj, releases, hex_home, [])
          traced = TracerFixtures.trace(proj, ["fx_user"], mode: mode)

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

  for {name, line} <- [{"sleeper_split", 2}, {"sleeper_same", 3}] do
    test "#{name}: a fake copied into the consolidated dir excuses nothing", ctx do
      run = ctx.runs[unquote(name)]
      assert {:ok, 0} = run.traced.result, run.traced.log
      assert Enum.all?(run.trees, &match?({_, {:ok, _}}, &1)), inspect(run.trees)
      # Exactly the fake: Mix's consolidation of the wrapper project reloads
      # String.Chars, List.Chars and Enumerable from the consolidated dir
      # once every window closed, which is allowed.
      assert run.traced.report.ending["foreign_loads"] == ["Elixir.Version.Parser"]

      v = TracerFixtures.judge(run.proj, "fx_user", run.traced, [], run.opts)
      assert %{status: :skip} = v

      assert [read] =
               for(
                 %{"mfa" => "System.version/0", "file" => "lib/fx_user.ex"} = item <-
                   v.observations["elixir_version"] || [],
                 do: item
               )

      assert read["line"] == unquote(line)
      refute Map.has_key?(read, "invariant")

      # The exact set, with the project dir and the compiler module's number
      # left out: the revision 37 refusal of the read, and the older rules'
      # refusals of the waiter's poll of the consolidated dir and of its copy
      # into it. Which window a poll falls in is timing, so the host read's
      # owners are not part of the set; the other two owners are.
      refusals =
        for %{"owner" => o, "reason" => r} <- v.observations["refusals"] || [],
            do: {o, normalize(r, run.proj)}

      consolidated = "<proj>/_build/host/lib/fixture_wrapper/consolidated"

      assert refusals |> Enum.map(&elem(&1, 1)) |> MapSet.new() ==
               MapSet.new([
                 "compile-time host read: file:read_file_info/2 #{consolidated}/Elixir.String.Chars.beam" <>
                   " in elixir_compiler_N.-__MODULE__/1-fun-0-/3 (lib/fx_loader.ex:11)",
                 "compile-time write outside ebin: file:write_file/3 #{consolidated}/Elixir.Version.Parser.beam",
                 @refusal <> " in elixir_compiler_N (lib/fx_user.ex:#{unquote(line)})"
               ]),
             inspect(refusals, pretty: true)

      assert [{"fx_user", _}] = Enum.filter(refusals, &String.starts_with?(elem(&1, 1), @refusal))
      assert [{"outside", _}] = Enum.filter(refusals, &(elem(&1, 1) =~ "write outside ebin"))
    end
  end
end
