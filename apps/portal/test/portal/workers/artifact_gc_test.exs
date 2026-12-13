defmodule Portal.Workers.ArtifactGcTest do
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  import ExUnit.CaptureLog

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Gc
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
end
