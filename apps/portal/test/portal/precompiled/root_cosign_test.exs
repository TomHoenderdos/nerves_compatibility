defmodule Portal.Precompiled.RootCosignTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{Keys, RootCosign}

  setup %{tmp_dir: dir} do
    %{key: k1} = signing_key!(dir)
    b1 = key()
    Keys.write!(Path.join(dir, "batch.key"), b1)
    key_paths!([Path.join(dir, "batch.key"), Path.join(dir, "signing.key")])
    %{k1: k1, b1: b1, ra: key(), rb: key(), dir: dir}
  end

  defp write_payload!(dir, spec) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    payload =
      root_payload(
        Map.merge(%{version: 2, issued: now, expires: DateTime.add(now, 365, :day)}, spec)
      )

    path = Path.join(dir, "v2-#{System.unique_integer([:positive])}.payload")
    File.write!(path, payload)
    {path, payload, Base.encode16(:crypto.hash(:sha256, payload), case: :lower)}
  end

  test "signs the reviewed payload with the served root's key, and prints only a signature",
       %{dir: dir, k1: k1, b1: b1, ra: ra, rb: rb} do
    {path, payload, sha} = write_payload!(dir, %{root: [ra, rb], batch: [b1], offline: [key()]})
    assert {:ok, json} = RootCosign.sign_file(path, sha)
    assert %{"keyid" => keyid, "sig" => sig} = JSON.decode!(json)
    assert map_size(JSON.decode!(json)) == 2
    assert keyid == k1.keyid
    {:ok, raw} = Base.url_decode64(sig, padding: false)
    assert :crypto.verify(:eddsa, :none, payload, raw, [k1.public, :ed25519])
    refute json =~ Base.url_encode64(k1.private, padding: false)
  end

  test "refuses bytes other than the reviewed ones", %{dir: dir, b1: b1, ra: ra} do
    {path, _payload, sha} = write_payload!(dir, %{root: [ra], batch: [b1]})
    File.write!(path, File.read!(path) <> " ")
    assert {:error, "the payload's sha256 is " <> _} = RootCosign.sign_file(path, sha)
  end

  test "refuses a payload that is not the served root's next version, or breaks the date rules",
       %{dir: dir, b1: b1, ra: ra} do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    for {spec, why} <- [
          {%{version: 3}, "version"},
          {%{issued: false}, "issued"},
          {%{expires: DateTime.add(now, 401, :day)}, "400 days"},
          {%{issued: DateTime.add(now, 3600, :second), expires: DateTime.add(now, 300, :day)},
           "future"}
        ] do
      {path, _, sha} = write_payload!(dir, Map.merge(%{root: [ra], batch: [b1]}, spec))
      assert {:error, text} = RootCosign.sign_file(path, sha)
      assert text =~ why, inspect(spec)
    end
  end

  test "refuses a payload that names the signing key anywhere", %{dir: dir, k1: k1, ra: ra} do
    {path, _, sha} = write_payload!(dir, %{root: [ra], batch: [k1]})
    assert {:error, "the payload names " <> _} = RootCosign.sign_file(path, sha)
  end

  test "refuses when no loaded key is in the served root's root role", %{dir: dir, b1: b1, ra: ra} do
    key_paths!([Path.join(dir, "batch.key")])
    {path, _, sha} = write_payload!(dir, %{root: [ra], batch: [b1]})

    assert {:error, "no loaded key is in root version 1's root role"} =
             RootCosign.sign_file(path, sha)
  end
end
