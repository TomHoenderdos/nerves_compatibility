defmodule Portal.Catalog.RegistryAssessment do
  @moduledoc """
  Records a `Portal.NativeClosure` `:pure` verdict as an ordinary catalog run.

  The verdict goes through `Portal.Catalog.Ingestion` as a `result.json`-shaped
  map with one `registry_deps` system, so every reader treats it as a run.
  `native_components.compatibility_basis` tells it apart.

  A `pass` here claims less than any other: nothing was compiled. That is a
  deliberate choice; a human request for the package replaces it with a real
  build. `image_digest` is the fixed `"registry"`, which is how
  `Portal.Workers.Backfill` recognises these runs.

  A fresh record enqueues `Portal.Workers.PackageMeta` itself, because this
  path bypasses `Portal.Workers.Ingest`.
  """

  require Logger

  alias Portal.Catalog
  alias Portal.Catalog.Ingestion
  alias Portal.Workers.PackageMeta

  @image_digest "registry"

  @doc "The `image_digest` every registry-assessed run carries."
  @spec image_digest() :: String.t()
  def image_digest, do: @image_digest

  @spec record(String.t(), String.t(), String.t() | nil) ::
          {:ok, Portal.Catalog.Run.t()} | {:error, term()}
  def record(name, version, scan_request_id) do
    run_id = "registry-#{name}-#{version}"

    # Idempotent on the unique run id: a retry or second sweep returns the run on file.
    case Catalog.committed_run(run_id) do
      {:ok, %{} = run} -> {:ok, run}
      {:ok, nil} -> ingest(name, version, run_id, scan_request_id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp ingest(name, version, run_id, scan_request_id) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    result = %{
      "package" => %{
        "name" => name,
        "version" => version,
        "description" => nil,
        "native_components" => %{"compatibility_basis" => "registry_deps"}
      },
      "started_at" => now,
      "finished_at" => now,
      "systems" => %{
        "registry_deps" => %{
          "status" => "pass",
          "duration_sec" => 0.0,
          "log_tail" =>
            "Assumed compatible: no native code in the dependency closure on hex.pm. " <>
              "Nothing was compiled."
        }
      }
    }

    with {:ok, run} <-
           Ingestion.ingest(result, %{
             run_id: run_id,
             image_digest: @image_digest,
             files_dir: System.tmp_dir!(),
             scan_request_id: scan_request_id,
             package: name,
             version: version
           }) do
      enqueue_package_meta(name)
      {:ok, run}
    end
  end

  # Metadata is decoration: a failed enqueue is logged, not a failed record.
  defp enqueue_package_meta(name) do
    case Oban.insert(PackageMeta.new(%{package: name})) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("PackageMeta enqueue failed for #{name}: #{inspect(reason)}")
    end
  end
end
