defmodule Portal.Repo.Migrations.AddOtpCompilerRunId do
  @moduledoc """
  `otp_compiler_run_id` beside `otp_compiler` on toolchain and pinned
  builds: the run that recorded the release, as `compile_env_run_id` and
  `foreign_priv_run_id` are. A release that does not know `otp_compiler`
  re-ingests a row under its own run and leaves the column as it was; the
  manifest publishes `otp_compiler` only while this names the row's own run.
  """

  use Ecto.Migration

  # Add-only and nullable, with no index, as 20261210090000.
  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_toolchain_builds) do
      add(:otp_compiler_run_id, :text)
    end

    alter table(:catalog_pinned_builds) do
      add(:otp_compiler_run_id, :text)
    end
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    alter table(:catalog_pinned_builds) do
      remove(:otp_compiler_run_id)
    end

    alter table(:catalog_toolchain_builds) do
      remove(:otp_compiler_run_id)
    end
  end
end
