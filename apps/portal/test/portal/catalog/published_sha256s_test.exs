defmodule Portal.Catalog.PublishedSha256sTest do
  # Changes application env.
  use Portal.DataCase, async: false

  import Portal.PrecompiledFixtures

  alias Portal.ArtifactStore
  alias Portal.Builders
  alias Portal.Builders.Builder
  alias Portal.Catalog

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:portal, :artifact_store)
    Application.put_env(:portal, :artifact_store, path: Path.join(dir, "store"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:portal, :artifact_store, previous),
        else: Application.delete_env(:portal, :artifact_store)
    end)
  end

  defp build!(prefix, opts \\ []) do
    ingest_toolchain_build("#{prefix}_#{System.unique_integer([:positive])}", "0.1.0", opts)
  end

  defp sha(build), do: hd(build.file_manifest["ebin"])["sha256"]

  defp builder! do
    name = "batch-#{System.unique_integer([:positive])}"

    Builder
    |> Ash.Changeset.for_create(:enrol, %{
      name: name,
      fingerprint: "fp-#{name}",
      cert_pem: "p",
      cert_expires_at: DateTime.utc_now(),
      enrolled_at: DateTime.utc_now()
    })
    |> Ash.create!(domain: Builders)
  end

  # A firmware run's one file, uploaded by `builder_id`.
  defp run_sha!(builder_id, dir) do
    content = "batch-beam-#{System.unique_integer([:positive])}"
    sha = Base.encode16(:crypto.hash(:sha256, content), case: :lower)
    File.write!(Path.join(dir, sha), content)

    result =
      Path.expand("../../support/fixtures/result.json", __DIR__)
      |> File.read!()
      |> String.replace("ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651", sha)
      |> Jason.decode!()
      |> keyed()
      |> Map.put("run_id", "batch-#{System.unique_integer([:positive])}")

    {:ok, _run} =
      Catalog.Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: result["run_id"],
        image_digest: "sha256:#{result["run_id"]}",
        files_dir: dir,
        builder_id: builder_id
      })

    assert Catalog.artifact_by_sha256(sha)
    sha
  end

  test "the batch query agrees with published_sha256?/1", %{tmp_dir: dir} do
    published = sha(build!("batch_ok"))
    no_lock = sha(build!("batch_nolock", deps_lock: nil))

    withheld_build = build!("batch_withheld")

    Repo.query!("UPDATE catalog_toolchain_builds SET revoked_at = now() WHERE id = $1", [
      Ecto.UUID.dump!(withheld_build.id)
    ])

    revoked = sha(withheld_build)

    builder = builder!()
    not_publishing = run_sha!(builder.id, dir)
    local_run = run_sha!(nil, dir)
    unknown = String.duplicate("0", 64)

    shas = [published, no_lock, revoked, not_publishing, local_run, unknown]
    assert agree(shas) == MapSet.new([published, local_run])

    # The withheld list is read per call.
    previous = Application.get_env(:portal, Portal.Precompiled.Withheld)
    on_exit(fn -> restore(Portal.Precompiled.Withheld, previous) end)

    name =
      Repo.query!(
        "SELECT p.name FROM catalog_packages p JOIN catalog_toolchain_builds b " <>
          "ON b.package_id = p.id WHERE p.name LIKE 'batch_ok_%'"
      ).rows
      |> hd()
      |> hd()

    Application.put_env(:portal, Portal.Precompiled.Withheld, packages: [name])
    assert ArtifactStore.local?(published)
    agree(shas)

    {:ok, _} = Builders.set_publishing(builder, true)
    assert not_publishing in agree(shas)
  end

  test "an empty list asks for nothing" do
    assert Catalog.published_sha256s([]) == MapSet.new()
  end

  defp agree(shas) do
    set = Catalog.published_sha256s(shas)
    assert set == MapSet.new(Enum.filter(shas, &Catalog.published_sha256?/1))
    set
  end

  defp restore(key, nil), do: Application.delete_env(:portal, key)
  defp restore(key, value), do: Application.put_env(:portal, key, value)
end
