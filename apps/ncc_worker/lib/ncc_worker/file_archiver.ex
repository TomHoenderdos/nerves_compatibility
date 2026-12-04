defmodule NccWorker.FileArchiver do
  @moduledoc """
  Archives files from package manifests by their SHA256 hash.

  Files are saved to an archive directory using their SHA256 hash as the filename.
  This naturally deduplicates files - if multiple packages have the same file,
  it will only be stored once.
  """

  alias NccWorker.{FirmwareDeterministic, OptionalDepsTargets}

  require Logger

  @doc """
  Archives files from the result's beam_scan and dependency_scans manifests.

  Extracts all files referenced in the manifests and saves them by their SHA256 hash
  to the archive directory. Files that already exist (same hash) are skipped.

  ## Parameters
    - files_dir: Global files directory where all files are archived (e.g., /out/files or public/files)
    - result: Worker result map containing beam_scan and dependency_scans
    - work_dir: Path to the work directory where the project is located

  ## Returns
    - {:ok, stats} - Map with :files_archived, :files_skipped, :bytes_archived
    - {:error, reason} - If archiving fails
  """
  @spec archive_manifest_files(String.t(), map(), String.t()) ::
          {:ok, map()} | {:error, term()}
  # files_dir is the runner-configured output mount in the disposable worker.
  # sobelow_skip ["Traversal.FileModule"]
  def archive_manifest_files(files_dir, result, work_dir) do
    File.mkdir_p!(files_dir)

    stats = %{files_archived: 0, files_skipped: 0, bytes_archived: 0}
    project_dir = Path.join(work_dir, "proj")
    # Mix names a package's build dirs after its application: the package's
    # `app` when a toolchain run declared it by one of another name
    # (hpack_erl as hpack), else its Hex name.
    package_name = get_in(result, [:package, :app]) || get_in(result, [:package, :name])

    # Collect all manifests from all systems
    manifests =
      result.systems
      |> Enum.flat_map(fn
        {"pure_elixir", system_result} ->
          collect_pure_elixir_manifest(system_result, project_dir, package_name)

        {system_name, system_result} ->
          collect_manifests_from_system(system_result, project_dir, system_name, package_name)
      end)
      |> Kernel.++(collect_toolchain_manifest(result, project_dir, package_name))
      |> Kernel.++(collect_deterministic(result, project_dir, package_name))
      |> Kernel.++(collect_foreign(result, project_dir))
      |> Kernel.++(collect_host_native(result, project_dir, package_name))

    # Archive each file
    final_stats =
      manifests
      |> Enum.reduce(stats, fn {source_path, entry}, acc ->
        case archive_file(files_dir, source_path, entry) do
          {:ok, :archived, bytes} ->
            %{
              acc
              | files_archived: acc.files_archived + 1,
                bytes_archived: acc.bytes_archived + bytes
            }

          {:ok, :skipped} ->
            %{acc | files_skipped: acc.files_skipped + 1}

          {:error, reason} ->
            Logger.warning(
              "Failed to archive #{source_path} (#{entry["sha256"]}): #{inspect(reason)}"
            )

            acc
        end
      end)

    {:ok, final_stats}
  end

  @spec collect_manifests_from_system(map(), String.t(), String.t(), String.t() | nil) ::
          [{String.t(), map()}]
  defp collect_manifests_from_system(_system_result, _project_dir, "host", _package), do: []

  defp collect_manifests_from_system(system_result, project_dir, system_name, package_name) do
    # The system_name is like "nerves_system_rpi4" but the build directory is "rpi4"
    # We need to find the actual build directory
    build_path = find_build_path(project_dir, system_name)

    if is_nil(build_path) do
      Logger.warning("Could not find build directory for system: #{system_name}")
      []
    else
      Logger.debug("Collecting manifests for #{system_name} from build_path: #{build_path}")

      index = build_rel_index(build_path)

      # The package's own files come from the target's compile output, which
      # is what its beam_scan described (`NccWorker.BeamScan.analyze/2`): the
      # release copy of a BEAM is stripped, so its bytes would not match the
      # manifest's SHA256. The release index is the fallback for a package
      # whose build output is not under its own name.
      package_files =
        collect_manifest_entries(
          system_result[:beam_scan],
          package_index(build_path, package_name, index),
          "package"
        )

      # Get all dependency scans
      dependency_files =
        dependency_files(system_result, index)

      all_files =
        package_files ++
          variant_files(system_result, build_path, package_name) ++
          sibling_files(system_result, build_path, package_name) ++ dependency_files

      Logger.debug("Found #{length(all_files)} files to archive for #{system_name}")
      all_files
    end
  end

  # The other builds a target publishes beside its own
  # (`NccWorker.OptionalDepsTargets`, `NccWorker.WorldTargets`): each from
  # its own `.<package>.<variant>` directory under
  # `_build/<target>/lib`, and never from the release, whose BEAMs are
  # stripped, nor from the package's own directory, which holds the other
  # build. A file not in that directory, or whose bytes no longer hash to what
  # the variant records, is not archived, and the portal then leaves the
  # variant out. The file is hashed before it is copied, not while, so this
  # only catches a change made before archiving; the guarantee is the
  # portal's digest check of every blob it stores (`Portal.ArtifactStore`).
  defp variant_files(_system_result, _build_path, nil), do: []

  defp variant_files(system_result, build_path, package_name) do
    system_result
    |> field(:published_variants)
    |> List.wrap()
    |> Enum.flat_map(&variant_entries(&1, build_path, package_name))
  end

  # Only the variants this image publishes name a dir; any other value
  # names none, so no path is ever built from what a result says.
  @variants ["without" | Compatibility.Worlds.firmware_variants()]

  defp variant_entries(variant, build_path, package_name) do
    name = field(variant, :variant)

    if name in @variants do
      app_dir =
        Path.join([build_path, "lib", OptionalDepsTargets.variant_dir(package_name, name)])

      index = app_dir |> walk_files() |> Map.new(&{Path.relative_to(&1, app_dir), &1})

      variant
      |> field(:beam_scan)
      |> collect_manifest_entries(index, "package")
      |> Enum.filter(fn {source, entry} -> file_sha256(source) == field(entry, :sha256) end)
    else
      []
    end
  end

  # A target's deterministic sibling (`NccWorker.FirmwareDeterministic`): its
  # own `.<package>.deterministic` dir under `_build/<target>/lib`, listed in
  # `deterministic_build.file_manifest` when it passed. As for a variant, a
  # file whose bytes no longer hash to its entry is not archived, and the
  # portal then leaves the sibling out.
  defp sibling_files(_system_result, _build_path, nil), do: []

  defp sibling_files(system_result, build_path, package_name) do
    with %{} = sibling <- field(system_result, :deterministic_build),
         %{} = manifest <- field(sibling, :file_manifest) do
      app_dir = Path.join([build_path, "lib", FirmwareDeterministic.dir(package_name)])
      index = app_dir |> walk_files() |> Map.new(&{Path.relative_to(&1, app_dir), &1})

      %{file_manifest: manifest}
      |> collect_manifest_entries(index, "package")
      |> Enum.filter(fn {source, entry} -> file_sha256(source) == field(entry, :sha256) end)
    else
      _ -> []
    end
  end

  # A pure Elixir package builds no firmware, so its files come from the host
  # compile instead: the same BEAMs for every target, which is what made the
  # package pure in the first place. Only the package's own application, keyed
  # by its path inside that application, like a release manifest entry.
  defp collect_pure_elixir_manifest(_system_result, _project_dir, nil), do: []

  defp collect_pure_elixir_manifest(system_result, project_dir, package_name) do
    app_dir = Path.join([project_dir, "_build", "host", "lib", package_name])

    index =
      app_dir
      |> walk_files()
      |> Map.new(&{Path.relative_to(&1, app_dir), &1})

    collect_manifest_entries(system_result[:beam_scan], index, "package")
  end

  # A toolchain run has no systems: its files are the package's host build,
  # listed in `toolchain_build.file_manifest` when the build passed. Only read
  # for a "toolchain" scope, so a stray key on another run archives nothing.
  defp collect_toolchain_manifest(%{scope: "toolchain"} = result, project_dir, package_name)
       when is_binary(package_name) do
    build = Map.get(result, :toolchain_build) || %{}

    # A relocated pass lists its files under `relocated_file_manifest`.
    case Map.get(build, :file_manifest) || Map.get(build, :relocated_file_manifest) do
      nil ->
        []

      manifest ->
        %{beam_scan: %{file_manifest: manifest}}
        |> collect_pure_elixir_manifest(project_dir, package_name)
        |> none_found(
          manifest,
          "the toolchain build",
          Path.join([project_dir, "_build", "host", "lib", package_name])
        )
    end
  end

  defp collect_toolchain_manifest(_result, _project_dir, _package_name), do: []

  # A toolchain run's deterministic sibling (`NccWorker.Deterministic`): its
  # own build of the package under `_build/deterministic`, listed in
  # `deterministic_build.file_manifest` when it passed. As for a firmware
  # variant, a file whose bytes no longer hash to its entry is not archived,
  # and the portal then leaves the sibling out.
  defp collect_deterministic(%{scope: "toolchain"} = result, project_dir, package_name)
       when is_binary(package_name) do
    case get_in(result, [:deterministic_build, :file_manifest]) do
      %{} = manifest ->
        app_dir =
          project_dir |> NccWorker.Deterministic.build_path() |> Path.join("lib/" <> package_name)

        index = app_dir |> walk_files() |> Map.new(&{Path.relative_to(&1, app_dir), &1})

        %{file_manifest: manifest}
        |> collect_manifest_entries(index, "package")
        |> Enum.filter(fn {source, entry} -> file_sha256(source) == field(entry, :sha256) end)
        |> none_found(manifest, "the deterministic sibling", app_dir)

      _ ->
        []
    end
  end

  defp collect_deterministic(_result, _project_dir, _package_name), do: []

  # A build whose manifest lists files of which none is in the dir it was
  # read from, as listed: the portal refuses such a pass as
  # `artifacts_unstaged`, so the run says so where it can be seen. A warning
  # only: the run's exit code stays what it was.
  defp none_found([], manifest, what, app_dir) do
    case length(split_manifest(manifest)) do
      0 ->
        :ok

      n ->
        Logger.warning(
          "Archiving none of the #{n} files #{what} lists: none is under #{app_dir} as listed"
        )
    end

    []
  end

  defp none_found(found, _manifest, _what, _app_dir), do: found

  # Foreign priv files (spec 3.6): each entry a toolchain build (or its
  # deterministic sibling) wrote into kino's build priv, only at an archive
  # path and only while the file still hashes to its entry.
  defp collect_foreign(%{scope: "toolchain"} = result, project_dir) do
    foreign_sources(
      get_in(result, [:toolchain_build, :foreign_priv]),
      Path.join([project_dir, "_build", "host"])
    ) ++
      foreign_sources(
        get_in(result, [:deterministic_build, :foreign_priv]),
        NccWorker.Deterministic.build_path(project_dir)
      )
  end

  defp collect_foreign(_result, _project_dir), do: []

  defp foreign_sources(entries, build_path) when is_list(entries) do
    for %{"app" => "kino", "path" => path, "sha256" => sha} = entry <- entries,
        match?({:ok, _, _}, Compatibility.ForeignPriv.parse_path(path)),
        source = Path.join([build_path, "lib", "kino", path]),
        file_sha256(source) == sha,
        do: {source, entry}
  end

  defp foreign_sources(_entries, _build_path), do: []

  # A host-native run's files: the package's host build, listed in
  # `host_native_build.file_manifest` when the build passed, and the
  # downloaded archives its native files were verified against
  # (`NccWorker.HostNative`), each `{path, %{"sha256", "size"}}`, so the
  # portal can verify them again. Only read for a "host_native" scope.
  defp collect_host_native(%{scope: "host_native"} = result, project_dir, package_name)
       when is_binary(package_name) do
    files =
      case get_in(result, [:host_native_build, :file_manifest]) do
        nil ->
          []

        manifest ->
          collect_pure_elixir_manifest(
            %{beam_scan: %{file_manifest: manifest}},
            project_dir,
            package_name
          )
      end

    archives =
      for {path, %{"sha256" => _} = entry} <- Map.get(result, :host_native_archives) || [],
          is_binary(path),
          do: {path, entry}

    files ++ archives
  end

  defp collect_host_native(_result, _project_dir, _package_name), do: []

  @spec package_index(String.t(), String.t() | nil, %{String.t() => String.t()}) ::
          %{String.t() => String.t()}
  defp package_index(_build_path, nil, release_index), do: release_index

  defp package_index(build_path, package_name, release_index) do
    app_dir = Path.join([build_path, "lib", package_name])

    if File.dir?(app_dir),
      do: app_dir |> walk_files() |> Map.new(&{Path.relative_to(&1, app_dir), &1}),
      else: release_index
  end

  @spec find_build_path(String.t(), String.t()) :: String.t() | nil
  defp find_build_path(project_dir, system_name) do
    build_dir = Path.join(project_dir, "_build")
    target_suffix = String.replace_prefix(system_name, "nerves_system_", "")
    candidate = Path.join(build_dir, target_suffix)

    if File.dir?(candidate), do: candidate, else: matching_build_path(build_dir, system_name)
  end

  defp matching_build_path(build_dir, system_name) do
    case File.ls(build_dir) do
      {:ok, dirs} -> Enum.find_value(dirs, &matching_target(build_dir, system_name, &1))
      _ -> nil
    end
  end

  defp matching_target(build_dir, system_name, dir) do
    path = Path.join(build_dir, dir)
    if File.dir?(path) and String.contains?(system_name, dir), do: path
  end

  @spec collect_manifest_entries(map() | nil, %{String.t() => String.t()}, String.t()) ::
          [{String.t(), map()}]
  defp collect_manifest_entries(nil, _index, _source), do: []

  defp collect_manifest_entries(scan, index, _source) do
    entries = manifest_entries(scan)

    # Map each manifest entry to {source_path, entry}
    entries
    |> Enum.map(fn entry ->
      # The manifest entry has a relative path like "ebin/myapp.beam" or "priv/static/file.js"
      # We need to locate this in the build directory structure
      relative_path = entry["path"] || entry[:path]
      source_path = Map.get(index, relative_path)

      if is_nil(source_path) do
        Logger.debug("Could not find file for path: #{relative_path}")
      end

      {source_path, entry}
    end)
    |> Enum.reject(fn {source, _entry} -> is_nil(source) end)
  end

  # Walk the release tree once and index every file by all of its trailing
  # segment suffixes, so a manifest entry like "ebin/jason.beam" becomes a map
  # lookup.
  #
  # This used to be one `Path.wildcard/1` call per manifest entry, with a `**`
  # pattern that walks the whole release tree. A single system carries on the
  # order of a thousand entries, so the archive step re-walked the same tree a
  # thousand times: measured at roughly 0.24s per file, several minutes per
  # target on top of a firmware build that itself takes about five.
  #
  # Ties keep the lexicographically smallest path, matching what the wildcard
  # returned: it sorts its results and the caller took the head.
  @spec build_rel_index(String.t()) :: %{String.t() => String.t()}
  defp build_rel_index(build_path) do
    # Firmware builds land under "rel"; other builds under "dev/rel".
    [Path.join(build_path, "rel"), Path.join([build_path, "dev", "rel"])]
    |> Enum.filter(&File.dir?/1)
    |> Enum.reduce(%{}, fn rel_dir, acc ->
      rel_dir
      |> walk_files()
      |> Enum.reduce(acc, fn path, inner ->
        index_file(path, rel_dir, inner)
      end)
    end)
  end

  @spec path_suffixes([String.t()]) :: [String.t()]
  defp path_suffixes(segments) do
    Enum.map(0..(length(segments) - 1)//1, fn drop ->
      segments |> Enum.drop(drop) |> Enum.join("/")
    end)
  end

  @spec walk_files(String.t()) :: [String.t()]
  defp walk_files(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          walk_entry(dir, entry)
        end)

      {:error, _} ->
        []
    end
  end

  @spec archive_file(String.t(), String.t(), map()) ::
          {:ok, :archived, non_neg_integer()} | {:ok, :skipped} | {:error, term()}
  defp archive_file(archive_dir, source_path, entry) do
    sha256 = entry["sha256"] || entry[:sha256]

    if is_nil(sha256) or sha256 == "" do
      {:error, :no_hash}
    else
      dest_path = Path.join(archive_dir, sha256)

      # Skip if file already exists
      if File.exists?(dest_path) do
        {:ok, :skipped}
      else
        copy_archive_file(source_path, dest_path)
      end
    end
  end

  defp dependency_files(system_result, index) do
    case system_result[:dependency_scans] do
      nil ->
        []

      deps when is_map(deps) ->
        deps
        |> Enum.flat_map(fn {app_version, dep_scan} ->
          collect_manifest_entries(dep_scan, index, app_version)
        end)

      _ ->
        []
    end
  end

  defp manifest_entries(scan) do
    case field(scan, :footprint) do
      nil ->
        split_manifest(field(scan, :file_manifest))

      footprint ->
        case field(footprint, :file_manifest) do
          nil -> field(footprint, :manifest) || []
          manifest -> split_manifest(manifest)
        end
    end
  end

  defp split_manifest(nil), do: []

  defp split_manifest(manifest),
    do: (field(manifest, :ebin) || []) ++ (field(manifest, :priv) || [])

  defp field(map, key), do: map[Atom.to_string(key)] || map[key]

  defp index_file(path, rel_dir, inner) do
    path
    |> Path.relative_to(rel_dir)
    |> Path.split()
    |> path_suffixes()
    |> Enum.reduce(inner, fn suffix, map ->
      Map.update(map, suffix, path, &min(&1, path))
    end)
  end

  defp walk_entry(dir, entry) do
    path = Path.join(dir, entry)

    cond do
      File.dir?(path) -> walk_files(path)
      File.regular?(path) -> [path]
      true -> []
    end
  end

  # Read-only hashing of a file found under the worker's own build tree.
  # sobelow_skip ["Traversal.FileModule"]
  defp file_sha256(path) do
    case File.read(path) do
      {:ok, bytes} -> :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      {:error, _} -> nil
    end
  end

  # Called with release files indexed by build_rel_index/1 and locally computed SHA256 names.
  # These operations run inside the worker; host ingestion validates blob names separately.
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_archive_file(source_path, dest_path) do
    # Copy the file to the archive
    case File.cp(source_path, dest_path) do
      :ok ->
        # Normalize non-executable permissions on all files
        File.chmod!(dest_path, 0o644)

        # Return the size
        %{size: size} = File.stat!(dest_path)
        {:ok, :archived, size}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
