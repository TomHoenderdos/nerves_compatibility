defmodule Portal.Precompiled.ManifestsTest do
  use Portal.DataCase, async: false
  import ExUnit.CaptureLog
  alias Portal.{ArtifactStore, Catalog}
  alias Portal.Precompiled.Manifests

  import Portal.PrecompiledFixtures

  test "render gives the same bytes JSON.decode gives the live manifest" do
    result = ingest_with_artifact()
    name = result["package"]["name"]
    assert {:ok, bytes} = Manifests.render(name)
    assert JSON.decode!(bytes) == JSON.decode!(JSON.encode!(Catalog.precompiled_manifest(name)))
    assert Manifests.render("no_such_package") == :none
  end

  test "render/2 writes the format it is given" do
    previous = Application.get_env(:portal, Manifests)
    Application.put_env(:portal, Manifests, format: 2)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:portal, Manifests, previous),
        else: Application.delete_env(:portal, Manifests)
    end)

    name = ingest_with_artifact()["package"]["name"]
    assert {:ok, b} = Manifests.render(name, 3)
    assert JSON.decode!(b)["format"] == 3
    assert {:ok, default} = Manifests.render(name)
    assert JSON.decode!(default)["format"] == 2
  end

  test "render_with_absent gives render's bytes and the shas this host lacks" do
    name = "tc_render_#{System.unique_integer([:positive])}"
    build = ingest_toolchain_build(name, "0.3.0")
    [%{"sha256" => sha}] = build.file_manifest["ebin"]

    assert {:ok, bytes} = Manifests.render(name)
    assert JSON.decode!(bytes)["format"] == Manifests.format()
    assert %{manifest: {:ok, ^bytes}, absent: []} = Manifests.render_with_absent(name)

    File.rm!(ArtifactStore.blob_path(sha))
    assert %{manifest: :none, absent: [^sha]} = Manifests.render_with_absent(name)
    assert Manifests.render_with_absent("no_such_package") == %{manifest: :none, absent: []}
  end

  test "a verified bucket-only member is listed while serving and absent otherwise" do
    name = "tc_bucket_#{System.unique_integer([:positive])}"
    build = ingest_toolchain_build(name, "0.3.0")
    [%{"sha256" => sha}] = build.file_manifest["ebin"]
    {:ok, bytes} = Manifests.render(name)
    File.rm!(ArtifactStore.blob_path(sha))
    Portal.Test.ArtifactRemoteEnv.mark_verified(sha)

    Portal.Test.ArtifactRemoteEnv.put(:serve)
    assert %{manifest: {:ok, ^bytes}, absent: []} = Manifests.render_with_absent(name)

    for {level, origins} <- [upload: "https://cdn.example", serve: nil] do
      Portal.Test.ArtifactRemoteEnv.put(level, origins)
      assert %{manifest: :none, absent: [^sha]} = Manifests.render_with_absent(name)
    end
  end

  test "store writes by sha256 and is idempotent" do
    {:ok, sha} = Manifests.store("hello")
    assert sha == Base.encode16(:crypto.hash(:sha256, "hello"), case: :lower)
    assert ArtifactStore.present?(sha)
    assert {:ok, ^sha} = Manifests.store("hello")
    assert {:ok, "hello"} = Manifests.read(sha)
    assert Manifests.read(String.duplicate("0", 64)) == :error
  end

  test "store leaves a blob that already holds the bytes as it is" do
    {:ok, sha} = Manifests.store("unchanged manifest")
    {:ok, before} = File.stat(ArtifactStore.blob_path(sha))

    assert {:ok, ^sha} = Manifests.store("unchanged manifest")

    # A put publishes a fresh copy by rename, which would be a new inode.
    {:ok, now} = File.stat(ArtifactStore.blob_path(sha))
    assert now.inode == before.inode
    assert {:ok, "unchanged manifest"} = Manifests.read(sha)
  end

  test "store repairs a blob that was already present with the wrong bytes" do
    sha = Base.encode16(:crypto.hash(:sha256, "hello"), case: :lower)
    File.mkdir_p!(ArtifactStore.path())
    File.write!(ArtifactStore.blob_path(sha), "wrong bytes")

    assert {:ok, ^sha} = Manifests.store("hello")
    assert {:ok, "hello"} = Manifests.read(sha)
  end

  test "read_intact returns bytes only when they hash to the name" do
    {:ok, sha} = Manifests.store(~s({"format":2}))
    assert {:ok, ~s({"format":2})} = Manifests.read_intact(sha)
    File.write!(Portal.ArtifactStore.blob_path(sha), "tampered")
    assert :error = Manifests.read_intact(sha)
    refute Manifests.intact?(sha)
    assert :error = Manifests.read_intact(String.duplicate("c", 64))
  end

  describe "zstd storage" do
    @zstd_magic <<0x28, 0xB5, 0x2F, 0xFD>>

    defp sha_of(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    # The test store outlives a run; fresh bytes keep blobs of earlier runs out.
    defp uniq, do: System.unique_integer([:positive]) + System.os_time()

    defp write_blob(sha, bytes) do
      File.mkdir_p!(ArtifactStore.path())
      File.write!(ArtifactStore.blob_path(sha), bytes)
    end

    test "a stored manifest is zstd on disk and reads back as the original bytes" do
      json = ~s({"format":3,"files":[) <> String.duplicate(~s("abc",), 200) <> ~s("#{uniq()}"]})
      assert {:ok, sha} = Manifests.store(json)
      assert sha == sha_of(json)

      on_disk = File.read!(ArtifactStore.blob_path(sha))
      assert <<@zstd_magic, _::binary>> = on_disk
      assert byte_size(on_disk) < byte_size(json)

      assert {:ok, ^json} = Manifests.read(sha)
      assert {:ok, ^json} = Manifests.read_intact(sha)
      assert Manifests.intact?(sha)
    end

    test "a manifest larger than one 128 KiB stream chunk round-trips exactly" do
      entries =
        for n <- 1..6_000,
            do: %{"path" => "ebin/m#{n}.beam", "sha256" => sha_of("#{uniq()}-#{n}")}

      json = JSON.encode!(%{"format" => 3, "files" => entries})
      assert byte_size(json) > 300 * 1024
      sha = sha_of(json)

      assert {:ok, ^sha} = Manifests.store(json)
      assert <<@zstd_magic, _::binary>> = File.read!(ArtifactStore.blob_path(sha))

      # Digests, not bytes: a failure printing 500 KB of JSON is no help.
      assert {:ok, read} = Manifests.read(sha)
      assert sha_of(read) == sha
      assert {:ok, intact} = Manifests.read_intact(sha)
      assert sha_of(intact) == sha
      assert Manifests.intact?(sha)
      assert Manifests.decoded_size(sha) == byte_size(json)
    end

    test "a plain manifest stored before the change still reads and is intact", %{} do
      json = ~s({"format":2,"plain":#{uniq()}})
      sha = sha_of(json)
      tmp = Path.join(System.tmp_dir!(), "plain-#{System.unique_integer([:positive])}")
      File.write!(tmp, json)
      assert {:ok, _} = ArtifactStore.put(sha, tmp)

      assert File.read!(ArtifactStore.blob_path(sha)) == json
      assert {:ok, ^json} = Manifests.read(sha)
      assert {:ok, ^json} = Manifests.read_intact(sha)
      assert Manifests.intact?(sha)
      assert {:ok, ^sha} = Manifests.store(json)
      assert File.read!(ArtifactStore.blob_path(sha)) == json
    end

    test "a corrupt zstd blob reads as :error" do
      json = ~s({"format":3,"corrupt":true})
      sha = sha_of(json)
      frame = Manifests.compress(json)

      for bytes <- [
            @zstd_magic <> :crypto.strong_rand_bytes(32),
            @zstd_magic <> <<1, 2>>,
            binary_part(frame, 0, byte_size(frame) - 3),
            frame <> frame
          ] do
        write_blob(sha, bytes)
        assert Manifests.read(sha) == :error
        assert Manifests.read_intact(sha) == :error
        refute Manifests.intact?(sha)
      end
    end

    test "a frame over the cap or without a content size reads as :error" do
      json = ~s({"format":3,"unsized":true})
      sha = sha_of(json)

      {:ok, ctx} = :zstd.context(:compress)
      {:continue, head} = :zstd.stream(ctx, json)
      {:done, tail} = :zstd.finish(ctx, "")
      unsized = IO.iodata_to_binary([head, tail])
      assert {:ok, %{frameContentSize: :undefined}} = :zstd.get_frame_header(unsized)
      assert IO.iodata_to_binary(:zstd.decompress(unsized)) == json

      write_blob(sha, unsized)
      assert Manifests.read(sha) == :error
      refute Manifests.intact?(sha)
      assert Manifests.decoded_size(sha) == nil

      over = 256 * 1024 * 1024 + 1
      write_blob(sha, <<@zstd_magic, 0xE0, over::little-64, 0x01, 0x00, 0x00>>)

      assert {:ok, %{frameContentSize: ^over}} =
               :zstd.get_frame_header(File.read!(ArtifactStore.blob_path(sha)))

      assert Manifests.read(sha) == :error
      refute Manifests.intact?(sha)
      assert Manifests.decoded_size(sha) == nil
    end

    test "store/1 of the same bytes twice keeps one blob and returns the same sha" do
      json = ~s({"format":3,"twice":#{uniq()}})
      before = File.ls!(ArtifactStore.path()) |> MapSet.new()

      assert {:ok, sha} = Manifests.store(json)
      {:ok, first} = File.stat(ArtifactStore.blob_path(sha))
      assert {:ok, ^sha} = Manifests.store(json)
      {:ok, second} = File.stat(ArtifactStore.blob_path(sha))

      assert second.inode == first.inode
      added = File.ls!(ArtifactStore.path()) |> MapSet.new() |> MapSet.difference(before)
      assert MapSet.to_list(added) == [sha]
    end

    test "decoded_size/1 is the uncompressed size for both encodings" do
      json = ~s({"format":3,"sized":") <> String.duplicate("z", 4096) <> ~s(#{uniq()}"})
      assert {:ok, sha} = Manifests.store(json)
      assert File.stat!(ArtifactStore.blob_path(sha)).size < byte_size(json)
      assert Manifests.decoded_size(sha) == byte_size(json)

      plain = ~s({"format":2,"plain_size":1})
      plain_sha = sha_of(plain)
      write_blob(plain_sha, plain)
      assert Manifests.decoded_size(plain_sha) == byte_size(plain)

      assert Manifests.decoded_size(String.duplicate("d", 64)) == nil
      assert Manifests.decoded_size("not-a-sha") == nil
    end
  end

  describe "compress_stored/1" do
    alias Portal.Precompiled.ManifestRefs

    @old 1_700_000_000

    defp plain_manifest(extra \\ "") do
      json = ~s({"format":3,"n":#{uniq()},"pad":") <> String.duplicate("p", 4096) <> ~s("})
      name_blob(json <> extra)
    end

    # A blob written plain, named by a manifest ref, last relied on long ago.
    defp name_blob(bytes, sha \\ nil) do
      sha = sha || sha_of(bytes)
      write_blob(sha, bytes)
      File.touch!(ArtifactStore.blob_path(sha), @old)
      :ok = ManifestRefs.record(1, %{"p#{uniq()}" => sha})
      {sha, bytes}
    end

    defp stat(sha), do: File.stat!(ArtifactStore.blob_path(sha), time: :posix)

    defp staging(sha), do: Path.wildcard("#{ArtifactStore.path()}/.#{sha}-*", match_dot: true)

    defp compress_stored(opts \\ []),
      do: Manifests.compress_stored(Keyword.merge([dry_run: false, pause_ms: 0], opts))

    test "compresses plain manifests in place, keeps their mtime, and they read back intact" do
      blobs = for _ <- 1..3, do: plain_manifest()
      before = blobs |> Enum.map(fn {_, b} -> byte_size(b) end) |> Enum.sum()

      summary = compress_stored(batch_size: 2)

      assert %{scanned: 3, compressed: 3, skipped: 0, stopped_by_budget: false} = summary
      assert summary.bytes_before == before

      assert summary.bytes_after ==
               blobs |> Enum.map(fn {sha, _} -> stat(sha).size end) |> Enum.sum()

      assert summary.bytes_after < before

      for {sha, bytes} <- blobs do
        assert <<@zstd_magic, _::binary>> = File.read!(ArtifactStore.blob_path(sha))
        assert stat(sha).mtime == @old
        assert {:ok, ^bytes} = Manifests.read_intact(sha)
        assert staging(sha) == []
      end
    end

    test "skips blobs already zstd, blobs whose bytes do not hash to their name, and non-manifest blobs" do
      json = ~s({"format":3,"done":#{uniq()}})
      {zstd_sha, frame} = name_blob(Manifests.compress(json), sha_of(json))
      {wrong_sha, wrong} = name_blob("not those bytes #{uniq()}", sha_of("#{uniq()}"))
      missing = sha_of("missing #{uniq()}")
      :ok = ManifestRefs.record(1, %{"missing" => missing})

      # A published file blob: a membership, no manifest ref.
      [%{"sha256" => file_sha}] =
        ingest_toolchain_build("tc_compress_#{uniq()}", "0.3.0").file_manifest["ebin"]

      file_bytes = File.read!(ArtifactStore.blob_path(file_sha))
      file_inode = stat(file_sha).inode

      assert %{scanned: 3, compressed: 0, skipped: 3, bytes_before: 0, bytes_after: 0} =
               compress_stored()

      assert File.read!(ArtifactStore.blob_path(zstd_sha)) == frame
      assert File.read!(ArtifactStore.blob_path(wrong_sha)) == wrong
      refute File.exists?(ArtifactStore.blob_path(missing))
      assert File.read!(ArtifactStore.blob_path(file_sha)) == file_bytes
      assert stat(file_sha).inode == file_inode
    end

    test "a blob the GC removed before the rename is not resurrected" do
      {sha, _} = plain_manifest()

      summary =
        compress_stored(before_rename: fn ^sha -> File.rm!(ArtifactStore.blob_path(sha)) end)

      assert %{scanned: 1, compressed: 0, skipped: 1} = summary
      refute File.exists?(ArtifactStore.blob_path(sha))
      assert staging(sha) == []
    end

    test "a refresh during the run keeps the newer mtime" do
      {sha, _} = plain_manifest()

      assert %{compressed: 1} =
               compress_stored(
                 before_rename: fn ^sha ->
                   File.touch!(ArtifactStore.blob_path(sha), @old + 60)
                 end
               )

      assert stat(sha).mtime == @old + 60
    end

    test "a failure before the rename leaves the plain blob and no staging file" do
      {sha, bytes} = plain_manifest()

      assert_raise RuntimeError, fn ->
        compress_stored(before_rename: fn _ -> raise "boom" end)
      end

      assert File.read!(ArtifactStore.blob_path(sha)) == bytes
      assert staging(sha) == []
    end

    test "a dry run counts and changes nothing" do
      {sha, bytes} = plain_manifest()
      inode = stat(sha).inode

      assert %{scanned: 1, compressed: 1, skipped: 0, stopped_by_budget: false} =
               summary = Manifests.compress_stored(pause_ms: 0)

      assert summary.bytes_before == byte_size(bytes)
      assert summary.bytes_after == byte_size(Manifests.compress(bytes))
      assert File.read!(ArtifactStore.blob_path(sha)) == bytes
      assert %{inode: ^inode, mtime: @old} = stat(sha)
      assert staging(sha) == []
    end

    test "a full disk stops the run" do
      blobs = for _ <- 1..3, do: plain_manifest()

      {summary, log} =
        with_log(fn ->
          compress_stored(batch_size: 2, before_rename: fn _ -> {:error, :enospc} end)
        end)

      assert %{scanned: 1, compressed: 0, skipped: 1, stopped_by_full_disk: true} = summary
      assert log =~ "full disk"

      for {sha, bytes} <- blobs do
        assert File.read!(ArtifactStore.blob_path(sha)) == bytes
        assert staging(sha) == []
      end
    end

    test "a spent budget stops before the next batch" do
      blobs = for _ <- 1..2, do: plain_manifest()

      assert %{scanned: 0, compressed: 0, stopped_by_budget: true} = compress_stored(budget_ms: 0)

      assert %{scanned: 1, compressed: 1, stopped_by_budget: true} =
               compress_stored(
                 batch_size: 1,
                 budget_ms: 2_000,
                 before_rename: fn _ -> Process.sleep(2_100) end
               )

      assert Enum.count(blobs, fn {sha, bytes} -> stat(sha).size < byte_size(bytes) end) == 1
    end
  end

  test "packages_with_precompiled_files lists only packages with stored files" do
    result = ingest_with_artifact()
    assert result["package"]["name"] in Catalog.packages_with_precompiled_files()
  end

  test "store cleans up its temp file when the put returns an error" do
    bytes = "refused-#{System.unique_integer([:positive])}"
    sha = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    glob_pattern = Path.join(System.tmp_dir!(), "manifest-#{sha}-*")
    File.mkdir_p!(ArtifactStore.path())
    # A symlink at the destination is refused, not followed.
    :ok = File.ln_s("/nonexistent-target", ArtifactStore.blob_path(sha))
    on_exit(fn -> File.rm(ArtifactStore.blob_path(sha)) end)

    assert {:error, :invalid_source} = Manifests.store(bytes)
    assert Path.wildcard(glob_pattern) == []
  end

  test "store cleans up temp file on ArtifactStore.put failure" do
    leak_bytes = "leak"
    leak_sha = Base.encode16(:crypto.hash(:sha256, leak_bytes), case: :lower)

    # Clean up any leftover files from previous test runs
    glob_pattern = Path.join(System.tmp_dir!(), "manifest-#{leak_sha}-*")

    Path.wildcard(glob_pattern)
    |> Enum.each(&File.rm/1)

    # Force ArtifactStore.put to fail by making the store path non-existent.
    old_config = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: "/nonexistent/dir")
    on_exit(fn -> Application.put_env(:portal, :artifact_store, old_config) end)

    # Store will fail with an exception (File.mkdir_p! in ArtifactStore.put_blob).
    # Catch the exception and verify temp cleanup happened.
    try do
      Manifests.store(leak_bytes)
      assert false, "store should have raised an exception"
    catch
      _kind, _reason ->
        # Exception was raised as expected. Now verify temp file was cleaned up.
        assert Path.wildcard(glob_pattern) == [],
               "Temp file was not cleaned up: #{inspect(Path.wildcard(glob_pattern))}"
    end
  end
end
