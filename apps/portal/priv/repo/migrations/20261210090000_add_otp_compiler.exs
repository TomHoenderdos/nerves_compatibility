defmodule Portal.Repo.Migrations.AddOtpCompiler do
  @moduledoc """
  `otp_compiler` on toolchain and pinned builds: the full OTP release whose
  compiler built the files (the worker's `toolchain.otp_full`, `28.5.0.10`),
  published as a manifest build's `otp_compiler`. The client takes a build
  only on the user's own side of every compiler boundary of its major
  (`Portal.Precompiled.OtpFloors`, the OTP security release of 2026-12-09),
  and a build without it misses everywhere such a boundary exists: a row
  from before this column has none until it is backfilled from its image
  (`Portal.Precompiled.OtpCompilerBackfill`) or rebuilt. A firmware or full-run result needs no column: its run's
  `toolchain` map carries the value.
  """

  use Ecto.Migration

  # Add-only and nullable, with no index: the release still running during
  # the deploy window never writes the column. A bounded lock wait fails the
  # migration, and the deploy, loudly. SET LOCAL lasts for the migration's own
  # transaction only, so it must keep its DDL transaction.
  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_toolchain_builds) do
      add(:otp_compiler, :text)
    end

    alter table(:catalog_pinned_builds) do
      add(:otp_compiler, :text)
    end
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_pinned_builds) do
      remove(:otp_compiler)
    end

    alter table(:catalog_toolchain_builds) do
      remove(:otp_compiler)
    end
  end
end
