defmodule Portal.Repo.Migrations.AddCatalogRunsArgusOkIndex do
  @moduledoc """
  A partial, covering index over the runs whose argus analysis finished `ok`,
  for `Portal.Catalog`'s latest-argus-run subquery (`triage_counts/0`, the
  triage list and its staleness checks).

  Without it that subquery filters every `catalog_runs` row on
  `argus->>'status'`, which detoasts each run's argus document: on
  2026-12-04 production read 13,468 buffers for a 2,521-page heap, took
  0.9 s warm and 17 s cold, and made `/admin` slow to load. The index holds
  only the ~7,800 `ok` runs and every column the subquery reads, so Postgres
  answers it with an index-only scan and never touches `argus`.

  Its predicate is the query's own expression, so the planner can prove the
  match; change one only together with the other.

  Non-unique and built `CONCURRENTLY`, so the release still serving keeps
  reading and ingesting while it builds.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create_if_not_exists(
      index(:catalog_runs, [:package_id],
        name: "catalog_runs_argus_ok_index",
        include: [:id, :version_tested, :finished_at, :inserted_at],
        where: "(argus->>'status') = 'ok'",
        concurrently: true
      )
    )
  end

  def down do
    drop_if_exists(
      index(:catalog_runs, [:package_id], name: "catalog_runs_argus_ok_index", concurrently: true)
    )
  end
end
