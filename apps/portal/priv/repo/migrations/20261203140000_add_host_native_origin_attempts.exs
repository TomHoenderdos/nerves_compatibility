defmodule Portal.Repo.Migrations.AddHostNativeOriginAttempts do
  @moduledoc """
  B1 origin re-check, every attempt recorded (`Portal.HostNative.OriginCheck`):
  `origin_attempted_at` and `origin_outcome` (`ok`, `missing`, `empty`,
  `sha256 <hex>`, `error: ...`) of the last fetch, and `origin_failed_at`, the
  first of the failed checks in a row, which a second failed check at least
  an hour later turns into a revocation.
  """

  use Ecto.Migration

  # Add-only and nullable, with no index, as the columns before them.
  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_host_native_builds) do
      add(:origin_attempted_at, :utc_datetime_usec)
      add(:origin_outcome, :text)
      add(:origin_failed_at, :utc_datetime_usec)
    end
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_host_native_builds) do
      remove(:origin_failed_at)
      remove(:origin_outcome)
      remove(:origin_attempted_at)
    end
  end
end
