defmodule Portal.Precompiled.ManifestsTest do
  use Portal.DataCase, async: false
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
