defmodule Portal.ArtifactStore.Remote.VerifyTest do
  # Changes application env.
  use Portal.DataCase, async: false

  import ExUnit.CaptureLog
  import Portal.PrecompiledFixtures

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote.Verify
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}
  alias Portal.Workers.ArtifactRemoteVerify

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:portal, :artifact_store, previous),
        else: Application.delete_env(:portal, :artifact_store)
    end)

    %{s: ArtifactRemoteEnv.put(:upload)}
  end

  # Publishes toolchain builds and returns their member shas.
  defp published!(count) do
    for _ <- 1..count,
        do: ingest_toolchain_build("vf_#{System.unique_integer([:positive])}", "0.1.0")

    %{rows: rows} = Repo.query!("SELECT DISTINCT sha256 FROM catalog_artifact_memberships")
    List.flatten(rows)
  end

  # The object and the ledger entry a verified upload leaves.
  defp uploaded!(s, sha) do
    FakeS3.put_object(s, "files/" <> sha, File.read!(ArtifactStore.blob_path(sha)))
    ArtifactRemoteEnv.mark_verified(sha)
    sha
  end

  defp run!(opts \\ []) do
    {report, _log} = with_log(fn -> Verify.run(Keyword.merge([sample_pct: 100.0], opts)) end)
    report
  end

  defp object_gets(s) do
    for {"GET", path, _} <- FakeS3.requests(s), String.contains?(path, "/files/"), do: path
  end

  defp staging_files do
    Enum.filter(File.ls!(ArtifactStore.path()), &String.starts_with?(&1, "."))
  end

  test "counts members, verified rows and listed objects", %{s: s} do
    [first, second | _] = shas = published!(2)
    Enum.each([first, second], &uploaded!(s, &1))
    FakeS3.put_object(s, "files/stray", "12345")
    FakeS3.put_object(s, "elsewhere/x", "1")

    bytes = Enum.sum_by([first, second], &File.stat!(ArtifactStore.blob_path(&1)).size) + 5
    members = length(shas)

    assert %{
             member_shas: ^members,
             verified: 2,
             listed_objects: 3,
             listed_bytes: ^bytes,
             list_truncated: false,
             stopped_by_budget: false
           } = run!(sample_pct: 0.0)
  end

  test "a sampled object whose bytes differ clears its row and is reported", %{s: s} do
    [good, bad | _] = published!(2)
    Enum.each([good, bad], &uploaded!(s, &1))
    FakeS3.put_object(s, "files/" <> bad, "not those bytes")

    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    {report, log} = with_log(fn -> Verify.run(sample_pct: 100.0) end)

    assert %{sampled: 2, sample_ok: 1, sample_bad: [^bad]} = report
    assert log =~ "artifact remote verify: "
    refute ArtifactStore.verified?(bad)
    assert ArtifactStore.verified?(good)
    assert ("files/" <> bad) in FakeS3.objects(s)
    refute Enum.any?(FakeS3.requests(s), &(elem(&1, 0) in ["PUT", "DELETE"]))
    assert staging_files() == []
  end

  test "a missing object and a wrong recorded size are bad", %{s: s} do
    [gone, short | _] = published!(2)
    Enum.each([gone, short], &uploaded!(s, &1))
    FakeS3.delete_object(s, "files/" <> gone)

    Repo.query!("UPDATE catalog_artifacts SET byte_size = byte_size + 1 WHERE sha256 = $1", [
      short
    ])

    report = run!()

    assert Enum.sort(report.sample_bad) == Enum.sort([gone, short])
    refute ArtifactStore.verified?(gone)
    refute ArtifactStore.verified?(short)
    assert staging_files() == []
  end

  test "a store error leaves the row verified", %{s: s} do
    [sha | _] = published!(1)
    uploaded!(s, sha)
    FakeS3.set_fault(s, {:get, :status, 500})

    assert %{sampled: 1, sample_ok: 0, sample_bad: []} = run!()
    assert ArtifactStore.verified?(sha)
    assert staging_files() == []
  end

  test "a clean sample reports zero bad and leaves no staging file", %{s: s} do
    [first, second | _] = published!(2)
    Enum.each([first, second], &uploaded!(s, &1))

    assert %{sampled: 2, sample_ok: 2, sample_bad: []} = run!()
    assert staging_files() == []
  end

  test "sample_pct 100 with max_sample 2 fetches two", %{s: s} do
    shas = published!(3)
    Enum.each(shas, &uploaded!(s, &1))

    assert %{sampled: 2, sample_ok: 2} = run!(max_sample: 2)
    assert length(object_gets(s)) == 2
  end

  test "a spent budget fetches nothing", %{s: s} do
    [sha | _] = published!(1)
    uploaded!(s, sha)

    assert %{sampled: 0, stopped_by_budget: true} = run!(budget_ms: 0)
    assert object_gets(s) == []
  end

  test "the worker runs the report, and is off when the node does not upload", %{s: s} do
    [sha | _] = published!(1)
    uploaded!(s, sha)

    {result, _log} =
      with_log(fn ->
        ArtifactRemoteVerify.perform(%Oban.Job{args: %{"sample_pct" => 100, "max_sample" => 5}})
      end)

    assert {:ok, %{sampled: 1, sample_ok: 1}} = result

    ArtifactRemoteEnv.put(:off)
    assert {:ok, :off} = ArtifactRemoteVerify.perform(%Oban.Job{args: %{}})
    assert ArtifactRemoteVerify.__opts__()[:queue] == :artifact_remote
  end

  test "only valid args become run options" do
    assert ArtifactRemoteVerify.opts(%{"sample_pct" => 5, "max_sample" => 0}) ==
             [sample_pct: 5, max_sample: 0]

    assert ArtifactRemoteVerify.opts(%{"sample_pct" => 101, "max_sample" => -1}) == []
    assert ArtifactRemoteVerify.opts(%{"sample_pct" => "1", "max_sample" => 1.5}) == []
  end
end
