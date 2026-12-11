defmodule Mix.Tasks.Portal.OtpCompilerBackfill do
  @shortdoc "Fill otp_compiler on rows made before it was recorded, by image digest"
  @moduledoc """
  `mix portal.otp_compiler_backfill FILE... [--apply --rollback PATH] [--batch N]`: the mappings in the
  FILEs (JSON, image digest to full OTP release, as
  `ops/otp-compiler-digests.sh` prints it, or an image-history table)
  merged, planned, or written with `--apply`
  (`Portal.Precompiled.OtpCompilerBackfill.run/2`). Idempotent. On a release,
  call `run/2` over rpc instead.
  """
  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, files, _} =
      OptionParser.parse(args, strict: [apply: :boolean, rollback: :string, batch: :integer])

    case files do
      [_ | _] ->
        Mix.Task.run("app.start")

        case Portal.Precompiled.OtpCompilerBackfill.run(files,
               apply: opts[:apply] == true,
               rollback: opts[:rollback],
               batch: opts[:batch] || 500
             ) do
          {:ok, _counts} -> :ok
          {:error, reason} -> Mix.raise(reason)
        end

      _ ->
        Mix.raise(
          "usage: mix portal.otp_compiler_backfill FILE... [--apply --rollback PATH] [--batch N]"
        )
    end
  end
end
