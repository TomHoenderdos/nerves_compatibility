defmodule Portal.Precompiled.SignerKmsTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{PublicKey, Signer}
  alias Portal.Test.FakeGcp

  @name "projects/p/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/1"

  setup %{tmp_dir: dir} do
    Signer.Kms.reset()
    on_exit(&Signer.Kms.reset/0)
    fake = FakeGcp.start()
    k = FakeGcp.add_kms_key(fake, @name, :p256)
    cred = FakeGcp.credential!(dir, fake)

    put_env!(Signer,
      kms_url: fake.base_url,
      credential_path: cred,
      backoff_ms: [0, 0, 0],
      timeout_ms: 500
    )

    %{fake: fake, k: k, cred: cred}
  end

  defp pk(k), do: elem(PublicKey.from_entry(entry(k), k.keyid), 1)

  test "signs SHA-256 of the message; the DER verifies over the message", %{k: k, fake: fake} do
    msg = "precompiled-batch\n" <> ~s({"sequence":1})
    assert {:ok, der} = Signer.Kms.sign(@name, msg)
    assert PublicKey.verify(pk(k), msg, der)
    assert [%{"digest" => %{"sha256" => d}, "digestCrc32c" => crc}] = FakeGcp.sign_calls(fake)
    assert Base.decode64!(d) == :crypto.hash(:sha256, msg)

    assert String.to_integer(crc) ==
             Portal.Precompiled.Crc32c.checksum(:crypto.hash(:sha256, msg))
  end

  test "a reply naming another key version is refused", %{fake: fake} do
    FakeGcp.fail(fake, ":asymmetricSign", [:wrong_name])
    assert {:error, {:kms_refused, why}} = Signer.Kms.sign(@name, "m")
    assert why =~ "name"
    assert length(FakeGcp.sign_calls(fake)) == 1
  end

  test "a wrong signature CRC32C or an unverified digest is refused", %{fake: fake} do
    for {answer, text} <- [wrong_crc: "signature CRC32C", unverified_digest: "digest CRC32C"] do
      FakeGcp.fail(fake, ":asymmetricSign", [answer])
      assert {:error, {:kms_refused, why}} = Signer.Kms.sign(@name, "m")
      assert why =~ text
    end
  end

  test "429 and 5xx are retried, then succeed", %{fake: fake} do
    FakeGcp.fail(fake, ":asymmetricSign", [{:status, 429}, {:status, 503}])
    assert {:ok, _} = Signer.Kms.sign(@name, "m")
    assert length(FakeGcp.sign_calls(fake)) == 3
  end

  test "four failures in a row: unavailable, and last_error says why", %{fake: fake} do
    FakeGcp.fail(fake, ":asymmetricSign", List.duplicate({:status, 500}, 4))
    assert {:error, :kms_unavailable} = Signer.Kms.sign(@name, "m")
    assert length(FakeGcp.sign_calls(fake)) == 4
    assert {%DateTime{}, why} = Signer.Kms.last_error()
    assert why =~ "500"
  end

  test "a timeout is retried", %{fake: fake} do
    FakeGcp.fail(fake, ":asymmetricSign", [:hang])
    assert {:ok, _} = Signer.Kms.sign(@name, "m")
    assert length(FakeGcp.sign_calls(fake)) == 2
  end

  test "a reply that drips slower than the timeout is cut off at the timeout, then retried",
       %{fake: fake} do
    FakeGcp.fail(fake, ":asymmetricSign", List.duplicate(:drip, 4))
    {us, result} = :timer.tc(fn -> Signer.Kms.sign(@name, "m") end)
    assert result == {:error, :kms_unavailable}
    assert length(FakeGcp.sign_calls(fake)) == 4
    # Four attempts of timeout_ms (500) each; without the cut-off, four 2 s drips.
    assert div(us, 1000) < 6_000
  end

  test "403 is not retried", %{fake: fake} do
    FakeGcp.fail(fake, ":asymmetricSign", [{:status, 403}])
    assert {:error, {:kms_refused, _}} = Signer.Kms.sign(@name, "m")
    assert length(FakeGcp.sign_calls(fake)) == 1
  end

  test "errors and logs never carry the token or the private key", %{fake: fake, cred: cred} do
    {:ok, _} = Signer.Kms.sign(@name, "a")
    FakeGcp.fail(fake, ":asymmetricSign", [{:status, 403}])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:kms_refused, refused}} = Signer.Kms.sign(@name, "m")
        send(self(), {:refused, refused})
      end)

    assert_received {:refused, refused}
    %{"private_key" => pem} = JSON.decode!(File.read!(cred))
    {_, why} = Signer.Kms.last_error()
    secrets = FakeGcp.issued_tokens(fake) ++ FakeGcp.assertions(fake) ++ [pem, pem_body(pem)]
    assert length(secrets) >= 4

    for secret <- secrets, text <- [log, why, refused] do
      refute text =~ secret
    end
  end

  test "a broken credential file is refused without its contents; a key-like path is hidden",
       %{tmp_dir: dir, fake: fake} do
    secret =
      "-----BEGIN PRIVATE KEY-----\nMIIsecretSECRET0123456789abcdefABCDEF\n-----END PRIVATE KEY-----\n"

    broken = Path.join(dir, "broken.json")

    File.write!(
      broken,
      JSON.encode!(%{
        "type" => "service_account",
        "client_email" => "signer@test.invalid",
        "private_key_id" => "k1",
        "private_key" => secret,
        "token_uri" => fake.base_url <> "/token"
      })
    )

    merge_env!(Signer, credential_path: broken)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:kms_refused, why}} = Signer.Kms.sign(@name, "m")
        refute why =~ "MIIsecret"
        assert why =~ "credential"
      end)

    refute log =~ "MIIsecret"
    assert FakeGcp.sign_calls(fake) == []

    key_like = "/run/creds/" <> String.duplicate("Ab3", 12)
    merge_env!(Signer, credential_path: key_like)
    assert {:error, {:kms_refused, why}} = Signer.Kms.sign(@name, "m")
    assert why =~ "<hidden>"
    refute why =~ "Ab3Ab3"

    merge_env!(Signer, credential_path: nil)
    assert {:error, {:kms_refused, why}} = Signer.Kms.sign(@name, "m")
    assert why =~ "credential"
  end

  test "the token is reused until it nears expiry", %{fake: fake} do
    {:ok, _} = Signer.Kms.sign(@name, "a")
    {:ok, _} = Signer.Kms.sign(@name, "b")
    assert length(FakeGcp.issued_tokens(fake)) == 1
  end

  test "a token close to expiry is replaced", %{fake: fake} do
    FakeGcp.token_lifetime(fake, 200)
    {:ok, _} = Signer.Kms.sign(@name, "a")
    {:ok, _} = Signer.Kms.sign(@name, "b")
    assert length(FakeGcp.issued_tokens(fake)) == 2
  end

  test "a new fake (another credential) never gets an earlier fake's token", %{tmp_dir: dir} do
    {:ok, _} = Signer.Kms.sign(@name, "a")
    other = FakeGcp.start()
    FakeGcp.add_kms_key(other, @name, :p256)
    sub = Path.join(dir, "other")
    File.mkdir_p!(sub)

    merge_env!(Signer, kms_url: other.base_url, credential_path: FakeGcp.credential!(sub, other))
    assert {:ok, _} = Signer.Kms.sign(@name, "b")
    assert length(FakeGcp.issued_tokens(other)) == 1
  end

  test "a 401 from KMS is refused and drops the cached token", %{fake: fake} do
    {:ok, _} = Signer.Kms.sign(@name, "a")
    FakeGcp.fail(fake, ":asymmetricSign", [{:status, 401}])
    assert {:error, {:kms_refused, _}} = Signer.Kms.sign(@name, "b")
    assert {:ok, _} = Signer.Kms.sign(@name, "c")
    assert length(FakeGcp.issued_tokens(fake)) == 2
  end

  test "the token endpoint: 5xx is retried, 400 is refused", %{fake: fake} do
    FakeGcp.fail(fake, "/token", [{:status, 503}])
    assert {:ok, _} = Signer.Kms.sign(@name, "a")
    Signer.Kms.reset()
    FakeGcp.fail(fake, "/token", [{:status, 400}])
    assert {:error, {:kms_refused, why}} = Signer.Kms.sign(@name, "b")
    assert why =~ "token"
    assert length(FakeGcp.sign_calls(fake)) == 1
  end

  test "a malformed key version name is refused before any request", %{fake: fake} do
    for bad <- ["x", @name <> "/../../other", @name <> "?alt=1", @name <> ":x"] do
      assert {:error, {:kms_refused, _}} = Signer.Kms.sign(bad, "m")
    end

    assert FakeGcp.sign_calls(fake) == []
    assert FakeGcp.issued_tokens(fake) == []
  end

  test "plain http is refused except to a loopback address", %{fake: fake} do
    merge_env!(Signer, kms_url: "http://kms.test.invalid")
    assert {:error, {:kms_refused, why}} = Signer.Kms.sign(@name, "m")
    assert why =~ "https"
    assert FakeGcp.issued_tokens(fake) == []
  end

  test "without timeout_ms and backoff_ms the defaults apply", %{fake: fake, cred: cred} do
    put_env!(Signer, kms_url: fake.base_url, credential_path: cred)
    assert {:ok, _} = Signer.Kms.sign(@name, "m")
  end

  test "public_key_pem: the version's PEM; an unknown version is refused", %{k: k} do
    assert {:ok, pem} = Signer.Kms.public_key_pem(@name)
    assert {:ok, %{keyid: id}} = PublicKey.from_pem(pem)
    assert id == k.keyid

    assert {:error, {:kms_refused, _}} =
             Signer.Kms.public_key_pem(String.replace(@name, "Versions/1", "Versions/9"))
  end

  test "public_key_pem refuses a reply with no name or another name", %{fake: fake} do
    for answer <- [:no_name, :wrong_name] do
      FakeGcp.fail(fake, "/publicKey", [answer])
      assert {:error, {:kms_refused, why}} = Signer.Kms.public_key_pem(@name)
      assert why =~ "name"
    end
  end

  test "PRECOMPILED_KMS_KEYS parsing" do
    ab = String.duplicate("ab", 32)
    cd = String.duplicate("cd", 32)
    assert {:ok, [{@name, ^ab}]} = Signer.Kms.parse_keys(" #{@name}=#{ab} ")
    assert {:ok, [_, _]} = Signer.Kms.parse_keys("#{@name}=#{ab},#{@name}2=#{cd}")
    assert {:ok, []} = Signer.Kms.parse_keys(nil)

    for bad <- [
          "#{@name}",
          "=#{ab}",
          "x=#{ab}",
          "#{@name}=AB",
          "#{@name}=#{ab},#{@name}=#{cd}"
        ],
        do: assert({:error, _} = Signer.Kms.parse_keys(bad))

    assert {:error, "PRECOMPILED_KMS_KEYS: a keyid named twice"} =
             Signer.Kms.parse_keys("#{@name}=#{ab},#{@name}2=#{ab}")
  end

  defp pem_body(pem),
    do: pem |> String.split("\n") |> Enum.reject(&String.starts_with?(&1, "-----")) |> Enum.at(1)
end
