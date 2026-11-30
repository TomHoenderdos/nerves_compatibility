defmodule NccWorker.Tracer.FixturesVersionForeignTest do
  # Judge revision 37, S23 review round 1 (F3): the forms a patch-invariant
  # version read may take call Float.parse/1, Version.parse!/1 and the like
  # untraced. A closure dependency compiled earlier loads its own `Float`
  # into the VM, whose parse/1 hands back the whole version; a dependency
  # compiled after it then takes mimic 2.5.0's `@elixir_version
  # System.version() |> Float.parse() |> elem(0)` line and bakes the patch.
  # The tracer's end line names the foreign load, and no read is marked.
  # Starts a real `elixir` VM: the :real_vm group.
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.Portability.Trees
  alias NccWorker.TracerFixtures

  @moduletag timeout: 900_000

  @refusal "compile-time Elixir patch dependence: System.version/0 read without a patch-invariant Version comparison"

  @loader %{
    "lib/fx_loader.ex" => """
    defmodule FxLoader do
      forms = [
        {:attribute, 1, :module, Float},
        {:attribute, 1, :export, [parse: 1]},
        {:function, 1, :parse, 1,
         [{:clause, 1, [{:var, 1, :S}], [], [{:tuple, 1, [{:var, 1, :S}, {:bin, 1, []}]}]}]}
      ]

      {:ok, Float, bin} = :compile.forms(forms, [:binary])
      {:module, Float} = :erlang.load_module(Float, bin)

      def ok, do: :ok
    end
    """
  }

  @user %{
    "lib/fx_float_user.ex" => """
    defmodule FxFloatUser do
      @elixir_version System.version() |> Float.parse() |> elem(0)

      def elixir_version, do: @elixir_version
    end
    """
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
    hex_home = Path.join(root, "hex")

    specs = %{
      "fx_loader" => {@loader, mix_exs("fx_loader", "[]")},
      "fx_float_user" =>
        {@user, mix_exs("fx_float_user", ~s([{:fx_loader, path: "../fx_loader"}]))}
    }

    releases =
      Map.new(specs, fn {name, {files, mix}} ->
        contents = Map.put(files, "mix.exs", mix)
        TracerFixtures.hex_release(hex_home, name, Map.keys(contents), contents)
      end)

    deps = Map.new(specs, fn {name, {files, mix}} -> {name, %{mix_exs: mix, files: files}} end)
    proj = TracerFixtures.project(root, ["fx_float_user"], deps)
    trees = Trees.snapshot(proj, releases, hex_home, [])
    traced = TracerFixtures.trace(proj, ["fx_float_user"])

    %{
      proj: proj,
      traced: traced,
      trees: trees,
      opts: [releases: releases, hex_home: hex_home, trees: trees]
    }
  end

  test "a dependency's own Float in the VM: listed, and the read is not marked", ctx do
    assert {:ok, 0} = ctx.traced.result, ctx.traced.log
    assert %{"fx_loader" => {:ok, _}, "fx_float_user" => {:ok, _}} = ctx.trees
    assert ctx.traced.report.ending["foreign_loads"] == ["Elixir.Float"]

    v = TracerFixtures.judge(ctx.proj, "fx_float_user", ctx.traced, [], ctx.opts)
    assert %{status: :skip} = v

    reads =
      for %{"mfa" => "System.version/0", "file" => "lib/fx_float_user.ex"} = item <-
            v.observations["elixir_version"] || [],
          do: item

    assert [%{"line" => 2} = read] = reads, inspect(v.observations["elixir_version"])
    refute Map.has_key?(read, "invariant")

    refusals = for %{"reason" => r} <- v.observations["refusals"] || [], do: r
    assert Enum.any?(refusals, &String.starts_with?(&1, @refusal)), inspect(refusals)
  end
end
