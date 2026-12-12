defmodule Portal.Catalog.RebuildBacklogTest do
  # The rebuild backlog (OTP slow-rebuild design, T5): the identities a
  # `builder_version` bump froze (an older verdict, no verdict at the current
  # version), which `Portal.Workers.ToolchainSweep` rebuilds slowly at
  # priority 9. Served builds first, most downloaded first.
  #
  # Not async: swaps the `Portal.Toolchains` application env.
  use Portal.DataCase, async: false

  require Ash.Query

  alias Portal.Catalog
  alias Portal.Catalog.{Package, PinnedBuild, ToolchainBuild}

  @day 86_400
  @toolchain "1.19/28"
  @jason %{"jason" => %{"version" => "1.4.4", "checksum" => "j"}}
  @lv hd(Compatibility.ConfigVariants.names())

  setup do
    previous = Application.fetch_env!(:portal, Portal.Toolchains)

    Application.put_env(
      :portal,
      Portal.Toolchains,
      Keyword.merge(previous,
        builder_version: 2,
        images: [%{toolchain: @toolchain, image: "ncc-worker:elixir-1.19-otp-28"}]
      )
    )

    on_exit(fn -> Application.put_env(:portal, Portal.Toolchains, previous) end)
    {:ok, _} = Portal.Settings.save(%{world_variants_enabled: true})
    %{name: "rebuild_#{System.unique_integer([:positive])}"}
  end

  describe "rebuild_backlog/3" do
    test "a v1 verdict with no v2 row is a candidate; a pass is served", %{name: name} do
      row!(name, "1.0.0", 1, :pass)
      row!(name, "1.1.0", 1, :fail)
      row!(name, "1.2.0", 1, :skipped)

      assert [
               %{version: "1.0.0", variant: :with, config_variant: "default", served: true},
               %{version: "1.2.0", served: false},
               %{version: "1.1.0", served: false}
             ] = backlog(name)
    end

    test "returns package, version, variant, config variant and served only", %{name: name} do
      row!(name, "1.0.0", 1, :pass)

      assert [
               %{
                 package: ^name,
                 version: "1.0.0",
                 variant: :with,
                 config_variant: "default",
                 served: true
               } = row
             ] = backlog(name)

      assert map_size(row) == 5
    end

    test "an identity whose older rows are all errors is the sweep's, not a candidate",
         %{name: name} do
      row!(name, "1.0.0", 1, :error)
      assert backlog(name) == []
    end

    test "several older versions give one row, the newest older verdict's", %{name: name} do
      row!(name, "1.0.0", 1, :fail)
      row!(name, "1.0.0", 2, :pass)
      row!(name, "1.1.0", 1, :pass)
      row!(name, "1.1.0", 2, :error)

      assert [
               %{version: "1.1.0", served: true},
               %{version: "1.0.0", served: true}
             ] = backlog(name, 3)
    end

    test "the newest older verdict decides a revocation", %{name: name} do
      row!(name, "1.0.0", 1, :pass)
      row!(name, "1.0.0", 2, :pass, revoked: true)
      assert backlog(name, 3) == []
    end

    test "a revoked v1 row is not rebuilt", %{name: name} do
      row!(name, "1.0.0", 1, :pass, revoked: true)
      row!(name, "1.1.0", 1, :skipped, revoked: true)
      assert backlog(name) == []
    end

    test "a v1 row revoked for its withheld closure is rebuilt, unserved", %{name: name} do
      row!(name, "1.0.0", 1, :pass, revoked: ToolchainBuild.withheld_revocation())
      assert [%{version: "1.0.0", served: false}] = backlog(name)
    end

    test "a v2 verdict or a revoked v2 row settles the identity", %{name: name} do
      for {status, version} <- [pass: "1.0.0", fail: "1.1.0", skipped: "1.2.0"] do
        row!(name, version, 1, :pass)
        row!(name, version, 2, status)
      end

      row!(name, "1.3.0", 1, :pass)
      row!(name, "1.3.0", 2, :error, finished_at: ago(3 * @day), revoked: true)

      assert backlog(name) == []
    end

    test "a v2 error is rebuilt once it is a day old", %{name: name} do
      row!(name, "1.0.0", 1, :pass)
      row!(name, "1.0.0", 2, :error, finished_at: ago(3600))
      row!(name, "1.1.0", 1, :pass)
      row!(name, "1.1.0", 2, :error, finished_at: ago(2 * @day))

      assert [%{version: "1.1.0"}] = backlog(name)
    end

    test "a v1 without build qualifies with no v2 with build", %{name: name} do
      row!(name, "1.0.0", 1, :pass, variant: :without)
      assert [%{variant: :without}] = backlog(name)
    end

    test "a named variant needs a v2 default of its variant that passed, unrevoked",
         %{name: name} do
      row!(name, "1.0.0", 1, :pass, config_variant: @lv)
      assert backlog(name) == []

      default = row!(name, "1.0.0", 2, :skipped)
      assert backlog(name) == []

      delete!(default)
      default = row!(name, "1.0.0", 2, :pass)
      assert [%{config_variant: @lv, served: true}] = backlog(name)

      revoke!(default)
      assert backlog(name) == []
    end

    test "a named variant of the without build needs the v2 without default", %{name: name} do
      row!(name, "1.0.0", 1, :pass, variant: :without, config_variant: @lv)
      row!(name, "1.0.0", 2, :pass)
      assert backlog(name) == []

      row!(name, "1.0.0", 2, :pass, variant: :without)
      assert [%{variant: :without, config_variant: @lv}] = backlog(name)
    end

    # Fix round 1, ruling 4 (Opus L3): as the sweep, only the enabled ones.
    test "no named variant is rebuilt while its overlay is off", %{name: name} do
      row!(name, "1.0.0", 1, :pass, config_variant: @lv)
      row!(name, "1.0.0", 1, :pass)
      row!(name, "1.0.0", 2, :pass)

      toolchains = Application.fetch_env!(:portal, Portal.Toolchains)

      Application.put_env(
        :portal,
        Portal.Toolchains,
        Keyword.put(toolchains, :config_variants, [])
      )

      assert backlog(name) == []

      Application.put_env(
        :portal,
        Portal.Toolchains,
        Keyword.put(toolchains, :config_variants, [@lv])
      )

      assert [%{config_variant: @lv}] = backlog(name)
    end

    test "a world needs a v2 with default, pass or skip, unrevoked, with a lock",
         %{name: name} do
      [world | _] = Portal.Toolchains.world_variants()
      row!(name, "1.0.0", 1, :pass, variant: world)
      assert backlog(name) == []

      with_row = row!(name, "1.0.0", 2, :skipped, deps_lock: %{})
      assert backlog(name) == []

      delete!(with_row)
      with_row = row!(name, "1.0.0", 2, :fail, deps_lock: @jason)
      assert backlog(name) == []

      delete!(with_row)
      with_row = row!(name, "1.0.0", 2, :skipped, deps_lock: @jason)
      assert [%{variant: ^world}] = backlog(name)

      revoke!(with_row)
      assert backlog(name) == []
    end

    test "no world is rebuilt while world builds are off", %{name: name} do
      [world | _] = Portal.Toolchains.world_variants()
      row!(name, "1.0.0", 1, :pass, variant: world)
      row!(name, "1.0.0", 2, :pass, deps_lock: @jason)
      assert [%{variant: ^world}] = backlog(name)

      {:ok, _} = Portal.Settings.save(%{world_variants_enabled: false})
      assert backlog(name) == []
    end

    test "only rows of the toolchain count", %{name: name} do
      row!(name, "1.0.0", 1, :pass, toolchain: "1.20/29")
      assert backlog(name) == []
    end

    test "served first, then package downloads, release downloads, newest version",
         %{name: name} do
      [big, small, unknown] = ["#{name}_big", "#{name}_small", "#{name}_unknown"]

      row!(small, "1.0.0", 1, :pass)
      row!(big, "1.9.0", 1, :pass)
      row!(big, "1.10.0", 1, :pass)
      row!(big, "2.0.0", 1, :pass)
      row!(big, "0.1.0", 1, :fail)
      row!(unknown, "1.0.0", 1, :pass)
      downloads!(big, 1_000)
      downloads!(small, 10)
      release_downloads!(big, "1.9.0", 50)

      assert Enum.map(backlog([big, small, unknown]), &{&1.package, &1.version, &1.served}) == [
               {big, "1.9.0", true},
               {big, "2.0.0", true},
               {big, "1.10.0", true},
               {small, "1.0.0", true},
               {unknown, "1.0.0", true},
               {big, "0.1.0", false}
             ]
    end

    test "with before without, default before named, then package name", %{name: name} do
      [a, b] = ["#{name}_a", "#{name}_b"]

      for pkg <- [b, a] do
        row!(pkg, "1.0.0", 2, :pass)
        row!(pkg, "1.0.0", 2, :pass, variant: :without)
        row!(pkg, "1.0.0", 1, :pass, config_variant: @lv)
        row!(pkg, "1.0.0", 1, :pass, variant: :without, config_variant: @lv)
        row!(pkg, "2.0.0", 1, :pass, variant: :without)
        row!(pkg, "2.0.0", 1, :pass)
      end

      assert Enum.map(backlog([a, b]), &{&1.package, &1.version, &1.variant, &1.config_variant}) ==
               [
                 {a, "2.0.0", :with, "default"},
                 {b, "2.0.0", :with, "default"},
                 {a, "2.0.0", :without, "default"},
                 {b, "2.0.0", :without, "default"},
                 {a, "1.0.0", :with, @lv},
                 {b, "1.0.0", :with, @lv},
                 {a, "1.0.0", :without, @lv},
                 {b, "1.0.0", :without, @lv}
               ]
    end

    test "takes at most limit rows", %{name: name} do
      for v <- ~w(1.0.0 1.1.0 1.2.0), do: row!(name, v, 1, :pass)
      assert length(Catalog.rebuild_backlog(@toolchain, 2, 2)) == 2
    end
  end

  describe "pinned_rebuild_backlog/3" do
    test "a v1 pure_elixir verdict with no v2 row is a candidate, with its pins", %{name: name} do
      pass = pinned!(name, "1.0.0", 1, :pass)
      pinned!(name, "1.1.0", 1, :skipped)

      assert [
               %{
                 package: ^name,
                 version: "1.0.0",
                 pin_hash: hash,
                 pins: pins,
                 served: true
               },
               %{version: "1.1.0", served: false}
             ] = pinned_backlog(name)

      assert hash == pass.pin_hash
      assert pins == pass.pins
    end

    test "an older error, a firmware target or a named config variant is no candidate",
         %{name: name} do
      pinned!(name, "1.0.0", 1, :error)
      pinned!(name, "1.1.0", 1, :pass, target: "nerves_system_rpi4", system_version: "2.0.0")
      pinned!(name, "1.2.0", 1, :pass, config_variant: @lv)
      assert pinned_backlog(name) == []
    end

    test "a revoked or withdrawn v1 build is not rebuilt", %{name: name} do
      pinned!(name, "1.0.0", 1, :pass, revoked: true)
      pinned!(name, "1.1.0", 1, :pass, unpublished: true)
      assert pinned_backlog(name) == []
    end

    test "a v2 verdict settles it; a day-old v2 error does not", %{name: name} do
      pinned!(name, "1.0.0", 1, :pass)
      pinned!(name, "1.0.0", 2, :skipped)
      pinned!(name, "1.1.0", 1, :pass)
      pinned!(name, "1.1.0", 2, :error, finished_at: ago(3600))
      pinned!(name, "1.2.0", 1, :pass)
      pinned!(name, "1.2.0", 2, :error, finished_at: ago(2 * @day))
      pinned!(name, "1.3.0", 1, :pass)
      pinned!(name, "1.3.0", 2, :error, finished_at: ago(2 * @day), revoked: true)

      assert [%{version: "1.2.0"}] = pinned_backlog(name)
    end

    test "several older versions give one row", %{name: name} do
      pinned!(name, "1.0.0", 1, :fail)
      pinned!(name, "1.0.0", 2, :pass)
      assert [%{version: "1.0.0", served: true}] = pinned_backlog(name, 3)
    end

    test "only rows of the toolchain count", %{name: name} do
      pinned!(name, "1.0.0", 1, :pass, toolchain: "1.20/29")
      assert pinned_backlog(name) == []
    end

    test "served first, then reporters, then package downloads", %{name: name} do
      [a, b, c] = ["#{name}_a", "#{name}_b", "#{name}_c"]
      pinned!(a, "1.0.0", 1, :pass)
      pinned!(b, "1.0.0", 1, :pass, reporters: 3)
      pinned!(c, "1.0.0", 1, :pass)
      pinned!(c, "1.1.0", 1, :skipped, reporters: 9)
      downloads!(a, 10)
      downloads!(c, 1_000)

      assert Enum.map(pinned_backlog([a, b, c]), &{&1.package, &1.version}) == [
               {b, "1.0.0"},
               {c, "1.0.0"},
               {a, "1.0.0"},
               {c, "1.1.0"}
             ]
    end

    test "takes at most limit rows", %{name: name} do
      for v <- ~w(1.0.0 1.1.0 1.2.0), do: pinned!(name, v, 1, :pass)
      assert length(Catalog.pinned_rebuild_backlog(@toolchain, 2, 2)) == 2
    end
  end

  defp backlog(names, builder_version \\ 2) do
    names = List.wrap(names)

    @toolchain
    |> Catalog.rebuild_backlog(builder_version, 1_000)
    |> Enum.filter(&(&1.package in names))
  end

  defp pinned_backlog(names, builder_version \\ 2) do
    names = List.wrap(names)

    @toolchain
    |> Catalog.pinned_rebuild_backlog(builder_version, 1_000)
    |> Enum.filter(&(&1.package in names))
  end

  defp row!(name, version, builder_version, status, opts \\ []) do
    variant = Keyword.get(opts, :variant, :with)
    config_variant = Keyword.get(opts, :config_variant, "default")

    row =
      ToolchainBuild
      |> Ash.Changeset.for_create(:create, %{
        package_id: package!(name).id,
        version: version,
        toolchain: Keyword.get(opts, :toolchain, @toolchain),
        builder_version: builder_version,
        variant: variant,
        config_variant: config_variant,
        status: status,
        file_manifest: if(status == :pass, do: %{"ebin" => [], "priv" => []}),
        deps_lock: Keyword.get(opts, :deps_lock, @jason),
        optional_deps: %{"added" => []},
        compile_env_rule: 1,
        compile_env: [],
        portability_rule: 2,
        judge_revision: 30,
        transient_attempts: 0,
        run_id: "tc-#{name}-#{version}-#{builder_version}-#{variant}-#{config_variant}",
        finished_at: Keyword.get(opts, :finished_at, ago(30 * @day))
      })
      |> Ash.create!(domain: Catalog)

    case Keyword.get(opts, :revoked, false) do
      false -> row
      true -> revoke!(row)
      reason -> revoke!(row, reason)
    end
  end

  defp revoke!(row, reason \\ nil) do
    Portal.Repo.query!(
      "UPDATE catalog_toolchain_builds SET revoked_at = now(), revoked_reason = $2 WHERE id = $1",
      [Ecto.UUID.dump!(row.id), reason]
    )

    row
  end

  defp delete!(row),
    do:
      Portal.Repo.query!("DELETE FROM catalog_toolchain_builds WHERE id = $1", [
        Ecto.UUID.dump!(row.id)
      ])

  defp pinned!(name, version, builder_version, status, opts \\ []) do
    pins = %{
      "hash" => "hash-#{name}-#{version}",
      "deps" => [%{"name" => "jason", "version" => "1.4.4"}]
    }

    row =
      PinnedBuild
      |> Ash.Changeset.for_create(:upsert, %{
        package_id: package!(name).id,
        version: version,
        pin_hash: pins["hash"],
        target: Keyword.get(opts, :target, "pure_elixir"),
        system_version: Keyword.get(opts, :system_version, ""),
        toolchain: Keyword.get(opts, :toolchain, @toolchain),
        builder_version: builder_version,
        config_variant: Keyword.get(opts, :config_variant, "default"),
        pins: pins,
        status: status,
        finished_at: Keyword.get(opts, :finished_at, ago(30 * @day))
      })
      |> Ash.create!(domain: Catalog)

    Portal.Repo.query!(
      """
      UPDATE catalog_pinned_builds
      SET reporters = $2,
          revoked_at = CASE WHEN $3 THEN now() END,
          unpublished_at = CASE WHEN $4 THEN now() END
      WHERE id = $1
      """,
      [
        Ecto.UUID.dump!(row.id),
        Keyword.get(opts, :reporters, 0),
        Keyword.get(opts, :revoked, false),
        Keyword.get(opts, :unpublished, false)
      ]
    )

    Ash.get!(PinnedBuild, row.id, domain: Catalog)
  end

  defp package!(name) do
    case Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog) do
      nil ->
        Package
        |> Ash.Changeset.for_create(:create, %{name: name})
        |> Ash.create!(domain: Catalog)

      package ->
        package
    end
  end

  defp downloads!(name, recent) do
    package!(name)
    |> Ash.Changeset.for_update(:update_hex_meta, %{hex_downloads_recent: recent})
    |> Ash.update!(domain: Catalog)
  end

  defp release_downloads!(name, version, downloads) do
    Portal.Catalog.ReleaseDownloads
    |> Ash.Changeset.for_create(:upsert, %{
      package: name,
      version: version,
      downloads: downloads,
      fetched_at: DateTime.utc_now()
    })
    |> Ash.create!(domain: Catalog)
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)
end
