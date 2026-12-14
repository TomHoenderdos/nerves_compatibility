defmodule NccWorker.Portability.RebarPlugins do
  @moduledoc """
  The rebar3 plugins a rebar3 app's build installed, each pinned to a
  reviewed Hex release.

  rebar3 installs a dependency's `plugins` (and their dependencies) inside
  `rebar3 bare compile`, from Hex at whatever release its registry cache
  resolves; no lock names them. A plugin's `init/1` runs in the traced child
  VM, but what it does to rebar3's state (an added compiler, `erl_opts`) no
  event shows. So `NccWorker.Portability.Rebar` lets only reviewed plugins
  through by name, and this module holds every installed release to the
  reviewed version and Hex outer checksum (`pins/0`). A release not in the
  table refuses, naming the plugin and its version.

  rebar3 extracts each one into `<app>/_build/default/plugins/<name>` and
  keeps its tarball at `<cache>/hex/hexpm/packages/<name>-<version>.tar`
  (`REBAR_CACHE_DIR` or `$HOME/.cache/rebar3`). A release is the reviewed one
  only when:

    * its `hex_metadata.config` names it and a pinned version;
    * its cached tarball hashes to the pinned checksum;
    * its dir holds exactly the tarball's files, byte for byte, plus
      `hex_metadata.config`, the `.erl` leex or yecc wrote next to a shipped
      `.xrl` or `.yrl`, and an `ebin` of `<name>.app` (the `env` its
      `.app.src` gives, so the same `providers`, and only modules its
      sources define) and beams that each hold the module they are named
      for: no file planted, changed or left out.

  Every entry of every `_build/<profile>/plugins` dir is judged (a link must
  name a plugin dir of the same name under `_build`), also under the
  `base_dir` the app's config sets (`Rebar.base_dirs/2`), and every reviewed
  plugin the config names must be installed. An unreadable dir, a missing
  tarball or an unknown cache dir cannot be judged.

  A new release of a plugin or its dependencies refuses until it is reviewed
  and added to `pins/0`.
  """

  alias Compatibility.KinoAssets
  alias NccWorker.Portability.{HexFiles, Rebar}

  # The 12 reviewed packages, a few releases each. A build that ran more
  # refuses rather than record part of them.
  @max_releases 64
  @max_tarball_bytes 32 * 1024 * 1024
  @max_files 2_000
  @max_bytes 64 * 1024 * 1024
  @version ~r/\A[0-9A-Za-z][0-9A-Za-z.+-]{0,63}\z/
  @name ~r/\A[a-z][a-z0-9_]{0,63}\z/

  @doc "The reviewed releases (`Compatibility.RebarPlugins.pins/0`)."
  @spec pins() :: %{String.t() => %{String.t() => String.t()}}
  def pins, do: Compatibility.RebarPlugins.pins()

  @doc """
  `:ok` when every plugin installed for the rebar3 app in `dest` is a
  reviewed release and every name in `named` is installed; `{:refuse,
  reason}` or `{:unjudged, why}` otherwise. `cache` is rebar3's cache dir of
  the compile (`nil` when unknown), `pins` the table (`pins/0`), `moved` the
  deps dirs the compile's deps dir was moved from, `{from, to}` each: a
  link into `from` is read at `to` (a firmware target's trace, S8 pilot
  F382), and judged there as any.
  """
  @spec check(String.t(), String.t() | nil, [String.t()], map(), list(), [String.t()]) ::
          :ok | {:refuse, String.t()} | {:unjudged, String.t()}
  def check(dest, cache, named, pins \\ pins(), moved \\ [], bases \\ ["_build"]) do
    with {:ok, installed} <- installed(dest, moved, bases),
         :ok <- all_named(named, installed) do
      installed
      |> Enum.sort()
      |> Enum.find_value(:ok, fn {name, dir} -> failed(release(name, dir, cache, pins)) end)
    end
  end

  @doc "The most distinct plugin releases a build may run and record."
  @spec max_releases() :: pos_integer()
  def max_releases, do: @max_releases

  @doc """
  A closure's record (review S5 R3): `releases/2`'s entries of every rebar3
  app, `[{owner, [release]}]`, as one entry per distinct release with the
  apps that ran it (`"owners"`, sorted), sorted by name and version. Never
  cut: `{:over, record}` when it holds more than `max_releases/0`, which
  refuses the build.
  """
  @spec record([{String.t(), [map()]}]) :: {:ok, [map()]} | {:over, [map()]}
  def record(per_app) do
    record =
      per_app
      |> Enum.flat_map(fn {owner, releases} -> Enum.map(releases, &{&1, owner}) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {release, owners} ->
        Map.put(release, "owners", owners |> Enum.uniq() |> Enum.sort())
      end)
      |> Enum.sort_by(&{&1["name"], &1["version"], &1["sha256"] || ""})

    if length(record) > @max_releases, do: {:over, record}, else: {:ok, record}
  end

  @doc """
  What a build records of the plugins installed for the rebar3 app in
  `dest`: each installed release's name, version and the sha256 of its
  tarball in `cache` (nil when it cannot be read), sorted by name, pinned or
  not; `[]` when nothing can be read. Only a record: `check/4` judges.
  """
  @spec releases(String.t(), String.t() | nil, list(), [String.t()]) :: [map()]
  def releases(dest, cache, moved \\ [], bases \\ ["_build"]) do
    case installed(dest, moved, bases) do
      {:ok, installed} ->
        for {name, dir} <- Enum.sort(installed),
            {:ok, version} <- [metadata_version(name, dir)],
            do: %{
              "name" => name,
              "version" => version,
              "sha256" => cached_sha(cache, name, version)
            }

      _ ->
        []
    end
  end

  defp cached_sha(cache, name, version) do
    case cached(cache, name, version) do
      {:ok, bytes} -> :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
      _ -> nil
    end
  end

  defp failed(:ok), do: nil
  defp failed(other), do: other

  defp all_named(named, installed) do
    case Enum.find(named, &(not Map.has_key?(installed, &1))) do
      nil -> :ok
      name -> {:unjudged, "rebar3 plugin #{name} is named but not installed"}
    end
  end

  # A name found in two dirs that are not one dir cannot be judged.
  defp installed(dest, moved, bases) do
    Enum.reduce_while(bases, {:ok, %{}}, fn base, {:ok, acc} ->
      with {:ok, found} <- installed_under(Path.join(dest, base), moved),
           {:ok, merged} <- merge(acc, found) do
        {:cont, {:ok, merged}}
      else
        other -> {:halt, other}
      end
    end)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp installed_under(build, moved) do
    case File.lstat(build) do
      {:error, :enoent} -> {:ok, %{}}
      {:ok, %File.Stat{type: :directory}} -> profiles(build, moved)
      _ -> {:unjudged, "rebar3 build dir cannot be read"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp profiles(build, moved) do
    case File.ls(build) do
      {:ok, names} ->
        names |> Enum.sort() |> Enum.reduce_while({:ok, %{}}, &profile(build, moved, &1, &2))

      _ ->
        {:unjudged, "rebar3 build dir cannot be read"}
    end
  end

  defp profile(build, moved, profile, {:ok, acc}) do
    case plugins_dir(build, moved, Path.join([build, profile, "plugins"])) do
      {:ok, found} -> {:cont, merge(acc, found)}
      other -> {:halt, other}
    end
  end

  defp merge(acc, found) do
    Enum.reduce_while(found, {:ok, acc}, fn {name, dir}, {:ok, acc} ->
      case Map.fetch(acc, name) do
        :error -> {:cont, {:ok, Map.put(acc, name, dir)}}
        {:ok, ^dir} -> {:cont, {:ok, acc}}
        {:ok, _other} -> {:halt, odd(name)}
      end
    end)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp plugins_dir(build, moved, dir) do
    case File.lstat(dir) do
      {:error, :enoent} ->
        {:ok, %{}}

      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(dir) do
          {:ok, names} ->
            entries(build, moved, dir, Enum.reject(names, &String.starts_with?(&1, ".")))

          _ ->
            {:unjudged, "rebar3 plugin dir cannot be read"}
        end

      {:ok, _other} ->
        {:refuse, "rebar3 build has a plugins dir that is not a directory"}

      _ ->
        {:unjudged, "rebar3 plugin dir cannot be read"}
    end
  end

  defp entries(build, moved, dir, names) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, acc} ->
      case entry(build, moved, Path.join(dir, name), name) do
        {:ok, real} -> {:cont, {:ok, Map.put(acc, name, real)}}
        other -> {:halt, other}
      end
    end)
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp entry(build, moved, path, name) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        {:ok, path}

      {:ok, %File.Stat{type: :symlink}} ->
        with {:ok, target} <- File.read_link(path),
             real = moved(Path.expand(target, Path.dirname(path)), moved),
             true <- Path.basename(real) == name,
             true <- Path.basename(Path.dirname(real)) == "plugins",
             true <- Path.dirname(Path.dirname(Path.dirname(real))) == Path.expand(build),
             {:ok, %File.Stat{type: :directory}} <- File.lstat(real) do
          {:ok, real}
        else
          _ -> odd(name)
        end

      _ ->
        odd(name)
    end
  end

  # `FirmwareInputs.in_build_layout/4` renames `deps/`, but rebar3's `prod`
  # plugin link still names the old absolute dir; the checks still apply.
  defp moved(real, moved) do
    Enum.find_value(moved, real, fn {from, to} ->
      if String.starts_with?(real, from <> "/"),
        do: to <> String.replace_prefix(real, from, "")
    end)
  end

  defp odd(name),
    do: {:refuse, "rebar3 build runs a plugin from a dir it cannot judge (#{name})"}

  defp release(name, dir, cache, pins) do
    with {:ok, version} <- metadata_version(name, dir),
         {:ok, sha} <- pinned(pins, name, version),
         {:ok, tarball} <- cached(cache, name, version),
         :ok <- same_sha(tarball, sha, name, version) do
      same_tree(tarball, dir, name, version)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp metadata_version(name, dir) do
    with true <- Regex.match?(@name, name),
         {:ok, text} <- small(Path.join(dir, "hex_metadata.config"), 1024 * 1024),
         {:ok, terms} <- HexFiles.parse(text),
         [^name] <- for({"name", n} <- terms, do: n),
         [version] when is_binary(version) <- for({"version", v} <- terms, do: v),
         true <- Regex.match?(@version, version) do
      {:ok, version}
    else
      _ -> {:unjudged, "rebar3 plugin #{name}: its release cannot be read"}
    end
  end

  defp pinned(pins, name, version) do
    case get_in(pins, [name, version]) do
      sha when is_binary(sha) -> {:ok, sha}
      _ -> {:refuse, "rebar3 build runs plugin #{name} #{version}, a release not reviewed"}
    end
  end

  defp cached(nil, name, version),
    do: {:unjudged, "rebar3 plugin #{name} #{version}: rebar3's cache dir is unknown"}

  defp cached(cache, name, version) do
    path = Path.join([cache, "hex", "hexpm", "packages", "#{name}-#{version}.tar"])

    case small(path, @max_tarball_bytes) do
      {:ok, bytes} -> {:ok, bytes}
      _ -> {:unjudged, "rebar3 plugin #{name} #{version}: no cached Hex tarball"}
    end
  end

  defp same_sha(tarball, sha, name, version) do
    if :sha256 |> :crypto.hash(tarball) |> Base.encode16(case: :lower) == sha,
      do: :ok,
      else:
        {:refuse,
         "rebar3 build runs plugin #{name} #{version} from a Hex tarball " <>
           "that is not the reviewed release"}
  end

  defp same_tree(tarball, dir, name, version) do
    differs =
      {:refuse,
       "rebar3 build runs plugin #{name} #{version} from files that are not " <>
         "its reviewed release's"}

    with {:ok, files, metadata} <- tarball_files(tarball),
         {:ok, disk} <- walk(dir) do
      {ebin, rest} = Enum.split_with(disk, fn {path, _} -> String.starts_with?(path, "ebin/") end)
      {generated, rest} = Enum.split_with(rest, &generated?(&1, files))
      expected = files |> Map.reject(fn {p, _} -> String.starts_with?(p, "ebin/") end)
      expected = Map.put(expected, "hex_metadata.config", metadata)

      if Map.new(rest) == expected and ebin_ok?(ebin, files, name, generated),
        do: :ok,
        else: differs
    else
      {:unjudged, _} = unjudged -> unjudged
      _ -> differs
    end
  end

  # leex/yecc output next to a shipped `.xrl`/`.yrl` (hex_core's
  # `safe_erl_term`) counts as the release's.
  defp generated?({"src/" <> _ = path, _bytes}, files) do
    Path.extname(path) == ".erl" and not Map.has_key?(files, path) and
      Enum.any?([".xrl", ".yrl"], &Map.has_key?(files, Path.rootname(path) <> &1))
  end

  defp generated?(_file, _files), do: false

  # The `.app` env decides the `providers` whose `init/1` rebar3 runs.
  defp ebin_ok?(ebin, files, name, generated) do
    sources = Map.merge(files, Map.new(generated))
    modules = defined_modules(sources)
    shipped? = fn path, bytes -> Map.get(files, path) == bytes end

    app_ok?(Map.new(ebin)["ebin/" <> name <> ".app"], files, name, modules) and
      Enum.all?(ebin, fn {"ebin/" <> file = path, bytes} ->
        cond do
          shipped?.(path, bytes) -> true
          String.contains?(file, "/") -> false
          file == name <> ".app" -> true
          Path.extname(file) == ".beam" -> beam_ok?(bytes, Path.basename(file, ".beam"), modules)
          true -> false
        end
      end)
  end

  defp defined_modules(sources) do
    for {"src/" <> _ = path, text} <- sources,
        module = source_module(Path.extname(path), path, text),
        is_binary(module),
        into: MapSet.new(),
        do: module
  end

  defp source_module(".erl", _path, text) do
    case Regex.run(~r/^\s*-module\(\s*'?([A-Za-z0-9_@.]+)'?\s*\)/m, text) do
      [_, module] -> module
      nil -> nil
    end
  end

  defp source_module(ext, path, _text) when ext in [".xrl", ".yrl"],
    do: Path.basename(path, ext)

  defp source_module(_ext, _path, _text), do: nil

  defp beam_ok?(bytes, module, modules) do
    match?({:ok, ^module, _exports?}, KinoAssets.exports_assets_info(bytes)) and
      MapSet.member?(modules, module)
  end

  defp app_ok?(app, files, name, modules) when is_binary(app) do
    app_src =
      Enum.find_value(files, fn {path, text} ->
        if Path.basename(path) == name <> ".app.src" and String.starts_with?(path, "src/"),
          do: text
      end)

    with {:ok, props} <- application(app, name),
         {:ok, src_props} <- application(app_src, name),
         true <- prop(props, "env") == prop(src_props, "env") do
      known_modules?(prop(props, "modules"), modules)
    else
      _ -> false
    end
  end

  defp app_ok?(_app, _files, _name, _modules), do: false

  defp known_modules?(list, modules) when is_list(list) do
    Enum.all?(list, fn
      {:atom, module} when is_binary(module) -> MapSet.member?(modules, module)
      _ -> false
    end)
  end

  defp known_modules?(_list, _modules), do: false

  defp application(text, name) when is_binary(text) do
    case HexFiles.parse(text) do
      {:ok, [{{:atom, "application"}, {:atom, ^name}, props}]} when is_list(props) -> {:ok, props}
      _ -> :error
    end
  end

  defp application(_text, _name), do: :error

  defp prop(props, key) do
    Enum.find_value(props, [], fn
      {{:atom, ^key}, value} -> value
      _ -> nil
    end)
  end

  # The outer Hex tar is uncompressed; `Rebar.contents_tar/1` caps the inner.
  # sobelow_skip ["DOS.Tar"]
  defp tarball_files(tarball) do
    with {:ok, [{_, metadata}]} <-
           :erl_tar.extract({:binary, tarball}, [:memory, {:files, [~c"metadata.config"]}]),
         {:ok, tar} <- Rebar.contents_tar(tarball),
         {:ok, files} <- :erl_tar.extract({:binary, tar}, [:memory]) do
      {:ok, Map.new(files, fn {path, bytes} -> {List.to_string(path), bytes} end), metadata}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # A link or device is not a release's file.
  defp walk(dir), do: walk(dir, "", {:ok, [], 0, 0})

  # sobelow_skip ["Traversal.FileModule"]
  defp walk(root, relative, acc) do
    case File.ls(Path.join(root, relative)) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce_while(acc, &walk_step(root, join(relative, &1), &2))
        |> walked(relative)

      _ ->
        {:unjudged, "rebar3 plugin dir cannot be read"}
    end
  end

  defp walk_step(root, relative, acc) do
    case walk_entry(root, relative, acc) do
      {:ok, _, _, _} = acc -> {:cont, acc}
      other -> {:halt, other}
    end
  end

  defp walked({:ok, files, _count, _bytes}, ""), do: {:ok, files}
  defp walked(other, _relative), do: other

  # sobelow_skip ["Traversal.FileModule"]
  defp walk_entry(root, relative, {:ok, files, count, bytes}) do
    path = Path.join(root, relative)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        walk(root, relative, {:ok, files, count, bytes})

      {:ok, %File.Stat{type: :regular, size: size}}
      when count < @max_files and bytes + size <= @max_bytes ->
        case File.read(path) do
          {:ok, data} -> {:ok, [{relative, data} | files], count + 1, bytes + size}
          _ -> {:unjudged, "rebar3 plugin dir cannot be read"}
        end

      _ ->
        :error
    end
  end

  defp join("", name), do: name
  defp join(relative, name), do: relative <> "/" <> name

  # sobelow_skip ["Traversal.FileModule"]
  defp small(path, max) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= max <- File.lstat(path),
         {:ok, bytes} <- File.read(path) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end
end
