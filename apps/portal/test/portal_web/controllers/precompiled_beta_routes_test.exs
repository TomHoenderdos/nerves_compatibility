defmodule PortalWeb.PrecompiledBetaRoutesTest do
  use PortalWeb.ConnCase, async: false
  @moduletag :tmp_dir
  @moduletag :capture_log

  import Portal.PrecompiledFixtures
  import Portal.PrecompiledTrust, except: [payload: 1, payload: 3]
  import Portal.Test.ReportFixtures, only: [body: 0]

  alias Portal.Precompiled.{Batches, Manifests, Roots, Signer, SigningKeys, Stream}

  @file_sha "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"

  setup %{tmp_dir: dir} do
    Signer.reset_node_state()
    put_env!(Manifests, format: 2)
    for s <- [:official, :beta], do: true = :ets.delete_all_objects(Stream.memo(s))

    path = Path.join(dir, "local.key")
    local = Signer.Local.generate_file!(path, :p256)
    pub = Base.url_decode64!(local.public, padding: false)
    lk = %{type: "ecdsa-p256-sha256", keyid: local.keyid, public: pub}
    merge_env!(Signer, kms_keys: nil, local_key_path: path)

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    %{s1: lk, now: now, dir: dir}
  end

  defp both_batches(c) do
    chain = beta_chain!(c)
    ingest_with_artifact()
    {:ok, _first} = Portal.BatchHooks.build_and_sign()
    {:ok, official} = Portal.BatchHooks.build_and_sign()
    {:ok, beta} = Batches.build_and_sign(:beta)
    {chain, official, beta}
  end

  defp sequence(conn), do: conn |> json_response(200) |> Map.fetch!("payload") |> decode_seq()

  defp decode_seq(payload),
    do: payload |> Base.url_decode64!(padding: false) |> JSON.decode!() |> Map.fetch!("sequence")

  test "beta root.json is the next root, official root.json is not", c do
    {%{next: next}, _, _} = both_batches(c)

    assert response(get(build_conn(), "/api/precompiled/beta/root.json"), 200) == next
    refute response(get(build_conn(), "/api/precompiled/root.json"), 200) == next
    assert get(build_conn(), "/api/precompiled/roots/2").status == 404
    assert get(build_conn(), "/api/precompiled/beta/roots/2").status == 200
  end

  test "beta batch.json serves the beta table", c do
    {_, official, _beta} = both_batches(c)

    assert sequence(get(build_conn(), "/api/precompiled/beta/batch.json")) ==
             Batches.latest(:beta).sequence

    assert sequence(get(build_conn(), "/api/precompiled/batch.json")) == official.sequence
    refute official.sequence == Batches.latest(:beta).sequence
  end

  test "beta batches/:sequence serves the beta table only", c do
    {_, official, beta} = both_batches(c)
    assert official.sequence > beta.sequence

    conn = get(build_conn(), "/api/precompiled/beta/batches/#{beta.sequence}.json")
    assert sequence(conn) == beta.sequence

    assert get(build_conn(), "/api/precompiled/beta/batches/#{official.sequence}.json").status ==
             404

    assert get(build_conn(), "/api/precompiled/batches/#{official.sequence}.json").status == 200
  end

  test "beta renders live a package no beta batch names", c do
    beta_chain!(c)
    {:ok, beta} = Batches.build_and_sign(:beta)
    ingest_with_artifact()
    {:ok, official} = Portal.BatchHooks.build_and_sign()
    [name] = official |> Batches.manifests() |> Map.keys()
    refute Map.has_key?(Batches.manifests(beta), name)

    assert %{"format" => 3} =
             build_conn()
             |> get("/api/precompiled/beta/manifests/#{name}.json")
             |> json_response(200)
  end

  test "beta manifests are format 3; official are format 2", c do
    {_, official, _} = both_batches(c)
    [name] = official |> Batches.manifests() |> Map.keys()

    assert %{"format" => 3} =
             build_conn()
             |> get("/api/precompiled/beta/manifests/#{name}.json")
             |> json_response(200)

    assert %{"format" => 2} =
             build_conn() |> get("/api/precompiled/manifests/#{name}.json") |> json_response(200)
  end

  test "by-sha is per format", c do
    {_, official, beta} = both_batches(c)
    [sha3] = beta |> Batches.manifests() |> Map.values()
    [sha2] = official |> Batches.manifests() |> Map.values()

    assert get(build_conn(), "/api/precompiled/beta/manifests/by-sha/#{sha3}.json").status == 200
    assert get(build_conn(), "/api/precompiled/manifests/by-sha/#{sha3}.json").status == 404
    assert get(build_conn(), "/api/precompiled/manifests/by-sha/#{sha2}.json").status == 200
    assert get(build_conn(), "/api/precompiled/beta/manifests/by-sha/#{sha2}.json").status == 404
  end

  test "beta keys/signing.json is the list the next root verifies", c do
    both_batches(c)
    conn = get(build_conn(), "/api/precompiled/beta/keys/signing.json")
    {:ok, _, _, root} = Roots.latest(:beta)
    assert {:ok, _} = SigningKeys.verify(response(conn, 200), root)
  end

  test "beta files and reports reach the same actions", c do
    both_batches(c)
    assert get(build_conn(), "/api/precompiled/beta/files/#{@file_sha}").status == 200

    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> post("/api/precompiled/beta/reports", Jason.encode!(body()))

    assert %{"id" => _} = json_response(conn, 201)
  end

  test "beta off: every beta route 404s", c do
    both_batches(c)
    empty = Path.join(c.dir, "roots-next-empty")
    File.mkdir_p!(empty)
    roots_next_dir!(empty)

    for path <- ["root.json", "batch.json", "files/#{@file_sha}", "keys/signing.json"] do
      assert build_conn() |> get("/api/precompiled/beta/#{path}") |> json_response(404)
    end

    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/precompiled/beta/reports", Jason.encode!(body()))

    assert json_response(conn, 404)
    assert build_conn() |> delete("/api/precompiled/beta/reports/x") |> json_response(404)
  end
end
