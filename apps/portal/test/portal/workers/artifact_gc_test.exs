defmodule Portal.Workers.ArtifactGcTest do
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  import ExUnit.CaptureLog

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Gc
  alias Portal.Catalog.{Artifact, ArtifactMembership, Ingestion, ToolchainBuild}
  alias Portal.Repo
  alias Portal.Workers.ArtifactGc

  setup do
    previous = Application.get_env(:portal, Gc)
    on_exit(fn -> Application.put_env(:portal, Gc, previous || []) end)
  end

  test "off runs nothing" do
    Application.put_env(:portal, Gc, mode: :off)

    log = capture_log(fn -> assert {:ok, :off} = perform_job(ArtifactGc, %{}) end)

    assert log =~ "NCC_ARTIFACT_GC=off"
  end

  test "a dry run removes nothing" do
    Application.put_env(:portal, Gc, mode: :dry_run, min_age_days: 2)
    File.mkdir_p!(ArtifactStore.path())
    sha = String.duplicate("9", 64)
    path = ArtifactStore.blob_path(sha)
    File.write!(path, "old")
    File.touch!(path, System.os_time(:second) - 5 * 86_400)
    on_exit(fn -> File.rm(path) end)

    assert {:ok, %{mode: :dry_run, eligible: eligible, removed: 0}} =
             perform_job(ArtifactGc, %{})

    assert eligible >= 1
    assert File.exists?(path)
  end

  test "defaults to the web host's queue, unique per queue" do
    assert Ecto.Changeset.get_field(ArtifactGc.new(%{}), :queue) == "remote"

    {:ok, a} = Oban.insert(ArtifactGc.new(%{}, queue: "node_a"))
    {:ok, b} = Oban.insert(ArtifactGc.new(%{}, queue: "node_b"))
    {:ok, again} = Oban.insert(ArtifactGc.new(%{}, queue: "node_a"))

    refute b.conflict?
    assert again.conflict?
    assert again.id == a.id
  end

  describe "eviction" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      saved =
        for key <- [
              :artifact_store,
              Oban,
              Portal.ArtifactStore.Remote,
              :precompiled_content_origins
            ],
            do: {key, Application.fetch_env(:portal, key)}

      on_exit(fn ->
        Enum.each(saved, fn
          {key, {:ok, value}} -> Application.put_env(:portal, key, value)
          {key, :error} -> Application.delete_env(:portal, key)
        end)
      end)

      Application.put_env(:portal, :artifact_store, path: dir)
      Application.put_env(:portal, Gc, mode: :on)
      %{sha: verified_member(dir)}
    end

    # A member blob with a verified object store copy, unused for 15 days.
    defp verified_member(dir) do
      bytes = "verified member"
      sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      path = Path.join(dir, sha)
      File.write!(path, bytes)
      File.touch!(path, System.os_time(:second) - 15 * 86_400)

      Artifact
      |> Ash.Changeset.for_create(:upsert, %{sha256: sha, byte_size: 15, disk_path: path})
      |> Ash.create!(domain: Portal.Catalog)

      {:ok, package_id} = Ingestion.ensure_package_id("gc_evict")

      build =
        ToolchainBuild
        |> Ash.Changeset.for_create(:create, %{
          package_id: package_id,
          version: "1.0.0",
          toolchain: "1.19/28",
          builder_version: 1,
          status: :pass
        })
        |> Ash.create!(domain: Portal.Catalog)

      :ok = ArtifactMembership.insert_new(:toolchain_build_id, build.id, [sha])

      Repo.query!("UPDATE catalog_artifacts SET remote_verified_at = now() WHERE sha256 = $1", [
        sha
      ])

      sha
    end

    defp level(level, env \\ []),
      do: Application.put_env(:portal, Portal.ArtifactStore.Remote, [level: level] ++ env)

    defp queues(queues) do
      Application.put_env(
        :portal,
        Oban,
        Keyword.put(Application.get_env(:portal, Oban, []), :queues, queues)
      )
    end

    defp serving do
      level(:evict,
        endpoint: "http://store.example:9000",
        bucket: "bucket-placeholder",
        access_key: "access-placeholder",
        secret_key: "secret-placeholder"
      )

      Application.put_env(:portal, :precompiled_content_origins, "https://cdn.example")
    end

    test "the worker evicts only at level evict", %{sha: sha} do
      queues(builds: 1, node: 2)

      for below <- [:off, :upload, :serve] do
        level(below)
        assert {:ok, %{evicted: 0}} = perform_job(ArtifactGc, %{})
        assert ArtifactStore.local?(sha)
      end

      level(:evict)
      assert {:ok, %{evicted: 1}} = perform_job(ArtifactGc, %{})
      refute ArtifactStore.local?(sha)
    end

    test "a builder-like node at evict without an endpoint evicts", %{sha: sha} do
      queues(builds: 1, node: 2, toolchain: 1)
      level(:evict)

      assert {:ok, %{evicted: 1}} = perform_job(ArtifactGc, %{})
      refute ArtifactStore.local?(sha)
    end

    # A remembered manifest still lists the blob; with no redirect it would 404.
    test "a node that renders batches at level evict without serving evicts nothing and warns",
         %{sha: sha} do
      queues(maintenance: 1, remote: 2)
      level(:evict)

      log = capture_log(fn -> assert {:ok, %{evicted: 0}} = perform_job(ArtifactGc, %{}) end)

      assert log =~ "eviction skipped"
      assert length(String.split(log, "eviction skipped")) == 2
      assert ArtifactStore.local?(sha)
    end

    test "a node that renders batches evicts while it serves from the object store",
         %{sha: sha} do
      queues(maintenance: 1, remote: 2)
      serving()

      log = capture_log(fn -> assert {:ok, %{evicted: 1}} = perform_job(ArtifactGc, %{}) end)

      refute log =~ "eviction skipped"
      refute ArtifactStore.local?(sha)
    end
  end
end
