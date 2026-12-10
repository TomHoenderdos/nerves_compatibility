defmodule Portal.PrecompiledFixtures do
  @moduledoc """
  Fixtures for precompiled artifact tests.
  """

  import ExUnit.Callbacks

  alias Portal.ArtifactStore
  alias Portal.Catalog.Ingestion

  @fixture Path.join([__DIR__, "..", "fixtures", "result.json"])

  @doc """
  Ingests a result with a precompiled artifact file: by default the fixture
  run, keyed (`keyed/1`).
  """
  def ingest_with_artifact(result \\ result_fixture()) do
    sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    _ = File.rm(ArtifactStore.blob_path(sha))
    dir = Path.join(System.tmp_dir!(), "catalog-api-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, sha), "precompiled-beam")
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, _run} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: result["run_id"],
        image_digest: "sha256:precompiled",
        files_dir: dir,
        scan_request_id: nil,
        log: "api log"
      })

    result
  end

  @doc """
  Ingests a passing toolchain build of `name` `version` with one ebin file,
  whose blob lands in the artifact store. Returns the `ToolchainBuild`.

  Options: `:toolchain` (`"1.19/28"`), `:elixir` (`"1.19.1"`), `:otp` (`"28"`),
  `:builder_version` (1), `:finished_at` (`"2026-10-24T10:00:00Z"`),
  `:deps_lock`, `:package_checksum` (`"outer"`), `:compile_env` (`[]`),
  `:compile_env_rule` (nil, the result's R5 mark: 1 when `compile_env` also
  lists the closure's traced config reads), `:status` (`"pass"`),
  `:mode` (`33_188`), `:config_variant` (`"default"`, both the result's echo
  and the job's value), `:portability_rule`, `:rule1_reason`, `:declared`,
  `:manager`, `:judge_revision`, `:app_file` (an app name: the ebin also
  lists `ebin/<app>.app`), `:compile_inputs`, `:defined_modules` and
  `:compile_observations` (each absent from the result unless given), `:otp_full` (the run's `toolchain.otp_full`,
  absent unless given), and `:variant` (the job's optional-deps variant and
  the result's echo of it; absent, a `with` build that echoes nothing).
  """
  def ingest_toolchain_build(name, version, opts \\ []) do
    content = beam_content(name, version, opts)
    sha = Base.encode16(:crypto.hash(:sha256, content), case: :lower)
    dir = tmp_files_dir()
    File.write!(Path.join(dir, sha), content)
    write_app!(dir, name, opts)

    if app = opts[:app_file],
      do: File.write!(Path.join(dir, sha256(app_file(app))), app_file(app))

    result = toolchain_result(name, version, Keyword.put(opts, :content, content))

    {:ok, build} =
      Ingestion.ingest_toolchain(result, ingest_opts(name, version, [files_dir: dir] ++ opts))

    build
  end

  # A relocated build's beam is a real one compiled from its package's dir
  # under the worker's first deps path, as the ingest's source check reads
  # it (`Compatibility.Relocation.compiled_in_problem/3`); any other's is
  # stand-in bytes.
  defp beam_content(name, version, opts) do
    if Keyword.has_key?(opts, :relocation),
      do: Portal.Test.RelocationFixtures.beam(name),
      else: "toolchain-beam-#{name}-#{version}-#{System.unique_integer([:positive])}"
  end

  # `:app_file`: the build's ebin also lists `ebin/<app>.app`, the app name
  # a trace names the package by.
  defp app_file(app), do: "{application,#{app},[]}."
  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp app_entries(nil), do: []

  defp app_entries(app) do
    [
      %{
        "path" => "ebin/#{app}.app",
        "sha256" => sha256(app_file(app)),
        "size" => byte_size(app_file(app)),
        "mode" => 33_188
      }
    ]
  end

  defp write_app!(dir, name, opts) do
    if Keyword.has_key?(opts, :relocation) do
      app = Portal.Test.RelocationFixtures.app(name)
      File.write!(Path.join(dir, Base.encode16(:crypto.hash(:sha256, app), case: :lower)), app)
    end
  end

  @doc """
  The `result.json` `ingest_toolchain_build/3` ingests, with the same options,
  plus `:content` (the one ebin file's bytes). A relocated build (with
  `:relocation`) also lists its `.app` file.
  """
  def toolchain_result(name, version, opts \\ []) do
    content = Keyword.get(opts, :content, "toolchain-beam-#{name}-#{version}")
    sha = Base.encode16(:crypto.hash(:sha256, content), case: :lower)

    deps_lock =
      Keyword.get(opts, :deps_lock, %{"decimal" => %{"version" => "2.1.1", "checksum" => "abc"}})

    %{
      "scope" => "toolchain",
      "finished_at" => Keyword.get(opts, :finished_at, "2026-10-24T10:00:00Z"),
      "package" => %{"name" => name, "version" => version},
      "systems" => %{},
      "toolchain_build" => %{
        "status" => Keyword.get(opts, :status, "pass"),
        "reason" => nil,
        "elixir" => Keyword.get(opts, :elixir, "1.19.1"),
        "otp" => Keyword.get(opts, :otp, "28"),
        "deps_lock" => deps_lock,
        "package_checksum" => Keyword.get(opts, :package_checksum, "outer"),
        "compile_env" => Keyword.get(opts, :compile_env, []),
        "compile_env_rule" => Keyword.get(opts, :compile_env_rule),
        "config_variant" => Keyword.get(opts, :config_variant, "default"),
        "file_manifest" => %{
          "ebin" =>
            [
              %{
                "path" => "ebin/#{name}.beam",
                "sha256" => sha,
                "size" => byte_size(content),
                "mode" => Keyword.get(opts, :mode, 33_188)
              }
            ] ++ app_entries(opts[:app_file]),
          "priv" => []
        }
      }
    }
    |> Map.update!("toolchain_build", fn build ->
      Map.merge(
        build,
        opts
        |> Keyword.take([
          :portability_rule,
          :rule1_reason,
          :declared,
          :manager,
          :judge_revision,
          :compile_inputs,
          :relocation,
          :compile_observations,
          :defined_modules
        ])
        |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
      )
    end)
    |> put_requested_optional_deps(Keyword.get(opts, :variant))
    |> put_otp_full(opts)
    |> relocated_shape(name)
  end

  # `:otp_full`: the run's `toolchain` map, with the worker VM's full OTP
  # release (`toolchain.otp_full`), as a worker writes it; absent otherwise.
  defp put_otp_full(result, opts) do
    case Keyword.fetch(opts, :otp_full) do
      {:ok, full} ->
        Map.put(result, "toolchain", %{
          "elixir" => Keyword.get(opts, :elixir, "1.19.1"),
          "erlang" => Keyword.get(opts, :otp, "28"),
          "otp_full" => full
        })

      :error ->
        result
    end
  end

  # A relocated pass lists its files under `relocated_file_manifest` (S4),
  # with its `.app`, as the worker writes it.
  defp relocated_shape(%{"toolchain_build" => %{"relocation" => %{}} = build} = result, name) do
    app = Portal.Test.RelocationFixtures.app(name)

    app_entry = %{
      "path" => "ebin/#{name}.app",
      "sha256" => Base.encode16(:crypto.hash(:sha256, app), case: :lower),
      "size" => byte_size(app),
      "mode" => 33_188
    }

    build =
      build
      |> Map.put(
        "relocated_file_manifest",
        Map.update!(build["file_manifest"], "ebin", &(&1 ++ [app_entry]))
      )
      |> Map.put("file_manifest", nil)

    %{result | "toolchain_build" => build}
  end

  defp relocated_shape(result, _name), do: result

  # The worker's echo of the optional-deps variant it was asked to build.
  defp put_requested_optional_deps(result, nil), do: result

  defp put_requested_optional_deps(result, :with),
    do: Map.put(result, "requested_optional_deps", "include")

  defp put_requested_optional_deps(result, :without),
    do:
      result
      |> Map.put("requested_optional_deps", "exclude")
      |> Map.put("optional_deps", %{"added" => [], "reason" => "not_requested"})

  defp put_requested_optional_deps(result, variant) do
    {:ok, world} = Compatibility.Worlds.world(variant)
    Map.put(result, "requested_optional_deps", "world:" <> world)
  end

  @doc """
  A registry read (`Portal.HexRegistry.snapshot/1` entries) that lists every
  reviewed rebar3 plugin package with exactly its reviewed releases
  (`Compatibility.RebarPlugins`), each `{name, versions}` of `overrides` in
  place of its package's: a complete read, which marks the plugin watch
  fresh (`Portal.Precompiled.PluginWatch.refresh/1`).
  """
  @spec plugin_registry([{String.t(), [String.t()]}]) :: [map()]
  def plugin_registry(overrides \\ []) do
    reviewed =
      for package <- Compatibility.RebarPlugins.packages(),
          into: %{},
          do:
            {package,
             Map.keys(Compatibility.RebarPlugins.pins()[package]) ++
               Map.get(Compatibility.RebarPlugins.left_out(), package, [])}

    for {name, versions} <- Map.merge(reviewed, Map.new(overrides)) |> Enum.sort(),
        do: %{
          name: name,
          latest_version: List.last(versions),
          versions: versions,
          updated_at: nil
        }
  end

  @doc """
  Revokes the toolchain build `id` as the 2026-11-21 probe revocation left
  its rows: `ToolchainBuild.probe_revocation/0` at
  `ToolchainBuild.probe_revocation_cutover/0`.
  """
  def probe_revoke!(id) do
    Portal.Repo.query!(
      "UPDATE catalog_toolchain_builds SET revoked_at = $2, revoked_reason = $3 WHERE id = $1",
      [
        Ecto.UUID.dump!(id),
        DateTime.to_naive(Portal.Catalog.ToolchainBuild.probe_revocation_cutover()),
        Portal.Catalog.ToolchainBuild.probe_revocation()
      ]
    )

    :ok
  end

  @doc """
  `ingest_toolchain_build/3` as a passing rebuild by a worker that records
  probe inputs (the `probe_inputs` observations key), which un-revokes a
  probe-revoked row (`Portal.Catalog.Ingestion`).
  """
  def probe_inputs_rebuild!(name, version, opts \\ []),
    do:
      ingest_toolchain_build(
        name,
        version,
        Keyword.put_new(opts, :compile_observations, %{"probe_inputs" => []})
      )

  @doc """
  The job opts `ingest_toolchain_build/3` ingests with: `:toolchain`,
  `:builder_version` and `:config_variant` as there, and `:files_dir` (a new
  empty directory when absent).
  """
  def ingest_opts(name, version, opts \\ []) do
    dir = Keyword.get_lazy(opts, :files_dir, &tmp_files_dir/0)

    %{
      package: name,
      version: version,
      run_id: "tc-#{System.unique_integer([:positive])}",
      image_digest: "sha256:toolchain",
      files_dir: dir,
      output_dir: dir,
      toolchain: Keyword.get(opts, :toolchain, "1.19/28"),
      builder_version: Keyword.get(opts, :builder_version, 1),
      config_variant: Keyword.get(opts, :config_variant, "default")
    }
    |> then(fn job_opts ->
      case Keyword.fetch(opts, :variant) do
        {:ok, variant} -> Map.put(job_opts, :variant, variant)
        :error -> job_opts
      end
    end)
  end

  defp tmp_files_dir do
    dir = Path.join(System.tmp_dir!(), "toolchain-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  @doc """
  Drops the toolchain build identity's legacy five-column index inside the
  test's sandbox transaction (rolled back with it), so a test can store a
  second config variant of one identity. A migration has dropped it since, so
  this is a no-op unless the test recreated it with
  `recreate_legacy_identity_index!/0`. Callers are `async: false`.
  """
  def drop_legacy_identity_index! do
    Portal.Repo.query!("DROP INDEX IF EXISTS #{Portal.Catalog.ToolchainIdentity.legacy_index()}")
    :ok
  end

  @doc """
  Recreates the legacy five-column index inside the test's sandbox
  transaction (rolled back with it), as a rollback of its drop would, so a
  test can check that config variants stay off while it exists. Callers are
  `async: false`.
  """
  def recreate_legacy_identity_index! do
    Portal.Repo.query!("""
    CREATE UNIQUE INDEX #{Portal.Catalog.ToolchainIdentity.legacy_index()}
    ON catalog_toolchain_builds (package_id, version, toolchain, builder_version, variant)
    """)

    :ok
  end

  @lv_keys ~w(debug_attributes debug_heex_annotations enable_expensive_runtime_checks root_tag_attribute)

  @doc """
  The `compile_env` of a default build whose closure read the four
  LiveView keys the config variants set and `phoenix` `json_library`, all
  unset.
  """
  def lv_default_env do
    unset =
      :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)

    [%{"app" => "phoenix", "path" => ["json_library"], "value" => unset}] ++
      for key <- @lv_keys,
          do: %{"app" => "phoenix_live_view", "path" => [key], "value" => unset}
  end

  @doc """
  `lv_default_env/0` as the config variant `name` reads it: each key its
  overlay sets at the overlay's value, so ingest takes it as recorded.
  """
  def overlay_env(name) do
    {:ok, items} = Compatibility.ConfigVariants.overlay(name)

    values =
      Map.new(items, fn {app, key, value} ->
        {{"#{app}", "#{key}"}, Compatibility.ConfigVariants.encode(value)}
      end)

    Enum.map(lv_default_env(), fn %{"app" => app, "path" => [key]} = item ->
      case Map.fetch(values, {app, key}) do
        {:ok, value} -> %{item | "value" => value}
        :error -> item
      end
    end)
  end

  @doc """
  `result` with what a manifest build needs and the fixture run lacks: the
  package's outer checksum (`"outer"`) and each target's `compile_env` (`[]`),
  each only where the result has none. A run without them has no build a
  client can match, so no manifest lists it.
  """
  def keyed(result) do
    result
    |> Map.put_new("package_checksum", "outer")
    |> Map.update!("systems", fn systems ->
      Map.new(systems, fn
        {"host", system} -> {"host", system}
        {name, system} -> {name, Map.put_new(system, "compile_env", [])}
      end)
    end)
  end

  # The fixture run, keyed (`keyed/1`) so that its passing target is listed.
  defp result_fixture do
    @fixture |> File.read!() |> Jason.decode!() |> keyed()
  end
end
