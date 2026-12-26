defmodule Portal.Precompiled.BatchesTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledFixtures
  import ExUnit.CaptureLog, only: [with_log: 1]
  alias Portal.ArtifactStore
  alias Portal.Precompiled.{Batches, Envelope, Keys, Manifests}

  # The one file `ingest_with_artifact/1` stores.
  @artifact_sha "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"

  @lv_lock %{"phoenix_live_view" => %{"version" => "1.1.0", "checksum" => "lv"}}

  setup %{tmp_dir: dir} do
    %{key: key} = Portal.PrecompiledTrust.signing_key!(dir)
    %{key: key, dir: dir}
  end

  test "without a key, no batch", %{} do
    Portal.PrecompiledTrust.key_paths!([])
    assert {:error, :no_signer} = Portal.BatchHooks.build_and_sign()
    assert Batches.latest() == nil
  end

  test "with a configured but unreadable key, the failure is distinct and loud" do
    missing =
      Path.join(System.tmp_dir!(), "missing-signing-key-#{System.unique_integer([:positive])}")

    Portal.PrecompiledTrust.key_paths!([missing])

    {result, log} =
      with_log(fn ->
        Portal.BatchHooks.build_and_sign()
      end)

    assert {:error, {:refused, _}} = result
    assert Batches.latest() == nil
    assert log =~ "[error]"
    assert log =~ missing
  end

  describe "keys against the served root" do
    test "two keys sign every batch; each verifies alone", %{key: key, tmp_dir: dir} do
      next = Keys.generate()
      next_path = Path.join(dir, "batch.key")
      Keys.write!(next_path, next)
      Portal.PrecompiledTrust.key_paths!([Path.join(dir, "signing.key"), next_path])
      ingest_with_artifact()
      assert {:ok, batch} = Portal.BatchHooks.build_and_sign()
      env = batch |> Batches.envelope() |> JSON.decode!()
      assert Enum.map(env["signatures"], & &1["keyid"]) == [key.keyid, next.keyid]
      assert {:ok, _} = Envelope.verify_legacy(env, %{key.keyid => key.public}, 1)
      assert {:ok, _} = Envelope.verify_legacy(env, %{next.keyid => next.public}, 1)
    end

    # A key the served root does not name signs nothing.
    test "refuses to sign when the loaded keys cannot meet the served root's batch threshold",
         %{tmp_dir: dir} do
      stranger = Keys.generate()
      path = Path.join(dir, "stranger.key")
      Keys.write!(path, stranger)
      Portal.PrecompiledTrust.key_paths!([path])
      ingest_with_artifact()

      {result, log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
      assert {:error, {:refused, _}} = result
      assert Batches.latest() == nil
      assert log =~ "[error]"
      assert log =~ "batch role"
    end

    test "a batch role of threshold 2 needs both keys loaded", %{tmp_dir: dir} do
      a = Keys.generate()
      b = Keys.generate()
      Keys.write!(Path.join(dir, "a.key"), a)
      Keys.write!(Path.join(dir, "b.key"), b)
      expires = DateTime.add(DateTime.utc_now(), 365, :day)

      root =
        Portal.PrecompiledTrust.root_envelope(
          %{version: 1, expires: expires, root: [a], batch: [a, b], batch_threshold: 2},
          [a]
        )

      Portal.PrecompiledTrust.write_roots!(Path.join(dir, "t2"), [root])
      ingest_with_artifact()
      Portal.PrecompiledTrust.key_paths!([Path.join(dir, "a.key")])
      assert {:error, {:refused, _}} = Portal.BatchHooks.build_and_sign()
      Portal.PrecompiledTrust.key_paths!([Path.join(dir, "a.key"), Path.join(dir, "b.key")])
      assert {:ok, _} = Portal.BatchHooks.build_and_sign()
    end

    test "no served root, no batch", %{tmp_dir: dir} do
      Portal.PrecompiledTrust.roots_dir!(Path.join(dir, "nothing"))
      ingest_with_artifact()
      {result, log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
      assert {:error, :no_served_root} = result
      assert log =~ "no served root"
    end
  end

  describe "signed through the signer" do
    @kms_s1 "projects/p/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/1"
    @kms_s2 "projects/p/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/2"

    setup %{tmp_dir: dir} do
      alias Portal.PrecompiledTrust, as: T
      alias Portal.Test.FakeGcp

      Portal.Precompiled.Signer.Kms.reset()
      on_exit(&Portal.Precompiled.Signer.Kms.reset/0)
      fake = FakeGcp.start()
      s1 = FakeGcp.add_kms_key(fake, @kms_s1, :p256)
      s2 = FakeGcp.add_kms_key(fake, @kms_s2, :p256)

      T.put_env!(Portal.Precompiled.Signer,
        kms_url: fake.base_url,
        credential_path: FakeGcp.credential!(dir, fake),
        backoff_ms: [0, 0, 0],
        kms_keys: "#{@kms_s1}=#{s1.keyid}",
        local_key_path: nil,
        env: :test
      )

      now = DateTime.utc_now()
      [ra, rb] = [T.key(), T.key()]
      i1 = T.p256_key()

      root =
        T.tiered_root_envelope(
          %{
            version: 1,
            expires: DateTime.add(now, 300, :day),
            root: [ra, rb],
            root_threshold: 2,
            intermediate: [i1]
          },
          [ra, rb]
        )

      T.write_roots!(Path.join(dir, "tiered"), [root])

      T.store_list!(
        T.list_envelope(
          %{
            version: 1,
            issued: DateTime.add(now, -60),
            expires: DateTime.add(now, 30, :day),
            keys: [{s1, "active"}, {s2, "active"}]
          },
          [i1]
        )
      )

      %{fake: fake, s1: s1, s2: s2, i1: i1, now: now}
    end

    test "a tiered root: the KMS signature, its digest and the key version name are stored",
         %{s1: s1} do
      ingest_with_artifact()
      assert {:ok, batch} = Portal.BatchHooks.build_and_sign()
      assert batch.signer_refs == [@kms_s1]

      assert batch.signed_digest ==
               Base.encode16(
                 :crypto.hash(:sha256, Envelope.prefix(:batch) <> batch.payload),
                 case: :lower
               )

      {:ok, pk} =
        Portal.Precompiled.PublicKey.from_entry(Portal.PrecompiledTrust.entry(s1), s1.keyid)

      assert {:ok, payload, [_]} =
               Envelope.verify(
                 Batches.envelope(batch),
                 Envelope.prefix(:batch),
                 %{
                   s1.keyid => pk
                 },
                 1
               )

      assert payload == batch.payload
      assert [stored] = Ash.read!(Portal.Precompiled.Batch, domain: Portal.Precompiled)
      assert stored.signer_refs == [@kms_s1] and stored.signed_digest == batch.signed_digest
    end

    test "a signature by the wrong key for its keyid stores nothing", %{s1: s1} do
      ingest_with_artifact()

      Portal.PrecompiledTrust.merge_env!(Portal.Precompiled.Signer,
        kms_keys: "#{@kms_s2}=#{s1.keyid}"
      )

      {result, log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
      assert {:error, {:refused, msg}} = result
      assert msg =~ "does not verify"
      assert log =~ "does not verify"
      assert Batches.latest() == nil
    end

    # The list job stores a list revoking the signing key while KMS is still answering.
    test "a list revoking the signing key, stored while KMS signs: nothing stored", c do
      alias Portal.PrecompiledTrust, as: T
      ingest_with_artifact()
      Portal.Test.FakeGcp.fail(c.fake, ":asymmetricSign", [{:status, 503}])
      T.merge_env!(Portal.Precompiled.Signer, backoff_ms: [1_000, 0, 0])
      task = Task.async(fn -> Portal.BatchHooks.build_and_sign() end)
      wait_sign_call(c.fake)

      revoking =
        T.list_envelope(
          %{
            version: 2,
            issued: DateTime.add(c.now, -30),
            expires: DateTime.add(c.now, 30, :day),
            keys: [{c.s1, "revoked"}, {c.s2, "active"}]
          },
          [c.i1]
        )

      {:ok, _v, _b, root} = Portal.Precompiled.Roots.latest()

      assert {:ok, :stored} =
               Portal.Precompiled.SigningKeys.store(revoking, root, DateTime.utc_now())

      {result, log} = with_log(fn -> Task.await(task, 10_000) end)
      assert {:error, {:refused, msg}} = result
      assert msg =~ "signing key list"
      assert log =~ "not stored"
      assert Batches.latest() == nil
    end

    test "KMS unavailable stores nothing", %{fake: fake} do
      ingest_with_artifact()
      Portal.Test.FakeGcp.fail(fake, ":asymmetricSign", List.duplicate({:status, 503}, 4))
      {result, _log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
      assert {:error, :kms_unavailable} = result
      assert Batches.latest() == nil
    end

    test "a key the list does not name refuses before any render", %{fake: fake} do
      ingest_with_artifact()
      other = Portal.PrecompiledTrust.p256_key()

      Portal.PrecompiledTrust.merge_env!(Portal.Precompiled.Signer,
        kms_keys: "#{@kms_s1}=#{other.keyid}"
      )

      {result, _log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
      assert {:error, {:refused, "signing key " <> _}} = result
      assert Batches.latest() == nil
      assert Portal.Test.FakeGcp.sign_calls(fake) == []
    end
  end

  test "dark: the legacy batch records its digest and no signer name" do
    ingest_with_artifact()
    assert {:ok, batch} = Portal.BatchHooks.build_and_sign()
    assert batch.signer_refs == []

    assert batch.signed_digest ==
             Base.encode16(:crypto.hash(:sha256, Envelope.prefix(:batch) <> batch.payload),
               case: :lower
             )
  end

  test "signs a batch naming every package's manifest hash", %{key: key} do
    result = ingest_with_artifact()
    name = result["package"]["name"]
    assert {:ok, batch} = Portal.BatchHooks.build_and_sign()
    assert batch.sequence == 1
    assert batch.manifest_count == 1

    assert {:ok, payload} =
             Envelope.verify_legacy(Batches.envelope(batch), %{key.keyid => key.public}, 1)

    doc = JSON.decode!(payload)
    assert doc["version"] == 1 and doc["sequence"] == 1

    assert DateTime.diff(
             DateTime.from_iso8601(doc["expires"]) |> elem(1),
             DateTime.from_iso8601(doc["issued"]) |> elem(1),
             :hour
           ) == 24

    sha = doc["manifests"][name]
    {:ok, bytes} = Manifests.read(sha)
    {:ok, ^bytes} = Manifests.render(name)
    assert Batches.manifests(batch) == %{name => sha}
  end

  # Hex allows names such as `addressBook`; the client refuses them, so a
  # batch never names one, and one never stops a batch.
  test "a package whose name is not lowercase is left out; the batch still signs", %{key: key} do
    run = ingest_with_artifact()
    name = run["package"]["name"]
    camel = "addressBook"
    ingest_toolchain_build(camel, "0.3.0")
    ingest_toolchain_build("yEnc", "0.3.0")
    assert camel in Portal.Catalog.packages_with_precompiled_files()

    {result, log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
    assert {:ok, batch} = result
    assert Batches.manifests(batch) |> Map.keys() == [name]
    assert batch.manifest_count == 1
    assert Batches.latest().sequence == batch.sequence

    assert {:ok, _} =
             Envelope.verify_legacy(Batches.envelope(batch), %{key.keyid => key.public}, 1)

    assert log =~ "[warning]"

    assert log =~
             "2 packages left out of the batch: names not lowercase Hex names (addressBook, yEnc)"
  end

  test "the warning names at most ten left-out packages" do
    names = for i <- 1..11, do: "camelCase#{<<?a + i - 1>>}"
    Enum.each(names, &ingest_toolchain_build(&1, "0.3.0"))

    {result, log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
    assert {:ok, batch} = result
    assert Batches.manifests(batch) == %{}

    shown = names |> Enum.sort() |> Enum.take(10) |> Enum.join(", ")

    assert log =~
             "11 packages left out of the batch: names not lowercase Hex names (#{shown}, ...)"

    refute log =~ "camelCasek"
  end

  # One map, `manifests`, names every package's manifest, a run's and a
  # toolchain build's alike; the payload has no other manifest map.
  test "the payload keeps version 1 and names every manifest in manifests alone" do
    run = ingest_with_artifact()
    name = run["package"]["name"]
    tc_only = "tc_batch_#{System.unique_integer([:positive])}"
    ingest_toolchain_build(tc_only, "0.3.0")
    raw = "raw_#{System.unique_integer([:positive])}"

    # The fixture run as it is: no package checksum or compile_env, so no
    # build a client can match and no manifest at all.
    "../../support/fixtures/result.json"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
    |> put_in(["package", "name"], raw)
    |> Map.put("run_id", "#{raw}-run")
    |> ingest_with_artifact()

    # The package with files and no manifest is left out quietly: legacy
    # runs like it would otherwise log a line each in every batch.
    {{:ok, batch}, log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
    refute log =~ raw
    refute log =~ "Dropping"
    assert raw in Portal.Catalog.packages_with_precompiled_files()
    doc = JSON.decode!(batch.payload)

    assert doc["version"] == 1

    assert doc |> Map.drop(["content", "systems", "release_index"]) |> Map.keys() |> Enum.sort() ==
             ["expires", "issued", "manifests", "otp_compiler_floors", "sequence", "version"]

    assert doc["otp_compiler_floors"] ==
             %{"27" => "27.3.4.21", "28" => "28.5.0.10", "29" => "29.2"}

    assert doc["manifests"] |> Map.keys() |> Enum.sort() == Enum.sort([name, tc_only])

    for package <- [name, tc_only] do
      {:ok, bytes} = Manifests.read(doc["manifests"][package])
      assert {:ok, ^bytes} = Manifests.render(package)
      assert JSON.decode!(bytes)["format"] == 3
    end

    assert Batches.manifests(batch) == doc["manifests"]
    assert batch.manifest_count == 2
  end

  test "sequence increments and latest is the newest" do
    ingest_with_artifact()
    {:ok, b1} = Portal.BatchHooks.build_and_sign()
    {:ok, b2} = Portal.BatchHooks.build_and_sign()
    assert b2.sequence == b1.sequence + 1
    assert Batches.latest().sequence == b2.sequence
    assert Batches.get(b1.sequence).id == b1.id
  end

  test "sequence is unique" do
    ingest_with_artifact()
    {:ok, b1} = Portal.BatchHooks.build_and_sign()

    attrs = %{
      sequence: b1.sequence,
      issued_at: b1.issued_at,
      expires_at: b1.expires_at,
      payload: b1.payload,
      signatures: b1.signatures,
      manifest_count: 0
    }

    assert {:error, %Ash.Error.Invalid{}} =
             Portal.Precompiled.Batch
             |> Ash.Changeset.for_create(:create, attrs)
             |> Ash.create(domain: Portal.Precompiled)
  end

  describe "a package whose inputs did not change since the last batch" do
    test "is not loaded again, and the batch names the same stored bytes" do
      run = ingest_with_artifact()
      name = run["package"]["name"]
      ingest_toolchain_build("tc_memo_a_#{System.unique_integer([:positive])}", "0.1.0")
      ingest_toolchain_build("tc_memo_b_#{System.unique_integer([:positive])}", "0.1.0")

      {first, {:ok, b1}} = count_queries(fn -> Portal.BatchHooks.build_and_sign() end)
      {second, {:ok, b2}} = count_queries(fn -> Portal.BatchHooks.build_and_sign() end)

      assert Batches.manifests(b2) == Batches.manifests(b1)
      assert map_size(Batches.manifests(b2)) == 3
      assert_stored_bytes_are_fresh_renders(b2)
      assert Map.has_key?(Batches.manifests(b2), name)

      # Three packages took a handful of queries each the first time.
      # The second batch reads the fingerprints (before and after), the
      # package list, the systems table and the release index's read set
      # (S10 round 5), records the named shas in one statement, and signs:
      # a count that does not grow with the catalog.
      assert first > 12
      assert second <= 10, "second batch ran #{second} queries"
    end

    # Its member exists only in the object store: listed while serving, and a
    # reused sha after serving stops would list a file the host cannot serve.
    test "a batch rendered while serving is not reused after serving turns off" do
      name = "tc_memo_serve_#{System.unique_integer([:positive])}"
      build = ingest_toolchain_build(name, "0.1.0")
      [%{"sha256" => sha}] = build.file_manifest["ebin"]
      File.rm!(ArtifactStore.blob_path(sha))
      Portal.Test.ArtifactRemoteEnv.mark_verified(sha)

      Portal.Test.ArtifactRemoteEnv.put(:serve)
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert Map.has_key?(Batches.manifests(b1), name)

      Portal.Test.ArtifactRemoteEnv.put(:upload)
      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      refute Map.has_key?(Batches.manifests(b2), name)
    end

    # A verify that finds the object bad clears the mark: the evicted file can
    # no longer be served, so a remembered manifest must not list it.
    test "a cleared mark of a file with no local copy is not listed through the memo" do
      name = "tc_memo_clear_#{System.unique_integer([:positive])}"
      build = ingest_toolchain_build(name, "0.1.0")
      [%{"sha256" => sha}] = build.file_manifest["ebin"]
      File.rm!(ArtifactStore.blob_path(sha))
      Portal.Test.ArtifactRemoteEnv.mark_verified(sha)

      Portal.Test.ArtifactRemoteEnv.put(:serve)
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert Map.has_key?(Batches.manifests(b1), name)

      assert Portal.ArtifactStore.Remote.clear_verified([sha]) == [sha]
      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      refute Map.has_key?(Batches.manifests(b2), name)
    end

    test "a revoked run drops out of the next batch" do
      run = ingest_with_artifact()
      name = run["package"]["name"]
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert Map.has_key?(Batches.manifests(b1), name)

      {:ok, _} = Portal.Catalog.revoke_run(run["run_id"])

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      refute Map.has_key?(Batches.manifests(b2), name)
    end

    test "a raw rewrite of a result's file manifest in another transaction is picked up" do
      run = ingest_with_artifact()
      name = run["package"]["name"]
      {:ok, b1} = Portal.BatchHooks.build_and_sign()

      # What `Portal.Catalog.ManifestModeRepair` does: plain SQL, so
      # `updated_at` stays as it was.
      {:ok, _} =
        Repo.transaction(fn ->
          Repo.query!(
            """
            UPDATE catalog_system_results s
            SET beam_scan = jsonb_set(s.beam_scan, '{footprint,file_manifest,ebin,0,mode}', '33261')
            FROM catalog_runs r
            WHERE r.id = s.run_id AND r.run_id = $1
              AND s.beam_scan->'footprint'->'file_manifest' IS NOT NULL
            """,
            [run["run_id"]]
          )
        end)

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      assert Batches.manifests(b2)[name] != Batches.manifests(b1)[name]
      assert_stored_bytes_are_fresh_renders(b2)
    end

    test "a file that reaches the store after a batch is published by the next one" do
      run = ingest_with_artifact()
      name = run["package"]["name"]
      blob = ArtifactStore.blob_path(@artifact_sha)
      File.rm!(blob)

      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      refute Map.has_key?(Batches.manifests(b1), name)

      File.write!(blob, "precompiled-beam")

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      assert Map.has_key?(Batches.manifests(b2), name)
      assert_stored_bytes_are_fresh_renders(b2)
    end

    test "a manifest whose stored bytes went missing or wrong is stored again" do
      run = ingest_with_artifact()
      name = run["package"]["name"]
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      sha = Batches.manifests(b1)[name]
      File.write!(ArtifactStore.blob_path(sha), "wrong bytes")

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      assert Batches.manifests(b2)[name] == sha
      assert_stored_bytes_are_fresh_renders(b2)

      File.rm!(ArtifactStore.blob_path(sha))
      {:ok, b3} = Portal.BatchHooks.build_and_sign()
      assert Batches.manifests(b3)[name] == sha
      assert_stored_bytes_are_fresh_renders(b3)
    end
  end

  describe "lanes" do
    setup do
      old = Application.fetch_env(:portal, Batches)

      on_exit(fn ->
        case old do
          {:ok, value} -> Application.put_env(:portal, Batches, value)
          :error -> Application.delete_env(:portal, Batches)
        end
      end)

      names =
        for i <- 1..6 do
          name = "tc_lanes_#{i}_#{System.unique_integer([:positive])}"
          ingest_toolchain_build(name, "0.1.0")
          name
        end

      %{names: names}
    end

    test "a full render in lanes signs the bytes one lane signs", %{names: names} do
      Application.put_env(:portal, Batches, lanes: 1)
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      forget_memo()
      Application.put_env(:portal, Batches, lanes: 4)
      {:ok, b2} = Portal.BatchHooks.build_and_sign()

      assert Batches.manifests(b2) == Batches.manifests(b1)
      assert names -- Map.keys(Batches.manifests(b2)) == []
      assert_stored_bytes_are_fresh_renders(b2)
    end

    test "packages the last batch named small render beside each other" do
      Application.put_env(:portal, Batches, lanes: 3)
      {:ok, _} = Portal.BatchHooks.build_and_sign()
      forget_memo()

      {renders, {:ok, batch}} = render_spans(fn -> Portal.BatchHooks.build_and_sign() end)

      assert most_at_once(renders) > 1
      assert_stored_bytes_are_fresh_renders(batch)
    end

    # A process gets a copy of everything its function closes over, made by
    # the process that starts it, one after another. A lane handed the whole
    # fingerprint map (14k entries, ~2 MB on production) costs ~0.7 ms per
    # package that way: ~10 s of copying per batch before any work. So each
    # fingerprint travels with its own package, once per phase.
    test "a lane is handed its own packages' fingerprints, never the map", %{names: names} do
      Application.put_env(:portal, Batches, lanes: 4)
      {:ok, _} = Portal.BatchHooks.build_and_sign()
      fingerprints = Portal.Catalog.precompiled_fingerprints()
      assert Enum.all?(names, &Map.has_key?(fingerprints, &1))

      # The memo check alone, then the memo check and a render of everything.
      for forget? <- [false, true] do
        if forget?, do: forget_memo()
        {copies, {:ok, _}} = spawned_copies(MapSet.new(Map.values(fingerprints)), &build/0)

        assert copies <= 2 * map_size(fingerprints),
               "lanes were handed #{copies} copies of #{map_size(fingerprints)} fingerprints"
      end
    end

    # As `NCC_PRECOMPILED_BATCH_LANES` sets it; anything else is the default.
    test "lanes may be a string, and one lane renders one package at a time" do
      Application.put_env(:portal, Batches, lanes: "1")
      {:ok, _} = Portal.BatchHooks.build_and_sign()
      forget_memo()
      {one, {:ok, _}} = render_spans(fn -> Portal.BatchHooks.build_and_sign() end)
      assert most_at_once(one) == 1

      forget_memo()
      Application.put_env(:portal, Batches, lanes: "none")
      {default, {:ok, _}} = render_spans(fn -> Portal.BatchHooks.build_and_sign() end)
      assert most_at_once(default) > 1
    end

    # The first batch knows no package's size, so it may not run two
    # renders at once, nor may a batch whose heavy packages each fill the
    # budget; heavy ones within it render beside each other.
    test "packages of unknown size, or heavy past the budget, render one at a time" do
      Application.put_env(:portal, Batches, lanes: 3)
      {first, {:ok, _}} = render_spans(fn -> Portal.BatchHooks.build_and_sign() end)
      assert map_size(first) >= 6
      assert most_at_once(first) == 1

      forget_memo()
      Application.put_env(:portal, Batches, lanes: 3, heavy_bytes: 1, heavy_budget_bytes: 1)
      {heavy, {:ok, batch}} = render_spans(fn -> Portal.BatchHooks.build_and_sign() end)
      assert map_size(heavy) >= 6
      assert most_at_once(heavy) == 1
      assert_stored_bytes_are_fresh_renders(batch)

      forget_memo()
      Application.put_env(:portal, Batches, lanes: 3, heavy_bytes: 1)
      {within, {:ok, _}} = render_spans(fn -> Portal.BatchHooks.build_and_sign() end)
      assert most_at_once(within) > 1
    end

    # The first batch after the single manifest format deploys renders
    # everything (an empty memo) while the newest batch is still one an older
    # release signed: its `manifests` named documents of a retired, much
    # smaller shape. Weighed by those, every package would look light and the
    # renders would start together. Only a sha a batch named under the current
    # format weighs; any other is a size nobody knows.
    test "a newest batch of a retired format weighs no render", %{names: names} do
      retired =
        Map.new(names, fn name ->
          {:ok, sha} = Manifests.store(~s({"versions":{"0.1.0":{}},"name":"#{name}"}))

          Portal.Repo.query!(
            "INSERT INTO precompiled_manifest_refs (sha256, format, first_sequence) " <>
              "VALUES ($1, 1, 1) ON CONFLICT DO NOTHING",
            [sha]
          )

          {name, sha}
        end)

      insert_retired_batch!(retired)

      # The retired documents are far under `heavy_bytes`; every current one
      # is over it, and over the budget too.
      Application.put_env(:portal, Batches, lanes: 3, heavy_bytes: 200, heavy_budget_bytes: 200)
      {spans, {:ok, batch}} = render_spans(fn -> Portal.BatchHooks.build_and_sign() end)

      assert map_size(spans) >= 6
      assert most_at_once(spans) == 1

      for name <- names do
        {:ok, bytes} = Manifests.read(Batches.manifests(batch)[name])
        assert byte_size(bytes) > 200
      end
    end
  end

  # A batch row as an older release signed it, its `manifests` naming
  # `retired`, without a signature anyone checks here.
  defp insert_retired_batch!(retired) do
    now = DateTime.utc_now()

    Portal.Precompiled.Batch
    |> Ash.Changeset.for_create(:create, %{
      sequence: 1,
      issued_at: now,
      expires_at: DateTime.add(now, 1, :day),
      payload: JSON.encode!(%{"version" => 1, "sequence" => 1, "manifests" => retired}),
      signatures: [],
      manifest_count: map_size(retired)
    })
    |> Ash.create!(domain: Portal.Precompiled)
  end

  defp build, do: Portal.BatchHooks.build_and_sign()

  # How many copies of `values` the processes that `fun` starts, and the
  # processes they start, were handed: in their start arguments, closures
  # included, and in every message they received. What `fun`'s own process
  # receives (the lanes' results) is not counted.
  defp spawned_copies(values, fun) do
    me = self()

    task =
      Task.async(fn ->
        receive do
          :go -> fun.()
        end
      end)

    1 = :erlang.trace(task.pid, true, [:procs, :receive, :set_on_spawn, {:tracer, me}])
    send(task.pid, :go)
    result = Task.await(task, :infinity)
    copies = drain_copies(task.pid, values, 0)
    {copies, result}
  end

  defp drain_copies(root, values, n) do
    receive do
      {:trace, _parent, :spawn, _child, {_m, _f, args}} ->
        drain_copies(root, values, n + count_in(args, values))

      {:trace, pid, :receive, message} when pid != root ->
        drain_copies(root, values, n + count_in(message, values))

      {:trace, _pid, _event, _info} ->
        drain_copies(root, values, n)

      {:trace, _pid, _event, _info, _extra} ->
        drain_copies(root, values, n)
    after
      100 -> n
    end
  end

  defp count_in(term, values) when is_binary(term),
    do: if(MapSet.member?(values, term), do: 1, else: 0)

  defp count_in(term, values) when is_list(term), do: count_list(term, values, 0)

  defp count_in(term, values) when is_tuple(term),
    do: term |> Tuple.to_list() |> count_in(values)

  defp count_in(term, values) when is_map(term),
    do: term |> Map.to_list() |> count_in(values)

  defp count_in(term, values) when is_function(term) do
    {:env, env} = :erlang.fun_info(term, :env)
    count_in(env, values)
  end

  defp count_in(_term, _values), do: 0

  # A list may be improper.
  defp count_list([head | tail], values, n),
    do: count_list(tail, values, n + count_in(head, values))

  defp count_list([], _values, n), do: n
  defp count_list(tail, values, n), do: n + count_in(tail, values)

  # What a node that never ran a batch has: an empty memo.
  defp forget_memo, do: true = :ets.delete_all_objects(Portal.Precompiled.Batches.Memo)

  # The time from the first to the last Ash query of each process `fun`
  # starts, other than this one: a render's span, since rendering is what
  # reads through Ash outside the calling process.
  defp render_spans(fun) do
    id = {__MODULE__, make_ref()}
    me = self()
    table = :ets.new(:render_spans, [:public, :bag])

    :ok =
      :telemetry.attach(
        id,
        [:portal, :repo, :query],
        fn _event, _measurements, meta, _ ->
          if self() != me and me in Process.get(:"$callers", []) and meta[:source] != nil,
            do: :ets.insert(table, {self(), System.monotonic_time()})
        end,
        nil
      )

    try do
      result = fun.()

      spans =
        table
        |> :ets.tab2list()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {pid, times} -> {pid, {Enum.min(times), Enum.max(times)}} end)

      {spans, result}
    after
      :telemetry.detach(id)
    end
  end

  # The most spans that overlap at one time.
  defp most_at_once(spans) do
    spans
    |> Map.values()
    |> Enum.flat_map(fn {from, to} -> [{from, 1}, {to, -1}] end)
    |> Enum.sort_by(fn {at, step} -> {at, step} end)
    |> Enum.scan(0, fn {_at, step}, n -> n + step end)
    |> Enum.max(fn -> 0 end)
  end

  describe "a package with config variants" do
    setup do
      drop_legacy_identity_index!()
      name = "cvb_#{System.unique_integer([:positive])}"

      # A LiveView closure: each build is served only on its own mark.
      default =
        ingest_toolchain_build(name, "1.0.0",
          deps_lock: @lv_lock,
          compile_env: lv_default_env(),
          compile_env_rule: 1
        )

      %{name: name, default: default}
    end

    defp signed_builds(batch, name) do
      case Batches.manifests(batch)[name] do
        nil ->
          []

        sha ->
          {:ok, bytes} = Manifests.read(sha)
          JSON.decode!(bytes)["versions"]["1.0.0"]["builds"]
      end
    end

    defp variant!(name, config_variant) do
      ingest_toolchain_build(name, "1.0.0",
        config_variant: config_variant,
        deps_lock: @lv_lock,
        compile_env: overlay_env(config_variant),
        compile_env_rule: 1
      )
    end

    test "the batch signs the bytes the manifest route serves", %{name: name} do
      variant!(name, "phx_dev")

      assert {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = JSON.decode!(batch.payload)["manifests"][name]
      {:ok, bytes} = Manifests.read(sha)
      assert length(JSON.decode!(bytes)["versions"]["1.0.0"]["builds"]) == 2
      assert {:ok, ^bytes} = Manifests.render(name)
      assert_stored_bytes_are_fresh_renders(batch)
    end

    test "adding a variant renders the package again", %{name: name} do
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert length(signed_builds(b1, name)) == 1

      variant!(name, "phx_prod")

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      assert Batches.manifests(b2)[name] != Batches.manifests(b1)[name]
      assert length(signed_builds(b2, name)) == 2
      assert_stored_bytes_are_fresh_renders(b2)
    end

    test "revoking the default withdraws its variants in the same batch", ctx do
      variant!(ctx.name, "phx_prod")
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert length(signed_builds(b1, ctx.name)) == 2

      ctx.default |> Ash.Changeset.for_update(:revoke, %{}) |> Ash.update!(domain: Portal.Catalog)

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      assert signed_builds(b2, ctx.name) == []
      refute Map.has_key?(Batches.manifests(b2), ctx.name)
    end

    test "a default whose mark is lost in another transaction withdraws its variants", ctx do
      variant!(ctx.name, "phx_prod")
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert length(signed_builds(b1, ctx.name)) == 2

      # A raw upsert's leftover mark: `updated_at` stays as it was.
      {:ok, _} =
        Repo.transaction(fn ->
          Repo.query!(
            "UPDATE catalog_toolchain_builds SET compile_env_run_id = 'tc-stale' WHERE id = $1",
            [Ecto.UUID.dump!(ctx.default.id)]
          )
        end)

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      assert signed_builds(b2, ctx.name) == []
      refute Map.has_key?(Batches.manifests(b2), ctx.name)
    end

    test "a variant whose own mark is lost is withdrawn alone", ctx do
      variant = variant!(ctx.name, "phx_prod")
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      assert length(signed_builds(b1, ctx.name)) == 2

      {:ok, _} =
        Repo.transaction(fn ->
          Repo.query!(
            "UPDATE catalog_toolchain_builds SET compile_env_run_id = 'tc-stale' WHERE id = $1",
            [Ecto.UUID.dump!(variant.id)]
          )
        end)

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      assert [build] = signed_builds(b2, ctx.name)
      refute Map.has_key?(build["build"], "config_variant")
      assert_stored_bytes_are_fresh_renders(b2)
    end
  end

  test "a package whose manifest fails to store is dropped with a warning" do
    result = ingest_with_artifact()
    name = result["package"]["name"]

    # Ingestion already landed the package's own artifact under the real
    # store dir, so render/1 succeeds. Make the store dir unwritable only
    # for the manifest put: present?/read of the existing blob only needs
    # read+execute, but ArtifactStore.put's staging write needs write too,
    # so that's the step that fails -- not render/1 finding nothing.
    store_dir = ArtifactStore.path()

    # The fixture renders the same bytes in every test, and a store that
    # already holds them is not written again, so take them out first.
    {:ok, bytes} = Manifests.render(name)

    _ =
      File.rm(ArtifactStore.blob_path(Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)))

    on_exit(fn -> File.chmod!(store_dir, 0o755) end)
    File.chmod!(store_dir, 0o500)

    {result, log} =
      with_log(fn ->
        Portal.BatchHooks.build_and_sign()
      end)

    assert {:ok, batch} = result
    assert batch.manifest_count == 0
    assert log =~ name
    assert log =~ "[warning]"
    assert log =~ "eacces"
  end

  describe "content origins" do
    setup do
      old = Application.get_env(:portal, :precompiled_content_origins)
      on_exit(fn -> Application.put_env(:portal, :precompiled_content_origins, old) end)
    end

    test "unset: the payload has no content field" do
      Application.put_env(:portal, :precompiled_content_origins, nil)
      ingest_with_artifact()
      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      refute Map.has_key?(JSON.decode!(batch.payload), "content")
    end

    test "set: content is signed into the payload", %{key: key} do
      Application.put_env(
        :portal,
        :precompiled_content_origins,
        "https://cdn.example,https://mirror.example/p"
      )

      ingest_with_artifact()
      {:ok, batch} = Portal.BatchHooks.build_and_sign()

      {:ok, payload} =
        Envelope.verify_legacy(Batches.envelope(batch), %{key.keyid => key.public}, 1)

      doc = JSON.decode!(payload)
      assert doc["content"] == ["https://cdn.example", "https://mirror.example/p"]
      assert doc["version"] == 1
    end

    test "invalid: the batch still signs, without content" do
      Application.put_env(:portal, :precompiled_content_origins, "http://cdn.example")
      ingest_with_artifact()
      {result, _log} = with_log(fn -> Portal.BatchHooks.build_and_sign() end)
      assert {:ok, batch} = result
      refute Map.has_key?(JSON.decode!(batch.payload), "content")
    end

    # Origins are a payload field, not a manifest input: changing them must
    # not need the memo busted, and must not be hidden by it.
    test "changing origins changes the next batch, and the memo still reuses manifests" do
      ingest_with_artifact()
      Application.put_env(:portal, :precompiled_content_origins, "https://cdn.example")
      {_, {:ok, b1}} = count_queries(fn -> Portal.BatchHooks.build_and_sign() end)
      Application.put_env(:portal, :precompiled_content_origins, "https://mirror.example")
      {second, {:ok, b2}} = count_queries(fn -> Portal.BatchHooks.build_and_sign() end)

      assert JSON.decode!(b2.payload)["content"] == ["https://mirror.example"]
      assert Batches.manifests(b2) == Batches.manifests(b1)
      assert second <= 10, "second batch ran #{second} queries"
      assert_stored_bytes_are_fresh_renders(b2)
    end
  end

  describe "the systems table" do
    defp abi_row!(system, version) do
      {:ok, _row} =
        Portal.Catalog.SystemAbi.observe(%{
          system_pkg: system,
          version: version,
          source: "lock",
          toolchain_pkg: "nerves_toolchain_aarch64_nerves_linux_gnu",
          toolchain_version: "15.3.1",
          otp: "28.1.2",
          libs: %{"libc.so.6" => ["GLIBC_2.17"]}
        })

      :ok
    end

    test "a batch names the table by the SHA-256 of the bytes stored for it" do
      ingest_toolchain_build("tc_sys_#{System.unique_integer([:positive])}", "0.1.0")
      abi_row!("nerves_system_rpi4", "2.2.2")

      assert {:ok, batch} = Portal.BatchHooks.build_and_sign()
      doc = JSON.decode!(batch.payload)

      assert doc["version"] == 1
      assert doc["systems"] =~ ~r/\A[0-9a-f]{64}\z/
      assert {:ok, body} = Portal.Precompiled.SystemAbi.stored(doc["systems"])
      assert Base.encode16(:crypto.hash(:sha256, body), case: :lower) == doc["systems"]
      assert {doc["systems"], body} == Portal.Precompiled.SystemAbi.render()
    end

    test "without rows the payload has no systems key" do
      ingest_toolchain_build("tc_nosys_#{System.unique_integer([:positive])}", "0.1.0")
      assert {:ok, batch} = Portal.BatchHooks.build_and_sign()
      refute Map.has_key?(JSON.decode!(batch.payload), "systems")
    end

    test "a new release changes the table and no manifest" do
      ingest_with_artifact()
      ingest_toolchain_build("tc_stable_#{System.unique_integer([:positive])}", "0.1.0")
      abi_row!("nerves_system_rpi4", "2.2.2")
      {:ok, b1} = Portal.BatchHooks.build_and_sign()

      abi_row!("nerves_system_rpi4", "2.3.0")
      {:ok, b2} = Portal.BatchHooks.build_and_sign()

      systems = &JSON.decode!(&1.payload)["systems"]
      assert systems.(b2) != systems.(b1)
      assert {:ok, _} = Portal.Precompiled.SystemAbi.stored(systems.(b1))
      assert {:ok, _} = Portal.Precompiled.SystemAbi.stored(systems.(b2))
      assert map_size(Batches.manifests(b2)) == 2
      assert Batches.manifests(b2) == Batches.manifests(b1)
    end
  end

  # Every manifest the batch names is in the store as exactly the bytes a
  # fresh render of the package gives now.
  defp assert_stored_bytes_are_fresh_renders(batch) do
    for {name, sha} <- Batches.manifests(batch) do
      assert {:ok, bytes} = Manifests.read(sha)
      assert {:ok, ^bytes} = Manifests.render(name)
    end
  end

  # Repo queries this process, and the processes it starts, run inside `fun`.
  defp count_queries(fun) do
    id = {__MODULE__, make_ref()}
    me = self()

    :ok =
      :telemetry.attach(
        id,
        [:portal, :repo, :query],
        fn _event, _measurements, _meta, pid ->
          if self() == pid or pid in Process.get(:"$callers", []),
            do: send(pid, {id, :query})
        end,
        me
      )

    try do
      result = fun.()
      {drain(id, 0), result}
    after
      :telemetry.detach(id)
    end
  end

  defp drain(id, n) do
    receive do
      {^id, :query} -> drain(id, n + 1)
    after
      0 -> n
    end
  end

  defp wait_sign_call(fake, n \\ 300) do
    cond do
      Portal.Test.FakeGcp.sign_calls(fake) != [] ->
        :ok

      n == 0 ->
        flunk("no sign call")

      true ->
        Process.sleep(10)
        wait_sign_call(fake, n - 1)
    end
  end
end
