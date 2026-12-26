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

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))
    :persistent_term.erase(@cursor)

    on_exit(fn ->
      :persistent_term.erase(@cursor)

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

  test "three slow-downs in a row stop the run with stopped_by_store", ctx do
    [first, second] = Enum.sort([published!(), published!()])
    FakeS3.set_fault(ctx.s, {:put, :slow_down, 1})

    assert %{uploaded: 0, slowed_down: 3, stopped_by_store: true, cursor: ""} =
             run!(ctx, concurrency: 1)

    # Two sleeps between three attempts, and the second sha never tried.
    assert length(FakeS3.put_headers(ctx.s)) == 3
    refute verified?(first) or verified?(second)
  end

  test "a spent budget stops between chunks and keeps the cursor", ctx do
    [first, second, third] = Enum.sort([published!(), published!(), published!()])
    slow = [before_head: fn -> Process.sleep(60) end]

    assert %{uploaded: 1, stopped_by_budget: true, cursor: ^first} =
             run!(ctx, concurrency: 1, budget_ms: 30, upload_opts: slow)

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

  test "dry_run counts candidates and uploads nothing", ctx do
    a = published!()
    b = published!()

    assert %{scanned: 2, uploaded: 0} = run!(ctx, dry_run: true)
    assert FakeS3.requests(ctx.s) == []
    refute verified?(a) or verified?(b)
    assert :persistent_term.get(@cursor, nil) == nil
  end
end
