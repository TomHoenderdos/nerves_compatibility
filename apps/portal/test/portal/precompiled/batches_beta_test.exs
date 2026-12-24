defmodule Portal.Precompiled.BatchesBetaTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  @moduletag :capture_log
  import Portal.PrecompiledFixtures
  import Portal.PrecompiledTrust, except: [payload: 1, payload: 3]
  import ExUnit.CaptureLog, only: [with_log: 1]
  alias Portal.Precompiled.{Batch, Batches, BetaBatch, ManifestRefs, Manifests, Signer, Stream}

  setup %{tmp_dir: dir} do
    Signer.reset_node_state()
    put_env!(Manifests, format: 2)
    # A node that never ran a batch of either stream.
    for s <- [:official, :beta], do: true = :ets.delete_all_objects(Stream.memo(s))

    # A local key in the signing key list: the official stream signs with it
    # beside the file key, the beta stream with it alone.
    path = Path.join(dir, "local.key")
    local = Signer.Local.generate_file!(path, :p256)
    pub = Base.url_decode64!(local.public, padding: false)
    lk = %{type: "ecdsa-p256-sha256", keyid: local.keyid, public: pub}
    merge_env!(Signer, kms_keys: nil, local_key_path: path)

    old = Application.get_env(:portal, :precompiled_content_origins)
    on_exit(fn -> Application.put_env(:portal, :precompiled_content_origins, old) end)

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    %{s1: lk, now: now, dir: dir}
  end

  defp format_of(sha) do
    {:ok, bytes} = Manifests.read(sha)
    JSON.decode!(bytes)["format"]
  end

  test "a beta batch is format 3, in its own table, with its own sequence", c do
    beta_chain!(c)
    ingest_with_artifact()
    {:ok, official} = Portal.BatchHooks.build_and_sign()

    assert {:ok, %BetaBatch{} = b} = Batches.build_and_sign(:beta)
    assert b.sequence == 1
    assert %BetaBatch{id: id} = Batches.latest(:beta)
    assert id == b.id
    assert Batches.get(1, :beta).id == b.id
    assert %Batch{sequence: seq} = Batches.latest()
    assert seq == official.sequence

    shas = b |> Batches.manifests() |> Map.values()
    assert shas != []

    for sha <- shas do
      assert format_of(sha) == 3
      assert ManifestRefs.named?(sha, 3)
      refute ManifestRefs.named?(sha, 2)
    end

    for sha <- official |> Batches.manifests() |> Map.values() do
      assert format_of(sha) == 2
      refute ManifestRefs.named?(sha, 3)
    end

    assert {:ok, _} = b |> Batches.envelope() |> JSON.decode()
  end

  test "a beta payload has no content origins", c do
    beta_chain!(c)
    Application.put_env(:portal, :precompiled_content_origins, "https://cdn.example")
    ingest_with_artifact()

    {:ok, official} = Portal.BatchHooks.build_and_sign()
    {:ok, b} = Batches.build_and_sign(:beta)

    assert JSON.decode!(official.payload)["content"] == ["https://cdn.example"]
    refute Map.has_key?(JSON.decode!(b.payload), "content")
  end

  test "a beta batch does not empty the official memo", c do
    beta_chain!(c)
    ingest_with_artifact()
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    {:ok, _} = Portal.BatchHooks.build_and_sign()
    {{:ok, _}, beta_log} = with_log(fn -> Batches.build_and_sign(:beta) end)
    {{:ok, _}, log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)

    # The beta renders under its own format; the official batch reuses its own memo.
    assert beta_log =~ "rendered 1 of 1 packages"
    assert log =~ "rendered 0 of 1 packages"
  end

  test "no beta batch without a next root", c do
    legacy_with_kms!(c)
    empty = Path.join(c.dir, "roots-next-empty")
    File.mkdir_p!(empty)
    roots_next_dir!(empty)
    ingest_with_artifact()

    assert {:error, :beta_off} = Batches.build_and_sign(:beta)
    assert Batches.latest(:beta) == nil
    assert {:ok, %Batch{}} = Portal.BatchHooks.build_and_sign()
  end
end
