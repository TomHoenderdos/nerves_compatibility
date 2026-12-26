defmodule Portal.ArtifactStoreTest do
  # Changes application env.
  use Portal.DataCase, async: false

  alias Portal.ArtifactStore
  alias Portal.Catalog.Artifact
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3, QueryLog}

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

  describe "fetch-through" do
    defp stored_row(bytes, byte_size \\ nil) do
      sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

      Artifact
      |> Ash.Changeset.for_create(:upsert, %{
        sha256: sha,
        byte_size: byte_size || byte_size(bytes),
        disk_path: ArtifactStore.blob_path(sha)
      })
      |> Ash.create!(domain: Portal.Catalog)

      ArtifactRemoteEnv.mark_verified(sha)
      sha
    end

    defp bucket_only(s, bytes) do
      sha = stored_row(bytes)
      FakeS3.put_object(s, "files/" <> sha, bytes)
      sha
    end

    defp store_files do
      case File.ls(ArtifactStore.path()) do
        {:ok, files} -> files
        {:error, :enoent} -> []
      end
    end

    test "with_local gives the store path of a local blob" do
      s = ArtifactRemoteEnv.put(:serve)
      sha = stored_row("local")
      File.mkdir_p!(ArtifactStore.path())
      File.write!(ArtifactStore.blob_path(sha), "local")

      assert ArtifactStore.with_local(sha, & &1) == ArtifactStore.blob_path(sha)
      assert FakeS3.requests(s) == []
    end

    test "with_local fetches a verified blob from the store into a staging file and removes it after" do
      s = ArtifactRemoteEnv.put(:upload)
      sha = bucket_only(s, "remote bytes")

      {path, bytes} = ArtifactStore.with_local(sha, &{&1, File.read!(&1)})

      assert bytes == "remote bytes"
      assert Path.dirname(path) == ArtifactStore.path()
      assert Path.basename(path) =~ ~r/\A\.#{sha}-[0-9a-f]{32}\z/
      assert store_files() == []
    end

    test "with_local removes the staging file when fun raises" do
      s = ArtifactRemoteEnv.put(:upload)
      sha = bucket_only(s, "raises")

      assert_raise RuntimeError, fn -> ArtifactStore.with_local(sha, fn _ -> raise "no" end) end
      assert store_files() == []
    end

    test "with_local gives an empty file for the empty blob" do
      s = ArtifactRemoteEnv.put(:upload)
      sha = bucket_only(s, "")

      assert ArtifactStore.with_local(sha, &File.read/1) == {:ok, ""}
      assert store_files() == []
    end

    test "a store body that does not hash to the sha is an error and leaves nothing" do
      s = ArtifactRemoteEnv.put(:upload)
      sha = stored_row("expected")
      FakeS3.put_object(s, "files/" <> sha, "tampered")

      assert ArtifactStore.with_local(sha, fn _ -> flunk("read") end) ==
               {:error, {:remote, :sha_mismatch}}

      assert store_files() == []
    end

    test "with_local reads no more than the row's byte_size, or max_bytes" do
      s = ArtifactRemoteEnv.put(:upload)
      sha = stored_row("longer than the row", 4)
      FakeS3.put_object(s, "files/" <> sha, "longer than the row")

      assert ArtifactStore.with_local(sha, & &1) == {:error, {:remote, :too_large}}
      assert ArtifactStore.with_local(sha, &File.read!/1, max_bytes: 100) == "longer than the row"
    end

    test "a blob the store does not hold is :enoent, another failure is not" do
      s = ArtifactRemoteEnv.put(:upload)
      sha = stored_row("absent")

      assert ArtifactStore.with_local(sha, & &1) == {:error, :enoent}

      FakeS3.set_fault(s, {:get, :status, 403})
      assert {:error, {:remote, _}} = ArtifactStore.with_local(sha, & &1)
      assert store_files() == []
    end

    test "without an endpoint a local miss is :enoent" do
      s = ArtifactRemoteEnv.put(:upload)
      sha = bucket_only(s, "unreachable")

      Application.put_env(:portal, Portal.ArtifactStore.Remote, level: :evict)

      assert ArtifactStore.with_local(sha, & &1) == {:error, :enoent}
      assert ArtifactStore.with_local("../x", & &1) == {:error, :enoent}
      assert FakeS3.requests(s) == []
    end

    test "size falls back to the row's byte_size for a verified bucket-only blob" do
      ArtifactRemoteEnv.put(:upload)
      sha = stored_row("row size", 4096)
      assert ArtifactStore.size(sha) == 4096

      File.mkdir_p!(ArtifactStore.path())
      File.write!(ArtifactStore.blob_path(sha), "row size")
      assert ArtifactStore.size(sha) == 8

      assert ArtifactStore.size(row(new_sha(), false)) == nil
      assert ArtifactStore.size(new_sha()) == nil
      assert ArtifactStore.size("../x") == nil
    end
  end
end
