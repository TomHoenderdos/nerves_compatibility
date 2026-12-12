defmodule Portal.Pins.Served do
  @moduledoc """
  Which pinned builds (`Portal.Catalog.PinnedBuild`) a manifest lists
  (lock-driven builds spec, section 3).

  A pinned build is served when it passed, is neither revoked (every
  revocation lever, `Portal.Catalog.revoke_run/1` included) nor withdrawn
  (`unpublished_at`), is the default config variant of a target this release
  builds (`Portal.Workers.PinnedBuild.targets/0`), was built locally or by a
  builder that is enrolled and publishing, and is not withheld
  (`Portal.Precompiled.Withheld`, on its own `deps_lock`, as any build). The
  files route, the package list and the batch fingerprints apply the same
  predicate in SQL (`Portal.Catalog`'s `@served_pinned_clause`).

  A manifest lists at most 8 closures per (package, version, target,
  system version) and side of the OTP compiler floor, most distinct
  reporters first, then the latest first build (`cap/1`); the rest stay
  stored and unlisted. A client takes only builds of its own side, so the
  builds of one side never push those of another out: after a
  `builder_version` bump the frozen pre-fix builds stay listed beside the
  new ones. A closure built at two builder versions on one side takes one
  place and ranks at its first build, so a rebuild never pushes a newer
  closure out; the manifest lists the newest of its builds this host can
  list.

  A firmware one (phase 2) is served at its own target and release only:
  `Portal.Catalog` renders it without the facts that let a client take a
  build on another release of the system.
  """

  require Ash.Query

  alias Portal.Catalog.{ArtifactMembership, PinnedBuild}
  alias Portal.Precompiled.Withheld

  @cap 8

  @doc "The most pinned closures one (package, version, target, system version) lists."
  @spec cap() :: pos_integer()
  def cap, do: @cap

  @doc "The served pinned builds of a package, by id and name, capped (`cap/1`)."
  @spec served(Ecto.UUID.t(), String.t(), [String.t()]) :: [PinnedBuild.t()]
  def served(package_id, package_name, withheld \\ Withheld.packages()) do
    targets = Portal.Workers.PinnedBuild.targets()

    PinnedBuild
    |> Ash.Query.filter(
      package_id == ^package_id and status == :pass and is_nil(revoked_at) and
        is_nil(unpublished_at) and config_variant == "default" and target in ^targets
    )
    |> Ash.read!(domain: Portal.Catalog)
    |> Enum.reject(&withheld?(&1, package_name, withheld))
    |> reject_plugin_withheld()
    |> only_publishing()
    |> cap(first_builds(package_id))
  end

  # The first verdict of each closure over every builder version, revoked,
  # withdrawn and withheld rows too: retiring a v1 twin must not let its
  # rebuild rank as new. An `error` is no verdict (the feed builds its set
  # again on demand), so it gives no time.
  @first_builds_sql """
  SELECT version, target, system_version, toolchain, pin_hash, min(finished_at)
  FROM catalog_pinned_builds
  WHERE package_id = $1 AND status <> 'error' AND config_variant = 'default'
  GROUP BY version, target, system_version, toolchain, pin_hash
  """

  defp first_builds(package_id) do
    %{rows: rows} = Portal.Repo.query!(@first_builds_sql, [Ecto.UUID.dump!(package_id)])

    Map.new(rows, fn [version, target, system_version, toolchain, pin_hash, at] ->
      {{version, target, system_version, toolchain, pin_hash}, unix(at)}
    end)
  end

  defp unix(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> unix()
  defp unix(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp unix(nil), do: -1

  # A build whose run ran a watched rebar3 plugin release
  # (`Portal.Precompiled.PluginWatch`).
  defp reject_plugin_withheld(builds) do
    withheld = Portal.Precompiled.PluginWatch.withheld_runs(Enum.map(builds, & &1.run_id))
    Enum.reject(builds, &MapSet.member?(withheld, &1.run_id))
  end

  defp only_publishing(builds) do
    if Enum.all?(builds, &is_nil(&1.builder_id)) do
      builds
    else
      builders = publishing_builders()
      Enum.filter(builds, &publishing?(&1, builders))
    end
  end

  @doc """
  At most `cap/0` closures per (version, target, system version) and side
  of the OTP compiler floor (`side/1`). A closure is one toolchain and pin
  hash on a side; all its builder versions take one place and stay in the
  list, so the manifest picks among those this host can list. Most distinct
  reporters first, then the latest first build of the closure across
  builder versions (`first`, by closure, else over `builds`), then by run
  id, so the pick and the manifest's bytes do not depend on read order.
  """
  @spec cap([PinnedBuild.t()], map()) :: [PinnedBuild.t()]
  def cap(builds, first \\ %{}) do
    first = Map.merge(first_built(builds), first)

    builds
    |> Enum.group_by(
      &{&1.version, &1.target, &1.system_version, &1.toolchain, &1.pin_hash, side(&1)}
    )
    |> Enum.group_by(fn {{version, target, sv, _toolchain, _hash, side}, _rows} ->
      {version, target, sv, side}
    end)
    |> Enum.flat_map(fn {_key, closures} ->
      closures
      |> Enum.sort_by(fn {_closure, rows} -> rank(rows, first) end, :desc)
      |> Enum.take(@cap)
      |> Enum.flat_map(fn {_closure, rows} -> rows end)
    end)
  end

  # A rebuild ranks at its closure's first build, so it never pushes a newer
  # demand-built closure out of the cap.
  defp first_built(builds) do
    builds
    |> Enum.group_by(&closure/1)
    |> Map.new(fn {key, rows} ->
      times = for %{finished_at: %DateTime{} = at} <- rows, do: unix(at)
      {key, Enum.min(times, fn -> -1 end)}
    end)
  end

  defp rank([row | _] = rows, first) do
    reporters = rows |> Enum.map(&(&1.reporters || 0)) |> Enum.max()

    {reporters, Map.fetch!(first, closure(row)),
     rows |> Enum.map(&(&1.run_id || "")) |> Enum.max()}
  end

  defp closure(row),
    do: {row.version, row.target, row.system_version, row.toolchain, row.pin_hash}

  # The side of the floor its own run's compiler is on, as
  # `Portal.Catalog.ToolchainBuild.EarlierBuilds.side/1`: a compiler another
  # run recorded says nothing of this build, so it counts as unknown.
  defp side(%{otp_compiler_run_id: run, run_id: run} = build) when is_binary(run),
    do: Portal.Precompiled.OtpFloors.side(build.otp_compiler, build.otp)

  defp side(build), do: Portal.Precompiled.OtpFloors.side(nil, build.otp)

  defp withheld?(build, package_name, withheld) do
    Withheld.withheld?(package_name, build.deps_lock, withheld, %{
      compile_env_rule: build.compile_env_rule,
      compile_env: build.compile_env,
      run_id: build.run_id,
      compile_env_run_id: build.run_id,
      foreign_priv: build.foreign_priv,
      foreign_priv_run_id: build.foreign_priv_run_id
    })
  end

  defp publishing?(%{builder_id: nil}, _builders), do: true
  defp publishing?(%{builder_id: id}, builders), do: MapSet.member?(builders, id)

  defp publishing_builders do
    %{rows: rows} =
      Portal.Repo.query!(
        "SELECT id FROM builders WHERE publishing AND status = 'enrolled'",
        []
      )

    MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  @doc "The stored file shas of each pinned build, by build id."
  @spec membership_shas([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => MapSet.t()}
  def membership_shas([]), do: %{}

  def membership_shas(ids) do
    ArtifactMembership
    |> Ash.Query.filter(pinned_build_id in ^ids)
    |> Ash.Query.select([:pinned_build_id, :sha256])
    |> Ash.read!(domain: Portal.Catalog)
    |> Enum.group_by(& &1.pinned_build_id, & &1.sha256)
    |> Map.new(fn {id, shas} -> {id, MapSet.new(shas)} end)
  end
end
