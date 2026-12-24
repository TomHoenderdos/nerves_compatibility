defmodule Portal.Precompiled.SignerBetaTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  @moduletag :capture_log
  import Portal.PrecompiledTrust, except: [payload: 1, payload: 3]
  alias Portal.Precompiled.{BetaBatch, Envelope, PublicKey, Roots, Signer, SigningKeys}
  alias Portal.Test.FakeGcp

  @s1 "projects/p/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/1"

  setup %{tmp_dir: dir} do
    Signer.reset_node_state()
    Signer.Kms.reset()
    on_exit(&Signer.Kms.reset/0)
    fake = FakeGcp.start()
    s1 = FakeGcp.add_kms_key(fake, @s1, :p256)

    put_env!(Signer,
      kms_url: fake.base_url,
      credential_path: FakeGcp.credential!(dir, fake),
      backoff_ms: [0, 0, 0],
      kms_keys: "#{@s1}=#{s1.keyid}",
      local_key_path: nil,
      env: :test
    )

    key_paths!([])
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    c = %{fake: fake, s1: s1, now: now, dir: dir}
    Map.merge(c, beta_chain!(c))
  end

  defp payload(at, seq) do
    JSON.encode!(%{
      "version" => 1,
      "sequence" => seq,
      "issued" => DateTime.to_iso8601(at),
      "expires" => DateTime.to_iso8601(DateTime.add(at, 24, :hour)),
      "manifests" => %{}
    })
  end

  defp stored!(resource, seq, at) do
    resource
    |> Ash.Changeset.for_create(:create, %{
      sequence: seq,
      issued_at: at,
      expires_at: DateTime.add(at, 24, :hour),
      payload: "{}",
      signatures: [],
      manifest_count: 0
    })
    |> Ash.create!(domain: Portal.Precompiled)
  end

  test "a beta batch is signed by the KMS keys only and verifies under the next root", c do
    p = payload(c.now, 1)
    assert {:ok, s} = Signer.sign_batch(p, nil, now: c.now, stream: :beta)
    assert [%{"keyid" => kid}] = s.envelope["signatures"]
    assert kid == c.s1.keyid
    assert s.recheck.mode == :tiered
    assert s.recheck.stream == :beta
    assert s.signer_refs == [@s1]

    # As a 1.0 client holding the next root: the served list's keys, prefixed signatures.
    {:ok, 2, _bytes, root} = Roots.latest(:beta)
    {:ok, row} = SigningKeys.served(root, c.now)
    {:ok, list} = SigningKeys.verify(row.body, root)
    keys = SigningKeys.usable_keys(list, root)
    assert {:ok, ^p, [^kid]} = Envelope.verify(s.envelope, Envelope.prefix(:batch), keys, 1)

    # Confirmed against the next root, not the official one.
    assert :ok = Signer.confirm(s)
  end

  test "beta signs within 5 minutes of an official batch", c do
    assert {:ok, %{recheck: %{stream: :official}}} =
             Signer.sign_batch(payload(c.now, 1), nil, now: c.now)

    later = DateTime.add(c.now, 10)

    assert {:ok, %{recheck: %{stream: :beta}}} =
             Signer.sign_batch(payload(later, 1), nil, now: later, stream: :beta)

    # The beta has its own rate.
    first = stored!(BetaBatch, 1, later)
    again = DateTime.add(later, 10)

    assert {:error, {:refused, "beta: batch signing rate" <> _}} =
             Signer.sign_batch(payload(again, 2), first, now: again, stream: :beta)
  end

  test "beta sequence is checked against the beta table", c do
    insert_batch!(sequence: 40, issued_at: c.now)
    assert {:ok, _} = Signer.sign_batch(payload(c.now, 1), nil, now: c.now, stream: :beta)

    Signer.reset_node_state()

    assert {:error, {:refused, msg}} =
             Signer.sign_batch(payload(c.now, 41), nil, now: c.now, stream: :beta)

    assert msg =~ "newest stored + 1"
    assert "beta: " <> _ = msg
    assert {_at, "beta: " <> _, :error} = Signer.last_refusal()
  end

  test "the official signer is unchanged by a next root", c do
    assert {:ok, s} = Signer.sign_batch(payload(c.now, 1), nil, now: c.now)
    assert s.recheck.mode == :migration
    assert Enum.map(s.envelope["signatures"], & &1["keyid"]) == [c.b1.keyid, c.s1.keyid]
    assert s.signer_refs == [@s1]
    assert :ok = Signer.confirm(s)

    {:ok, pk} = PublicKey.from_entry(entry(c.s1), c.s1.keyid)

    assert {:ok, _, [_]} =
             Envelope.verify(s.envelope, Envelope.prefix(:batch), %{c.s1.keyid => pk}, 1)

    assert :ok = Signer.ready?()
    assert :ok = Signer.ready?(:beta)
  end
end
