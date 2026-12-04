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
    :ok
  end

  test "runs on the maintenance queue" do
    assert PrecompiledBatch.__opts__()[:queue] == :maintenance
  end

  test "perform signs a batch" do
    ingest_with_artifact()
    assert :ok = perform_job(PrecompiledBatch, %{})
    assert Batches.latest().sequence == 1
  end

  test "perform without a key cancels instead of raising" do
    Portal.PrecompiledTrust.key_paths!([])
    assert {:cancel, :no_signing_key} = perform_job(PrecompiledBatch, %{})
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

    assert {:error, :signing_key_unreadable} = result
    assert Batches.latest() == nil
    assert log =~ "[error]"
    assert log =~ missing
  end
end
