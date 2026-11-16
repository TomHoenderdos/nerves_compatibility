defmodule NccWorker.EdgeDiffTest do
  use ExUnit.Case, async: true

  alias NccWorker.EdgeDiff

  @moduletag :tmp_dir

  test "files/1 hashes ebin and priv, and diff/2 names what differs", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "ebin"))
    File.mkdir_p!(Path.join(dir, "priv/sub"))
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "ebin/a.beam"), "a")
    File.write!(Path.join(dir, "priv/sub/.x"), "x")
    File.write!(Path.join(dir, "src/a.erl"), "ignored")

    files = EdgeDiff.files(dir)
    assert Map.keys(files) |> Enum.sort() == ["ebin/a.beam", "priv/sub/.x"]
    assert EdgeDiff.diff(files, files) == []

    other = files |> Map.put("ebin/a.beam", "0") |> Map.put("ebin/b.beam", "1")
    assert EdgeDiff.diff(files, other) == ["ebin/a.beam", "ebin/b.beam"]
  end

  test "project/2 writes the deps, an override and a path dep", %{tmp_dir: dir} do
    EdgeDiff.project(dir, [
      {"jason", "== 1.4.4"},
      {"decimal", "== 2.1.0", "override: true"},
      {"fine", [path: "/x/fine", override: true]}
    ])

    mix_exs = File.read!(Path.join(dir, "mix.exs"))
    assert mix_exs =~ ~s({:jason, "== 1.4.4"})
    assert mix_exs =~ ~s({:decimal, "== 2.1.0", override: true})
    assert mix_exs =~ ~s({:fine, [path: "/x/fine", override: true]})
    assert {:ok, _} = Code.string_to_quoted(mix_exs)
  end
end
