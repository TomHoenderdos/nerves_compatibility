defmodule Portal.Precompiled.KeysTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  alias Portal.Precompiled.Keys

  setup %{tmp_dir: dir} do
    %{path: Path.join([dir, "keys", "signing.key"])}
  end

  test "keyid is the hex sha256 of the public key" do
    key = Keys.generate()
    assert key.keyid == Base.encode16(:crypto.hash(:sha256, key.public), case: :lower)
    assert byte_size(key.public) == 32 and byte_size(key.private) == 32
  end

  test "write! then load round-trips with mode 0600", %{path: path} do
    key = Keys.generate()
    Keys.write!(path, key)
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert File.stat!(Path.dirname(path)).mode |> Bitwise.band(0o777) == 0o700
    Portal.PrecompiledTrust.key_paths!([path])
    assert {:ok, [^key]} = Keys.load_all()
  end

  test "write! leaves the mode of a directory that already exists alone", %{tmp_dir: dir} do
    shared = Path.join(dir, "shared")
    File.mkdir_p!(shared)
    File.chmod!(shared, 0o755)
    Keys.write!(Path.join(shared, "offline.key"), Keys.generate())
    assert File.stat!(shared).mode |> Bitwise.band(0o777) == 0o755
    assert File.stat!(Path.join(shared, "offline.key")).mode |> Bitwise.band(0o777) == 0o600
  end

  test "read of a missing or corrupt file is :unreadable", %{path: path} do
    assert {:error, :unreadable} = Keys.read(path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "{}")
    assert {:error, :unreadable} = Keys.read(path)
  end

  test "parse_paths splits PRECOMPILED_SIGNING_KEY on commas, drops blanks and repeats" do
    assert Keys.parse_paths(nil) == []
    assert Keys.parse_paths("") == []
    assert Keys.parse_paths("/k/a.key") == ["/k/a.key"]
    assert Keys.parse_paths(" /k/a.key , /k/b.key,,/k/a.key ") == ["/k/a.key", "/k/b.key"]
  end

  test "key_paths splits the raw PRECOMPILED_SIGNING_KEY value runtime.exs passes" do
    Portal.PrecompiledTrust.put_env!(:precompiled_signing, key_paths: " /k/a.key, /k/b.key ")
    assert Keys.key_paths() == ["/k/a.key", "/k/b.key"]
    Portal.PrecompiledTrust.put_env!(:precompiled_signing, key_paths: nil)
    assert Keys.key_paths() == []
  end

  test "load_all reads every configured key, in order", %{tmp_dir: dir} do
    a = Keys.generate()
    b = Keys.generate()
    Keys.write!(Path.join(dir, "a.key"), a)
    Keys.write!(Path.join(dir, "b.key"), b)
    Portal.PrecompiledTrust.key_paths!([Path.join(dir, "a.key"), Path.join(dir, "b.key")])
    assert {:ok, [^a, ^b]} = Keys.load_all()
  end

  test "load_all: none configured, or one unreadable, is an error naming it", %{tmp_dir: dir} do
    Portal.PrecompiledTrust.key_paths!([])
    assert {:error, :no_key} = Keys.load_all()
    good = Path.join(dir, "a.key")
    Keys.write!(good, Keys.generate())
    missing = Path.join(dir, "missing.key")
    Portal.PrecompiledTrust.key_paths!([good, missing])
    assert {:error, {:unreadable, ^missing}} = Keys.load_all()
  end

  test "generate_file! writes a 0600 key, shows only its public half, refuses to overwrite",
       %{tmp_dir: dir} do
    path = Path.join(dir, "batch.key")
    assert %{keyid: keyid, public: public} = Keys.generate_file!(path)
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert {:ok, %{keyid: ^keyid} = key} = Keys.read(path)
    assert public == Base.url_encode64(key.public, padding: false)

    assert_raise ArgumentError, ~r/exists; refusing to overwrite/, fn ->
      Keys.generate_file!(path)
    end
  end

  test "an unreadable configured key is named by path, never by key material", %{tmp_dir: dir} do
    k = Keys.generate()
    material = Base.url_encode64(k.private, padding: false)
    pasted = ~s({"type":"ed25519","private":"#{material}"})
    Portal.PrecompiledTrust.key_paths!([pasted])
    assert {:error, {:unreadable, ^pasted}} = Keys.load_all()
    refute Keys.shown_path(pasted) =~ material
    assert Keys.shown_path(Path.join(dir, "batch.key")) == inspect(Path.join(dir, "batch.key"))
  end

  test "a value that is not path-like is hidden" do
    k = Keys.generate()
    bare = Base.url_encode64(k.private, padding: false)
    std = Base.encode64(k.private)

    for value <- [bare, std, "/" <> std, "keys/batch.key", "batch.key", "/a b/k.key", ""] do
      assert Keys.shown_path(value) == "<hidden>", inspect(value)
    end

    random_run = String.duplicate("aB3", 11)

    for value <- ["/keys/" <> random_run <> ".key"] do
      assert Keys.shown_path(value) == "<hidden>", inspect(value)
    end

    for value <- [
          "/etc/precompiled/batch.key",
          "./batch.key",
          "~/keys/batch.key",
          "/var/folders/z1/dwkchzxj3dxg7v5q1qnrc2300000gq/T/missing-signing-key-47042"
        ] do
      assert Keys.shown_path(value) == inspect(value)
    end
  end
end
