defmodule Portal.ArtifactStore.GcTest do
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog

  alias Portal.ArtifactStore.Gc
  alias Portal.Catalog.{Artifact, ArtifactMembership, Ingestion, ToolchainBuild}
  alias Portal.Precompiled.{Batch, BetaBatch, ManifestRefs, SystemAbi}
  alias Portal.Repo

  @moduletag :tmp_dir

  # `find` lists by the wall clock, so the test's times are real ones.
  defp now, do: System.os_time(:second)
  defp old, do: now() - 3 * 86_400
  defp young, do: now() - 3_600

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "store")
    File.mkdir_p!(root)
    %{root: root}
  end

  defp blob(root, bytes, mtime) do
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    path = Path.join(root, sha)
    File.write!(path, bytes)
    File.touch!(path, mtime)

    Artifact
    |> Ash.Changeset.for_create(:upsert, %{
      sha256: sha,
      byte_size: byte_size(bytes),
      disk_path: path
    })
    |> Ash.create!(domain: Portal.Catalog)

    sha
  end

  defp run(root, opts \\ []) do
    {summary, _log} =
      with_log(fn -> Gc.run(Keyword.merge([root: root, now: now(), pause_ms: 0], opts)) end)

    summary
  end

  defp row?(sha),
    do: Repo.query!("SELECT 1 FROM catalog_artifacts WHERE sha256 = $1", [sha]).num_rows == 1

  defp toolchain_build do
    {:ok, package_id} = Ingestion.ensure_package_id("gc_#{System.unique_integer([:positive])}")

    ToolchainBuild
    |> Ash.Changeset.for_create(:create, %{
      package_id: package_id,
      version: "1.0.0",
      toolchain: "1.19/28",
      builder_version: 1,
      status: :pass
    })
    |> Ash.create!(domain: Portal.Catalog)
  end

  test "an old blob nothing names goes, with its registry row", %{root: root} do
    sha = blob(root, "unreferenced", old())

    summary = run(root)

    refute File.exists?(Path.join(root, sha))
    refute row?(sha)
    assert %{scanned: 1, eligible: 1, removed: 1, bytes: 12, rows_deleted: 1} = summary
    assert File.ls!(root) == []
  end

  # The listing once came through a port, which sent every name to the job
  # process at once: millions of messages on a large store.
  test "the listing never floods the job's mailbox", %{root: root} do
    for i <- 1..2_000 do
      sha = :crypto.hash(:sha256, "flood #{i}") |> Base.encode16(case: :lower)
      path = Path.join(root, sha)
      File.write!(path, "x")
      File.touch!(path, old())
    end

    probe = fn _sha ->
      {:message_queue_len, n} = Process.info(self(), :message_queue_len)
      Process.put(:gc_max_queue, max(n, Process.get(:gc_max_queue, 0)))
    end

    assert %{scanned: 2_000, removed: 2_000} = run(root, batch_size: 10, before_rename: probe)
    assert Process.get(:gc_max_queue) < 50
    assert File.ls!(root) == []
  end

  test "a crashed run's old name list goes, a young one stays", %{root: root} do
    stale = Path.join(root, ".gc-list-0123abcd")
    fresh = Path.join(root, ".gc-list-4567ef01")
    File.write!(stale, "names")
    File.touch!(stale, old())
    File.write!(fresh, "names")

    assert %{leftovers_removed: 1} = run(root)
    assert File.ls!(root) == [".gc-list-4567ef01"]
  end

  # Its row is the bucket GC's, which deletes the object before the row.
  test "a verified row is not deleted by the local GC when its blob goes", %{root: root} do
    sha = blob(root, "verified elsewhere", old())

    Repo.query!(
      "UPDATE catalog_artifacts SET remote_verified_at = now() WHERE sha256 = $1",
      [sha]
    )

    assert %{removed: 1, rows_deleted: 0} = run(root)
    refute File.exists?(Path.join(root, sha))
    assert row?(sha)
  end

  test "a blob used within the minimum age stays", %{root: root} do
    sha = blob(root, "young", young())

    assert %{removed: 0} = run(root)
    assert File.exists?(Path.join(root, sha))
    assert row?(sha)
  end

  test "a blob a membership, a manifest ref or a system table names stays", %{root: root} do
    member = blob(root, "member", old())
    manifest = blob(root, "manifest", old())
    table = blob(root, "table", old())
    loose = blob(root, "loose", old())

    :ok = ArtifactMembership.insert_new(:toolchain_build_id, toolchain_build().id, [member])
    :ok = ManifestRefs.record(1, %{"pkg" => manifest})
    :ok = SystemAbi.store(table, "{}")

    assert %{scanned: 4, eligible: 1, removed: 1} = run(root)

    for sha <- [member, manifest, table], do: assert(File.exists?(Path.join(root, sha)))
    refute File.exists?(Path.join(root, loose))
  end

  @day 86_400

  # A manifest blob whose ref a batch last named `age` seconds ago.
  defp named_manifest(root, bytes, age) do
    sha = blob(root, bytes, old())
    :ok = ManifestRefs.record(1, %{"pkg" => sha})
    at = (now() - age) |> DateTime.from_unix!() |> DateTime.to_naive()

    Repo.query!("UPDATE precompiled_manifest_refs SET last_named_at = $2 WHERE sha256 = $1", [
      sha,
      at
    ])

    sha
  end

  defp batch_row(resource, sequence, sha),
    do: batch_row_payload(resource, sequence, %{"manifests" => %{"pkg" => sha}})

  defp batch_row_payload(resource, sequence, payload) do
    resource
    |> Ash.Changeset.for_create(:create, %{
      sequence: sequence,
      issued_at: DateTime.utc_now(),
      expires_at: DateTime.utc_now(),
      payload: JSON.encode!(payload),
      signatures: [],
      manifest_count: 1
    })
    |> Ash.create!(domain: Portal.Precompiled)
  end

  test "a manifest no batch named in the keep window goes", %{root: root} do
    sha = named_manifest(root, "stale manifest", 9 * @day)

    assert %{removed: 1} = run(root)
    refute File.exists?(Path.join(root, sha))
  end

  test "a manifest a batch named inside the keep window stays", %{root: root} do
    sha = named_manifest(root, "recent manifest", 7 * @day)

    assert %{removed: 0} = run(root)
    assert File.exists?(Path.join(root, sha))
  end

  # last_named_at is bumped at most every six hours, so the window is that much longer.
  test "the keep window allows for the lag of last_named_at", %{root: root} do
    inside = named_manifest(root, "8 days 3 hours", 8 * @day + 3 * 3_600)
    outside = named_manifest(root, "8 days 7 hours", 8 * @day + 7 * 3_600)

    assert %{removed: 1} = run(root)
    assert File.exists?(Path.join(root, inside))
    refute File.exists?(Path.join(root, outside))
  end

  test "a manifest the newest batch of a stream names stays, however old its ref",
       %{root: root} do
    official = named_manifest(root, "official", 30 * @day)
    beta = named_manifest(root, "beta", 30 * @day)
    superseded = named_manifest(root, "superseded", 30 * @day)

    batch_row(Batch, 1, superseded)
    batch_row(Batch, 2, official)
    batch_row(BetaBatch, 1, beta)

    assert %{removed: 1} = run(root)
    for sha <- [official, beta], do: assert(File.exists?(Path.join(root, sha)))
    refute File.exists?(Path.join(root, superseded))
  end

  test "a newest batch without manifests names none", %{root: root} do
    sha = named_manifest(root, "stale", 30 * @day)
    batch_row_payload(Batch, 1, %{})

    assert %{removed: 1} = run(root)
    refute File.exists?(Path.join(root, sha))
  end

  test "refuses a manifest keep window under one day", %{root: root} do
    assert_raise ArgumentError, fn -> Gc.run(root: root, manifest_keep_days: 0) end
  end

  test "symlinks and names that are not a sha are left alone", %{root: root, tmp_dir: dir} do
    target = Path.join(dir, "target")
    File.write!(target, "kept")
    link = Path.join(root, String.duplicate("c", 64))
    File.ln_s!(target, link)
    other = Path.join(root, "README")
    File.write!(other, "x")
    File.touch!(other, old())

    assert %{scanned: 0, removed: 0} = run(root)
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
    assert File.exists?(other)
    assert File.read!(target) == "kept"
  end

  test "a blob refreshed between the listing and the rename is restored", %{root: root} do
    sha = blob(root, "refreshed", old())
    hook = fn ^sha -> File.touch!(Path.join(root, sha), now()) end

    assert %{eligible: 1, removed: 0, restored: 1, rows_deleted: 0} =
             run(root, before_rename: hook)

    assert File.read!(Path.join(root, sha)) == "refreshed"
    assert row?(sha)
    assert File.ls!(root) == [sha]
  end

  test "a dry run counts what would go and changes nothing", %{root: root} do
    sha = blob(root, "dry", old())
    {:ok, before} = File.lstat(Path.join(root, sha), time: :posix)

    assert %{mode: :dry_run, eligible: 1, removed: 0, bytes: 3, rows_deleted: 0} =
             run(root, mode: :dry_run)

    assert {:ok, ^before} = File.lstat(Path.join(root, sha), time: :posix)
    assert row?(sha)
  end

  test "a spent budget stops the run before the next batch", %{root: root} do
    shas = for n <- 1..3, do: blob(root, "budget #{n}", old())

    assert %{removed: 0, stopped_by_budget: true} = run(root, budget_ms: -1)
    assert Enum.all?(shas, &File.exists?(Path.join(root, &1)))
  end

  test "batches are processed one at a time until the budget ends", %{root: root} do
    for n <- 1..3, do: blob(root, "batch #{n}", old())

    assert %{removed: 3, stopped_by_budget: false} = run(root, batch_size: 1)
  end

  test "old staging and crashed-run leftovers go; a named leftover is restored",
       %{root: root} do
    sha = String.duplicate("d", 64)
    staging = Path.join(root, ".#{sha}-#{String.duplicate("e", 32)}")
    File.write!(staging, "staging")
    File.touch!(staging, old())

    stale = Path.join(root, ".gc-#{String.duplicate("f", 64)}-0123abcd")
    File.write!(stale, "stale")
    File.touch!(stale, old())

    named = blob(root, "named leftover", old())
    :ok = ManifestRefs.record(1, %{"pkg" => named})
    held = Path.join(root, ".gc-#{named}-89abcdef")
    File.rename!(Path.join(root, named), held)

    # A leftover's ctime is when its run renamed it; one from a run still
    # going is too new to touch.
    summary = run(root, now: System.os_time(:second) + 7_200)

    refute File.exists?(staging)
    refute File.exists?(stale)
    assert File.read!(Path.join(root, named)) == "named leftover"
    assert %{leftovers_removed: 2, restored: 1} = summary
  end

  test "a leftover a run may still hold is not touched", %{root: root} do
    stale = Path.join(root, ".gc-#{String.duplicate("f", 64)}-0123abcd")
    File.write!(stale, "in flight")
    File.touch!(stale, old())

    assert %{leftovers_removed: 0} = run(root, now: System.os_time(:second))
    assert File.exists?(stale)
  end

  test "a missing store is a warning, not a crash", %{tmp_dir: dir} do
    log =
      capture_log(fn ->
        assert %{scanned: 0} = Gc.run(root: Path.join(dir, "none"), now: now())
      end)

    assert log =~ "cannot list"
  end

  test "refuses a minimum age under one day", %{root: root} do
    assert_raise ArgumentError, fn -> Gc.run(root: root, min_age_days: 0) end
  end

  describe "eviction" do
    # A builder's queues: it renders no batches, so eviction needs no serving.
    setup do
      previous = Application.get_env(:portal, Oban)
      Application.put_env(:portal, Oban, Keyword.put(previous || [], :queues, builds: 1, node: 2))
      on_exit(fn -> Application.put_env(:portal, Oban, previous) end)
    end

    defp member(root, bytes, days, verified?) do
      sha = blob(root, bytes, now() - days * @day)
      :ok = ArtifactMembership.insert_new(:toolchain_build_id, toolchain_build().id, [sha])

      if verified?,
        do:
          Repo.query!(
            "UPDATE catalog_artifacts SET remote_verified_at = now() WHERE sha256 = $1",
            [sha]
          )

      sha
    end

    test "a verified member blob unused for 15 days is evicted and its row stays",
         %{root: root} do
      sha = member(root, "fifteen days", 15, true)

      assert %{evicted: 1, evicted_bytes: 12, removed: 0, rows_deleted: 0} =
               run(root, evict: true)

      refute File.exists?(Path.join(root, sha))
      assert row?(sha)
      assert File.ls!(root) == []
    end

    test "a verified member blob unused for 13 days stays", %{root: root} do
      sha = member(root, "thirteen days", 13, true)

      assert %{evicted: 0, evicted_bytes: 0} = run(root, evict: true)
      assert File.exists?(Path.join(root, sha))
    end

    test "an unverified member blob stays however old", %{root: root} do
      sha = member(root, "unverified", 365, false)

      assert %{evicted: 0} = run(root, evict: true)
      assert File.exists?(Path.join(root, sha))
    end

    test "a manifest blob is never evicted", %{root: root} do
      bytes = "a manifest with no row"
      sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      path = Path.join(root, sha)
      File.write!(path, bytes)
      File.touch!(path, now() - 30 * @day)
      :ok = ManifestRefs.record(1, %{"pkg" => sha})

      assert %{evicted: 0, removed: 0} = run(root, evict: true)
      assert File.exists?(path)
    end

    test "eviction is off unless asked", %{root: root} do
      sha = member(root, "not asked", 15, true)

      assert %{evicted: 0} = run(root)
      assert File.exists?(Path.join(root, sha))
    end

    test "a blob refreshed between the check and the rename is restored", %{root: root} do
      sha = member(root, "refreshed", 15, true)
      hook = fn ^sha -> File.touch!(Path.join(root, sha), now()) end

      assert %{evicted: 0, restored: 1} = run(root, evict: true, before_rename: hook)
      assert File.read!(Path.join(root, sha)) == "refreshed"
      assert File.ls!(root) == [sha]
    end

    # A verify clear between the check and the unlink would leave no copy.
    test "a blob whose mark is cleared before the rename is put back", %{root: root} do
      sha = member(root, "cleared mark", 15, true)

      hook = fn ^sha ->
        Repo.query!("UPDATE catalog_artifacts SET remote_verified_at = NULL WHERE sha256 = $1", [
          sha
        ])
      end

      assert %{evicted: 0, restored: 1} = run(root, evict: true, before_rename: hook)
      assert File.read!(Path.join(root, sha)) == "cleared mark"
      assert File.ls!(root) == [sha]
    end

    test "dry_run counts evicted bytes and removes nothing", %{root: root} do
      sha = member(root, "dry eviction", 15, true)
      {:ok, before} = File.lstat(Path.join(root, sha), time: :posix)

      assert %{mode: :dry_run, evicted: 1, evicted_bytes: 12} =
               run(root, evict: true, mode: :dry_run)

      assert {:ok, ^before} = File.lstat(Path.join(root, sha), time: :posix)
      assert row?(sha)
    end

    test "a custom eviction age applies", %{root: root} do
      sha = member(root, "five days", 5, true)

      assert %{evicted: 1} = run(root, evict: true, evict_after_days: 4)
      refute File.exists?(Path.join(root, sha))
    end

    test "refuses an eviction age under one day", %{root: root} do
      assert_raise ArgumentError, fn -> Gc.run(root: root, evict: true, evict_after_days: 0) end
    end

    test "the summary line names the evictions", %{root: root} do
      member(root, "fifteen days", 15, true)

      assert Gc.summary_line(run(root, evict: true)) =~ "evicted=1 evicted_bytes=12"
    end

    # Unreadable queues could hide a node that renders batches: refuse to evict.
    for queues <- [nil, :not_a_list, [{"maintenance", 1}], [maintenance: :bad]] do
      test "queues #{inspect(queues)} block eviction on a node that does not serve",
           %{root: root} do
        Application.put_env(
          :portal,
          Oban,
          Keyword.put(Application.get_env(:portal, Oban, []), :queues, unquote(queues))
        )

        sha = member(root, "unreadable queues", 15, true)

        {summary, log} =
          with_log(fn -> Gc.run(root: root, now: now(), pause_ms: 0, evict: true) end)

        assert %{evicted: 0} = summary
        assert log =~ "eviction skipped"
        assert File.exists?(Path.join(root, sha))
      end
    end
  end
end
