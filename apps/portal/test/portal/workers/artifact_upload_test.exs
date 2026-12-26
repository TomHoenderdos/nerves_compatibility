defmodule Portal.Workers.ArtifactUploadTest do
  # Changes application env and holds a Postgres advisory lock.
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog
  import Portal.PrecompiledFixtures

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Uploader
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}
  alias Portal.Workers.ArtifactUpload

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))
    :persistent_term.erase({Uploader, :cursor})
    :persistent_term.erase({Uploader, :idle_since})

    on_exit(fn ->
      :persistent_term.erase({Uploader, :cursor})
      :persistent_term.erase({Uploader, :idle_since})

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
        Postgrex.query!(conn, "SELECT pg_advisory_lock($1)", [Remote.writer_lock()])
        send(test, :locked)

        receive do
          :release ->
            Postgrex.query!(conn, "SELECT pg_advisory_unlock($1)", [Remote.writer_lock()])
        end

        send(test, :released)
      end)

    assert_receive :locked, 5_000
    assert {:ok, :busy} = perform()

    send(holder, :release)
    assert_receive :released, 5_000
  end

  test "runs the uploader under the lock with the args' limit" do
    s = ArtifactRemoteEnv.put(:upload)
    shas = for _ <- 1..2, do: published!()

    {result, _log} =
      with_log(fn -> perform(%{"limit" => 1, "max_rps" => 400, "budget_ms" => 60_000}) end)

    assert {:ok, %{uploaded: 1, stopped_by_budget: false, stopped_by_store: false}} = result
    assert [uploaded] = Enum.filter(shas, &ArtifactStore.verified?/1)
    assert FakeS3.objects(s) == ["files/" <> uploaded]
  end

  test "a job with args runs while the uploader skips idle ticks" do
    ArtifactRemoteEnv.put(:upload)
    :persistent_term.put({Uploader, :idle_since}, System.monotonic_time(:millisecond))
    published!()

    {tick, _log} = with_log(fn -> perform() end)
    assert {:ok, %{skipped_idle: true}} = tick

    {by_hand, _log} = with_log(fn -> perform(%{"max_rps" => 400}) end)
    assert {:ok, %{uploaded: 1, skipped_idle: false}} = by_hand
  end

  test "a spent budget from the args uploads nothing" do
    s = ArtifactRemoteEnv.put(:upload)
    published!()

    {result, _log} = with_log(fn -> perform(%{"budget_ms" => 0}) end)

    assert {:ok, %{uploaded: 0, stopped_by_budget: true}} = result
    assert FakeS3.requests(s) == []
  end

  test "concurrency from the args is passed on, 1..32" do
    assert ArtifactUpload.opts(%{"concurrency" => 1}) == [concurrency: 1]
    assert ArtifactUpload.opts(%{"concurrency" => 32}) == [concurrency: 32]

    for bad <- [0, 33, "8", nil] do
      assert ArtifactUpload.opts(%{"concurrency" => bad}) == []
    end
  end

  test "valid args become run options; others are ignored" do
    assert ArtifactUpload.opts(%{"budget_ms" => 0, "max_rps" => 7, "limit" => 3}) ==
             [budget_ms: 0, max_rps: 7, limit: 3]

    assert ArtifactUpload.opts(%{"budget_ms" => "60", "max_rps" => 0, "limit" => -1}) == []
    assert ArtifactUpload.opts(%{"max_rps" => 401}) == []
  end

  defp published! do
    build = ingest_toolchain_build("au_#{System.unique_integer([:positive])}", "0.1.0")
    hd(build.file_manifest["ebin"])["sha256"]
  end

  # A second database session, outside the test's sandbox.
  defp session_config do
    Repo.config()
    |> Keyword.take([:hostname, :port, :username, :password, :database])
    |> Keyword.put(:pool_size, 1)
  end
end
