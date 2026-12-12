defmodule Portal.Catalog.ToolchainBacklogOlderVersionTest do
  # The sweep filter (OTP slow-rebuild design, T4): after a `builder_version`
  # bump, the backlog leaves out an identity that has a verdict of an older
  # version (a pass, fail or skipped row) and no verdict at the current one
  # (no row there whose status is other than `error`). Without it, a bump
  # puts every old build back at priority 0/1, ranked by downloads, ahead of
  # new releases of smaller packages. An identity whose older rows are all
  # errors serves nothing a new build could take away, so it is built as one
  # with no older row: a new build, or the current version's error rules. A
  # version with no row at any version is a new build, as before, and an
  # identity with a current verdict follows the usual live-row rules.
  #
  # Not async: swaps the `Portal.Toolchains` application env.
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  require Ash.Query

  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, Package, ToolchainBuild}

  @pure %{"nif_language" => nil, "port_languages" => [], "compatibility_basis" => "pure_elixir"}
  @day 86_400
  @toolchain "1.19/28"
  @lv4 ~w(debug_attributes debug_heex_annotations enable_expensive_runtime_checks root_tag_attribute)
  @jason %{"jason" => %{"version" => "1.4.4", "checksum" => "j"}}

  setup do
    previous = Application.fetch_env!(:portal, Portal.Toolchains)

    Application.put_env(
      :portal,
      Portal.Toolchains,
      previous
      |> Keyword.merge(
        builder_version: 2,
        images: [%{toolchain: @toolchain, image: "ncc-worker:elixir-1.19-otp-28"}],
        backfill_top_versions_packages: 0,
        backfill_packages: 0
      )
      |> Keyword.drop([:config_variants, :worlds, :world_top_packages, :world_share])
    )

    on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, previous) end)
    {:ok, _} = Portal.Settings.save(%{world_variants_enabled: true})
    %{name: "older_#{System.unique_integer([:positive])}"}
  end

  describe "a default" do
    test "with no row at any version is a new build, as before", %{name: name} do
      run!(name, "1.0.0")
      assert [%{variant: :with, refresh: false, reopen: false}] = wanted(name)
    end

    for status <- [:pass, :skipped, :fail] do
      test "with a v1 #{status} row and no v2 row is not a candidate or queued", %{name: name} do
        run!(name, "1.0.0")
        row!(name, "1.0.0", 1, unquote(status), finished_at: ago(30 * @day))
        assert wanted(name) == []
        assert backlog_count() == 0

        assert :ok = perform_job(Portal.Workers.ToolchainSweep, %{"force" => true})
        assert queued(name) == []
      end
    end

    test "with only a v1 error row is queued as a new build, at its priority", %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 1, :error, finished_at: ago(30 * @day))
      assert [%{variant: :with, refresh: false, reopen: false}] = wanted(name)

      assert :ok = perform_job(Portal.Workers.ToolchainSweep, %{"force" => true})

      assert [%{priority: 0, args: %{"version" => "1.0.0", "builder_version" => 2}}] =
               Enum.filter(queued(name), &(&1.args["variant"] == "with"))
    end

    test "with a v1 error row, a v2 error follows the current version's error rules",
         %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 1, :error, finished_at: ago(30 * @day))
      v2 = row!(name, "1.0.0", 2, :error, finished_at: ago(3_600))
      assert wanted(name) == []

      Portal.Repo.query!(
        "UPDATE catalog_toolchain_builds SET finished_at = $2, updated_at = $2 WHERE id = $1",
        [Ecto.UUID.dump!(v2.id), DateTime.to_naive(ago(2 * @day))]
      )

      assert [%{variant: :with}] = wanted(name)
    end

    test "an older verdict below a later older error keeps the identity frozen",
         %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 1, :pass)
      row!(name, "1.0.0", 2, :error, finished_at: ago(30 * @day))

      env = Application.fetch_env!(:portal, Portal.Toolchains)
      Application.put_env(:portal, Portal.Toolchains, Keyword.put(env, :builder_version, 3))

      assert @toolchain
             |> Catalog.toolchain_backlog(3, 1_000, backfill: [])
             |> Enum.filter(&(&1.package == name)) == []
    end

    test "with a revoked v1 row and no v2 row is not a candidate", %{name: name} do
      run!(name, "1.0.0")

      name
      |> row!("1.0.0", 1, :pass)
      |> Ash.Changeset.for_update(:revoke, %{})
      |> Ash.update!(domain: Catalog)

      assert wanted(name) == []
    end

    test "with a v1 row and a v2 error older than a day is not a candidate", %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 1, :pass)
      row!(name, "1.0.0", 2, :error, finished_at: ago(2 * @day))
      assert wanted(name) == []
    end

    test "with no older row, a v2 error older than a day is built again", %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 2, :error, finished_at: ago(2 * @day))
      assert [%{variant: :with}] = wanted(name)
    end

    test "with a v1 row and a settled v2 pass is not a candidate", %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 1, :pass)
      row!(name, "1.0.0", 2, :pass)
      assert wanted(name) == []
    end

    test "with a v1 row and a v2 pass follows the refresh rule", %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 1, :pass)
      # A pass that does not record its config reads is refreshed.
      row!(name, "1.0.0", 2, :pass, compile_env: nil)
      assert [%{variant: :with, refresh: true}] = wanted(name)
    end

    test "with a v1 row and a v2 skip follows the reopen rules", %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 1, :pass)
      # A skip for shipping priv files is reopened a week after its build.
      row!(name, "1.0.0", 2, :skipped, reason: "ships priv files")
      assert [%{variant: :with, refresh: false}] = wanted(name)
    end

    test "only the older row's own identity is left out", %{name: name} do
      run!(name, "1.0.0")
      run!(name, "1.1.0")
      row!(name, "1.0.0", 1, :pass)
      assert [%{version: "1.1.0", variant: :with}] = wanted(name)
    end

    test "the sweep queues no build of a frozen identity", %{name: name} do
      run!(name, "1.0.0")
      run!(name, "1.1.0")
      row!(name, "1.0.0", 1, :pass)

      assert :ok = perform_job(Portal.Workers.ToolchainSweep, %{"force" => true})

      assert [%{args: %{"version" => "1.1.0", "builder_version" => 2}}] =
               all_enqueued(worker: Portal.Workers.ToolchainBuild)
               |> Enum.filter(&(&1.args["package"] == name))
    end
  end

  describe "a named config variant" do
    setup %{name: name} do
      run!(name, "1.0.0")
      row!(name, "1.0.0", 2, :pass, compile_env: lv_env(@lv4))
      before = wanted(name)
      assert [%{config_variant: variant} | _] = before
      assert variant != "default"
      %{variant: variant, others: Enum.reject(before, &(&1.config_variant == variant))}
    end

    test "with a v1 row of its own and no v2 verdict is not a candidate", ctx do
      row!(ctx.name, "1.0.0", 1, :pass, config_variant: ctx.variant)
      assert wanted(ctx.name) == ctx.others
    end

    test "with a v1 row and a v2 verdict follows the live-row rules", ctx do
      row!(ctx.name, "1.0.0", 1, :pass, config_variant: ctx.variant)

      v2 =
        row!(ctx.name, "1.0.0", 2, :skipped,
          config_variant: ctx.variant,
          reason: "ships priv files"
        )

      # A skip for shipping priv files reopens a week after its build.
      assert [%{config_variant: variant} | _] = wanted(ctx.name)
      assert variant == ctx.variant

      # A revoked one is settled.
      v2 |> Ash.Changeset.for_update(:revoke, %{}) |> Ash.update!(domain: Catalog)
      assert wanted(ctx.name) == ctx.others
    end
  end

  describe "a world" do
    setup %{name: name} do
      run!(name, "1.0.0")
      downloads!(name, 1_000)
      row!(name, "1.0.0", 2, :pass, deps_lock: @jason)
      [%{variant: world} | _] = wanted(name)
      assert world in Portal.Toolchains.world_variants()
      %{world: world}
    end

    test "with a v1 row of its own and no v2 verdict is not a candidate", ctx do
      before = wanted(ctx.name)
      row!(ctx.name, "1.0.0", 1, :skipped, variant: ctx.world)
      assert wanted(ctx.name) == Enum.reject(before, &(&1.variant == ctx.world))
    end
  end

  defp wanted(name) do
    @toolchain
    |> Catalog.toolchain_backlog(2, 1_000, backfill: [])
    |> Enum.filter(&(&1.package == name))
  end

  defp queued(name),
    do:
      all_enqueued(worker: Portal.Workers.ToolchainBuild)
      |> Enum.filter(&(&1.args["package"] == name))

  defp backlog_count do
    %{@toolchain => %{backlog: backlog}} = Catalog.toolchain_counts()
    backlog
  end

  # A row nothing reopens unless told: rule 2, config reads recorded, an
  # optional-deps report with nothing added, built a month ago.
  defp row!(name, version, builder_version, status, opts \\ []) do
    compile_env = Keyword.get(opts, :compile_env, [])
    variant = Keyword.get(opts, :variant, :with)
    config_variant = Keyword.get(opts, :config_variant, "default")

    ToolchainBuild
    |> Ash.Changeset.for_create(:create, %{
      package_id: package!(name).id,
      version: version,
      toolchain: @toolchain,
      builder_version: builder_version,
      variant: variant,
      config_variant: config_variant,
      status: status,
      file_manifest: if(status == :pass, do: %{"ebin" => [], "priv" => []}),
      reason: Keyword.get(opts, :reason),
      deps_lock: Keyword.get(opts, :deps_lock, %{}),
      optional_deps: %{"added" => []},
      compile_env_rule: if(compile_env, do: 1),
      compile_env: compile_env,
      portability_rule: 2,
      judge_revision: 30,
      transient_attempts: 0,
      run_id: "tc-#{name}-#{version}-#{builder_version}-#{variant}-#{config_variant}",
      finished_at: Keyword.get(opts, :finished_at, ago(30 * @day))
    })
    |> Ash.create!(domain: Catalog)
  end

  defp lv_env(keys) do
    unset =
      :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)

    for key <- keys, do: %{"app" => "phoenix_live_view", "path" => [key], "value" => unset}
  end

  defp run!(name, version) do
    {:ok, _run} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => version, "native_components" => @pure},
          "finished_at" => "2026-10-20T10:00:00Z",
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          run_id: "run-#{name}-#{version}-#{System.unique_integer([:positive])}",
          image_digest: "sha256:x",
          files_dir: System.tmp_dir!(),
          package: name,
          version: version
        }
      )

    :ok
  end

  defp package!(name),
    do: Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog)

  defp downloads!(name, recent) do
    package!(name)
    |> Ash.Changeset.for_update(:update_hex_meta, %{hex_downloads_recent: recent})
    |> Ash.update!(domain: Catalog)
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)
end
