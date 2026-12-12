defmodule Portal.Precompiled.SignerLocalTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{PublicKey, Signer}

  test "a generated P-256 key file signs; generate_file! prints only public values", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "local.key")
    shown = Signer.Local.generate_file!(path, :p256)
    assert Map.keys(shown) |> Enum.sort() == [:keyid, :public]
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600

    {:ok, pk} =
      PublicKey.from_entry(
        %{"type" => "ecdsa-p256-sha256", "public" => shown.public},
        shown.keyid
      )

    assert {:ok, sig} = Signer.Local.sign(path, "precompiled-batch\nx")
    assert PublicKey.verify(pk, "precompiled-batch\nx", sig)
  end

  test "a generated Ed25519 key file signs", %{tmp_dir: dir} do
    path = Path.join(dir, "local.key")
    shown = Signer.Local.generate_file!(path, :ed25519)

    {:ok, pk} =
      PublicKey.from_entry(%{"type" => "ed25519", "public" => shown.public}, shown.keyid)

    assert {:ok, sig} = Signer.Local.sign(path, "m")
    assert PublicKey.verify(pk, "m", sig)
  end

  test "generate_file! never overwrites, a dangling link included", %{tmp_dir: dir} do
    path = Path.join(dir, "local.key")
    Signer.Local.generate_file!(path, :p256)
    before = File.read!(path)
    assert_raise ArgumentError, fn -> Signer.Local.generate_file!(path, :p256) end
    assert File.read!(path) == before

    link = Path.join(dir, "link.key")
    File.ln_s!(Path.join(dir, "nowhere"), link)
    assert_raise ArgumentError, fn -> Signer.Local.generate_file!(link, :p256) end
    refute File.exists?(Path.join(dir, "nowhere"))
  end

  test "a key file whose private half does not give its public half is unreadable", %{
    tmp_dir: dir
  } do
    for type <- [:p256, :ed25519] do
      a = Path.join(dir, "a-#{type}.key")
      b = Path.join(dir, "b-#{type}.key")
      Signer.Local.generate_file!(a, type)
      Signer.Local.generate_file!(b, type)
      mixed = %{JSON.decode!(File.read!(a)) | "private" => JSON.decode!(File.read!(b))["private"]}
      File.write!(a, JSON.encode!(mixed))
      assert {:error, :unreadable} = Signer.Local.sign(a, "m")
    end

    File.write!(Path.join(dir, "junk.key"), "not json")
    assert {:error, :unreadable} = Signer.Local.sign(Path.join(dir, "junk.key"), "m")
    assert {:error, :unreadable} = Signer.Local.sign(Path.join(dir, "absent.key"), "m")
  end

  test "in :prod it signs only on the break-glass date, checked at every signature", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "local.key")
    Signer.Local.generate_file!(path, :p256)
    merge_env!(Signer, env: :prod, break_glass: nil)
    assert {:error, :break_glass_not_today} = Signer.Local.sign(path, "m")
    refute Signer.Local.break_glass?()

    merge_env!(Signer,
      env: :prod,
      break_glass: Date.utc_today() |> Date.add(-1) |> Date.to_iso8601()
    )

    assert {:error, :break_glass_not_today} = Signer.Local.sign(path, "m")
    merge_env!(Signer, env: :prod, break_glass: Date.utc_today() |> Date.to_iso8601())
    assert {:ok, _} = Signer.Local.sign(path, "m")
    assert Signer.Local.break_glass?()
  end

  test "without an env setting it acts as :prod", %{tmp_dir: dir} do
    path = Path.join(dir, "local.key")
    Signer.Local.generate_file!(path, :p256)
    put_env!(Signer, [])
    assert {:error, :break_glass_not_today} = Signer.Local.sign(path, "m")
  end

  describe "configured/0" do
    @name "projects/p/locations/l/keyRings/r/cryptoKeys/batch/cryptoKeyVersions/1"

    test "KMS keys in order, then the local key", %{tmp_dir: dir} do
      path = Path.join(dir, "local.key")
      %{keyid: lid} = Signer.Local.generate_file!(path, :p256)
      ab = String.duplicate("ab", 32)

      merge_env!(Signer, kms_keys: "#{@name}=#{ab}", local_key_path: path)

      assert {:ok,
              [
                %{backend: Signer.Kms, ref: @name, keyid: ^ab, name: @name},
                %{backend: Signer.Local, ref: ^path, keyid: ^lid, name: "local:" <> ^lid}
              ]} = Signer.configured()
    end

    test "nothing configured is an empty list; a bad setting is an error", %{tmp_dir: dir} do
      merge_env!(Signer, kms_keys: nil, local_key_path: nil)
      assert {:ok, []} = Signer.configured()

      merge_env!(Signer, kms_keys: "nonsense")
      assert {:error, "PRECOMPILED_KMS_KEYS" <> _} = Signer.configured()

      merge_env!(Signer, kms_keys: nil, local_key_path: Path.join(dir, "absent.key"))
      assert {:error, "PRECOMPILED_LOCAL_SIGNING_KEY" <> _} = Signer.configured()
    end
  end
end
