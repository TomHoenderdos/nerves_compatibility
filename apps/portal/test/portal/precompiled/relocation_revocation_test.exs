defmodule Portal.Precompiled.RelocationRevocationTest do
  use Portal.DataCase, async: false

  alias Portal.Catalog
  alias Portal.Precompiled.RelocationRevocation

  import Portal.PrecompiledFixtures, only: [ingest_toolchain_build: 3]

  defp record(name), do: Portal.Test.RelocationFixtures.record(name)

  setup do
    {:ok, _} = Portal.Settings.save(%{relocated_enabled: true})
    a = "rel_a_#{System.unique_integer([:positive])}"
    b = "rel_b_#{System.unique_integer([:positive])}"
    ra = ingest_toolchain_build(a, "1.0.0", compile_env_rule: 1, relocation: record(a))
    rb = ingest_toolchain_build(b, "1.0.0", compile_env_rule: 1, relocation: record(b))
    plain = ingest_toolchain_build("jason", "1.4.4", compile_env_rule: 1)
    %{a: a, b: b, ra: ra, rb: rb, plain: plain}
  end

  defp listed?(name) do
    name
    |> Catalog.precompiled_manifest()
    |> Portal.ManifestView.entries("1.0.0", kind: :relocated)
    |> Enum.any?()
  end

  test "a dry run is the default, counts, and writes nothing", %{a: a, b: b} do
    assert {:dry_run, rows} = RelocationRevocation.revoke(package: a)
    assert [%{package: ^a, version: "1.0.0"}] = rows
    assert {:dry_run, all} = RelocationRevocation.revoke()

    assert Enum.map(all, & &1.package) |> Enum.filter(&(&1 in [a, b])) |> Enum.sort() ==
             Enum.sort([a, b])

    assert listed?(a)
  end

  # The umbrella re-review's Q1: a dependent that passed because a
  # dependency was held is gated as a relocated build, so the same lever
  # takes it back.
  test "a dependent's relocated pass is selected and revoked too", _ctx do
    d = "rel_dep_#{System.unique_integer([:positive])}"

    ingest_toolchain_build(d, "1.0.0",
      compile_env_rule: 1,
      relocation: Portal.Test.RelocationFixtures.dependent_record()
    )

    assert listed?(d)
    assert {:dry_run, [%{package: ^d}]} = RelocationRevocation.revoke(package: d)

    assert {:revoked, 1, [%{package: ^d}], _at} =
             RelocationRevocation.revoke(package: d, dry_run: false)

    refute listed?(d)
  end

  test "an act needs a filter", _ctx do
    assert {:error, :filter_required} = RelocationRevocation.revoke(dry_run: false)
  end

  test "revoking a package takes its relocated builds out; undo puts them back", %{
    a: a,
    b: b,
    plain: plain
  } do
    assert {:revoked, 1, [%{package: ^a}], at} =
             RelocationRevocation.revoke(package: a, dry_run: false)

    refute listed?(a)
    assert listed?(b)

    assert Ash.get!(Portal.Catalog.ToolchainBuild, plain.id, domain: Portal.Catalog).revoked_at ==
             nil

    assert RelocationRevocation.undo(at) == 1
    assert listed?(a)
  end

  test "everything revokes every relocated build and no other", %{a: a, b: b, plain: plain} do
    assert {:revoked, n, _rows, _at} =
             RelocationRevocation.revoke(everything: true, dry_run: false)

    assert n >= 2
    refute listed?(a)
    refute listed?(b)

    assert Ash.get!(Portal.Catalog.ToolchainBuild, plain.id, domain: Portal.Catalog).revoked_at ==
             nil
  end

  # The umbrella review's S1: a row whose own build is plain and whose
  # earlier build (another lock) is relocated is selected too; revoking the
  # row hides its earlier builds.
  test "a relocated earlier build is selected and revoked with its row", %{a: a} do
    lock = %{"decimal" => %{"version" => "2.1.2", "checksum" => "def"}}

    _plain =
      ingest_toolchain_build(a, "1.0.0",
        compile_env_rule: 1,
        deps_lock: lock,
        finished_at: "2026-10-25T10:00:00Z"
      )

    assert listed?(a)
    assert {:dry_run, [%{package: ^a}]} = RelocationRevocation.revoke(package: a)
    assert {:revoked, 1, _, _} = RelocationRevocation.revoke(package: a, dry_run: false)
    refute listed?(a)
  end

  # S18 re-review 2, S1: the act reads its rows, then writes them. A row an
  # S18 ingest un-revokes in between (a recorded rebuild) is revoked all the
  # same, and a row another writer revoked in between is neither changed nor
  # listed: the act lists exactly what it wrote.
  test "a row un-revoked between the read and the write is revoked, and the act lists what it wrote",
       %{a: a, b: b, ra: ra, rb: rb} do
    Portal.PrecompiledFixtures.probe_revoke!(ra.id)
    assert {:dry_run, rows} = RelocationRevocation.revoke(everything: true)
    rows = Enum.filter(rows, &(&1.package in [a, b]))
    assert length(rows) == 2

    Portal.Repo.query!(
      "UPDATE catalog_toolchain_builds SET revoked_at = NULL, revoked_reason = NULL WHERE id = $1",
      [Ecto.UUID.dump!(ra.id)]
    )

    Portal.Repo.query!(
      "UPDATE catalog_toolchain_builds SET revoked_at = now(), revoked_reason = 'leaked secret' WHERE id = $1",
      [Ecto.UUID.dump!(rb.id)]
    )

    at = DateTime.utc_now()
    assert [%{package: ^a}] = RelocationRevocation.take(rows, at)
    assert stamp(ra) == {at, RelocationRevocation.reason()}
    assert elem(stamp(rb), 1) == "leaked secret"
    assert RelocationRevocation.take(rows, DateTime.utc_now()) == []
  end

  defp stamp(row) do
    row = Ash.get!(Portal.Catalog.ToolchainBuild, row.id, domain: Portal.Catalog)
    {row.revoked_at, row.revoked_reason}
  end

  # S18 re-review N1: a row the probe revocation took first, which a
  # recorded rebuild un-revokes, carries this lever's reason once the lever
  # matches it, so the rebuild leaves it revoked.
  test "a row the probe revocation took is restamped and stays revoked after a recorded rebuild",
       %{a: a, b: b, ra: ra, rb: rb} do
    cutover = Portal.Catalog.ToolchainBuild.probe_revocation_cutover()
    Portal.PrecompiledFixtures.probe_revoke!(ra.id)

    assert {:dry_run, rows} = RelocationRevocation.revoke(everything: true)
    listed = rows |> Enum.filter(&(&1.package in [a, b])) |> Map.new(&{&1.package, &1.restamp})
    assert listed == %{a => true, b => false}

    assert {:revoked, _n, acted, at} =
             RelocationRevocation.revoke(everything: true, dry_run: false)

    assert Enum.find(acted, &(&1.package == a)).restamp
    assert stamp(ra) == {cutover, RelocationRevocation.reason()}
    assert stamp(rb) == {at, RelocationRevocation.reason()}
    assert {:dry_run, []} = RelocationRevocation.revoke(package: a)

    # An undo puts back the fresh revocation and never a restamp.
    assert RelocationRevocation.undo(cutover) == 0
    assert RelocationRevocation.undo(at) >= 1
    assert stamp(rb) == {nil, nil}
    assert stamp(ra) == {cutover, RelocationRevocation.reason()}

    Portal.PrecompiledFixtures.probe_inputs_rebuild!(a, "1.0.0",
      compile_env_rule: 1,
      relocation: record(a)
    )

    assert stamp(ra) == {cutover, RelocationRevocation.reason()}
    refute listed?(a)
  end
end
