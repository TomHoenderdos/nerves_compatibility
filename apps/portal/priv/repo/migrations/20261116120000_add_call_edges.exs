defmodule Portal.Repo.Migrations.AddCallEdges do
  @moduledoc """
  Compile-time call edges (spec #108): a toolchain build's `call_edges`
  (`NccWorker.Portability`), and the `publish_call_edges` setting
  (`Portal.Settings`) under which a build that passed only because the edges
  scoped a closure dependency's taint is published, under
  `builds_with_edges`. Off by default.
  """

  use Ecto.Migration

  # Add-only and nullable (the setting with a constant default), so the
  # release still running during the deploy window keeps inserting rows and
  # upserting settings without the columns. A bounded lock wait fails the
  # migration, and the deploy, loudly rather than queueing every writer.
  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_toolchain_builds) do
      add(:call_edges, :map)
    end

    alter table(:settings) do
      add(:publish_call_edges, :boolean, null: false, default: false)
    end
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:settings) do
      remove(:publish_call_edges)
    end

    alter table(:catalog_toolchain_builds) do
      remove(:call_edges)
    end
  end
end
