defmodule Mix.Tasks.Portal.Precompiled.KeygenTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  import ExUnit.CaptureIO

  test "writes batch.key only and prints its public half", %{tmp_dir: dir} do
    out = capture_io(fn -> Mix.Tasks.Portal.Precompiled.Keygen.run(["--out", dir]) end)
    assert {:ok, key} = Portal.Precompiled.Keys.read(Path.join(dir, "batch.key"))
    assert File.ls!(dir) == ["batch.key"]
    assert out =~ "keyid:  #{key.keyid}"
    assert out =~ Base.url_encode64(key.public, padding: false)
    refute out =~ Base.url_encode64(key.private, padding: false)
  end

  test "refuses to overwrite an existing key", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "batch.key"), "x")
    assert_raise Mix.Error, fn -> Mix.Tasks.Portal.Precompiled.Keygen.run(["--out", dir]) end
  end
end
