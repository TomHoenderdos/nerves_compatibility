defmodule Portal.Workers.PrecompiledBatchTest do
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo
  @moduletag :tmp_dir
  import Portal.PrecompiledFixtures
  import ExUnit.CaptureLog, only: [with_log: 1]
  alias Portal.Precompiled.Batches
  alias Portal.Workers.PrecompiledBatch

  setup %{tmp_dir: dir} do
    Portal.PrecompiledTrust.signing_key!(dir)
    Portal.Precompiled.Signer.reset_node_state()
    :ok
  end

  test "runs on the maintenance queue" do
    assert PrecompiledBatch.__opts__()[:queue] == :maintenance
  end

  test "its timeout holds a full render and a KMS signature at its slowest" do
    full_render = :timer.minutes(40)

    assert PrecompiledBatch.timeout(%Oban.Job{}) >
             full_render + 2 * Portal.Precompiled.Signer.Kms.worst_case_ms()
  end

  test "a signer refusal errors, so Oban retries, and stores nothing" do
    stranger = Portal.Precompiled.Keys.generate()
    path = Path.join(System.tmp_dir!(), "stranger-#{System.unique_integer([:positive])}.key")
    Portal.Precompiled.Keys.write!(path, stranger)
    on_exit(fn -> File.rm(path) end)
    Portal.PrecompiledTrust.key_paths!([path])
    assert {:error, {:refused, _}} = perform_job(PrecompiledBatch, %{})
    assert Batches.latest() == nil
  end

  test "perform signs a batch" do
    ingest_with_artifact()
    assert :ok = perform_job(PrecompiledBatch, %{})
    assert Batches.latest().sequence == 1
  end

  test "perform without a signer cancels instead of raising" do
    Portal.PrecompiledTrust.key_paths!([])
    assert {:cancel, :no_signer} = perform_job(PrecompiledBatch, %{})
    assert Batches.latest() == nil
  end

  test "perform with a configured but unreadable key errors loudly instead of cancelling" do
    missing =
      Path.join(System.tmp_dir!(), "missing-signing-key-#{System.unique_integer([:positive])}")

    Portal.PrecompiledTrust.key_paths!([missing])

    {result, log} =
      with_log(fn ->
        perform_job(PrecompiledBatch, %{})
      end)

    assert {:error, {:refused, _}} = result
    assert Batches.latest() == nil
    assert log =~ "[error]"
    assert log =~ missing
  end
end
