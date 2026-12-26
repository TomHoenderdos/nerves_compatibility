defmodule Portal.ArtifactStore.Remote.GcTest do
  # Changes application env and holds a Postgres advisory lock.
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog
  import Portal.PrecompiledFixtures

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Gc
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}
  alias Portal.Workers.ArtifactBucketGc

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))
    File.mkdir_p!(Path.join(dir, "store"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:portal, :artifact_store, previous),
        else: Application.delete_env(:portal, :artifact_store)
    end)

    test = self()
    %{s: ArtifactRemoteEnv.put(:upload), sleep: fn ms -> send(test, {:slept, ms}) end}
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # A verified row with its object and no membership, last updated `age_s` ago;
  # `local: true` keeps the blob on this host too.
  defp verified!(s, bytes, opts \\ []) do
    sha = sha(bytes)
    age_s = Keyword.get(opts, :age_s, 3 * 86_400)
    if opts[:local], do: File.write!(ArtifactStore.blob_path(sha), bytes)

    Repo.query!(
      "INSERT INTO catalog_artifacts (id, sha256, byte_size, disk_path, inserted_at, updated_at, " <>
        "remote_verified_at) VALUES (gen_random_uuid(), $1, $2, $3, now(), " <>
        "now() - make_interval(secs => $4), now())",
      [sha, byte_size(bytes), ArtifactStore.blob_path(sha), age_s]
    )

    ArtifactRemoteEnv.put_blob(s, bytes)
  end

  defp row(sha) do
    case Repo.query!("SELECT remote_verified_at FROM catalog_artifacts WHERE sha256 = $1", [sha]) do
      %{rows: [[at]]} -> {:row, at}
      %{rows: []} -> :none
    end
  end

  defp object?(s, sha), do: match?({:ok, _}, FakeS3.get_object(s, "files/" <> sha))

  defp gc!(ctx, opts \\ []) do
    {result, _log} =
      with_log(fn ->
        Remote.with_writer_lock(fn ->
          Gc.run(Keyword.merge([sleep: ctx.sleep, max_rps: 400], opts))
        end)
      end)

    {:ok, summary} = result
    summary
  end

  test "a verified blob with no membership and an old row is cleared, then deleted, then its row goes",
       %{s: s} = ctx do
    sha = verified!(s, "unreferenced")
    test = self()
    FakeS3.on_delete(s, fn key -> send(test, {:deleting, key, row(sha)}) end)

    assert %{scanned: 1, cleared: 1, deleted: 1, delete_failed: 0, rows_deleted: 1} = gc!(ctx)

    # The DELETE saw the ledger already cleared.
    key = "files/" <> sha
    assert_received {:deleting, ^key, {:row, nil}}
    refute object?(s, sha)
    assert row(sha) == :none
  end

  test "a cleared blob still on this host keeps its row for the local GC", %{s: s} = ctx do
    sha = verified!(s, "still local", local: true)

    assert %{cleared: 1, deleted: 1, rows_deleted: 0} = gc!(ctx)
    refute object?(s, sha)
    assert row(sha) == {:row, nil}
  end

  test "a blob with a membership stays", %{s: s} = ctx do
    build = ingest_toolchain_build("bgc_#{System.unique_integer([:positive])}", "0.1.0")
    sha = hd(build.file_manifest["ebin"])["sha256"]
    ArtifactRemoteEnv.mark_verified(sha)

    Repo.query!(
      "UPDATE catalog_artifacts SET updated_at = now() - interval '30 days' WHERE sha256 = $1",
      [sha]
    )

    FakeS3.put_object(s, "files/" <> sha, "member bytes")

    assert %{scanned: 1, cleared: 0, deleted: 0} = gc!(ctx)
    assert object?(s, sha)
    assert {:row, %NaiveDateTime{}} = row(sha)
  end

  test "a row updated within min_age_days stays", %{s: s} = ctx do
    sha = verified!(s, "recent", age_s: 3_600)

    assert %{scanned: 1, cleared: 0} = gc!(ctx, min_age_days: 2)
    assert object?(s, sha)
    assert {:row, %NaiveDateTime{}} = row(sha)
  end

  test "a failed DELETE leaves the row cleared and counts delete_failed", %{s: s} = ctx do
    sha = verified!(s, "store refuses")
    FakeS3.set_fault(s, {:delete, :status, 500})

    assert %{cleared: 1, deleted: 0, delete_failed: 1, rows_deleted: 0} = gc!(ctx)
    assert object?(s, sha)
    assert row(sha) == {:row, nil}
  end

  test "three slow-downs in a row stop the run with the rest cleared", %{s: s} = ctx do
    a = verified!(s, "slow a")
    b = verified!(s, "slow b")
    FakeS3.set_fault(s, {:delete, :status, 503})

    assert %{cleared: 2, deleted: 0, delete_failed: 2, stopped_by_store: true} = gc!(ctx)
    assert_received {:slept, 1000}
    assert_received {:slept, 1000}
    assert object?(s, a) and object?(s, b)
    assert row(a) == {:row, nil} and row(b) == {:row, nil}
  end

  test "dry_run clears and deletes nothing", %{s: s} = ctx do
    sha = verified!(s, "dry")

    {summary, _log} = with_log(fn -> Gc.run(mode: :dry_run, sleep: ctx.sleep) end)

    assert %{mode: :dry_run, scanned: 1, cleared: 1, deleted: 0, rows_deleted: 0} = summary
    assert object?(s, sha)
    assert {:row, %NaiveDateTime{}} = row(sha)
    refute Enum.any?(FakeS3.requests(s), &match?({"DELETE", _, _}, &1))
  end

  test "a run that deletes refuses to start outside the writer lock or inside a transaction" do
    assert_raise ArgumentError, ~r/with_writer_lock/, fn -> Gc.run() end
    assert_raise ArgumentError, ~r/with_writer_lock/, fn -> Gc.sweep_orphans() end

    assert {:ok, _} =
             Remote.with_writer_lock(fn ->
               Repo.transaction(fn ->
                 assert_raise ArgumentError, ~r/transaction/, fn -> Gc.run() end
               end)
             end)
  end

  test "sweep_orphans deletes an old key with no verified row and keeps a verified one and a fresh one",
       %{s: s} = ctx do
    old = DateTime.add(DateTime.utc_now(), -2 * 86_400)
    orphan = sha("orphan")
    fresh = sha("fresh")
    FakeS3.put_object(s, "files/" <> orphan, "orphan", %{}, last_modified: old)
    FakeS3.put_object(s, "files/" <> fresh, "fresh")
    FakeS3.put_object(s, "files/not-a-sha", "other", %{}, last_modified: old)
    kept = verified!(s, "verified")
    FakeS3.put_object(s, "files/" <> kept, "verified", %{}, last_modified: old)

    {result, _log} =
      with_log(fn ->
        Remote.with_writer_lock(fn ->
          Gc.sweep_orphans(sleep: ctx.sleep, max_rps: 400, max_keys: 2)
        end)
      end)

    assert {:ok, %{listed: 4, deleted: 1, failed: 0, stopped_by_budget: false}} = result
    refute object?(s, orphan)
    assert object?(s, fresh) and object?(s, kept)
    assert {:ok, _} = FakeS3.get_object(s, "files/not-a-sha")
  end

  test "restore_missing brings back verified blobs with no local copy and skips local ones",
       %{s: s} = ctx do
    missing = verified!(s, "evicted")
    local = verified!(s, "kept here", local: true)
    refute ArtifactStore.local?(missing)

    {summary, _log} = with_log(fn -> Remote.restore_missing(sleep: ctx.sleep, max_rps: 400) end)

    assert %{scanned: 2, restored: 1, failed: 0, stopped_by_budget: false} = summary
    assert File.read!(ArtifactStore.blob_path(missing)) == "evicted"
    assert ArtifactStore.local?(local)
    assert {:row, %NaiveDateTime{}} = row(missing)
  end

  test "restore_missing waits out two slow-downs and stops at the third", %{s: s} = ctx do
    verified!(s, "slow restore")
    FakeS3.set_fault(s, {:get, :status, 503})

    {summary, _log} = with_log(fn -> Remote.restore_missing(sleep: ctx.sleep, max_rps: 400) end)

    assert %{restored: 0, failed: 1, stopped_by_store: true} = summary
    assert_received {:slept, 1000}
    assert_received {:slept, 1000}
    refute_received {:slept, 1000}
  end

  describe "the worker" do
    test "is off while the store is off" do
      ArtifactRemoteEnv.put(:off)
      assert {:ok, :off} = ArtifactBucketGc.perform(%Oban.Job{})
    end

    test "the bucket GC snoozes while another run holds the lock" do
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
      assert {:snooze, 600} = ArtifactBucketGc.perform(%Oban.Job{})

      send(holder, :release)
      assert_receive :released, 5_000
    end

    test "runs a pass under the lock", %{s: s} do
      sha = verified!(s, "worker pass")

      {result, _log} = with_log(fn -> ArtifactBucketGc.perform(%Oban.Job{}) end)

      assert {:ok, %{mode: :on, deleted: 1}} = result
      refute object?(s, sha)
    end
  end

  # A second database session, outside the test's sandbox.
  defp session_config do
    Repo.config()
    |> Keyword.take([:hostname, :port, :username, :password, :database])
    |> Keyword.put(:pool_size, 1)
  end
end
