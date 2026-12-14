defmodule Compatibility.Builder.Argv do
  @moduledoc """
  The `docker run` argument list for one worker build container.

  A pure function of a plain map, so every host that starts a worker (portal
  builders and remote builders) runs the same sandbox. Callers resolve paths,
  user and config into the map; this module alone decides what the container
  gets. `test/fixtures/argv/post_isolation.exs` pins the result.

  Caches (`:paths` are host paths):

    * build cache: always read-only; host-side promotion is its only writer.
    * `/nerves-cache` by `:nerves_cache_mode`: `:readonly` for builds, `:warm`
      (rw) for the warm run, its only writer, `:rw` (rw plus
      `NCC_NERVES_CACHE_RW=1`) for the one-release rollback.
    * `/hex-cache` by `:hex_cache_mode` (`hex_cache_mode/2`): `:readonly` for
      builds, `:rw` (plus `NCC_HEX_CACHE_RW=1`) for the rollback, `:legacy`
      (rw, no env) for an image without the `ncc.hex-cache=seeded` label.

  Every container runs under gVisor (`runtime_flag/0`) with no fallback, and
  must have a memory limit, or `build/1` raises: docker-ncc's authz policy
  denies a container without one, and under gVisor's kvm platform, which
  ignores the pids limit, it is the only bound on a fork bomb.
  """

  @type paths :: %{
          required(:work) => Path.t(),
          required(:out) => Path.t(),
          required(:files) => Path.t(),
          required(:tmp) => Path.t(),
          required(:cache) => Path.t(),
          required(:nerves_cache) => Path.t(),
          required(:hex_cache) => Path.t(),
          optional(:build_cache) => Path.t() | nil,
          optional(:relocate) => %{second: Path.t(), third: Path.t()} | nil
        }

  @type nerves_cache_mode :: :readonly | :warm | :rw
  @type hex_cache_mode :: :readonly | :rw | :legacy

  @hex_cache_label "ncc.hex-cache"
  @relocate_label "ncc.relocate"

  @runtime_flag "--runtime=runsc"

  @type spec :: %{
          required(:container_name) => String.t(),
          required(:user) => String.t(),
          required(:image) => String.t(),
          required(:paths) => paths(),
          required(:nerves_cache_mode) => nerves_cache_mode(),
          optional(:hex_cache_mode) => hex_cache_mode(),
          optional(:cpus) => String.t() | number() | nil,
          required(:memory) => String.t() | pos_integer(),
          optional(:build_concurrency) => String.t() | pos_integer() | nil
        }

  @doc "The argument list for `docker`, starting with `run` and ending with the image."
  @spec build(spec()) :: [String.t()]
  def build(spec) do
    paths = Map.fetch!(spec, :paths)
    image = Map.fetch!(spec, :image)
    nerves_cache_mode = Map.fetch!(spec, :nerves_cache_mode)
    hex_cache_mode = Map.get(spec, :hex_cache_mode, :readonly)

    validate_paths!(paths)
    validate_image!(image)
    validate_memory!(Map.get(spec, :memory))

    flags(spec) ++
      limits(spec) ++
      mounts(paths, nerves_cache_mode, hex_cache_mode) ++
      env() ++
      nerves_cache_env(nerves_cache_mode) ++
      hex_cache_env(hex_cache_mode) ++
      build_cache_env(paths) ++
      cpu_env(spec) ++ concurrency_env(spec) ++ [image]
  end

  # A comma would inject extra `--mount` options.
  defp validate_paths!(paths) do
    Enum.each(paths, fn {_key, value} ->
      if is_binary(value) and String.contains?(value, ",") do
        raise ArgumentError,
              "path contains a comma, which `--mount` would read as a separator: #{inspect(value)}"
      end
    end)
  end

  @doc """
  Whether `value` is a memory limit `docker run --memory` reads as a positive
  size: a number of bytes, or one with a `k`, `m`, `g`, `t` or `p` unit (and
  an optional `i`/`b`). docker reads `0` as no limit at all, so that is not
  one.
  """
  @spec memory_limit?(term()) :: boolean()
  def memory_limit?(value) when is_integer(value), do: value > 0

  def memory_limit?(value) when is_binary(value) do
    case Regex.run(~r/\A([0-9]+(?:\.[0-9]+)?)[kmgtp]?i?b?\z/i, value) do
      [_, number] -> String.trim(number, "0") not in ["", "."]
      nil -> false
    end
  end

  def memory_limit?(_value), do: false

  defp validate_memory!(memory) do
    unless memory_limit?(memory) do
      raise ArgumentError,
            "every ncc container needs a memory limit (`docker run --memory`), got #{inspect(memory)}"
    end
  end

  defp validate_image!(image) do
    if String.starts_with?(image, "-") do
      raise ArgumentError,
            "image starts with '-', which docker would read as a flag: #{inspect(image)}"
    end
  end

  defp flags(spec) do
    [
      "run",
      "--rm",
      "--pull=never",
      "--name",
      Map.fetch!(spec, :container_name),
      "--user",
      Map.fetch!(spec, :user),
      "--cap-drop=ALL",
      "--security-opt=no-new-privileges",
      # /tmp and ~/.cache, the toolchain's only write targets, are per-run binds.
      "--read-only",
      "--pids-limit",
      "4096",
      # An escape lands in the gVisor sentry, not the host kernel.
      @runtime_flag
    ]
  end

  @doc """
  The `docker run` flag every ncc container starts with: a build, a warm
  run, the egress probe and the build-cache promotion copy alike.
  """
  @spec runtime_flag() :: String.t()
  def runtime_flag, do: @runtime_flag

  # A CPU cap keeps a build from starving other services on a shared host.
  defp limits(spec) do
    [{:cpus, "--cpus"}, {:memory, "--memory"}]
    |> Enum.flat_map(fn {key, flag} ->
      case Map.get(spec, key) do
        nil -> []
        value -> [flag, to_string(value)]
      end
    end)
  end

  defp mounts(paths, nerves_cache_mode, hex_cache_mode) do
    List.flatten([
      bind(Map.fetch!(paths, :work), "/work"),
      bind(Map.fetch!(paths, :out), "/out"),
      bind(Map.fetch!(paths, :files), "/files"),
      # Not tmpfs: `mix firmware` puts whole rootfs images in /tmp.
      bind(Map.fetch!(paths, :tmp), "/tmp"),
      bind(Map.fetch!(paths, :cache), "/home/nerves/.cache"),
      nerves_cache_mount(Map.fetch!(paths, :nerves_cache), nerves_cache_mode),
      hex_cache_mount(Map.fetch!(paths, :hex_cache), hex_cache_mode),
      build_cache_mount(Map.get(paths, :build_cache)),
      relocate_mounts(Map.get(paths, :relocate))
    ])
  end

  # Writable per-run scratch for a relocating build's second and third
  # builds (`Compatibility.Relocation.bases/0`); no other build gets them.
  defp relocate_mounts(%{second: second, third: third}) do
    bases = Compatibility.Relocation.bases()
    [bind(second, bases.second), bind(third, bases.third)]
  end

  defp relocate_mounts(nil), do: []

  defp bind(source, target), do: ["--mount", "type=bind,source=#{source},target=#{target}"]

  # Read-only: Nerves only checks `.fingerprint`, so a writable cache would
  # let a build swap a toolchain or rootfs under every later firmware.
  defp nerves_cache_mount(dir, :readonly),
    do: ["--mount", "type=bind,source=#{dir},target=/nerves-cache,readonly"]

  defp nerves_cache_mount(dir, mode) when mode in [:warm, :rw], do: bind(dir, "/nerves-cache")

  defp nerves_cache_env(:rw), do: ["-e", "NCC_NERVES_CACHE_RW=1"]
  defp nerves_cache_env(mode) when mode in [:readonly, :warm], do: []

  # Read-only: a writable cache would let a build leave a `hex.config` or
  # registry cache with its own mirror or checksums for later builds to trust.
  defp hex_cache_mount(dir, :readonly),
    do: ["--mount", "type=bind,source=#{dir},target=/hex-cache,readonly"]

  defp hex_cache_mount(dir, mode) when mode in [:rw, :legacy], do: bind(dir, "/hex-cache")

  # An unlabelled image ignores the variable, so `:legacy` sends nothing.
  defp hex_cache_env(:rw), do: ["-e", "NCC_HEX_CACHE_RW=1"]
  defp hex_cache_env(mode) when mode in [:readonly, :legacy], do: []

  @doc """
  The image label that says the image's worker seeds a per-run `HEX_HOME`
  from a read-only `/hex-cache` (`NccWorker.HexCache`). Both worker
  Dockerfiles set it to `seeded`.
  """
  @spec hex_cache_label() :: String.t()
  def hex_cache_label, do: @hex_cache_label

  @doc """
  The Hex cache mode for an image whose `hex_cache_label/0` reads `label`
  (`nil` when absent or unknown), with the `NCC_HEX_CACHE_RW=1` rollback
  `rw?` taking precedence. Only a `seeded` image gets the read-only mount:
  an older one would write into it and fail its `deps.get`, which the run
  would publish as the package failing to build. A lease keeps the image it
  was created with, so a host can be asked to run one from before the label.
  """
  @spec hex_cache_mode(String.t() | nil, boolean()) :: hex_cache_mode()
  def hex_cache_mode(_label, true), do: :rw
  def hex_cache_mode("seeded", false), do: :readonly
  def hex_cache_mode(_label, false), do: :legacy

  @doc """
  The image label that says the image pre-creates the relocation mount
  points (`/home/ncc-relocate`, `/Users`, `Compatibility.Relocation.bases/0`)
  and its worker reads `NCC_INPUT.judge.relocate`. Both worker Dockerfiles
  set it to `1`.
  """
  @spec relocate_label() :: String.t()
  def relocate_label, do: @relocate_label

  @doc """
  Whether an image whose `relocate_label/0` reads `label` (`nil` when absent)
  may run a build that relocates: only `"1"`. An older image has neither
  mount point on its read-only root, so a job on it is sent no `relocate`
  and gets no relocation binds (the umbrella re-review's T1).
  """
  @spec relocate_ready?(String.t() | nil) :: boolean()
  def relocate_ready?("1"), do: true
  def relocate_ready?(_label), do: false

  defp build_cache_mount(nil), do: []

  # Read-only: a writable cache would let package code plant beams under
  # another dependency's key. Host-side promotion is the only writer.
  defp build_cache_mount(dir),
    do: ["--mount", "type=bind,source=#{dir},target=/build-cache,readonly"]

  defp env do
    [
      "-e",
      "NCC_INPUT=/work/input.json",
      "-e",
      "LANG=C.UTF-8",
      "-e",
      "HOME=/home/nerves",
      "-e",
      "HEX_HOME=/hex-cache",
      # As uid 0 GNU tar chowns, which fails under --cap-drop=ALL. Drop the
      # chown rather than grant CAP_CHOWN to untrusted code.
      "-e",
      "TAR_OPTIONS=--no-same-owner"
    ]
  end

  defp build_cache_env(paths) do
    case Map.get(paths, :build_cache) do
      nil -> []
      _dir -> ["-e", "NCC_BUILD_CACHE=/build-cache"]
    end
  end

  # `--cpus` is a quota: nproc still shows every host core, so the BEAM would
  # start a busy-waiting scheduler per host core. Tell the runtimes the quota.
  # MAKEFLAGS: elixir_make passes no -j, so big NIFs would build on one core.
  # A Makefile that is not parallel-safe fails only here ("No such file" on
  # one target's object file): that is a package bug, not an incompatibility.
  defp cpu_env(spec) do
    case cpu_quota(spec) do
      nil ->
        []

      quota ->
        beam_flags = "+S #{quota}:#{quota} +sbwt none +sbwtdcpu none +sbwtdio none"

        # sqfstar also sizes threads by host cores; the worker passes `-processors`.
        [
          "-e",
          "ERL_FLAGS=#{beam_flags}",
          "-e",
          "ELIXIR_ERL_OPTIONS=#{beam_flags}",
          "-e",
          "NCC_SQUASHFS_PROCESSORS=#{quota}",
          "-e",
          "MAKEFLAGS=-j#{quota}"
        ]
    end
  end

  # Whole cores, at least one.
  defp cpu_quota(spec) do
    with value when not is_nil(value) <- Map.get(spec, :cpus),
         {cpus, _rest} <- Float.parse(to_string(value)) do
      max(1, trunc(cpus))
    else
      _ -> nil
    end
  end

  # Targets built at once in one container; unset means one. The gain is
  # overlapping single-threaded stretches (release, squashfs, fwup).
  defp concurrency_env(spec) do
    case Map.get(spec, :build_concurrency) do
      nil -> []
      value -> ["-e", "NCC_BUILD_CONCURRENCY=#{value}"]
    end
  end

  @doc """
  The container name for a run id: `ncc-` plus `safe_name/1` of it. Every
  host names its containers this way, so a run's container can be found,
  killed or listed by the same rule on any of them.
  """
  @spec container_name(String.t()) :: String.t()
  def container_name(run_id), do: "ncc-#{safe_name(run_id)}"

  @doc """
  The one transform from a run id to a directory or container name: anything
  outside `[A-Za-z0-9_.-]` becomes `_`, and the names that would escape a
  scratch root (`""`, `"."`, `".."`) raise. `Portal.Builder.safe_name/1` and
  the remote agent's scratch layout are this function.
  """
  @spec safe_name(String.t()) :: String.t()
  def safe_name(run_id) when run_id in ["", ".", ".."],
    do: raise(ArgumentError, "invalid directory name")

  def safe_name(run_id), do: String.replace(run_id, ~r/[^A-Za-z0-9_.\-]/, "_")
end
