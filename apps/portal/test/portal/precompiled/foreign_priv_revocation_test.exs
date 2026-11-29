defmodule Portal.Precompiled.ForeignPrivRevocationTest do
  use Portal.DataCase, async: false

  alias Portal.Catalog
  alias Portal.Precompiled.ForeignPrivRevocation, as: R
  alias Portal.Test.ForeignPrivFixtures, as: F

  setup do
    {:ok, _} = Portal.Settings.save(%{foreign_priv_enabled: true})
    {:ok, writer} = F.ingest!()
    %{writer: writer, sha: hd(writer.foreign_priv)["sha256"]}
  end

  test "a dry run counts and writes nothing", %{sha: sha} do
    assert {:dry_run,
            [
              %{
                package: "kino_vega_lite",
                version: "0.1.13",
                rule: "kino_js_v1",
                table: "catalog_toolchain_builds",
                config_variant: "default"
              }
            ]} = R.revoke(rule: "kino_js_v1")

    assert Catalog.published_sha256?(sha)
  end

  test "acting needs a filter; it revokes, unserves and is undone by its timestamp", %{sha: sha} do
    assert {:error, :filter_required} = R.revoke(dry_run: false)
    js_sha = Compatibility.ForeignPriv.rule("kino_js_v1").js_sha256
    assert {:revoked, 1, [_], at} = R.revoke(js_sha256: js_sha, dry_run: false)
    refute Catalog.published_sha256?(sha)

    refute get_in(Catalog.precompiled_manifest_v2("kino_vega_lite") || %{}, [
             "versions",
             "0.1.13",
             "foreign_priv"
           ])

    assert R.undo(at) == 1
    assert Catalog.published_sha256?(sha)
  end

  test "package and version filters, and everything" do
    assert {:dry_run, []} = R.revoke(package: "kino_db")
    assert {:dry_run, [_]} = R.revoke(package: "kino_vega_lite", version: "0.1.13")
    assert {:dry_run, [_]} = R.revoke(everything: true)
  end

  test "a foreign build's sibling is revoked with it, and a stale mark is no candidate" do
    {sibling, beams} = F.sibling()
    result = Map.put(F.writer_result(), "deterministic_build", sibling)
    {:ok, row} = Catalog.Ingestion.ingest_toolchain(result, F.ingest_opts(F.files_dir!(beams)))
    {:ok, _} = Portal.Settings.save(%{deterministic_builds_enabled: true})

    assert {:dry_run, rows} = R.revoke(package: "kino_vega_lite")
    tables = rows |> Enum.map(& &1.table) |> Enum.sort()
    assert tables == ["catalog_deterministic_builds", "catalog_toolchain_builds"]

    [%{"sha256" => sibling_sha} | _] = F.entries("otp29")
    assert Catalog.published_sha256?(sibling_sha)
    assert {:revoked, 2, _, at} = R.revoke(package: "kino_vega_lite", dry_run: false)
    refute Catalog.published_sha256?(sibling_sha)
    assert R.undo(at) == 2

    Portal.Repo.query!(
      "UPDATE catalog_toolchain_builds SET run_id = 'old-release-run' WHERE id = $1",
      [Ecto.UUID.dump!(row.id)]
    )

    assert {:dry_run, [%{table: "catalog_deterministic_builds"}]} = R.revoke(everything: true)
  end

  # S18 re-review N1: a row the probe revocation took first, which a
  # recorded rebuild un-revokes, carries this lever's reason once the lever
  # matches it, so the rebuild leaves it revoked.
  test "a row the probe revocation took is restamped and stays revoked after a recorded rebuild",
       %{writer: writer, sha: sha} do
    cutover = Portal.Catalog.ToolchainBuild.probe_revocation_cutover()
    Portal.PrecompiledFixtures.probe_revoke!(writer.id)
    writer_id = writer.id

    assert {:dry_run, [%{id: ^writer_id, restamp: true, table: "catalog_toolchain_builds"}]} =
             R.revoke(rule: "kino_js_v1")

    assert {:revoked, 1, [%{id: ^writer_id, restamp: true}], at} =
             R.revoke(rule: "kino_js_v1", dry_run: false)

    assert stamp(writer_id) == {cutover, R.reason()}
    assert {:dry_run, []} = R.revoke(rule: "kino_js_v1")

    # An undo never puts a restamp back.
    assert R.undo(at) == 0
    assert R.undo(cutover) == 0
    assert stamp(writer_id) == {cutover, R.reason()}

    assert {:ok, _} = F.ingest!(%{"compile_observations" => %{"probe_inputs" => []}})
    assert stamp(writer_id) == {cutover, R.reason()}
    refute Catalog.published_sha256?(sha)
  end

  test "a fresh revocation and a restamp in one act are listed apart", %{writer: writer} do
    {:ok, pinned} = F.ingest_pinned!()
    Portal.PrecompiledFixtures.probe_revoke!(writer.id)

    assert {:dry_run, rows} = R.revoke(package: "kino_vega_lite")

    assert rows |> Enum.map(&{&1.table, &1.restamp}) |> Enum.sort() ==
             [{"catalog_pinned_builds", false}, {"catalog_toolchain_builds", true}]

    assert {:revoked, 2, _rows, at} = R.revoke(package: "kino_vega_lite", dry_run: false)
    assert R.undo(at) == 1
    assert Ash.get!(Portal.Catalog.PinnedBuild, pinned.id, domain: Catalog).revoked_at == nil

    assert stamp(writer.id) ==
             {Portal.Catalog.ToolchainBuild.probe_revocation_cutover(), R.reason()}
  end

  # S18 re-review 2, S1: the act reads its rows, then writes them. A row an
  # S18 ingest un-revokes in between (a recorded rebuild) is revoked all the
  # same, and a row another writer revoked in between is neither changed nor
  # listed: the act lists exactly what it wrote.
  test "a row un-revoked between the read and the write is revoked, and the act lists what it wrote",
       %{writer: writer} do
    {:ok, pinned} = F.ingest_pinned!()
    Portal.PrecompiledFixtures.probe_revoke!(writer.id)
    writer_id = writer.id
    assert {:dry_run, rows} = R.revoke(package: "kino_vega_lite")
    assert length(rows) == 2

    # Meanwhile: the ingest un-revokes the toolchain row; another writer
    # revokes the pinned one.
    Portal.Repo.query!(
      "UPDATE catalog_toolchain_builds SET revoked_at = NULL, revoked_reason = NULL WHERE id = $1",
      [Ecto.UUID.dump!(writer_id)]
    )

    Portal.Repo.query!(
      "UPDATE catalog_pinned_builds SET revoked_at = now(), revoked_reason = 'leaked secret' WHERE id = $1",
      [Ecto.UUID.dump!(pinned.id)]
    )

    at = DateTime.utc_now()
    assert [%{id: ^writer_id}] = R.take(rows, at)
    assert stamp(writer_id) == {at, R.reason()}

    assert Ash.get!(Portal.Catalog.PinnedBuild, pinned.id, domain: Catalog).revoked_reason ==
             "leaked secret"

    # Written once: a second write of the same listing changes nothing.
    assert R.take(rows, DateTime.utc_now()) == []
  end

  defp stamp(id) do
    %{rows: [[at, reason]]} =
      Portal.Repo.query!(
        "SELECT revoked_at, revoked_reason FROM catalog_toolchain_builds WHERE id = $1",
        [Ecto.UUID.dump!(id)]
      )

    {at && DateTime.from_naive!(at, "Etc/UTC"), reason}
  end
end
