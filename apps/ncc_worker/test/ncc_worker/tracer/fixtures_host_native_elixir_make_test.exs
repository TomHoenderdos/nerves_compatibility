defmodule NccWorker.Tracer.FixturesHostNativeElixirMakeTest do
  # B1: a host-native build's verdict on real compiles of the elixir_make +
  # cc_precompiler shape (lazy_html, exqlite): Mix runs the package's
  # `:elixir_make` compiler, which asks cc_precompiler for the target
  # (`CCPrecompiler.current_target/0`: the `TARGET_*` variables, then
  # `:erlang.system_info(:system_architecture)`), reads the NIF version,
  # fetches the archive and unpacks it with `:erl_tar` from memory
  # (`ElixirMake.Artefact.verify_and_decompress/4`, OTP's ram_file driver).
  # Stand-ins with the reviewed releases' shapes (elixir_make 0.10.1,
  # cc_precompiler 0.1.11). Starts real `elixir` VMs (the :real_vm group).
  use ExUnit.Case, async: true, group: :real_vm

  alias NccWorker.TracerFixtures

  @moduletag timeout: 600_000

  defp elixir_make(tgz) do
    %{
      files: %{
        "lib/mix/tasks/compile.elixir_make.ex" => """
        defmodule Mix.Tasks.Compile.ElixirMake do
          use Mix.Task.Compiler

          def run(_args) do
            config = Mix.Project.config()
            app = config[:app]
            _force = Keyword.get(Application.get_env(:elixir_make, :force_build, []), app, false)
            {:nif, precompiler} = config[:make_precompiler]
            nif = "\#{:erlang.system_info(:nif_version)}"
            {:ok, target} = precompiler.current_target()
            _ = precompiler.all_supported_targets(:fetch)
            name = "\#{app}-nif-\#{nif}-\#{target}-\#{config[:version]}.tar.gz"
            url = String.replace(config[:make_precompiler_url], "@{artefact_filename}", name)

            _ =
              try do
                :httpc.request(:get, {String.to_charlist(url), []}, [], [])
              catch
                _, _ -> :error
              end

            if config[:peek], do: ElixirMake.Artefact.peek()
            ElixirMake.Artefact.verify_and_decompress(Path.join(Mix.Project.app_path(config), "priv"))
            {:ok, []}
          end
        end
        """,
        "lib/elixir_make/artefact.ex" => """
        defmodule ElixirMake.Artefact do
          @tgz Base.decode64!("#{Base.encode64(tgz)}")

          def verify_and_decompress(app_priv),
            do: verify_and_decompress("archive", "path", @tgz, app_priv)

          defp verify_and_decompress(_basename, _path, contents, app_priv) do
            File.mkdir_p!(app_priv)
            :ok = :erl_tar.extract({:binary, contents}, [:compressed, {:cwd, String.to_charlist(app_priv)}])
            :ok
          end

          # The same driver from another of the tool's functions.
          def peek do
            {:ok, _names} = :erl_tar.table({:binary, @tgz}, [:compressed])
            :ok
          end
        end
        """
      }
    }
  end

  @cc_precompiler %{
    files: %{
      "lib/cc_precompiler.ex" => """
      defmodule CCPrecompiler do
        def current_target do
          arch = System.get_env("TARGET_ARCH")
          os = System.get_env("TARGET_OS")
          abi = System.get_env("TARGET_ABI")

          if !Enum.all?([arch, os, abi], &Kernel.is_nil/1),
            do: {:ok, "\#{arch}-\#{os}-\#{abi}"},
            else: current_target(:os.type())
        end

        def current_target({:unix, _}) do
          system_architecture = to_string(:erlang.system_info(:system_architecture))

          case String.split(system_architecture, "-", trim: true) do
            [a, _vendor, os, abi] -> {:ok, "\#{a}-\#{os}-\#{abi}"}
            _ -> {:ok, system_architecture}
          end
        end

        def all_supported_targets(:fetch), do: ["x86_64-linux-gnu", "aarch64-linux-gnu"]
      end
      """
    },
    deps: ["elixir_make"]
  }

  defp cc_package(app, extra \\ "", body \\ "") do
    %{
      mix_exs: """
      defmodule #{Macro.camelize(app)}.MixProject do
        use Mix.Project

        def project,
          do: [
            app: :#{app},
            version: "0.1.0",
            compilers: [:elixir_make] ++ Mix.compilers(),
            make_precompiler: {:nif, CCPrecompiler},
            make_precompiler_url: "https://example.invalid/v0.1.0/@{artefact_filename}",
            deps: [{:elixir_make, path: "../elixir_make"}, {:cc_precompiler, path: "../cc_precompiler"}]#{extra}
          ]

        def application, do: [extra_applications: [:logger]]
      end
      """,
      files: %{
        "lib/#{app}.ex" => "defmodule #{Macro.camelize(app)} do\n#{body}  def x, do: 1\nend\n"
      },
      deps: ["elixir_make", "cc_precompiler"]
    }
  end

  defp deps(tgz) do
    %{
      "elixir_make" => elixir_make(tgz),
      "cc_precompiler" => @cc_precompiler,
      "fx_cc" => cc_package("fx_cc"),
      # The package's own read of the triple in its module body.
      "fx_cc_arch" =>
        cc_package(
          "fx_cc_arch",
          "",
          "  @arch :erlang.system_info(:system_architecture)\n  def arch, do: @arch\n"
        ),
      # The tool's ram_file port outside its unpack.
      "fx_cc_peek" => cc_package("fx_cc_peek", ",\n            peek: true")
    }
  end

  @apps ~w(elixir_make cc_precompiler fx_cc fx_cc_arch fx_cc_peek)
  @reviewed %{"elixir_make" => "0.10.1", "cc_precompiler" => "0.1.11"}

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "ncc-fixtures-host-native-em-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    proj = TracerFixtures.project(Path.join(root, "p"), @apps, deps(tgz(root)))
    home = Path.join(root, "hex")
    releases = Map.new(@apps, &release(home, proj, &1, @reviewed))
    traced = TracerFixtures.trace(proj, @apps, native: @apps)
    %{proj: proj, traced: traced, home: home, hex: [releases: releases, hex_home: home]}
  end

  # A `.tar.gz` of one member, as a downloaded NIF archive is.
  defp tgz(root) do
    File.mkdir_p!(root)
    path = Path.join(root, "nif.tar.gz")
    member = {~c"fx_cc.so", "not a library"}
    :ok = :erl_tar.create(String.to_charlist(path), [member], [:compressed])
    File.read!(path)
  end

  defp release(home, proj, app, versions) do
    dir = Path.join([proj, "deps", app])

    contents =
      for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
          File.regular?(path),
          rel = Path.relative_to(path, dir),
          rel != "hex_metadata.config",
          into: %{},
          do: {rel, File.read!(path)}

    meta = if v = versions[app], do: [{"version", v}], else: []
    TracerFixtures.hex_release(home, app, Map.keys(contents), contents, meta)
  end

  defp verdict(ctx, app, opts),
    do: TracerFixtures.judge(ctx.proj, app, ctx.traced, @apps, opts ++ ctx.hex)

  test "cc_precompiler's and elixir_make's selection reads are system_info inputs", ctx do
    assert {:ok, 0} = ctx.traced.result, ctx.traced.log
    v = verdict(ctx, "fx_cc", target: "host", host_native: true)
    assert %{status: :pass} = v, inspect(v.observations["refusals"], pretty: true)

    arch = List.to_string(:erlang.system_info(:system_architecture))
    nif = List.to_string(:erlang.system_info(:nif_version))

    assert %{"kind" => "system_info", "key" => "system_architecture", "value" => arch} in v.compile_inputs

    assert %{"kind" => "system_info", "key" => "nif_version", "value" => nif} in v.compile_inputs

    # cc_precompiler's reads of the variables that override its target stay
    # inputs, recorded unset.
    for name <- ~w(TARGET_ARCH TARGET_OS TARGET_ABI) do
      assert Enum.any?(v.compile_inputs, &match?(%{"kind" => "env", "name" => ^name}, &1)),
             name
    end

    # elixir_make's force-build config read is a compile_env item.
    assert Enum.any?(v.compile_env, &match?(%{app: "elixir_make", path: ["force_build"]}, &1)),
           inspect(v.compile_env)

    assert Compatibility.CompileInputs.validate(v.compile_inputs) == {:ok, v.compile_inputs}

    target =
      case String.split(arch, "-", trim: true) do
        [a, _vendor, os, abi] -> "#{a}-#{os}-#{abi}"
        _ -> arch
      end

    assert v.observations["selection_urls"] ==
             ["https://example.invalid/v0.1.0/fx_cc-nif-#{nif}-#{target}-0.1.0.tar.gz"]

    # The ram_file driver elixir_make's unpack opened is the tool's.
    built = Enum.map(v.observations["native_build"], & &1["mfa"])
    assert "erlang:open_port/2" in built, inspect(built)
    assert File.regular?(Path.join(ctx.proj, "_build/host/lib/fx_cc/priv/fx_cc.so"))
  end

  test "only in host-native mode: a firmware target and the toolchain judge refuse", ctx do
    assert %{status: :skip, compile_inputs: nil} = verdict(ctx, "fx_cc", target: "host")
    assert %{status: :skip, compile_inputs: nil} = verdict(ctx, "fx_cc", [])
  end

  test "an unreviewed cc_precompiler or elixir_make release is not set apart", ctx do
    for {app, version} <- [{"cc_precompiler", "0.1.9"}, {"elixir_make", "0.10.2"}] do
      # A Hex cache of its own: a tarball written again has new member
      # times, and so another checksum than the one the other tests verify.
      home = ctx.home <> "-" <> app
      releases = Map.new(@apps, &release(home, ctx.proj, &1, Map.put(@reviewed, app, version)))

      v =
        TracerFixtures.judge(ctx.proj, "fx_cc", ctx.traced, @apps,
          target: "host",
          host_native: true,
          releases: releases,
          hex_home: home
        )

      assert %{status: :skip, compile_inputs: nil} = v, app
    end
  end

  test "the package's own read of the triple refuses", ctx do
    v = verdict(ctx, "fx_cc_arch", target: "host", host_native: true)
    assert %{status: :skip, compile_inputs: nil, reason: reason} = v
    assert reason =~ "system_info/1 (system_architecture)", reason
  end

  test "the ram_file driver is the tool's only in its unpack", ctx do
    v = verdict(ctx, "fx_cc_peek", target: "host", host_native: true)
    assert %{status: :skip, compile_inputs: nil} = v
    reasons = Enum.map(v.observations["refusals"], & &1["reason"])

    assert Enum.any?(reasons, &(&1 =~ "erlang:open_port/2 via ram_file:ll_open/3")),
           inspect(reasons, printable_limit: 200)
  end
end
