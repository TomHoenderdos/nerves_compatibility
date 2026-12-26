defmodule Portal.ArtifactStoreTest do
  # Changes application env.
  use Portal.DataCase, async: false

  alias Portal.ArtifactStore
  alias Portal.Catalog.Artifact
  alias Portal.Test.{ArtifactRemoteEnv, QueryLog}

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:portal, :artifact_store, previous),
        else: Application.delete_env(:portal, :artifact_store)
    end)

    %{dir: dir}
  end

  @moduletag :tmp_dir

  test "stores a regular content-addressed blob", %{dir: dir} do
    source = Path.join(dir, "blob")
    File.write!(source, "blob")
    sha = :crypto.hash(:sha256, "blob") |> Base.encode16(case: :lower)
    assert {:ok, %{disk_path: dest}} = ArtifactStore.put(sha, source)
    assert File.read!(dest) == "blob"
  end

  test "rejects path components before touching either file", %{dir: dir} do
    source = Path.join(dir, "source")
    File.write!(source, "keep")

    for sha <- ["../outside", "/tmp/outside", ".", "..", "", String.duplicate("g", 64)] do
      assert {:error, :invalid_sha256} = ArtifactStore.put(sha, source)
    end

    assert File.read!(source) == "keep"
  end

  test "rejects symlinks in worker output", %{dir: dir} do
    source = Path.join(dir, "source")
    target = Path.join(dir, "target")
    File.write!(target, "keep")
    File.ln_s!(target, source)
    assert {:error, :invalid_source} = ArtifactStore.put(String.duplicate("a", 64), source)
    assert File.read!(target) == "keep"
  end

  test "rejects bytes that do not match their digest without publishing them", %{dir: dir} do
    source = Path.join(dir, "source")
    File.write!(source, "wrong bytes")
    sha = :crypto.hash(:sha256, "expected bytes") |> Base.encode16(case: :lower)

    assert {:error, :checksum_mismatch} = ArtifactStore.put(sha, source)
    refute File.exists?(ArtifactStore.blob_path(sha))
    assert File.read!(source) == "wrong bytes"
    assert File.ls!(ArtifactStore.path()) == []
  end

  test "verifies an existing blob when the source was already moved", %{dir: dir} do
    source = Path.join(dir, "source")
    sha = :crypto.hash(:sha256, "expected bytes") |> Base.encode16(case: :lower)
    File.mkdir_p!(ArtifactStore.path())
    File.write!(ArtifactStore.blob_path(sha), "wrong bytes")

    assert {:error, :checksum_mismatch} = ArtifactStore.put(sha, source)

    File.write!(source, "expected bytes")
    assert {:ok, %{disk_path: dest}} = ArtifactStore.put(sha, source)
    assert File.read!(dest) == "expected bytes"
    refute File.exists?(source)
    assert {:ok, %{disk_path: ^dest}} = ArtifactStore.put(sha, source)
  end

  # mtime is "last relied on" for `Portal.ArtifactStore.Gc`: a reuse must
  # refresh it, and must never create a blob that is gone.
  test "reusing a stored blob refreshes its mtime", %{dir: dir} do
    source = Path.join(dir, "source")
    File.write!(source, "reused")
    sha = :crypto.hash(:sha256, "reused") |> Base.encode16(case: :lower)
    assert {:ok, %{disk_path: dest}} = ArtifactStore.put(sha, source)
    File.touch!(dest, System.os_time(:second) - 5 * 86_400)

    assert {:ok, %{disk_path: ^dest}} = ArtifactStore.put(sha, source)
    assert {:ok, %File.Stat{mtime: mtime}} = File.lstat(dest, time: :posix)
    assert mtime >= System.os_time(:second) - 60
  end

  test "a reuse whose blob is gone is source_missing, and creates nothing", %{dir: dir} do
    sha = :crypto.hash(:sha256, "gone") |> Base.encode16(case: :lower)
    File.mkdir_p!(ArtifactStore.path())

    assert {:error, :source_missing} = ArtifactStore.put(sha, Path.join(dir, "source"))
    refute File.exists?(ArtifactStore.blob_path(sha))
  end

  test "refresh sets the mtime of a stored blob and never creates one" do
    sha = :crypto.hash(:sha256, "refresh") |> Base.encode16(case: :lower)
    File.mkdir_p!(ArtifactStore.path())

    assert {:error, :enoent} = ArtifactStore.refresh(sha)
    refute File.exists?(ArtifactStore.blob_path(sha))

    File.write!(ArtifactStore.blob_path(sha), "refresh")
    File.touch!(ArtifactStore.blob_path(sha), System.os_time(:second) - 5 * 86_400)
    assert :ok = ArtifactStore.refresh(sha)

    assert {:ok, %File.Stat{mtime: mtime}} =
             File.lstat(ArtifactStore.blob_path(sha), time: :posix)

    assert mtime >= System.os_time(:second) - 60

    assert {:error, :invalid_sha256} = ArtifactStore.refresh("../x")
  end

  test "a mismatched upload cannot replace an existing valid blob", %{dir: dir} do
    source = Path.join(dir, "source")
    sha = :crypto.hash(:sha256, "expected bytes") |> Base.encode16(case: :lower)
    File.write!(source, "expected bytes")
    assert {:ok, %{disk_path: dest}} = ArtifactStore.put(sha, source)

    File.write!(source, "wrong bytes")
    assert {:error, :checksum_mismatch} = ArtifactStore.put(sha, source)
    assert File.read!(dest) == "expected bytes"
  end

  test "put with encoding :zstd checks the digest of the decompressed content", %{dir: dir} do
    bytes = ~s({"format":3,"zstd":true})
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    compressed = bytes |> :zstd.compress() |> IO.iodata_to_binary()
    source = Path.join(dir, "source")
    File.write!(source, compressed)

    assert {:ok, %{disk_path: dest}} = ArtifactStore.put(sha, source, encoding: :zstd)
    assert File.read!(dest) == compressed
    refute File.exists?(source)

    # The reuse path checks the stored blob the same way.
    assert {:ok, %{disk_path: ^dest}} = ArtifactStore.put(sha, source, encoding: :zstd)

    # The default encoding never accepts a zstd-decoded match.
    File.write!(source, compressed)
    assert {:error, :checksum_mismatch} = ArtifactStore.put(sha, source)
    assert {:error, :checksum_mismatch} = ArtifactStore.put(sha, Path.join(dir, "gone"))
    assert File.read!(dest) == compressed
  end

  test "put with encoding :zstd refuses content whose decompressed sha differs", %{dir: dir} do
    sha = :crypto.hash(:sha256, "expected") |> Base.encode16(case: :lower)
    source = Path.join(dir, "source")

    for bytes <- [
          "other" |> :zstd.compress() |> IO.iodata_to_binary(),
          "expected",
          <<0x28, 0xB5, 0x2F, 0xFD>> <> :crypto.strong_rand_bytes(16)
        ] do
      File.write!(source, bytes)
      assert {:error, :checksum_mismatch} = ArtifactStore.put(sha, source, encoding: :zstd)
      refute File.exists?(ArtifactStore.blob_path(sha))
    end

    # A plain blob already stored is no zstd match either.
    File.write!(ArtifactStore.blob_path(sha), "expected")

    assert {:error, :checksum_mismatch} =
             ArtifactStore.put(sha, Path.join(dir, "gone"), encoding: :zstd)

    File.write!(source, "expected")
    assert {:error, :invalid_encoding} = ArtifactStore.put(sha, source, encoding: :gzip)
  end

  test "concurrent publishers produce a complete verified blob", %{dir: dir} do
    bytes = :binary.copy("artifact", 32_768)
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    sources =
      for n <- 1..4 do
        source = Path.join(dir, "source-#{n}")
        File.write!(source, bytes)
        source
      end

    results = Task.async_stream(sources, &ArtifactStore.put(sha, &1)) |> Enum.to_list()
    assert Enum.all?(results, &match?({:ok, {:ok, _}}, &1))
    assert File.read!(ArtifactStore.blob_path(sha)) == bytes
    assert File.ls!(ArtifactStore.path()) == [sha]
  end

  describe "with the object store" do
    defp new_sha, do: :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)

    defp row(sha, verified?) do
      Artifact
      |> Ash.Changeset.for_create(:upsert, %{
        sha256: sha,
        byte_size: 4,
        disk_path: ArtifactStore.blob_path(sha)
      })
      |> Ash.create!(domain: Portal.Catalog)

      if verified?, do: ArtifactRemoteEnv.mark_verified(sha)
      sha
    end

    defp write_local(sha) do
      File.mkdir_p!(ArtifactStore.path())
      File.write!(ArtifactStore.blob_path(sha), "blob")
      sha
    end

    test "present? is a local regular file when not serving, whatever the ledger says" do
      ArtifactRemoteEnv.put(:upload)
      sha = row(new_sha(), true)
      refute ArtifactStore.present?(sha)
      write_local(sha)
      assert ArtifactStore.present?(sha)
    end

    test "present? counts a verified row while serving" do
      ArtifactRemoteEnv.put(:serve)
      verified = row(new_sha(), true)
      assert ArtifactStore.present?(verified)
      # Ingest staging needs the bytes here, so a bucket-only blob is never reused.
      refute ArtifactStore.reuse?(verified)
      refute ArtifactStore.present?(row(new_sha(), false))
      refute ArtifactStore.present?(new_sha())
    end

    test "present? at serve with no content origin is local only" do
      ArtifactRemoteEnv.put(:serve, nil)
      sha = row(new_sha(), true)
      refute ArtifactStore.present?(sha)
      assert ArtifactStore.present?(write_local(row(new_sha(), true)))
    end

    test "present? and present_set read no row when not serving" do
      ArtifactRemoteEnv.put(:upload)
      shas = for _ <- 1..5, do: row(new_sha(), true)

      {_, queries} =
        QueryLog.capture(fn ->
          Enum.each(shas, &ArtifactStore.present?/1)
          ArtifactStore.present_set(shas)
        end)

      assert queries == []
    end

    test "present_set asks the database once for all shas" do
      ArtifactRemoteEnv.put(:serve)
      shas = for n <- 1..50, do: row(new_sha(), rem(n, 2) == 0)

      {set, queries} = QueryLog.capture(fn -> ArtifactStore.present_set(shas) end)

      assert length(QueryLog.selects(queries, "catalog_artifacts")) == 1
      assert MapSet.size(set) == 25
    end

    test "present_set equals the present? of each sha" do
      local = write_local(row(new_sha(), false))
      verified = row(new_sha(), true)
      both = write_local(row(new_sha(), true))
      neither = row(new_sha(), false)
      no_row = new_sha()
      shas = [local, verified, both, neither, no_row, "../#{no_row}", String.upcase(both)]

      for {level, expected} <- [upload: [local, both], serve: [local, verified, both]] do
        ArtifactRemoteEnv.put(level)
        set = ArtifactStore.present_set(shas)
        assert set == MapSet.new(expected), inspect(level)
        assert set == shas |> Enum.filter(&ArtifactStore.present?/1) |> MapSet.new()
        assert set == ArtifactStore.present_set(MapSet.new(shas))
      end
    end

    test "local? stays false for a symlink even when verified", %{dir: dir} do
      ArtifactRemoteEnv.put(:serve)
      sha = row(new_sha(), true)
      target = Path.join(dir, "target")
      File.write!(target, "blob")
      File.mkdir_p!(ArtifactStore.path())
      File.ln_s!(target, ArtifactStore.blob_path(sha))

      refute ArtifactStore.local?(sha)
      refute ArtifactStore.reuse?(sha)
      assert ArtifactStore.verified?(sha)
      assert ArtifactStore.local?(write_local(new_sha()))
    end
  end
end
