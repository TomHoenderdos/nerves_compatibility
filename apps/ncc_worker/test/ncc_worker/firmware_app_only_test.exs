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
          {"def application do\n    []", "def application do\n    [env: [m: NervesMotd.f()]]"},
          {"def application do\n    []", "def application do\n    [env: [m: :motd.f()]]"},
          {"def application do\n    []",
           ~s|def application do\n    [env: [m: String.to_atom("x")]]|},
          {"def application do\n    []", "def application do\n    [env: [m: apply(M, :f, [])]]"},
          {"def application do\n    []",
           "def application do\n    [env: [m: Code.eval_string(\"1\")]]"},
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
