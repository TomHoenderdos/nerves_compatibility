defmodule Portal.Precompiled.ElfFactsTest do
  use ExUnit.Case, async: true

  alias Portal.Precompiled.ElfFacts

  @fixtures Path.expand("../../../../compatibility/test/fixtures/elf", __DIR__)

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  defp sha(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

  # The priv entries of `{path, content}` files and the reader of their blobs.
  defp priv(files) do
    blobs = Map.new(files, fn {_path, content} -> {sha(content), content} end)

    entries =
      Enum.map(files, fn {path, content} -> %{"path" => path, "sha256" => sha(content)} end)

    read_blob = fn sha ->
      case Map.fetch(blobs, sha) do
        {:ok, content} -> {:ok, content}
        :error -> {:error, :enoent}
      end
    end

    {entries, read_blob}
  end

  defp compute(files) do
    {entries, read_blob} = priv(files)
    ElfFacts.compute(entries, read_blob)
  end

  test "a NIF is native and portable, with its needs" do
    assert compute([{"priv/gpio_nif.so", fixture("nif_aarch64.so")}]) == %{
             native: true,
             portable: true,
             needs: %{
               "libc.so.6" => ["GLIBC_2.17"],
               "ld-linux-aarch64.so.1" => ["GLIBC_2.17"]
             }
           }
  end

  test "a file that is not ELF is neither native nor a reason to refuse" do
    assert compute([{"priv/data.json", ~s({"beam": "ish"})}]) == %{
             native: false,
             portable: true,
             needs: %{}
           }
  end

  test "a relocatable object beside a NIF is not portable" do
    assert %{native: true, portable: false} =
             compute([
               {"priv/gpio_nif.so", fixture("nif_aarch64.so")},
               {"priv/obj.o", fixture("rel_aarch64.o")}
             ])
  end

  test "an ELF file that does not read is native and not portable" do
    assert %{native: true, portable: false} =
             compute([{"priv/broken.so", fixture("noshdr_aarch64.so")}])
  end

  test "needs are the per-soname union, sorted and deduplicated" do
    %{needs: needs} =
      compute([
        {"priv/gpio_nif.so", fixture("nif_aarch64.so")},
        {"priv/libz.so.1", fixture("libz_aarch64.so.1")}
      ])

    assert needs == %{
             "libc.so.6" => ["GLIBC_2.17"],
             "ld-linux-aarch64.so.1" => ["GLIBC_2.17"]
           }

    # A library needed with no version still counts as needed.
    assert %{needs: %{"libc.so" => []}} = compute([{"priv/x.so", fixture("nif_x86_64.so")}])
  end

  test "a library the build ships itself is not a need, matched by file name" do
    # The NIF needs ld-linux-aarch64.so.1; a copy under priv/lib provides it.
    %{needs: needs} =
      compute([
        {"priv/gpio_nif.so", fixture("nif_aarch64.so")},
        {"priv/lib/ld-linux-aarch64.so.1", fixture("libz_aarch64.so.1")}
      ])

    assert needs == %{"libc.so.6" => ["GLIBC_2.17"]}
  end

  test "a library the build ships itself is not a need, matched by its soname" do
    {:ok, libz} = Compatibility.Elf.read(fixture("libz_aarch64.so.1"))
    assert libz.soname == "libz.so.1"

    needs = %{"libz.so.1" => ["ZLIB_1.2.0"], "libc.so.6" => ["GLIBC_2.17"]}

    # Shipped under another file name, found by DT_SONAME.
    assert ElfFacts.without_bundled(needs, [{"priv/lib/libz-1.3.so", libz}]) ==
             %{"libc.so.6" => ["GLIBC_2.17"]}

    # Shipped under its soname, with no DT_SONAME of its own.
    assert ElfFacts.without_bundled(needs, [{"priv/lib/libz.so.1", %{soname: nil}}]) ==
             %{"libc.so.6" => ["GLIBC_2.17"]}

    assert ElfFacts.without_bundled(needs, []) == needs
  end

  test "a blob that cannot be read is an error naming it" do
    entries = [%{"path" => "priv/gone.so", "sha256" => String.duplicate("a", 64)}]

    assert ElfFacts.compute(entries, fn _sha -> {:error, :enoent} end) ==
             {:error, {:blob, String.duplicate("a", 64)}}
  end
end

defmodule Portal.Precompiled.ElfFactsStoreTest do
  # Ingests into the shared catalog and changes application env.
  use Portal.DataCase, async: false

  alias Portal.ArtifactStore
  alias Portal.Catalog
  alias Portal.Catalog.{Ingestion, SystemResult}
  alias Portal.Precompiled.ElfFacts
  alias Portal.Test.{ArtifactRemoteEnv, FakeS3}

  require Ash.Query

  @moduletag :tmp_dir
  @support Path.expand("../../support/fixtures/result.json", __DIR__)
  @nif Path.expand("../../../../compatibility/test/fixtures/elf/nif_aarch64.so", __DIR__)

  defp ingest!(dir, nif) do
    sha = Base.encode16(:crypto.hash(:sha256, nif), case: :lower)
    File.write!(Path.join(dir, sha), nif)

    manifest = %{
      "ebin" => [],
      "priv" => [
        %{"path" => "priv/nif.so", "sha256" => sha, "size" => byte_size(nif), "mode" => 33_261}
      ]
    }

    result =
      @support
      |> File.read!()
      |> Jason.decode!()
      |> Map.merge(%{"run_id" => "elf-#{System.unique_integer([:positive])}"})
      |> put_in(["systems", "nerves_system_rpi4", "beam_scan"], %{
        "footprint" => %{"file_manifest" => manifest}
      })

    {:ok, run} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: result["run_id"],
        image_digest: "sha256:precompiled",
        files_dir: dir,
        scan_request_id: nil,
        log: "log"
      })

    {run, sha}
  end

  test "ElfFacts.store_for reads an evicted ELF blob through the store", %{tmp_dir: dir} do
    nif = File.read!(@nif)
    {run, sha} = ingest!(dir, nif)

    [result] =
      SystemResult
      |> Ash.Query.filter(run_id == ^run.id and system_pkg == "nerves_system_rpi4")
      |> Ash.read!(domain: Catalog)

    s = ArtifactRemoteEnv.put(:upload)
    FakeS3.put_object(s, "files/" <> sha, nif)
    ArtifactRemoteEnv.mark_verified(sha)
    File.rm!(ArtifactStore.blob_path(sha))

    assert {:ok, %{native: true, portable: true, elf_needs: needs}} =
             ElfFacts.store_for(result.id)

    assert Map.has_key?(needs, "libc.so.6")
    refute File.exists?(ArtifactStore.blob_path(sha))
  end

  test "an evicted blob over the ELF limit counts as native, not portable" do
    s = ArtifactRemoteEnv.put(:upload)
    over = :binary.copy(<<0>>, 64 * 1024 * 1024 + 1)
    sha = ArtifactRemoteEnv.put_blob(s, over)

    assert %{native: true, portable: false, needs: needs} =
             ElfFacts.compute_stored([%{"path" => "priv/big", "sha256" => sha}])

    assert needs == %{}
  end
end
