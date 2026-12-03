defmodule Portal.Repo.Migrations.AddHostNativeExactOrigin do
  @moduledoc """
  B1, exact-origin host-native builds: `catalog_host_native_builds` gains
  `system_architecture` (the builder VM's raw one), `selection` (the one
  upstream archive the NIF downloader selected, `Compatibility.NifSelection`)
  and `origin_checked_at` (when `Portal.Workers.HostNativeOriginCheck` last
  fetched that archive again and found it unchanged).
  """

  use Ecto.Migration

  # Add-only and nullable, with no index: the release still running during
  # the deploy window never writes the columns, and a row without
  # `selection` is simply not served by the new one. A bounded lock wait
  # fails the migration, and the deploy, loudly. SET LOCAL lasts for the
  # migration's own transaction only, so it must keep its DDL transaction.
  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_host_native_builds) do
      add(:system_architecture, :text)
      add(:selection, :map)
      add(:origin_checked_at, :utc_datetime_usec)
    end
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_host_native_builds) do
      remove(:origin_checked_at)
      remove(:selection)
      remove(:system_architecture)
    end
  end
end
