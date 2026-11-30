defmodule NccWorker.Portability.CompiledSourcesTest do
  use ExUnit.Case, async: true

  alias NccWorker.Portability.CompiledSources

  @moduletag :tmp_dir

  # Mix.Compilers.Elixir's manifest: {vsn, modules, sources, ...}, 11
  # elements, `sources` keyed by the relative path of each compiled file.
  defp source, do: {:source, 10, 0, "d", [], [], [], [], [], [], [], [Fx]}

  defp manifest(vsn, sources) do
    {vsn, %{Fx => {:module, :module, Map.keys(sources), nil, false, 0}}, sources, %{}, [], nil,
     "/x", %{}, 0, 0, %{}}
  end

  defp write(dir, term, opts \\ [:compressed]) do
    path = Path.join([dir, ".mix", "compile.elixir"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :erlang.term_to_binary(term, opts))
    dir
  end

  test "the sources of the manifests Elixir 1.19 and 1.20 write", %{tmp_dir: dir} do
    for vsn <- [29, 35] do
      build = write(dir, manifest(vsn, %{"lib/a.ex" => source(), "lib/b/c.ex" => source()}))
      assert {:ok, sources} = CompiledSources.read(build)
      assert MapSet.to_list(sources) == ["lib/a.ex", "lib/b/c.ex"]
    end

    build = write(dir, manifest(35, %{"lib/a.ex" => source()}), [])
    assert {:ok, %MapSet{}} = CompiledSources.read(build)
  end

  # Elixir 1.19.0 and 1.19.1 write manifest 28 without `cwd`: 10 elements.
  test "the 10-element manifest 28 of Elixir 1.19.0 and 1.19.1 is not read", %{tmp_dir: dir} do
    term = manifest(28, %{"lib/a.ex" => source()}) |> Tuple.delete_at(6)
    assert tuple_size(term) == 10
    assert CompiledSources.read(write(dir, term)) == :error
  end

  test "a build path through a link is not read; its real path is", %{tmp_dir: dir} do
    real = write(Path.join(dir, "real"), manifest(35, %{"lib/a.ex" => source()}))
    File.ln_s!(Path.join(dir, "real"), Path.join(dir, "via"))
    assert CompiledSources.read(Path.join(dir, "via")) == :error
    assert {:ok, _} = CompiledSources.read(real)
  end

  test "no manifest, another shape, a key or value that is not a source", %{tmp_dir: dir} do
    assert CompiledSources.read(Path.join(dir, "none")) == :error

    for term <- [
          {35, %{}, %{"lib/a.ex" => source()}},
          Tuple.insert_at(manifest(35, %{"lib/a.ex" => source()}), 11, :extra),
          manifest(:vsn, %{"lib/a.ex" => source()}),
          manifest(35, %{:lib => source()}),
          manifest(35, %{"" => source()}),
          manifest(35, %{"lib/a.ex" => {:module, 1}}),
          put_elem(manifest(35, %{"lib/a.ex" => source()}), 2, []),
          [:not, :a, :manifest]
        ] do
      assert CompiledSources.read(write(dir, term)) == :error, inspect(term)
    end

    path = Path.join([dir, ".mix", "compile.elixir"])
    File.write!(path, "not a term")
    assert CompiledSources.read(dir) == :error
  end

  test "a link in place of the manifest is not read", %{tmp_dir: dir} do
    real = write(Path.join(dir, "real"), manifest(35, %{"lib/a.ex" => source()}))
    build = Path.join(dir, "linked")
    File.mkdir_p!(Path.join(build, ".mix"))

    File.ln_s!(
      Path.join([real, ".mix", "compile.elixir"]),
      Path.join([build, ".mix", "compile.elixir"])
    )

    assert CompiledSources.read(build) == :error

    # A linked dir on the way, the file itself regular.
    dir_link = Path.join(dir, "dir_linked")
    File.mkdir_p!(dir_link)
    File.ln_s!(Path.join(real, ".mix"), Path.join(dir_link, ".mix"))
    assert CompiledSources.read(dir_link) == :error
  end

  test "a FIFO in place of the manifest is never opened", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".mix"))
    {_, 0} = System.cmd("mkfifo", [Path.join([dir, ".mix", "compile.elixir"])])
    assert CompiledSources.read(dir) == :error
  end
end
