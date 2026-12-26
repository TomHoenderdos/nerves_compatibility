defmodule Portal.ArtifactStore.RemoteTest do
  # Changes application env and holds a Postgres advisory lock.
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}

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

    s = ArtifactRemoteEnv.put(:upload)
    {:ok, cfg} = Config.config()
    %{s: s, cfg: cfg, dir: dir}
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  # A stored blob with its catalog row, not yet verified.
  defp blob!(bytes) do
    sha = sha(bytes)
    File.write!(ArtifactStore.blob_path(sha), bytes)

    Repo.query!(
      "INSERT INTO catalog_artifacts (id, sha256, byte_size, disk_path, inserted_at, updated_at) " <>
        "VALUES (gen_random_uuid(), $1, $2, $3, now(), now())",
      [sha, byte_size(bytes), ArtifactStore.blob_path(sha)]
    )

    sha
  end

  defp verified_at(sha) do
    %{rows: [[at]]} =
      Repo.query!("SELECT remote_verified_at FROM catalog_artifacts WHERE sha256 = $1", [sha])

    at
  end

  test "upload PUTs files/<sha> with checksum, sha meta and octet-stream, then marks verified",
       %{s: s, cfg: cfg} do
    sha = blob!("blob-bytes")

    assert Remote.key(sha) == "files/" <> sha
    assert :ok = Remote.upload(cfg, sha)

    assert {:ok, %{body: "blob-bytes", meta: %{"x-amz-meta-sha256" => ^sha}}} =
             FakeS3.get_object(s, "files/" <> sha)

    [headers] = FakeS3.put_headers(s)
    assert headers["content-type"] == "application/octet-stream"

    assert headers["x-amz-checksum-sha256"] ==
             Base.encode64(:crypto.hash(:sha256, "blob-bytes"))

    assert %NaiveDateTime{} = verified_at(sha)
  end

  test "clear_verified counts each clear that cleared a mark, in the ledger" do
    verified = blob!("cleared-once")
    ArtifactRemoteEnv.mark_verified(verified)
    pending = blob!("never-verified")
    before = Remote.ledger_clears()

    assert Remote.clear_verified([pending]) == []
    assert Remote.ledger_clears() == before

    assert Remote.clear_verified([verified, pending]) == [verified]
    assert Remote.ledger_clears() == before + 1

    assert Remote.clear_verified([verified]) == []
    assert Remote.ledger_clears() == before + 1
  end

  test "a store that drops the meta header leaves the row unverified", %{s: s, cfg: cfg} do
    sha = blob!("dropped-meta")
    FakeS3.set_fault(s, {:put, :drop_meta})

    assert {:error, :verify_failed} = Remote.upload(cfg, sha)
    assert verified_at(sha) == nil
  end

  test "a HEAD that reports another size leaves the row unverified", %{s: s, cfg: cfg} do
    sha = blob!("the full bytes")

    before_head = fn ->
      FakeS3.put_object(s, "files/" <> sha, "short", %{"x-amz-meta-sha256" => sha})
    end

    assert {:error, :verify_failed} = Remote.upload(cfg, sha, before_head: before_head)
    assert verified_at(sha) == nil
  end

  test "a HEAD that finds nothing is asked five times, 250 ms apart", %{s: s, cfg: cfg} do
    sha = blob!("late")
    FakeS3.set_fault(s, {:head, :status, 404})
    test = self()
    sleep = fn ms -> send(test, {:slept, ms}) end

    assert {:error, :verify_failed} = Remote.upload(cfg, sha, sleep: sleep)
    assert Enum.count(FakeS3.requests(s), &(inspect(&1) =~ "HEAD")) == 5
    for _ <- 1..4, do: assert_received({:slept, 250})
    refute_received {:slept, _}
  end

  test "a 503 surfaces as slow_down and marks nothing", %{s: s, cfg: cfg} do
    sha = blob!("slow")
    FakeS3.set_fault(s, {:put, :slow_down, 2})

    assert {:error, {:slow_down, 2000}} = Remote.upload(cfg, sha)
    assert verified_at(sha) == nil
    assert FakeS3.objects(s) == []
  end

  test "fetch writes the bytes and checks the sha; a truncated body is sha_mismatch and leaves no file",
       %{s: s, dir: dir} do
    bytes = "fetched bytes, long enough to halve"
    sha = sha(bytes)
    FakeS3.put_object(s, "files/" <> sha, bytes, %{"x-amz-meta-sha256" => sha})
    dest = Path.join(dir, "fetched")

    assert {:ok, size} = Remote.fetch(sha, dest, max_bytes: 1_000)
    assert size == byte_size(bytes)
    assert File.read!(dest) == bytes

    File.rm!(dest)
    FakeS3.set_fault(s, {:get, :truncate})
    assert {:error, :sha_mismatch} = Remote.fetch(sha, dest, max_bytes: 1_000)
    refute File.exists?(dest)

    FakeS3.set_fault(s, nil)
    assert {:error, :not_found} = Remote.fetch(sha("absent"), dest, [])
    refute File.exists?(dest)
  end

  test "with_writer_lock returns :busy while another process holds it" do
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
    assert :busy = Remote.with_writer_lock(fn -> :ran end)

    send(holder, :release)
    assert_receive :released, 5_000
    assert {:ok, :ran} = Remote.with_writer_lock(fn -> :ran end)
  end

  # Not a pool checkout, whose deadline would drop the lock mid-run, and a
  # holder that dies frees it.
  test "with_writer_lock holds the lock on its own connection, which a crash frees" do
    %{rows: [[repo_pid]]} = Repo.query!("SELECT pg_backend_pid()")

    assert {:ok, holders} = Remote.with_writer_lock(fn -> lock_holders() end)
    assert [holder] = holders
    refute holder == repo_pid
    assert lock_holders() == []

    capture_log(fn ->
      {pid, ref} =
        spawn_monitor(fn -> Remote.with_writer_lock(fn -> raise "run crashed" end) end)

      assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{}, _}}, 5_000
    end)

    assert eventually(fn -> lock_holders() == [] end)
    assert {:ok, :ran} = Remote.with_writer_lock(fn -> :ran end)
  end

  # A reconnected session would no longer hold the lock, so a second run
  # could take it while this one carries on.
  test "a dropped lock session stops the run instead of reconnecting without the lock" do
    test = self()

    capture_log(fn ->
      {pid, ref} =
        spawn_monitor(fn ->
          Remote.with_writer_lock(fn ->
            send(test, {:holding, lock_holders()})
            Process.sleep(:infinity)
          end)
        end)

      assert_receive {:holding, [backend]}, 5_000
      Repo.query!("SELECT pg_terminate_backend($1)", [backend])

      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
      refute reason == :normal
    end)

    assert eventually(fn -> lock_holders() == [] end)
  end

  # A refused connection (a server at its connection limit) is busy, not a
  # crash, and leaves the caller as it was.
  test "a lock connection that fails to connect is busy" do
    log =
      capture_log(fn ->
        assert :busy =
                 Remote.with_writer_lock(fn -> :ran end,
                   connection: [hostname: "127.0.0.1", port: 1, socket_dir: nil, socket: nil]
                 )
      end)

    assert log =~ "writer lock unreachable"
    assert Process.info(self(), :trap_exit) == {:trap_exit, false}
    refute_received {:EXIT, _, _}
    assert {:ok, :ran} = Remote.with_writer_lock(fn -> :ran end)
  end

  defp lock_holders do
    key = Remote.writer_lock()

    %{rows: rows} =
      Repo.query!(
        "SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND granted " <>
          "AND classid = $1 AND objid = $2 AND objsubid = 1",
        [Bitwise.bsr(key, 32), Bitwise.band(key, 0xFFFF_FFFF)]
      )

    List.flatten(rows)
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  test "pace sleeps the remainder of the request budget" do
    test = self()
    sleep = fn ms -> send(test, {:slept, ms}) end

    assert :ok = Remote.pace(System.monotonic_time(:millisecond), 100, 100, sleep)
    assert_received {:slept, ms}
    assert ms in 995..1000

    # A run already past its budget does not sleep.
    assert :ok = Remote.pace(System.monotonic_time(:millisecond) - 5_000, 2, 100, sleep)
    refute_received {:slept, _}
  end

  describe "log_unserved_evictions" do
    setup do
      previous = Application.get_env(:portal, Oban)
      on_exit(fn -> Application.put_env(:portal, Oban, previous) end)
    end

    defp queues(queues),
      do:
        Application.put_env(
          :portal,
          Oban,
          Keyword.put(Application.get_env(:portal, Oban, []), :queues, queues)
        )

    # A verified blob whose local copy is gone, as eviction leaves it.
    defp evicted!(bytes) do
      sha = blob!(bytes)
      ArtifactRemoteEnv.mark_verified(sha)
      File.rm!(ArtifactStore.blob_path(sha))
      sha
    end

    test "errors on a batch-rendering node that does not serve while verified blobs are evicted" do
      queues(maintenance: 1)
      evicted!("evicted-unserved")

      log = capture_log(fn -> assert Config.log_unserved_evictions() == :ok end)
      assert log =~ "[error]"
      assert log =~ "no local copy"
      assert log =~ "restore_missing"
    end

    test "is quiet while the node serves from the object store" do
      queues(maintenance: 1)
      ArtifactRemoteEnv.put(:serve)
      evicted!("evicted-served")

      assert capture_log(fn -> Config.log_unserved_evictions() end) == ""
    end

    test "is quiet on a node that renders no batches" do
      queues(builds: 1, node: 2)
      evicted!("evicted-builder")

      assert capture_log(fn -> Config.log_unserved_evictions() end) == ""
    end

    test "is quiet when every verified blob is local" do
      queues(maintenance: 1)
      ArtifactRemoteEnv.mark_verified(blob!("verified-local"))

      assert capture_log(fn -> Config.log_unserved_evictions() end) == ""
    end
  end

  # A second database session, outside the test's sandbox.
  defp session_config do
    Repo.config()
    |> Keyword.take([:hostname, :port, :username, :password, :database])
    |> Keyword.put(:pool_size, 1)
  end
end
