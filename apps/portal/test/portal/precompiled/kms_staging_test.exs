defmodule Portal.Precompiled.KmsStagingTest do
  @moduledoc """
  Against a real staging Cloud KMS project (SOFTWARE P-256 keys), never
  production. Excluded by default; the owner runs it with the staging env set:

      KMS_STAGING_CREDENTIAL=<service account key file> \\
      KMS_STAGING_SIGNING_KEY=<batch key version name> \\
      KMS_STAGING_INTERMEDIATE_KEY=<intermediate key version name> \\
      KMS_STAGING_LIST_URL=https://<host>/<path>/signing/latest.json \\
      mix test apps/portal/test/portal/precompiled/kms_staging_test.exs --only kms

  The staging service account needs `roles/cloudkms.signer` and
  `roles/cloudkms.publicKeyViewer` on both staging keys. The test reads no
  other env, and writes the root and batch it made to its tmp dir.
  """
  use Portal.DataCase, async: false
  @moduletag :kms
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Envelope, PublicKey, Signer, SigningKeys}

  @env ~w(KMS_STAGING_CREDENTIAL KMS_STAGING_SIGNING_KEY KMS_STAGING_INTERMEDIATE_KEY KMS_STAGING_LIST_URL)

  setup do
    for v <- @env, System.get_env(v) in [nil, ""], do: flunk("#{v} is not set")

    Signer.reset_node_state()
    Signer.Kms.reset()
    on_exit(&Signer.Kms.reset/0)

    # The production client settings, not test.exs's zero backoff.
    merge_env!(Signer,
      kms_url: "https://cloudkms.googleapis.com",
      credential_path: System.fetch_env!("KMS_STAGING_CREDENTIAL"),
      backoff_ms: [1_000, 4_000, 16_000],
      timeout_ms: 10_000
    )

    :ok
  end

  test "real KMS: the job's list, a batch signed through KMS, verified under a staging tiered root",
       %{tmp_dir: dir} do
    s = System.fetch_env!("KMS_STAGING_SIGNING_KEY")
    i = System.fetch_env!("KMS_STAGING_INTERMEDIATE_KEY")
    assert {:ok, s_pem} = Signer.Kms.public_key_pem(s)
    assert {:ok, i_pem} = Signer.Kms.public_key_pem(i)
    assert {:ok, sk} = PublicKey.from_pem(s_pem)
    assert {:ok, ik} = PublicKey.from_pem(i_pem)

    [ra, rb] = [key(), key()]

    root =
      tiered_root_envelope(
        %{
          version: 1,
          expires: DateTime.add(DateTime.utc_now(), 300, :day),
          root: [ra, rb],
          root_threshold: 2,
          intermediate: [%{type: "ecdsa-p256-sha256", keyid: ik.keyid, public: ik.der}]
        },
        [ra, rb]
      )

    write_roots!(Path.join(dir, "roots"), [root])
    merge_env!(SigningKeys, url: System.fetch_env!("KMS_STAGING_LIST_URL"), allow_http: false)
    assert {:ok, _} = SigningKeys.fetch_and_store()

    merge_env!(Signer, kms_keys: "#{s}=#{sk.keyid}")
    now = DateTime.truncate(DateTime.utc_now(), :second)

    payload =
      JSON.encode!(%{
        "version" => 1,
        "sequence" => 1,
        "issued" => DateTime.to_iso8601(now),
        "expires" => DateTime.to_iso8601(DateTime.add(now, 24, :hour)),
        "manifests" => %{}
      })

    assert {:ok, %{envelope: env}} = Signer.sign_batch(payload, nil)
    assert {:ok, pk} = PublicKey.from_entry(sk.entry, sk.keyid)

    assert {:ok, ^payload, [_]} =
             Envelope.verify(env, Envelope.prefix(:batch), %{sk.keyid => pk}, 1)

    File.write!(Path.join(dir, "staging-batch.json"), JSON.encode!(env))
    File.write!(Path.join(dir, "staging-root.json"), root)
    IO.puts("staging root and batch written to #{dir}")
  end
end
