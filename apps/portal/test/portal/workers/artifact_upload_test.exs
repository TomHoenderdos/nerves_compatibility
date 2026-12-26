defmodule Portal.Workers.ArtifactUploadTest do
  # Changes application env and holds a Postgres advisory lock.
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog
  import Portal.PrecompiledFixtures

  alias Portal.ArtifactStore.Remote.Uploader
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}
  alias Portal.Workers.ArtifactUpload

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))
    :persistent_term.erase({Uploader, :cursor})

    on_exit(fn ->
      :persistent_term.erase({Uploader, :cursor})

      if previous,
        do: Application.put_env(:portal, :artifact_store, previous),
        else: Application.delete_env(:portal, :artifact_store)
    end)

    :ok
  end

  defp perform(args \\ %{}), do: ArtifactUpload.perform(%Oban.Job{args: args})

  test "off when the level is off or the endpoint is unset" do
    s = ArtifactRemoteEnv.put(:off)
    assert {:ok, :off} = perform()

    Application.put_env(
      :portal,
      Portal.ArtifactStore.Remote,
      s |> FakeS3.artifact_env(:upload) |> Keyword.delete(:endpoint)
    )

    assert {:ok, :off} = perform()
    assert FakeS3.requests(s) == []
  end

  test "busy when another run holds the lock" do
    ArtifactRemoteEnv.put(:upload)
    test = self()

    holder =
      spawn_link(fn ->
        {:ok, conn} = Postgrex.start_link(session_config())
        Postgrex.query!(conn, "SELECT pg_advisory_lock($1)", [7_431_002_917])
        send(test, :locked)

        receive do
          :release -> Postgrex.query!(conn, "SELECT pg_advisory_unlock($1)", [7_431_002_917])
        end

        send(test, :released)
      end)

    assert_receive :locked, 5_000
    assert {:ok, :busy} = perform()

    send(holder, :release)
    assert_receive :released, 5_000
  end

  # A spent budget stops before the first chunk, so the args reach the run.
  # No upload here: under the lock this process holds the sandbox connection,
  # which the upload tasks would wait on.
  test "runs the uploader with the args' budget" do
    s = ArtifactRemoteEnv.put(:upload)
    ingest_toolchain_build("au_#{System.unique_integer([:positive])}", "0.1.0")

    {result, _log} = with_log(fn -> perform(%{"budget_ms" => 0, "limit" => 5}) end)

    assert {:ok, %{uploaded: 0, stopped_by_budget: true}} = result
    assert FakeS3.requests(s) == []
  end

  # A second database session, outside the test's sandbox.
  defp session_config do
    Repo.config()
    |> Keyword.take([:hostname, :port, :username, :password, :database])
    |> Keyword.put(:pool_size, 1)
  end
end
