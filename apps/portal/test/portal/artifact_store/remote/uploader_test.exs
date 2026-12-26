defmodule Portal.ArtifactStore.Remote.UploaderTest do
  # Changes application env and the uploader's node-wide cursor.
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog
  import Portal.PrecompiledFixtures

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote.Uploader
  alias Portal.Catalog
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}

  @moduletag :tmp_dir
  @cursor {Uploader, :cursor}
  @idle {Uploader, :idle_since}

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))
    :persistent_term.erase(@cursor)
    :persistent_term.erase(@idle)

    on_exit(fn ->
      :persistent_term.erase(@cursor)
      :persistent_term.erase(@idle)

      if previous,
        do: Application.put_env(:portal, :artifact_store, previous),
        else: Application.delete_env(:portal, :artifact_store)
    end)

    test = self()
    %{s: ArtifactRemoteEnv.put(:upload), sleep: fn ms -> send(test, {:slept, ms}) end}
  end

  # A published toolchain build's one ebin blob, stored on this host.
  defp published! do
    build = ingest_toolchain_build("up_#{System.unique_integer([:positive])}", "0.1.0")
    sha = hd(build.file_manifest["ebin"])["sha256"]
    assert Catalog.published_sha256?(sha)
    assert ArtifactStore.local?(sha)
    sha
  end

  defp unpublished! do
    name = "up_nolock_#{System.unique_integer([:positive])}"
    build = ingest_toolchain_build(name, "0.1.0", deps_lock: nil)
    sha = hd(build.file_manifest["ebin"])["sha256"]
    refute Catalog.published_sha256?(sha)
    sha
  end

  defp verified?(sha), do: ArtifactStore.verified?(sha)

  defp seen?(ref, tries) do
    cond do
      :atomics.get(ref, 1) > 0 -> true
      tries == 0 -> false
      true -> Process.sleep(20) && seen?(ref, tries - 1)
    end
  end

  defp stored?(s, count, tries) do
    cond do
      length(FakeS3.objects(s)) >= count -> true
      tries == 0 -> false
      true -> Process.sleep(20) && stored?(s, count, tries - 1)
    end
  end

  defp run!(ctx, opts \\ []) do
    {summary, _log} =
      with_log(fn ->
        Uploader.run(Keyword.merge([sleep: ctx.sleep, max_rps: 400], opts))
      end)

    summary
  end

  test "uploads published local member blobs and skips unpublished and missing ones", ctx do
    uploaded = published!()
    unpublished = unpublished!()
    missing = published!()
    File.rm!(ArtifactStore.blob_path(missing))

    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    {summary, log} = with_log(fn -> Uploader.run(sleep: ctx.sleep) end)

    assert %{scanned: 3, uploaded: 1, unpublished: 1, missing_local: 1, failed: 0} = summary
    refute summary.stopped_by_budget or summary.stopped_by_store
    assert log =~ "artifact upload: "

    assert FakeS3.objects(ctx.s) == ["files/" <> uploaded]
    assert verified?(uploaded)
    refute verified?(unpublished)
    refute verified?(missing)
  end

  test "a non-member row is never a candidate", ctx do
    bytes = "no membership"
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    File.mkdir_p!(ArtifactStore.path())
    File.write!(ArtifactStore.blob_path(sha), bytes)

    Repo.query!(
      "INSERT INTO catalog_artifacts (id, sha256, byte_size, disk_path, inserted_at, updated_at) " <>
        "VALUES (gen_random_uuid(), $1, $2, $3, now(), now())",
      [sha, byte_size(bytes), ArtifactStore.blob_path(sha)]
    )

    assert %{scanned: 0, uploaded: 0} = run!(ctx)
    assert FakeS3.objects(ctx.s) == []
  end

  test "a verified row is never uploaded again", ctx do
    sha = published!()
    ArtifactRemoteEnv.mark_verified(sha)

    assert %{scanned: 0, uploaded: 0} = run!(ctx)
    assert FakeS3.put_headers(ctx.s) == []
  end

  test "a 503 once then success uploads after the Retry-After", ctx do
    sha = published!()
    FakeS3.set_fault(ctx.s, {:put, :slow_down_once, 1})

    assert %{uploaded: 1, slowed_down: 1, stopped_by_store: false} = run!(ctx)
    assert_received {:slept, 1000}
    assert verified?(sha)
  end

  test "a 503 pauses every slot, not only its own", ctx do
    for _ <- 1..6, do: published!()
    FakeS3.set_fault(ctx.s, {:put, :slow_down_once, 1})
    paused = :atomics.new(1, [])
    test = self()

    # Only the Retry-After waits are this long; pacing waits are a few ms.
    sleep = fn
      ms when ms > 500 ->
        if :atomics.add_get(paused, 1, 1) == 1 do
          Process.sleep(600)
          send(test, {:puts_in_pause, length(FakeS3.put_headers(ctx.s))})
          Process.sleep(ms - 600)
        else
          Process.sleep(ms)
        end

      ms ->
        Process.sleep(ms)
    end

    # A sibling already uploading finishes only once the 503 has arrived.
    hook = fn -> true = seen?(paused, 250) end

    assert %{uploaded: 6, slowed_down: 1} =
             run!(ctx, concurrency: 2, sleep: sleep, upload_opts: [before_head: hook])

    # The refused PUT and at most the one already in flight.
    assert_received {:puts_in_pause, puts}
    assert puts <= 2
  end

  test "three slow-downs in a row stop the run with stopped_by_store", ctx do
    [first, second] = Enum.sort([published!(), published!()])
    FakeS3.set_fault(ctx.s, {:put, :slow_down, 1})

    assert %{uploaded: 0, slowed_down: 3, stopped_by_store: true, cursor: ""} =
             run!(ctx, concurrency: 1)

    # Two sleeps between three attempts, and the second sha never tried.
    assert length(FakeS3.put_headers(ctx.s)) == 3
    refute verified?(first) or verified?(second)
  end

  test "a spent budget stops between uploads and keeps the cursor", ctx do
    [first, second, third] = Enum.sort([published!(), published!(), published!()])
    slow = [before_head: fn -> Process.sleep(600) end]

    assert %{uploaded: 1, stopped_by_budget: true, cursor: ^first} =
             run!(ctx, concurrency: 1, budget_ms: 500, upload_opts: slow)

    assert :persistent_term.get(@cursor) == first
    assert verified?(first)

    # The next run carries on after the stored cursor.
    assert %{uploaded: 2, stopped_by_budget: false, cursor: ^third} = run!(ctx)
    assert verified?(second) and verified?(third)
  end

  test "limit caps the uploads", ctx do
    for _ <- 1..3, do: published!()

    assert %{uploaded: 2} = run!(ctx, limit: 2, concurrency: 4)
    assert length(FakeS3.objects(ctx.s)) == 2
  end

  test "a slow upload holds back no sibling", ctx do
    shas = for _ <- 1..4, do: published!()
    calls = :atomics.new(1, [])
    test = self()

    # The first upload stays unfinished until all four objects are in the store.
    hook = fn ->
      if :atomics.add_get(calls, 1, 1) == 1,
        do: send(test, {:siblings_done, stored?(ctx.s, 4, 250)})
    end

    assert %{uploaded: 4} = run!(ctx, concurrency: 2, upload_opts: [before_head: hook])
    assert_received {:siblings_done, true}
    assert Enum.all?(shas, &verified?/1)
  end

  test "completed uploads are paced to two requests each at max_rps", ctx do
    for _ <- 1..4, do: published!()
    started = System.monotonic_time(:millisecond)

    # 100 ms an upload: the fourth completion is due 300 ms after the first.
    assert %{uploaded: 4} = run!(ctx, sleep: &Process.sleep/1, max_rps: 20, concurrency: 4)
    assert System.monotonic_time(:millisecond) - started >= 300
  end

  test "twenty failures in a row stop the run", ctx do
    for _ <- 1..22, do: published!()
    FakeS3.set_fault(ctx.s, {:put, :status, 500})

    assert %{uploaded: 0, failed: 20, stopped_by_store: true} = run!(ctx, concurrency: 1)
  end

  # Counts this process's queries while `fun` runs.
  defp count_queries(fun) do
    id = {__MODULE__, make_ref()}
    me = self()

    :ok =
      :telemetry.attach(
        id,
        [:portal, :repo, :query],
        fn _event, _measurements, _meta, pid -> if self() == pid, do: send(pid, {id, :query}) end,
        me
      )

    try do
      result = fun.()
      {drain(id, 0), result}
    after
      :telemetry.detach(id)
    end
  end

  defp drain(id, n) do
    receive do
      {^id, :query} -> drain(id, n + 1)
    after
      0 -> n
    end
  end

  test "a candidate with no local copy costs no publication query", ctx do
    for _ <- 1..3, do: File.rm!(ArtifactStore.blob_path(published!()))

    # The candidates query alone.
    assert {1, %{scanned: 3, missing_local: 3}} = count_queries(fn -> run!(ctx) end)
  end

  test "after a full pass with nothing to upload, the next ticks are skipped", ctx do
    pending = unpublished!()

    assert %{scanned: 1, unpublished: 1, skipped_idle: false} = run!(ctx)
    assert {0, %{scanned: 0, skipped_idle: true}} = count_queries(fn -> run!(ctx) end)

    # A dry run and a run told not to skip always walk.
    assert %{scanned: 1, skipped_idle: false} = run!(ctx, dry_run: true)
    assert %{scanned: 1, skipped_idle: false} = run!(ctx, skip_idle: false)

    # The skip lasts under an hour.
    :persistent_term.put(@idle, System.monotonic_time(:millisecond) - :timer.hours(1))
    assert %{scanned: 1, skipped_idle: false} = run!(ctx)
    refute verified?(pending)
  end

  test "a pass that uploads, fails or stops early is no reason to skip", ctx do
    published!()
    assert %{uploaded: 1} = run!(ctx)
    assert :persistent_term.get(@idle, nil) == nil

    [_first, _second] = [published!(), published!()]
    slow = [before_head: fn -> Process.sleep(600) end]

    assert %{stopped_by_budget: true} =
             run!(ctx, concurrency: 1, budget_ms: 500, upload_opts: slow)

    assert :persistent_term.get(@idle, nil) == nil

    FakeS3.set_fault(ctx.s, {:put, :status, 500})
    published!()
    assert %{failed: failed} = run!(ctx)
    assert failed > 0
    assert :persistent_term.get(@idle, nil) == nil
  end

  test "dry_run counts candidates and uploads nothing", ctx do
    a = published!()
    b = published!()

    assert %{scanned: 2, uploaded: 0} = run!(ctx, dry_run: true)
    assert FakeS3.requests(ctx.s) == []
    refute verified?(a) or verified?(b)
    assert :persistent_term.get(@cursor, nil) == nil
  end
end
