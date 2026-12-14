defmodule NccWorker.HexHome do
  @moduledoc """
  Gives every build target its own `HEX_HOME` while keeping the tarball cache shared.

  Hex rewrites its registry cache wholesale, without a lock, so concurrent `mix`
  processes on one `HEX_HOME` crashed each other and the package was recorded as a
  false build failure. Targets share one project dir, so the home is per target, not
  per container: one writer per file.

  `packages/` (content-addressed tarballs) is shared by symlink. The registry cache is
  copied in, under every name in `@registries`, each under its own name: Hex 2.5 uses
  `cache.ets`, 2.6 and later `cache.bin`. The image pins Hex, and `registry_file/1`
  names the file of each checked release line, so an unknown Hex bump fails
  `NccWorker.DockerfileTest` until someone checks.

  `publish/1` copies the registry back to a temporary name in the shared dir and then
  renames it: atomic within one filesystem, so a reader never sees a torn file. The
  temporary file must be in the shared dir because a cross-device rename fails.

  The "shared" home is the worker's own `HEX_HOME`, for a build the run's home that
  `NccWorker.HexCache` seeds, never the read-only host mount.

  Every failure returns `nil` or `:ok`: falling back to the shared home or a stale
  registry is not worth failing a build over.
  """

  # From `Hex.Registry.Server`'s `@filename`. Add a line only after reading that
  # release's source.
  @registry_by_hex %{{2, 5} => "cache.ets", {2, 6} => "cache.bin", {2, 8} => "cache.bin"}
  # Newest first: the file the pinned Hex uses leads.
  @registries ["cache.bin", "cache.ets"]
  @config "hex.config"

  # Not `.hex`: typedstruct's mix.exs reads `<deps_path>/../.hex` as a file and raises
  # on a directory.
  @dir ".ncc-hex"

  @doc """
  Creates a private `HEX_HOME` under `project_dir` and returns its path, or
  `nil` when there is no shared cache to seed it from and the caller should
  keep whatever `HEX_HOME` it already has.
  """
  @spec prepare(String.t(), String.t()) :: String.t() | nil
  # project_dir is the generated worker project; name is host or a target from Systems.select/1.
  # sobelow_skip ["Traversal.FileModule"]
  def prepare(project_dir, name) do
    with shared when is_binary(shared) <- shared_root(),
         dir = Path.join([project_dir, @dir, name]),
         false <- Path.expand(dir) == Path.expand(shared),
         :ok <- File.mkdir_p(dir) do
      link_packages(shared, dir)
      Enum.each(@registries, &seed(shared, dir, &1))
      seed(shared, dir, @config)
      dir
    else
      _ -> nil
    end
  end

  @doc """
  The registry cache file `hex_version` reads and writes, or `:error` for a
  Hex release line nobody has checked.
  """
  @spec registry_file(String.t()) :: {:ok, String.t()} | :error
  def registry_file(hex_version) do
    with {:ok, %Version{major: major, minor: minor}} <- Version.parse(hex_version),
         {:ok, name} <- Map.fetch(@registry_by_hex, {major, minor}) do
      {:ok, name}
    else
      _ -> :error
    end
  end

  @doc "Every registry cache name this module shares, newest Hex first."
  @spec registry_files() :: [String.t()]
  def registry_files, do: @registries

  @doc """
  Copies this build's registry back over the shared one so the next build
  starts warm. Never raises: a stale shared registry costs a refetch.
  """
  @spec publish(String.t() | nil) :: :ok
  def publish(nil), do: :ok

  def publish(dir) do
    with shared when is_binary(shared) <- shared_root() do
      Enum.each(@registries, &publish(dir, shared, &1))
    end

    :ok
  rescue
    _ -> :ok
  end

  # dir is a private HEX_HOME returned by prepare/2; shared root comes from the
  # worker environment; name is one of @registries.
  # sobelow_skip ["Traversal.FileModule"]
  defp publish(dir, shared, name) do
    src = Path.join(dir, name)

    if File.regular?(src) do
      tmp = Path.join(shared, ".#{name}.#{:erlang.unique_integer([:positive])}")

      with :ok <- File.cp(src, tmp),
           :ok <- File.rename(tmp, Path.join(shared, name)) do
        :ok
      else
        _ -> File.rm(tmp)
      end
    end
  end

  # Only the envs handed to `mix` are rewritten, so this still reads the shared home.
  defp shared_root do
    case System.get_env("HEX_HOME") do
      dir when is_binary(dir) and dir != "" -> if File.dir?(dir), do: dir, else: nil
      _ -> nil
    end
  end

  # Both roots are from prepare/2; the intentional link exposes only the mounted package cache.
  # sobelow_skip ["Traversal.FileModule"]
  defp link_packages(shared, dir) do
    target = Path.join(shared, "packages")
    link = Path.join(dir, "packages")

    File.mkdir_p(target)

    case File.read_link(link) do
      {:ok, _} -> :ok
      _ -> File.ln_s(target, link)
    end
  end

  # Called by prepare/2 with fixed registry/hex.config names and worker-owned cache directories.
  # sobelow_skip ["Traversal.FileModule"]
  defp seed(shared, dir, name) do
    src = Path.join(shared, name)
    dest = Path.join(dir, name)

    if File.regular?(src) and not File.exists?(dest) do
      File.cp(src, dest)
    end

    :ok
  end
end
