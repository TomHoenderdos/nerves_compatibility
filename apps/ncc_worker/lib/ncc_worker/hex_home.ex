defmodule NccWorker.HexHome do
  @moduledoc """
  Gives every build target its own `HEX_HOME` while keeping the expensive part
  of the cache shared.

  The container mounts one host directory at `/hex-cache` and points `HEX_HOME`
  at it, so every concurrent build wrote to the same `cache.ets`. Hex kept its
  registry in that single file and rewrote it wholesale from
  `Hex.Registry.Server.persist/2`, which was not atomic and did not lock. Two
  mix processes persisting at the same moment left one of them matching on
  `{:error, :eaccess}`, and because that crash surfaces as a non-zero `mix`
  exit, the package was recorded as failing to build. It read as a property of
  the package, so the catalogue published false negatives: 15 of 552 builds on
  the day this was found, spread over unrelated packages and single targets,
  which is the signature of a race rather than of anything the packages had in
  common.

  Per-target isolation rather than per-container: three targets share one
  project directory inside a container and each runs its own `mix`, so a
  container-wide `HEX_HOME` would only have narrowed the race, not closed it.
  One writer per file closes it.

  What stays shared is `packages/`, the 22k downloaded tarballs, by symlink.
  Those are content-addressed, written once under a name that already encodes
  the version, and re-downloading them is what the cache exists to avoid.
  The registry cache is copied in instead, because it is the file being
  written.

  Hex 2.6 renamed that file: it writes `cache.bin` (a header, a CRC32 and one
  term, replaced by rename), reads `cache.ets` only when there is no
  `cache.bin`, and leaves `cache.ets` where it is; 2.5 and earlier read and
  write only `cache.ets`, an ETS file. Hex 2.8, the first to verify hex.pm's
  registry with root keys, keeps `cache.bin` in the same format and stores
  the key lists in it too. Both are seeded and published, each
  under its own name and never under the other's, so a Hex only ever finds
  the format it reads. Sharing only `cache.ets` after the image moved to 2.6
  shared nothing: every target fetched the whole registry again. The image
  pins Hex, and `registry_file/1` names the file of each Hex release line this
  was checked against, so a bump to one it does not know fails
  `NccWorker.DockerfileTest` until someone checks.

  Publishing back is a copy to a temporary name in the shared directory
  followed by `rename`, which is atomic within a filesystem: a reader either
  sees the whole old file or the whole new one. Last writer wins, and a build
  that started with a slightly older registry can only put back a registry that
  is complete, never a torn one. `File.rename/2` is used rather than a plain
  copy for exactly that reason, and the temporary file has to live in the
  shared directory rather than in the build's own tree, because the two are
  separate mounts and a cross-device rename fails with `:exdev`.

  The "shared" home is whatever `HEX_HOME` the worker runs with. For a build
  that is no longer the host's `/hex-cache`, which is read-only, but the
  run's own home that `NccWorker.HexCache` seeds from it: the targets share
  that run's tarballs and registry, never another run's, and a download lands
  in the run's dir for the host to verify and promote.

  Every failure path here returns `nil` or `:ok`. The worst case is a build
  that falls back to the shared `HEX_HOME` and might hit the original race, or
  one that leaves the shared registry a little staler than it found it. Neither
  is worth failing a build over.
  """

  # Hex release line => the registry cache it reads and writes, from
  # `Hex.Registry.Server`'s `@filename`. Add a line only after reading that
  # release's source.
  @registry_by_hex %{{2, 5} => "cache.ets", {2, 6} => "cache.bin", {2, 8} => "cache.bin"}
  # Newest first: the file the pinned Hex uses leads.
  @registries ["cache.bin", "cache.ets"]
  @config "hex.config"

  # Not `.hex`: typedstruct's mix.exs (0.5.4) reads `<deps_path>/../.hex` to
  # learn the version it was published at, and `File.read!/1` on a directory
  # raises, which failed every project depending on it (15 packages on
  # 2026-10-21). Hex writes no such file in a project, so the name is ours to
  # choose; this one no package has a reason to look for.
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

  # The worker's own environment still points at the mounted cache: only the
  # environments handed to `mix` are rewritten, so this keeps reading the
  # original value however many private homes have been created.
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
