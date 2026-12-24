defmodule Portal.Workers.PrecompiledBetaBatchTest do
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo
  @moduletag :tmp_dir
  @moduletag :capture_log
  import Portal.PrecompiledFixtures
  import Portal.PrecompiledTrust, except: [payload: 1, payload: 3]
  alias Portal.Precompiled.{Batches, BetaBatch, Manifests, Signer, Stream}
  alias Portal.Workers.PrecompiledBetaBatch

  setup %{tmp_dir: dir} do
    Signer.reset_node_state()
    put_env!(Manifests, format: 2)
    for s <- [:official, :beta], do: true = :ets.delete_all_objects(Stream.memo(s))

    path = Path.join(dir, "local.key")
    local = Signer.Local.generate_file!(path, :p256)
    pub = Base.url_decode64!(local.public, padding: false)
    lk = %{type: "ecdsa-p256-sha256", keyid: local.keyid, public: pub}
    merge_env!(Signer, kms_keys: nil, local_key_path: path)

    old = Application.get_env(:portal, Portal.Precompiled.Beta)
    on_exit(fn -> Application.put_env(:portal, Portal.Precompiled.Beta, old || []) end)

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    %{s1: lk, now: now, dir: dir}
  end

  defp beta_rows, do: Repo.aggregate(BetaBatch, :count)

  test "off: does nothing", c do
    legacy_with_kms!(c)
    empty = Path.join(c.dir, "roots-next-empty")
    File.mkdir_p!(empty)
    roots_next_dir!(empty)
    ingest_with_artifact()

    assert :ok = perform_job(PrecompiledBetaBatch, %{})
    assert beta_rows() == 0
  end

  test "off by config with a next root", c do
    beta_chain!(c)
    ingest_with_artifact()
    Application.put_env(:portal, Portal.Precompiled.Beta, enabled: false)

    assert :ok = perform_job(PrecompiledBetaBatch, %{})
    assert beta_rows() == 0
  end

  test "on: signs a beta batch", c do
    beta_chain!(c)
    ingest_with_artifact()

    assert :ok = perform_job(PrecompiledBetaBatch, %{})
    assert beta_rows() == 1
    assert Batches.latest(:beta).sequence == 1
  end

  test "timeout is 2 hours" do
    assert PrecompiledBetaBatch.timeout(%Oban.Job{}) == :timer.hours(2)
    assert PrecompiledBetaBatch.__opts__()[:queue] == :maintenance
  end
end
