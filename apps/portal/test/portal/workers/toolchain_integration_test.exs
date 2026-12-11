defmodule Portal.Workers.ToolchainIntegrationTest do
  @moduledoc """
  End-to-end test of a toolchain build: `Portal.Builder.build/2` with
  `mode: "toolchain"` against two real worker images, then
  `Portal.Catalog.Ingestion.ingest_toolchain/2` into Postgres, then the
  manifest that the client reads.

  jason 1.4.5 is built on `ncc-worker:elixir-1.19-otp-28` (1.19/28) and on
  `ncc-worker:elixir-1.20-otp-29` (1.20/29), both on the OTP of the
  2026-12-09 security release, and each build publishes the release that
  compiled it (`build.otp_compiler`). Excluded from `mix test` by default; run with:

      mix test --include integration apps/portal/test/portal/workers/toolchain_integration_test.exs

  Requires: Docker running, both images built (`make build` and
  `make build-toolchains`), and network access to Hex.pm.

  The rendered manifest is written to `ncc-toolchain-it/jason.json` under the system tmp dir
  together with a script, `match_check.exs`, that feeds it to the client's
  `ElixirPrecompiled.Match.select/2`. The test prints the command that runs it
  from an `elixir_precompiled` checkout.
  """
  use Portal.DataCase, async: false

  require Ash.Query

  alias Portal.Builder
  alias Portal.Catalog
  alias Portal.Catalog.{ArtifactMembership, Ingestion, ToolchainBuild}
  alias Portal.ManifestView

  # `make test-integration TOOLCHAIN_SUFFIX=-it` builds on images of its own.
  @suffix System.get_env("NCC_IT_TOOLCHAIN_SUFFIX", "")

  @moduletag :integration
  @moduletag timeout: 600_000

  @package "jason"
  @version "1.4.5"

  @toolchains [
    %{
      image: "ncc-worker:elixir-1.19-otp-28" <> @suffix,
      elixir: "1.19",
      otp: "28",
      compiler: "28.5.0.10"
    },
    %{
      image: "ncc-worker:elixir-1.20-otp-29" <> @suffix,
      elixir: "1.20",
      otp: "29",
      compiler: "29.2"
    }
  ]

  setup do
    assert docker_running?(), "docker daemon is not running"

    for %{image: image} <- @toolchains do
      assert image_built?(image), "#{image} not built"
    end

    :ok
  end

  test "builds jason on two toolchains and publishes both as pure_elixir builds" do
    rows = Enum.map(@toolchains, &build_and_ingest/1)

    # Format 3: one `builds` list per version holds every kind; the regular,
    # plain entries are the two toolchain builds.
    manifest = Catalog.precompiled_manifest(@package)
    assert %{"format" => 3, "versions" => %{@version => version}} = manifest

    pure = version |> ManifestView.entries() |> Enum.filter(&(&1["target"] == "pure_elixir"))
    assert length(pure) == 2

    elixirs = Enum.map(pure, & &1["build"]["elixir"])
    assert Enum.uniq(elixirs) == elixirs
    assert Enum.any?(elixirs, &String.starts_with?(&1, "1.19."))
    assert Enum.any?(elixirs, &String.starts_with?(&1, "1.20."))

    for build <- pure do
      expected_otp =
        if String.starts_with?(build["build"]["elixir"], "1.19."), do: "28", else: "29"

      assert build["build"]["otp"] == expected_otp
      # The image's own OTP release, the one the floor needs.
      assert build["build"]["otp_compiler"] ==
               Enum.find(@toolchains, &(&1.otp == expected_otp)).compiler

      assert build["build"]["dep_env"] == "prod"
      assert is_list(build["ebin"]) and build["ebin"] != []
    end

    write_client_check(manifest, Enum.find(rows, &(&1.toolchain == "1.19/28")))
  end

  # A package that ships static priv data: its priv files are published with
  # the build once the host has checked each one against the release's own
  # Hex tarball. Asks the real Hex CDN and registry for that tarball, since
  # the test config's stand-in for them answers nothing.
  test "builds phoenix_html with its static priv JavaScript and publishes it" do
    package = "phoenix_html"
    version = "4.4.0"
    %{image: image, elixir: elixir, otp: otp} = List.last(@toolchains)
    toolchain = "#{elixir}/#{otp}"
    run_id = "toolchain-it-#{package}-#{System.unique_integer([:positive])}"
    image_digest = Builder.image_digest(image)

    assert {:ok, build} =
             Builder.build(%{
               package: package,
               version: version,
               run_id: run_id,
               image: image,
               image_digest: image_digest,
               mode: "toolchain",
               toolchain: %{elixir: elixir, otp: otp},
               optional_deps: "include"
             })

    on_exit(fn -> Builder.cleanup(run_id) end)

    assert build.exit_code == 0, "#{image} exited #{build.exit_code}:\n#{build.log}"

    assert %{"toolchain_build" => %{"status" => "pass", "compile_env_rule" => 1} = tb} =
             build.result,
           inspect(build.result)

    assert Enum.any?(tb["file_manifest"]["priv"], &(&1["path"] == "priv/static/phoenix_html.js")),
           inspect(tb["file_manifest"]["priv"])

    assert {:ok, %ToolchainBuild{status: :pass, compile_env_rule: 1} = row} =
             Ingestion.ingest_toolchain(build.result, %{
               package: package,
               files_dir: build.files_dir,
               output_dir: build.output_dir,
               toolchain: toolchain,
               builder_version: 1,
               image_digest: image_digest,
               run_id: run_id,
               version: version,
               variant: :with,
               hex_outer_checksum: &Portal.HexDeps.outer_checksum/2,
               hex_tarball: &Portal.HexDeps.tarball/2
             })

    assert %{"format" => 3, "versions" => %{^version => entries}} =
             Catalog.precompiled_manifest(package)

    assert [served] =
             entries
             |> ManifestView.entries()
             |> Enum.filter(&(&1["target"] == "pure_elixir" and &1["build"]["otp"] == otp))

    assert served["build"]["otp_compiler"] ==
             Enum.find(@toolchains, &(&1.otp == otp)).compiler

    assert [js] = Enum.filter(served["priv"], &(&1["path"] == "priv/static/phoenix_html.js"))
    assert js["mode"] == 33_188

    assert ArtifactMembership
           |> Ash.Query.filter(toolchain_build_id == ^row.id and sha256 == ^js["sha256"])
           |> Ash.exists?(domain: Portal.Catalog)

    IO.puts("phoenix_html #{version} on #{toolchain}: pass, serves priv/static/phoenix_html.js")
  end

  defp build_and_ingest(%{image: image, elixir: elixir, otp: otp}) do
    toolchain = "#{elixir}/#{otp}"
    run_id = "toolchain-it-#{@package}-#{elixir}-#{otp}-#{System.unique_integer([:positive])}"
    image_digest = Builder.image_digest(image)

    assert {:ok, build} =
             Builder.build(%{
               package: @package,
               version: @version,
               run_id: run_id,
               image: image,
               image_digest: image_digest,
               mode: "toolchain",
               toolchain: %{elixir: elixir, otp: otp}
             })

    on_exit(fn -> Builder.cleanup(run_id) end)

    assert build.exit_code == 0, "#{image} exited #{build.exit_code}:\n#{build.log}"
    assert %{"scope" => "toolchain", "toolchain_build" => tb} = build.result
    assert tb["status"] == "pass", inspect(tb)
    # A traced pass records its compile-time config reads (R5) and the mark.
    assert tb["compile_env_rule"] == 1, inspect(tb)
    assert is_list(tb["compile_env"])
    # A real container run sweeps its processes (`NccWorker.ProcessSweep`).
    assert build.result["process_sweep"] == "ok", build.log

    assert {:ok, %ToolchainBuild{} = row} =
             Ingestion.ingest_toolchain(build.result, %{
               package: @package,
               version: @version,
               files_dir: build.files_dir,
               output_dir: build.output_dir,
               toolchain: toolchain,
               builder_version: 1,
               image_digest: image_digest,
               run_id: run_id
             })

    assert row.status == :pass
    assert row.compile_env_rule == 1
    assert String.starts_with?(row.elixir, elixir <> ".")
    assert row.otp == otp
    assert %{"decimal" => %{"version" => _, "checksum" => _}} = row.deps_lock
    assert is_binary(row.package_checksum)

    memberships =
      ArtifactMembership
      |> Ash.Query.filter(toolchain_build_id == ^row.id)
      |> Ash.read!(domain: Portal.Catalog)

    assert memberships != []

    IO.puts(
      "toolchain #{toolchain} on #{image}: status=#{row.status} elixir=#{row.elixir} " <>
        "otp=#{row.otp} memberships=#{length(memberships)}"
    )

    row
  end

  # Writes the manifest and a script for the client's Match.select/2,
  # with the lock tuples a project locking this jason and decimal would have.
  # Match reads only the version and outer checksum of each lock entry and
  # jason's declared deps, so the inner checksum is a placeholder.
  defp write_client_check(manifest, row) do
    dir = Path.join(System.tmp_dir!(), "ncc-toolchain-it")
    File.mkdir_p!(dir)
    doc_path = Path.join(dir, "jason.json")
    script_path = Path.join(dir, "match_check.exs")
    File.write!(doc_path, Jason.encode!(manifest, pretty: true))

    %{"decimal" => %{"version" => decimal_version, "checksum" => decimal_checksum}} =
      row.deps_lock

    jason_lock =
      {:hex, :jason, @version, "inner", [:mix],
       [{:decimal, "~> 1.0 or ~> 2.0 or ~> 3.0", [hex: :decimal, repo: "hexpm", optional: true]}],
       "hexpm", row.package_checksum}

    decimal_lock =
      {:hex, :decimal, decimal_version, "inner", [:mix], [], "hexpm", decimal_checksum}

    script = """
    doc = File.read!(#{inspect(doc_path)}) |> :json.decode()
    {:ok, m} = ElixirPrecompiled.Manifest.normalize(doc)
    jason = #{inspect(jason_lock, limit: :infinity, printable_limit: :infinity)}
    decimal = #{inspect(decimal_lock, limit: :infinity, printable_limit: :infinity)}

    m
    |> ElixirPrecompiled.Match.select(%{
      name: "jason",
      version: #{inspect(@version)},
      lock_entry: jason,
      lock: %{jason: jason, decimal: decimal},
      system: {"host", ""},
      elixir: #{inspect(row.elixir)},
      otp: #{inspect(row.otp)},
      dep_env: "prod",
      config: fn _, _ -> :error end
    })
    |> then(fn {:ok, build, target} -> {:ok, build["build"], target}; other -> other end)
    |> IO.inspect(label: "Match.select")
    """

    File.write!(script_path, script)
    IO.puts("manifest: #{doc_path}")
    IO.puts("client check: cd ~/Projects/elixir_precompiled && mix run --no-start #{script_path}")
  end

  defp docker_running? do
    match?(
      {_, 0},
      System.cmd("docker", ["version", "--format", "{{.Server.Version}}"], stderr_to_stdout: true)
    )
  end

  defp image_built?(image) do
    match?({_, 0}, System.cmd("docker", ["image", "inspect", image], stderr_to_stdout: true))
  end
end
