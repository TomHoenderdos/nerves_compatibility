defmodule Portal.Builder do
  @moduledoc """
  Host-side Docker invocation for a single package build.

  Host-side replacement for the retired standalone runner. Keeps the `docker run`
  invocation contract stable for the worker: same mounts (`/work`, `/out`, `/files`,
  `/nerves-cache` ← nerves cache (read-only except for a warm run),
  `/hex-cache` ← hex cache), `--user uid:gid`, `--pull=never`, the worker image,
  `NCC_INPUT=/work/input.json`, container naming, and a wall-clock timeout.

  This module never writes to the database. `Portal.Workers.Build` calls
  `build/2`, interprets the returned exit code, and ingests the parsed
  `result.json` into `Portal.Catalog`.

  The docker argv itself is `Compatibility.Builder.Argv.build/1`, shared with
  remote builders so both run the same sandbox; this module resolves the
  host's config into its input and runs the container.
  """

  require Logger

  alias Compatibility.Builder.Argv
  alias Portal.BuildCache.L2
  alias Portal.Builder.{Cmd, Stop}
  alias Portal.Builders.ResultJson

  # See `read_log/1`.
  @log_tail_bytes 1024 * 1024

  @total_timeout_ms :timer.hours(2)
  @zero_digest "sha256:0000000000000000000000000000000000000000000000000000000000000000"

  # The build egress filter (isolation spec, section 3), declared in the
  # builder host's configuration. The preflight looks for this marker, the
  # comment on the ruleset's final drop, so a table that is present but older
  # or emptied does not pass. Bump it together with that ruleset and the
  # release's `:egress_table_hashes` when no build host may keep the old
  # ruleset for a moment; a change that only adds drops keeps the marker, and
  # the old ruleset's hashes stay in the list until every host lists the new.
  @egress_table "ncc_egress"
  @egress_marker "ncc_egress_v1"
  @egress_icc_marker "ncc_egress_icc_v1"

  # Listing an nftables table takes CAP_NET_ADMIN, which the portal does not
  # have. On a builder a root helper answers every connection to this socket
  # with `nft -s list` of the filter's tables and nothing else; the builder
  # host's configuration runs it. `:egress_status_socket` overrides it.
  @egress_status_socket "/run/ncc-egress/status.sock"

  # A hung helper must not block a `:builds` slot forever; `probe_egress/1`
  # bounds the whole read to this many milliseconds and fails closed past it.
  # Overridable per call (`:timeout_ms`) so tests use a short bound.
  @egress_probe_timeout_ms :timer.seconds(10)

  # The helper's answer is two short tables; anything much longer is not one.
  @egress_status_max_bytes 64 * 1024

  @type build_args :: %{
          required(:run_id) => String.t(),
          # Required for every mode except "warm_nerves" and "system_abi",
          # which build no package.
          optional(:package) => String.t(),
          optional(:version) => String.t(),
          optional(:image) => String.t(),
          optional(:image_digest) => String.t(),
          optional(:systems_filter) => [String.t()] | nil,
          # For a pinned firmware build (`Portal.Pins.FirmwareBuild`): its
          # one system at its exact release, `%{system => "== X.Y.Z"}`,
          # `NCC_INPUT.systems_override`.
          optional(:systems_override) => %{String.t() => String.t()} | nil,
          optional(:mode) => String.t() | nil,
          # For `mode: "toolchain"`: the toolchain the run was queued for,
          # e.g. `%{elixir: "1.19", otp: "28"}`.
          optional(:toolchain) => %{elixir: String.t(), otp: String.t()} | nil,
          # For `mode: "host_native"`: the glibc Linux triple the build is
          # for (`Compatibility.HostTriple`), `NCC_INPUT.triple`.
          optional(:triple) => String.t() | nil,
          # For `mode: "toolchain"`: `"include"` runs the worker's optional
          # dependencies pass, `"exclude"` builds without it, `"world"`
          # resolves the closure of `:world_members`.
          optional(:optional_deps) => String.t() | nil,
          # For mode: "toolchain": a Compatibility.ConfigVariants name; nil is "default".
          optional(:config_variant) => String.t() | nil,
          # For mode: "toolchain" and a firmware build (no mode): `true` also
          # builds the deterministic siblings (`Portal.Deterministic`,
          # `NCC_INPUT.deterministic`); any other value asks for none.
          optional(:deterministic) => boolean() | nil,
          # For `optional_deps: "world"`: the world's name and its member
          # package names (`Compatibility.Worlds`).
          optional(:world) => String.t() | nil,
          optional(:world_members) => [String.t()] | nil,
          # For `optional_deps: "pinned"` (`Portal.Workers.PinnedBuild`): the
          # set (`Compatibility.Pins`), `NCC_INPUT.pins`.
          optional(:pins) => map() | nil,
          # For a firmware build (no `mode`): `%{"name", "members"}`, the
          # firmware world the worker builds per passing target
          # (`Portal.Settings.worker_firmware_world/1`). Never sent with a mode.
          optional(:firmware_world) => map() | nil,
          optional(:argus) => map() | nil,
          # For `mode: "warm_nerves"`: `%{"name", "version"}` pairs to warm
          # (`Portal.Workers.WarmNerves`); `[]` warms what the template resolves.
          optional(:nerves_packages) => [%{String.t() => String.t()}] | nil,
          # For `mode: "system_abi"`: at most eight `%{"system", "version"}`
          # pairs whose ABI to read (`Portal.Workers.SystemAbiRun`).
          optional(:system_abi) => [%{String.t() => String.t()}] | nil,
          # TCP targets the worker probes before any `mix` (`Portal.EgressCheck`).
          optional(:egress_probe) => [%{String.t() => String.t() | pos_integer()}] | nil,
          # NCC_INPUT.judge (precompiled judge refinements): judge options for a toolchain build.
          optional(:judge) => map() | nil,
          # Per-call overrides of `NCC_BUILD_MEMORY` (or the run kind's limit,
          # `memory_for/1`) and `NCC_BUILD_CONCURRENCY`: the retry of an
          # OOM-killed build (`Portal.Workers.OomRetry`).
          optional(:memory) => String.t() | pos_integer() | nil,
          optional(:build_concurrency) => pos_integer() | nil
        }

  @type build_result :: %{
          exit_code: non_neg_integer(),
          result: map() | nil,
          files_dir: Path.t(),
          output_dir: Path.t(),
          log: String.t(),
          # The parsed `/out/resources.json` (`read_resources/1`), or nil.
          resources: map() | nil
        }

  # ── Config ───────────────────────────────────────────────────────────────

  @doc "Configured worker docker image (tag or name@digest)."
  @spec docker_image() :: String.t()
  def docker_image, do: config(:docker_image, "ncc-worker:local")

  @doc "Root directory for per-run scratch dirs."
  @spec scratch_root() :: Path.t()
  def scratch_root, do: config(:scratch_root, Path.expand("~/.ncc-scratch"))

  @doc "Host path for the shared Nerves cache (mounted at /nerves-cache)."
  @spec nerves_cache() :: Path.t()
  def nerves_cache, do: config(:nerves_cache, Path.expand("~/.ncc-nerves-cache"))

  @doc "Host path for the shared Hex cache (mounted at /hex-cache)."
  @spec hex_cache() :: Path.t()
  def hex_cache, do: config(:hex_cache, Path.expand("~/.ncc-hex-cache"))

  @doc """
  Host path for the shared dependency build cache, or nil when it is off.

  Unset is the default and means the worker compiles every dependency from
  scratch, which is what it did before the cache existed. That makes turning it
  off a config change rather than a deploy, which is what you want for something
  whose failure mode is subtly wrong artifacts rather than a crash.
  """
  @spec build_cache() :: Path.t() | nil
  def build_cache, do: config(:build_cache, nil)

  @doc """
  Minimum free bytes on the scratch filesystem required to start a build.

  One scratch tree is ~3.5G and the build host runs `builds:3`, so three can be
  live at once. 25G is roughly two builds of headroom above that worst case.

  This is a per-build check at start, not a reservation: three builds can each
  pass it and still fill the disk between them. It turns a full disk into a
  clean, visible refusal instead of an `:enospc` mid-stream — maintaining the
  headroom in the first place is `Portal.Workers.Sweep`'s job.
  """
  @spec min_free_bytes() :: non_neg_integer()
  def min_free_bytes, do: gb_config(:min_free_disk_gb, 25)

  @doc """
  Minimum free bytes on the scratch filesystem to start a build of `mode`
  (`build/2`'s `:mode`).

  A toolchain build (`"toolchain"`) has its own floor,
  `:min_free_disk_gb_toolchain` (`NCC_MIN_FREE_GB_TOOLCHAIN`, default 5),
  never above `min_free_bytes/0`. Its scratch tree is a `mix new` project
  with its deps: 32 MB at the median and 242 MB at the most over 47 live
  runs sampled on three builders (2026-11-17), against ~3.5 GB for a
  firmware tree. Six at that maximum, the widest toolchain queue any
  builder runs, is 1.5 GB; 5 GB leaves three times that for what 20 s
  samples miss. Under the firmware floor a node keeps building toolchain
  jobs instead of refusing every one. Every other mode, a host-native NIF
  build and a Nerves cache warm included, keeps `min_free_bytes/0`.
  """
  @spec min_free_bytes(String.t() | nil) :: non_neg_integer()
  def min_free_bytes("toolchain"),
    do: min(gb_config(:min_free_disk_gb_toolchain, 5), min_free_bytes())

  def min_free_bytes(_mode), do: min_free_bytes()

  # Env vars arrive as strings (nil when unset); config.exs supplies a number.
  defp gb_config(key, default) do
    case key |> config(default) |> to_string() |> Float.parse() do
      {gb, _rest} -> trunc(gb * 1024 * 1024 * 1024)
      :error -> trunc(default * 1024 * 1024 * 1024)
    end
  end

  @doc """
  Minimum free bytes on the build cache filesystem for the L2 prefetch to
  start, and to fetch each further object (`Portal.BuildCache.L2.Prefetch`).
  The prefetch writes up to its byte budget plus the extracted trees into the
  cache root, which may be another filesystem than scratch, so it keeps the
  same headroom as a build: `:prefetch_min_free_bytes`, default
  `min_free_bytes/0`.
  """
  @spec prefetch_min_free_bytes() :: non_neg_integer()
  def prefetch_min_free_bytes, do: config(:prefetch_min_free_bytes, nil) || min_free_bytes()

  @doc """
  Hard wall-clock ceiling for one build, in milliseconds.

  Exposed so the Oban config test can assert `Lifeline`'s `rescue_after` still
  sits above it. Rescuing a build that is genuinely still running starts a second
  container and a second multi-gigabyte scratch tree for the same work.
  """
  @spec total_timeout_ms() :: pos_integer()
  def total_timeout_ms, do: @total_timeout_ms

  @doc """
  Whether builds on this host need the egress filter (`check_egress/0`).

  On unless `NCC_EGRESS_CHECK=0` (`:egress_check`), which is for a host without
  docker-ncc and its filter (a laptop, the integration test).
  """
  @spec egress_check?() :: boolean()
  def egress_check?, do: config(:egress_check, true) != false

  @doc """
  The `NCC_INPUT.judge` options for a build of `mode`: for a toolchain
  build (pinned toolchain builds included), `"makefile_rule2" => true`
  while `NCC_JUDGE_MAKEFILE_RULE2=1` (`:judge_makefile_rule2`, precompiled
  judge refinements, item 1), `"foreign_priv" => true` while the
  `foreign_priv_enabled` setting is on (foreign priv spec 3.1, gate 1),
  `"native_side" => true` while `NCC_JUDGE_NATIVE_SIDE=1`
  (`:judge_native_side`: a natively built dependency's native side set
  apart from its beams, and rule 2's finer target and native-tool
  reading, `NccWorker.Portability`; part of the judge revision, so a
  `:toolchain` node without it writes a lower one, which the portal's
  reopen loops on), `"differential" => true` while
  `NCC_JUDGE_DIFFERENTIAL=1` (`:judge_differential`, differential builds:
  `NccWorker.Portability.Differential`), and `"relocate" => true` while the
  `relocate_builds_enabled` setting is on (relocatable builds,
  `NccWorker.Portability.Relocate`; such a job also gets two binds of its
  own scratch, `build_docker_args/4`, when its image carries the relocate
  label, `gate_relocation/1`), but never for a pinned build (`args.pins`):
  ingest stores a pinned build that held as a skip, so its two extra
  compiles would be thrown away (the umbrella re-review's T2); nil when
  none, which the worker reads as off. Remote builds never run toolchain
  builds, so the builder API sends none.
  """
  @spec judge_input(String.t() | nil, map()) :: map() | nil
  def judge_input(mode, args \\ %{})

  def judge_input("toolchain", args) do
    %{}
    |> put_on("makefile_rule2", config(:judge_makefile_rule2, false) == true)
    |> put_on("foreign_priv", Portal.Precompiled.ForeignPriv.enabled?())
    |> put_on("native_side", config(:judge_native_side, false) == true)
    |> put_on(
      "relocate",
      Portal.Settings.get().relocate_builds_enabled == true and Map.get(args, :pins) == nil
    )
    |> put_on("differential", config(:judge_differential, false) == true)
    |> none_as_nil()
  end

  def judge_input(_mode, _args), do: nil

  defp none_as_nil(options) when map_size(options) == 0, do: nil
  defp none_as_nil(options), do: options

  @doc """
  `job` as it may run on its image (the umbrella re-review's T1): a job
  sent `relocate` keeps it, and with it the two relocation binds
  (`build_docker_args/4`), only when the image it runs carries
  `ncc.relocate=1` (`Compatibility.Builder.Argv.relocate_ready?/1`), read
  as the Hex cache label is (`hex_cache_mode/1`: once per digest-pinned
  image, per build for a tag). Otherwise, an image from before the label
  or one docker cannot inspect, `relocate` is dropped and the build runs
  without relocation, the setting notwithstanding: that image has no mount
  point for either bind on its read-only root. Any other job is returned
  as it is, uninspected. `:relocate_image_label` (a fixed label, or
  `fn ref -> {:ok, label} | :error end`) replaces the inspect in tests.
  """
  @spec gate_relocation(map()) :: map()
  def gate_relocation(%{judge: %{"relocate" => true} = judge} = job) do
    ready? =
      case image_label(image_ref(job), :relocate) do
        {:ok, label} -> Argv.relocate_ready?(label)
        :error -> false
      end

    if ready?,
      do: job,
      else: %{job | judge: judge |> Map.delete("relocate") |> none_as_nil()}
  end

  def gate_relocation(job), do: job

  defp put_on(options, key, true), do: Map.put(options, key, true)
  defp put_on(options, _key, _on), do: options

  @doc """
  The `NCC_INPUT.deterministic` of a build of `mode` whose args are `args`:
  `true` when `args.deterministic` is exactly `true` and the build is a
  toolchain build (its sibling, `NccWorker.Deterministic`) or a firmware
  build, no mode (each passing target's, `NccWorker.FirmwareDeterministic`);
  else nil, no key, which the worker reads as off. The builder API sends the
  same for a remote lease.
  """
  @spec deterministic_input(String.t() | nil, map()) :: true | nil
  def deterministic_input(mode, %{deterministic: true}) when mode in ["toolchain", nil], do: true
  def deterministic_input(_mode, _args), do: nil

  @doc """
  The `NCC_INPUT.firmware_inputs` of a build of `mode`: `false` for a
  firmware build (no mode) while `NCC_FIRMWARE_INPUTS=0`
  (`:firmware_inputs`), which turns off the worker's traced pass for its
  firmware targets' compile inputs (`NccWorker.FirmwareInputs`); else nil,
  no key, which the worker (and every worker before it) reads as on. The
  builder API sends the same for a remote lease.
  """
  @spec firmware_inputs_input(String.t() | nil) :: false | nil
  def firmware_inputs_input(nil) do
    if config(:firmware_inputs, true) == false, do: false
  end

  def firmware_inputs_input(_mode), do: nil

  @doc """
  The `NCC_INPUT.firmware_judge` of a build of `mode`: `true` for a
  firmware build (no mode) while `NCC_FIRMWARE_JUDGE=1` (`:firmware_judge`),
  which turns on the worker's judge of every passing firmware target
  (`NccWorker.FirmwareInputs`); else nil, no key, which the worker reads as
  off. The builder API sends the same for a remote lease.
  """
  @spec firmware_judge_input(String.t() | nil) :: true | nil
  def firmware_judge_input(nil) do
    if config(:firmware_judge, false) == true, do: true
  end

  def firmware_judge_input(_mode), do: nil

  @doc """
  The `NCC_INPUT.firmware_judge_budget_sec` of a build of `mode`: the
  judge's own budget (`NCC_FIRMWARE_JUDGE_BUDGET_SEC`,
  `:firmware_judge_budget_sec`) for a firmware build the judge is on for;
  else nil, no key, the worker's default.
  """
  @spec firmware_judge_budget_input(String.t() | nil) :: non_neg_integer() | nil
  def firmware_judge_budget_input(mode) do
    case {firmware_judge_input(mode), config(:firmware_judge_budget_sec, nil)} do
      {true, n} when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  @doc """
  The memory limit `job`'s container runs with: its own `:memory` when set,
  else `NCC_TOOLCHAIN_MEMORY` (`:toolchain_memory`) for a toolchain run and
  `NCC_WARM_MEMORY` (`:warm_memory`) for a warm run, falling back to
  `NCC_BUILD_MEMORY` (`:memory`), which every other run uses. The warm limit
  also bounds the deploy-time warm (`Portal.NervesCache.deploy_warm/1`).
  """
  @spec memory_for(map()) :: String.t() | pos_integer() | nil
  def memory_for(%{memory: memory}) when not is_nil(memory), do: memory
  def memory_for(%{mode: "host_native"}), do: memory_for(%{mode: "toolchain"})
  def memory_for(%{mode: "toolchain"}), do: config(:toolchain_memory, nil) || config(:memory, nil)
  def memory_for(%{mode: "warm_nerves"}), do: config(:warm_memory, nil) || config(:memory, nil)
  def memory_for(_job), do: config(:memory, nil)

  @doc """
  The memory limit of a toolchain run on the `toolchain_big` queue
  (`Portal.Toolchains.MemoryRouting`): `NCC_TOOLCHAIN_BIG_MEMORY`
  (`:toolchain_big_memory`), falling back to `NCC_BUILD_MEMORY` (`:memory`).
  `Portal.Workers.ToolchainBuild` passes it as the run's `:memory`.
  """
  @spec toolchain_big_memory() :: String.t() | pos_integer() | nil
  def toolchain_big_memory, do: config(:toolchain_big_memory, nil) || config(:memory, nil)

  @doc """
  `:ok` unless `queues` (an Oban `:queues` keyword, default this node's) run
  `toolchain_big` with a memory limit (`toolchain_big_memory/0`) that is not
  strictly above the toolchain one (`memory_for(%{mode: "toolchain"})`):
  such a slot OOMs the same packages the `toolchain` slot did, and they
  cycle between the two queues. Then `{:error,
  {:toolchain_big_memory_not_above_toolchain, big, toolchain}}`, the two
  configured values. A limit that is not a memory size counts as not above.
  `Portal.Toolchains.MemoryRouting.with_checked_queue/1` drops the queue at
  boot on it, and the builder deploy's new-release check refuses on it
  (`ops/builder-deploy.sh`).
  """
  @spec check_toolchain_big_memory(keyword() | nil) ::
          :ok | {:error, {:toolchain_big_memory_not_above_toolchain, term(), term()}}
  def check_toolchain_big_memory(queues \\ configured_queues()) do
    big = toolchain_big_memory()
    toolchain = memory_for(%{mode: "toolchain"})

    cond do
      not runs_toolchain_big?(queues) -> :ok
      above?(memory_limit_bytes(%{memory: big}), memory_limit_bytes(%{memory: toolchain})) -> :ok
      true -> {:error, {:toolchain_big_memory_not_above_toolchain, big, toolchain}}
    end
  end

  defp above?(big, toolchain) when is_integer(big) and is_integer(toolchain), do: big > toolchain
  defp above?(_big, _toolchain), do: false

  defp runs_toolchain_big?(queues) when is_list(queues) do
    case Keyword.get(queues, :toolchain_big, 0) do
      limit when is_integer(limit) -> limit > 0
      opts when is_list(opts) -> Keyword.get(opts, :limit, 0) > 0
      _ -> false
    end
  end

  defp runs_toolchain_big?(_queues), do: false

  defp configured_queues, do: :portal |> Application.get_env(Oban, []) |> Keyword.get(:queues)

  @doc """
  The memory limit of `job`'s kind (`memory_for/1`) in bytes, or nil when it
  is not a memory limit (`Argv.memory_limit?/1`). The units are docker's,
  which are binary: `"3g"` is 3 GiB, `"512m"`, `"4096k"`, and a plain number
  is bytes. `memory_limit_bytes/0` is a firmware build's.
  """
  @spec memory_limit_bytes(map()) :: pos_integer() | nil
  def memory_limit_bytes(job \\ %{mode: nil}) do
    memory = memory_for(job)

    cond do
      not Argv.memory_limit?(memory) -> nil
      is_integer(memory) -> memory
      true -> parse_memory(memory)
    end
  end

  @memory_units %{"" => 0, "k" => 1, "m" => 2, "g" => 3, "t" => 4, "p" => 5}

  defp parse_memory(memory) do
    [_, number, unit] = Regex.run(~r/\A([0-9]+(?:\.[0-9]+)?)([kmgtp]?)i?b?\z/i, memory)
    {value, ""} = Float.parse(number)
    trunc(value * Integer.pow(1024, Map.fetch!(@memory_units, String.downcase(unit))))
  end

  @doc "The configured `NCC_BUILD_CONCURRENCY` (`:build_concurrency`), or nil when unset."
  @spec build_concurrency() :: pos_integer() | nil
  def build_concurrency do
    case config(:build_concurrency, nil) do
      value when is_integer(value) and value > 0 ->
        value

      value when is_binary(value) ->
        case Integer.parse(value) do
          {n, ""} when n > 0 -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc "The configured `NCC_BUILD_CPUS` (`:cpus`) as a string, or nil when unset."
  @spec cpus() :: String.t() | nil
  def cpus do
    case config(:cpus, nil) do
      nil -> nil
      "" -> nil
      value -> to_string(value)
    end
  end

  defp config(key, default) do
    :portal
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc """
  Check that Docker is available; returns its server version.
  """
  @spec check_docker() :: {:ok, String.t()} | {:error, String.t()}
  def check_docker do
    case docker_cmd(["version", "--format", "{{.Server.Version}}"]) do
      {:ok, version, 0} -> {:ok, String.trim(version)}
      {:ok, error, _status} -> {:error, "Docker not available: #{error}"}
      {:error, reason} -> {:error, "Docker not available: #{inspect(reason)}"}
    end
  end

  # Every short docker call a build makes, under a deadline: a daemon stuck
  # on one container can block every CLI call that touches it, and the
  # caller is a `:builds` slot (`Portal.Builder.Cmd`).
  @docker_cmd_timeout_ms :timer.minutes(1)

  defp docker_cmd(args) do
    case System.find_executable("docker") do
      nil -> {:error, :docker_not_found}
      exe -> Cmd.run(exe, args, @docker_cmd_timeout_ms)
    end
  end

  @doc """
  Run one package build in a worker container and read its `result.json`.

  Creates per-run scratch dirs (`work_dir`/`output_dir`/`files_dir`) under
  `scratch_root/<run_id>`, writes `input.json`, runs the container, and reads
  `/out/result.json`.

  Returns `{:ok, %{exit_code:, result:, resources:, files_dir:, output_dir:, log:}}`
  where `result` is the parsed `result.json` (or `nil` if the container produced
  none) and `resources` the parsed `resources.json` (`read_resources/1`).
  The caller maps `exit_code` → outcome. `{:error, reason}` is reserved for
  runner-side failures (docker unavailable, scratch setup, etc).
  `{:error, {:build_timeout, seconds, container}}` means the container ran
  past the wall clock (`total_timeout_ms/0`, or `opts[:timeout_ms]`) and is
  being stopped; the scratch dir, with whatever `out/logs` the worker had
  written, is left for the caller to read and remove.

  `args[:memory]` and `args[:build_concurrency]`, when set, override the
  configured limit and concurrency for this one run. A `:memory` that is not
  a memory limit (`Argv.memory_limit?/1`) returns
  `{:error, {:invalid_memory_override, value}}` before anything runs.
  """
  @spec build(build_args(), keyword()) :: {:ok, build_result()} | {:error, term()}
  def build(args, opts \\ []) do
    run_id = Map.fetch!(args, :run_id)
    image = Map.get(args, :image) || docker_image()
    image_digest = Map.get(args, :image_digest) || image_digest(image)

    scratch = Path.join(opts[:scratch_root] || scratch_root(), safe_name(run_id))
    work_dir = Path.join(scratch, "work")
    output_dir = Path.join(scratch, "out")
    files_dir = Path.join(scratch, "files")
    tmp_dir = Path.join(scratch, "tmp")
    cache_dir = Path.join(scratch, "cache")
    log_file = Path.join(output_dir, "runner.log")

    mode = Map.get(args, :mode)

    job = %{
      run_id: run_id,
      image_name: image,
      image_digest: image_digest,
      package: job_package(mode, args),
      systems_filter: Map.get(args, :systems_filter),
      systems_override: Map.get(args, :systems_override),
      mode: mode,
      toolchain: Map.get(args, :toolchain),
      triple: Map.get(args, :triple),
      optional_deps: Map.get(args, :optional_deps),
      config_variant: Map.get(args, :config_variant),
      deterministic: deterministic_input(mode, args),
      world: Map.get(args, :world),
      world_members: Map.get(args, :world_members),
      pins: Map.get(args, :pins),
      firmware_world: Map.get(args, :firmware_world),
      argus: Map.get(args, :argus),
      nerves_packages: Map.get(args, :nerves_packages),
      system_abi: Map.get(args, :system_abi),
      egress_probe: Map.get(args, :egress_probe),
      judge: judge_input(mode, args),
      firmware_inputs: firmware_inputs_input(mode),
      firmware_judge: firmware_judge_input(mode),
      firmware_judge_budget_sec: firmware_judge_budget_input(mode),
      memory: Map.get(args, :memory),
      build_concurrency: Map.get(args, :build_concurrency)
    }

    # Free space first: it is the cheapest check in the chain, and it is the
    # condition most likely to be true during an incident. Ahead of
    # `ensure_directories/1` so a refusal leaves nothing at all on disk, and
    # ahead of `check_docker/0` so the log carries the disk error rather than a
    # downstream `:enospc` from `IO.binwrite/2` — which is the exception that
    # took the host down.
    with :ok <- check_memory_override(job.memory),
         :ok <- distrust_rw_cache(job),
         :ok <- check_memory_limit(),
         :ok <- check_disk(mode),
         :ok <- check_scratch_exec(),
         :ok <- check_egress(),
         {:ok, _version} <- check_docker(),
         # After docker answers: the label is read through it. A failure is
         # a runner error, retried like docker being unavailable, never a
         # reason to mount the cache read-write.
         {:ok, hex_cache_mode} <- hex_cache_mode(job),
         job = Map.put(job, :hex_cache_mode, hex_cache_mode),
         job = gate_relocation(job),
         :ok <-
           ensure_directories(
             [
               work_dir,
               output_dir,
               files_dir,
               tmp_dir,
               cache_dir,
               nerves_cache(),
               hex_cache()
             ] ++ relocate_list(relocate_dirs(job, scratch))
           ),
         {:ok, prefetch_line} <- prefetch_build_cache(job),
         job = with_known_system_abi(job),
         :ok <- write_worker_input(job, work_dir),
         {:ok, exit_code} <-
           run_container(
             job,
             work_dir,
             output_dir,
             files_dir,
             log_file,
             prefetch_line,
             opts[:timeout_ms] || @total_timeout_ms
           ) do
      result = read_result_json(output_dir)
      log = read_log(log_file)

      {:ok,
       %{
         exit_code: exit_code,
         result: result,
         resources: read_resources_json(output_dir),
         files_dir: files_dir,
         output_dir: output_dir,
         log: log
       }}
    end
  end

  @doc """
  Re-read a finished run's output from its scratch directory.

  The counterpart to `build/2` for `Portal.Workers.Ingest`, which runs as a
  separate job and so cannot be handed the return value of the build that
  produced it. Same shape as `build/2` returns, minus a meaningful exit code:
  reaching this point at all means the container exited 0.

  `{:error, :missing_result_json}` means the scratch dir is gone or never held a
  result, which no retry can fix.
  """
  @spec load_run(String.t()) :: {:ok, build_result()} | {:error, term()}
  def load_run(run_id) do
    scratch = Path.join(scratch_root(), safe_name(run_id))
    output_dir = Path.join(scratch, "out")
    files_dir = Path.join(scratch, "files")

    case read_result_json(output_dir) do
      nil ->
        {:error, :missing_result_json}

      result ->
        {:ok,
         %{
           exit_code: 0,
           result: result,
           resources: read_resources_json(output_dir),
           files_dir: files_dir,
           output_dir: output_dir,
           log: read_log(Path.join(output_dir, "runner.log"))
         }}
    end
  end

  @doc """
  Remove a run's scratch directory. Best-effort.
  """
  @spec cleanup(String.t()) :: :ok
  # Only service-generated run IDs reach this helper; safe_name rejects path components.
  # sobelow_skip ["Traversal.FileModule"]
  def cleanup(run_id) do
    _ = File.rm_rf(Path.join(scratch_root(), safe_name(run_id)))
    :ok
  end

  @doc """
  Where a run's `runner.log` lives. The file may not exist.

  Failure paths that never got a `build` map still want the log, and it is about
  to be deleted along with the scratch dir. A path rather than the bytes: the
  only consumer keeps the last 16 KB, and one of its callers is the crash path,
  where what crashed the build is often a full disk. `LogSanitizer` reads the
  tail it needs and nothing else.
  """
  @spec runner_log_path(String.t()) :: Path.t()
  def runner_log_path(run_id) do
    scratch_root()
    |> Path.join(safe_name(run_id))
    |> Path.join("out")
    |> Path.join("runner.log")
  end

  @doc """
  A run's `out/resources.json`, the memory record the worker rewrites after
  every sample (`NccWorker.Resources`), parsed with its string keys; nil when
  it is missing or not a JSON object.

  For the callers that only have the run id: a timed-out build returns no
  build map, and an OOM-killed container leaves this file but no
  `result.json`.
  """
  @spec read_resources(String.t()) :: map() | nil
  def read_resources(run_id), do: run_id |> output_dir() |> read_resources_json()

  @doc """
  The digest `image_digest/1` returns when it cannot read one: no image, and
  never any image's.
  """
  @spec zero_digest() :: String.t()
  def zero_digest, do: @zero_digest

  @doc """
  Resolve the digest for a (usually local) image via `docker inspect`.

  Local images have no RepoDigest, so we fall back to the image Id. Returns a
  normalized `sha256:<64-hex>` string, or a zero digest if it can't be read.
  """
  @spec image_digest(String.t()) :: String.t()
  def image_digest(image_name) do
    case docker_cmd(["inspect", "--format={{.Id}}", image_name]) do
      {:ok, id, 0} -> id |> String.trim() |> normalize_digest()
      _ -> @zero_digest
    end
  end

  @doc """
  Free bytes on the filesystem holding `path`, or nil when it cannot be measured.

  `df -Pk` rather than `:disksup`: os_mon is not started, and starting it would
  run memsup and cpu_sup on every node including the web host and every test run.
  `:disksup` also answers from a table it refreshes every 30 minutes — stale in
  the one direction that matters, since during a fill it reports the free space
  from before the fill began. `-P` is POSIX and gives identical single-line
  output on macOS (dev) and Linux (prod).
  """
  @spec free_bytes(Path.t()) :: non_neg_integer() | nil
  def free_bytes(path) do
    with dir when is_binary(dir) <- existing_ancestor(path),
         {out, 0} <- System.cmd("df", ["-Pk", dir], stderr_to_stdout: true),
         [_header, line | _] <- String.split(out, "\n", trim: true),
         [_fs, _blocks, _used, avail | _] <- String.split(line, ~r/\s+/, trim: true),
         {kb, ""} <- Integer.parse(avail) do
      kb * 1024
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Names of the docker containers running right now.

  `Portal.Workers.Sweep` uses this to refuse to delete the scratch dir of a build
  that is still executing. Returns an empty set when docker cannot be reached: a
  docker outage does not make directories live, and failing the sweep closed
  would disable reclamation exactly when the disk is most likely to be the
  underlying problem. The sweep's age floor is what makes that safe to do.
  """
  @spec running_containers() :: MapSet.t(String.t())
  def running_containers do
    case fetch_running_containers() do
      {:ok, names} -> names
      :error -> MapSet.new()
    end
  end

  @doc """
  Like `running_containers/0`, but tells a failed docker lookup (`:error`) apart
  from "nothing running". `Portal.Workers.Sweep` needs that for the hex cache,
  which it may only touch while no build is running and must leave alone when
  it cannot tell.
  """
  @spec fetch_running_containers() :: {:ok, MapSet.t(String.t())} | :error
  def fetch_running_containers do
    case docker_cmd(["ps", "--format", "{{.Names}}"]) do
      {:ok, out, 0} -> {:ok, out |> String.split("\n", trim: true) |> MapSet.new(&String.trim/1)}
      _ -> :error
    end
  end

  @doc """
  Directory name under `build_cache/0` for an image digest.

  `Portal.Workers.Sweep` prunes that directory, so the writer and the pruner have
  to agree on this exactly — if the two sanitizers ever drift apart, the sweep
  deletes the live cache. One function, one regex.
  """
  @spec cache_slug(String.t()) :: String.t()
  def cache_slug(digest), do: safe_name(digest)

  @doc """
  The per-image build cache directory mounted at `/build-cache`, or nil when
  the cache is off. Not created here; `Portal.BuildCache.Promotion` writes
  into it after a build.
  """
  @spec build_cache_slug_dir(String.t() | nil) :: Path.t() | nil
  def build_cache_slug_dir(image_digest) do
    case build_cache() do
      nil -> nil
      root -> Path.join(root, cache_slug(image_digest || "unknown"))
    end
  end

  @doc """
  A run's output directory, mounted at `/out`. It may not exist.
  """
  @spec output_dir(String.t()) :: Path.t()
  # Only service-generated run IDs reach this helper; safe_name rejects path components.
  # sobelow_skip ["Traversal.FileModule"]
  def output_dir(run_id), do: Path.join([scratch_root(), safe_name(run_id), "out"])

  @doc """
  Scratch directory name for a run id.

  Public because `Portal.Workers.Sweep` has to map a directory on disk back to
  the `run_id` in an Oban job's args, and must use this exact transform to do it.
  """
  @spec safe_name(String.t()) :: String.t()
  def safe_name(run_id), do: Argv.safe_name(run_id)

  # ── Internals ──────────────────────────────────────────────────────────────

  # Directories are constructed by build/2 from operator configuration and the run ID.
  # sobelow_skip ["Traversal.FileModule"]
  defp ensure_directories(dirs) do
    Enum.each(dirs, &File.mkdir_p!/1)
    :ok
  rescue
    e -> {:error, {:scratch_setup_failed, Exception.message(e)}}
  end

  @doc """
  The disk preflight of a build of `mode` (`build/2`'s `:mode`): `:ok` when
  the scratch filesystem has `min_free_bytes/1` free, or cannot be measured,
  else `{:error, {:insufficient_disk, free, required}}`.
  """
  @spec check_disk(String.t() | nil) :: :ok | {:error, {:insufficient_disk, integer(), integer()}}
  def check_disk(mode), do: check_free_space(scratch_root(), min_free_bytes(mode))

  defp check_free_space(path, required) do
    case free_bytes(path) do
      nil ->
        # A preflight that cannot measure must not block every build. This leaves
        # the pre-existing failure mode (fill up, crash on :enospc) exactly as it
        # was, so nothing regresses when `df` is unavailable.
        Logger.warning("Could not measure free space on #{path}; skipping preflight")
        :ok

      free when free >= required ->
        :ok

      free ->
        {:error, {:insufficient_disk, free, required}}
    end
  end

  # The container's /tmp is bound from scratch, and fakeroot executes helpers
  # in /tmp, so a scratch filesystem mounted noexec breaks every firmware build
  # in a way that would be recorded as the package's failure. Probe it the way
  # fakeroot will: write a script and run it. Nothing to measure means nothing
  # to parse, and it is the same check on macOS and Linux.
  @doc """
  The scratch preflight: `:ok` when a file in the scratch root can be
  executed, else `{:error, :scratch_noexec}`.
  """
  @spec check_scratch_exec() :: :ok | {:error, :scratch_noexec}
  def check_scratch_exec do
    probe = config(:exec_probe, &__MODULE__.probe_exec/1)
    dir = existing_ancestor(scratch_root())

    case probe.(dir) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Scratch root #{dir} cannot execute a file (#{inspect(reason)}); is it mounted noexec?"
        )

        {:error, :scratch_noexec}
    end
  end

  @doc false
  # Writes a one-line shell script into `dir` and executes it. `{:error, :eacces}`
  # is what a noexec mount answers; anything else is reported as is.
  # `dir` is the operator-configured scratch root and the file name is generated
  # here; the executed script is the fixed two-line body written just above, so
  # neither the command nor its contents come from a package or a request.
  # sobelow_skip ["Traversal.FileModule", "CI.System"]
  def probe_exec(dir) do
    path = Path.join(dir, ".ncc-exec-probe-#{System.unique_integer([:positive])}")

    try do
      File.write!(path, "#!/bin/sh\nexit 0\n")
      File.chmod!(path, 0o700)

      case System.cmd(path, [], stderr_to_stdout: true) do
        {_, 0} -> :ok
        {out, status} -> {:error, {:exit, status, String.trim(out)}}
      end
    rescue
      e in File.Error -> {:error, e.reason}
      e in ErlangError -> {:error, e.original}
    after
      File.rm(path)
    end
  end

  @doc """
  The memory limit preflight: `:ok` when `NCC_BUILD_MEMORY` (`:memory`) is a
  positive size `docker run --memory` reads (`Argv.memory_limit?/1`), and
  `NCC_TOOLCHAIN_MEMORY` (`:toolchain_memory`), `NCC_TOOLCHAIN_BIG_MEMORY`
  (`:toolchain_big_memory`) and `NCC_WARM_MEMORY` (`:warm_memory`) are each
  unset or one too.

  Otherwise logs which variable is wrong and returns
  `{:error, :build_memory_limit_missing}`, which every worker that builds
  snoozes on, as for a missing egress filter: docker-ncc's authz policy
  denies a container without a memory limit, and under gVisor's kvm
  platform, which does not enforce `--pids-limit`, it is the only bound on a
  fork bomb.
  """
  @spec check_memory_limit() :: :ok | {:error, :build_memory_limit_missing}
  def check_memory_limit do
    limits = [
      {"NCC_BUILD_MEMORY", config(:memory, nil), :required},
      {"NCC_TOOLCHAIN_MEMORY", config(:toolchain_memory, nil), :optional},
      {"NCC_TOOLCHAIN_BIG_MEMORY", config(:toolchain_big_memory, nil), :optional},
      {"NCC_WARM_MEMORY", config(:warm_memory, nil), :optional}
    ]

    case Enum.find(limits, &(not memory_limit_ok?(&1))) do
      nil ->
        :ok

      {var, memory, _} ->
        Logger.error(
          "#{var} is #{inspect(memory)}, not a memory limit such as 8g; " <>
            "refusing to build: every build container needs one"
        )

        {:error, :build_memory_limit_missing}
    end
  end

  defp memory_limit_ok?({_var, nil, :optional}), do: true
  defp memory_limit_ok?({_var, memory, _}), do: Argv.memory_limit?(memory)

  # A caller's own `:memory` (`build_args`) must be a limit `docker run
  # --memory` reads, or the build is refused before anything runs.
  defp check_memory_override(nil), do: :ok

  defp check_memory_override(memory) do
    if Argv.memory_limit?(memory),
      do: :ok,
      else: {:error, {:invalid_memory_override, memory}}
  end

  @doc """
  The egress preflight: `:ok` when the build egress filter is loaded in the
  host's network namespace, where docker-ncc's bridge lives, or when
  `egress_check?/0` is off.

  Otherwise logs why and returns `{:error, :egress_filter_missing}`, which
  every worker that builds snoozes on: a host whose filter is missing refuses
  to build rather than building unfiltered. The probe is
  `config :portal, Portal.Builder, egress_filter_probe:`, `probe_egress/0` by
  default, so tests inject it as they do `exec_probe`.
  """
  @spec check_egress() :: :ok | {:error, :egress_filter_missing}
  def check_egress do
    if egress_check?() do
      case egress_probe_result() do
        :ok -> :ok
        {:error, reason} -> egress_missing(reason)
      end
    else
      :ok
    end
  end

  defp egress_probe_result, do: (config(:egress_filter_probe, nil) || (&probe_egress/0)).()

  defp egress_missing(reason) do
    Logger.error(
      "Build egress filter missing (#{inspect(reason)}); refusing to build. " <>
        "Check that ncc-egress (nftables) and ncc-egress-status.socket are up, or set " <>
        "NCC_EGRESS_CHECK=0 on a host without docker-ncc"
    )

    {:error, :egress_filter_missing}
  end

  @doc """
  Logs the egress filter's state once at boot, on a node that runs builds
  (`Portal.Application`), where an operator looks first.

  At boot the portal can come up before the filter and its status helper
  do, so a missing filter is probed again every
  `:interval_ms` for up to `:attempts` tries (`boot_egress_retry/0`, about a
  minute) before the "missing" error is logged. Builds themselves never
  wait: each one runs `check_egress/0` on its own.
  """
  @spec boot_egress_check(keyword()) :: :ok | :disabled | {:error, :egress_filter_missing}
  def boot_egress_check(opts \\ []) do
    {attempts, interval_ms} = boot_egress_retry()
    attempts = Keyword.get(opts, :attempts, attempts)
    interval_ms = Keyword.get(opts, :interval_ms, interval_ms)

    if egress_check?() do
      case await_egress(attempts, interval_ms) do
        :ok ->
          Logger.info("Build egress filter is loaded")
          :ok

        {:error, reason} ->
          egress_missing(reason)
      end
    else
      Logger.warning("NCC_EGRESS_CHECK=0: builds on this host are not egress-filtered")
      :disabled
    end
  end

  @doc false
  # Tries and the pause between them: the first at boot, the last a minute on.
  @spec boot_egress_retry() :: {pos_integer(), non_neg_integer()}
  def boot_egress_retry, do: {13, 5_000}

  defp await_egress(attempts, interval_ms) do
    case egress_probe_result() do
      :ok ->
        :ok

      {:error, _reason} when attempts > 1 ->
        Process.sleep(interval_ms)
        await_egress(attempts - 1, interval_ms)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # Reads the filter from the root status helper's socket (`:socket`,
  # `@egress_status_socket` by default): `nft -s list` of `inet ncc_egress`
  # and the bridge icc table, written by the helper, which takes no input,
  # then closed. Passes only a complete listing whose normalised sha256
  # (`egress_listing_sha256/1`) is in `:expected_hashes`, by default the
  # release's `:egress_table_hashes`, or in `:superseded_hashes` (default
  # `:egress_table_hashes_superseded`), which passes with a warning: a table
  # that is present but weakened has another hash. The whole read is bounded by `:timeout_ms` and
  # `@egress_status_max_bytes`: a wedged or runaway helper fails closed
  # instead of blocking the caller's `:builds` slot.
  @spec probe_egress(keyword()) :: :ok | {:error, term()}
  def probe_egress(opts \\ []) do
    socket =
      Keyword.get_lazy(opts, :socket, fn ->
        config(:egress_status_socket, @egress_status_socket)
      end)

    expected =
      Keyword.get_lazy(opts, :expected_hashes, fn -> config(:egress_table_hashes, []) end)

    superseded =
      Keyword.get_lazy(opts, :superseded_hashes, fn ->
        config(:egress_table_hashes_superseded, [])
      end)

    timeout_ms = Keyword.get(opts, :timeout_ms, @egress_probe_timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], timeout_ms) do
      {:ok, conn} ->
        result = read_status(conn, deadline, [], 0)
        :gen_tcp.close(conn)

        with {:ok, listing} <- result,
             do: egress_listing_result(listing, expected, superseded)

      {:error, reason} ->
        {:error, {:status_socket, socket, reason}}
    end
  end

  defp read_status(_conn, _deadline, _acc, size) when size > @egress_status_max_bytes,
    do: {:error, :egress_status_oversized}

  defp read_status(conn, deadline, acc, size) do
    case :gen_tcp.recv(conn, 0, max(deadline - System.monotonic_time(:millisecond), 0)) do
      {:ok, data} -> read_status(conn, deadline, [acc | data], size + byte_size(data))
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, :timeout} -> {:error, :timeout}
      {:error, reason} -> {:error, {:status_socket, reason}}
    end
  end

  defp egress_listing_result(listing, expected, superseded) do
    hash = egress_listing_sha256(listing)

    cond do
      String.starts_with?(String.trim_leading(listing), "Error") ->
        {:error, {:nft_failed, listing |> String.trim() |> String.slice(0, 500)}}

      not egress_table_complete?(listing) ->
        {:error, :egress_table_incomplete}

      expected == [] ->
        {:error, {:no_expected_egress_hashes, hash}}

      hash in expected ->
        :ok

      # A host still on the ruleset the current one replaced builds on, but
      # says so on every check, so the transition window shows in the logs
      # until its configuration lists the current ruleset.
      hash in superseded ->
        Logger.warning(
          "build egress filter is the superseded ruleset (#{hash}); " <>
            "update this host's ncc_egress table to the current one"
        )

        :ok

      true ->
        {:error, {:unexpected_egress_table, hash}}
    end
  end

  @doc """
  The sha256 the release's `:egress_table_hashes` holds for a status
  listing: each line without a trailing `# handle N` and right-trimmed,
  leading and trailing blank lines dropped, joined with "\\n", lowercase hex.
  """
  @spec egress_listing_sha256(String.t()) :: String.t()
  def egress_listing_sha256(listing) do
    listing
    |> String.split("\n")
    |> Enum.map(&(&1 |> String.replace(~r/\s*# handle \d+$/, "") |> String.trim_trailing()))
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.join("\n")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc false
  # The table, its forward hook, the final drop of the ruleset version this
  # release expects, and the bridge table's drop between containers.
  @spec egress_table_complete?(String.t()) :: boolean()
  def egress_table_complete?(listing) do
    String.contains?(listing, "table inet #{@egress_table}") and
      String.contains?(listing, "hook forward") and
      String.contains?(listing, ~s(comment "#{@egress_marker}")) and
      String.contains?(listing, "table bridge ") and
      String.contains?(listing, ~s(drop comment "#{@egress_icc_marker}"))
  end

  # `~/.ncc-scratch` does not exist until the first build creates it, and `df` on
  # a missing path exits non-zero.
  defp existing_ancestor("/"), do: "/"
  defp existing_ancestor("."), do: "."

  defp existing_ancestor(path) do
    if File.dir?(path), do: path, else: existing_ancestor(Path.dirname(path))
  end

  @doc "The `NCC_INPUT` document for `job`. Pure, so tests need no Docker."
  @spec worker_input(map()) :: map()
  def worker_input(job) do
    %{
      "run_id" => job.run_id,
      "image" => %{"name" => job.image_name, "digest" => job.image_digest},
      "paths" => %{
        "work_dir" => "/work",
        "output_dir" => "/out",
        "files_dir" => "/files"
      }
    }
    |> maybe_put("package", Map.get(job, :package))
    |> maybe_put("systems_filter", job.systems_filter)
    |> maybe_put("systems_override", Map.get(job, :systems_override))
    |> maybe_put("mode", Map.get(job, :mode))
    |> maybe_put("toolchain", Map.get(job, :toolchain))
    |> maybe_put("triple", Map.get(job, :triple))
    |> maybe_put("optional_deps", Map.get(job, :optional_deps))
    |> maybe_put("config_variant", Map.get(job, :config_variant))
    |> maybe_put("deterministic", Map.get(job, :deterministic))
    |> maybe_put("world", Map.get(job, :world))
    |> maybe_put("world_members", Map.get(job, :world_members))
    |> maybe_put("pins", Map.get(job, :pins))
    |> maybe_put("firmware_world", firmware_world(job))
    |> maybe_put("argus", Map.get(job, :argus))
    |> maybe_put("nerves_packages", Map.get(job, :nerves_packages))
    |> maybe_put("system_abi", Map.get(job, :system_abi))
    |> maybe_put("known_system_abi", Map.get(job, :known_system_abi))
    |> maybe_put("egress_probe", Map.get(job, :egress_probe))
    |> maybe_put("judge", Map.get(job, :judge))
    |> maybe_put("firmware_inputs", Map.get(job, :firmware_inputs))
    |> maybe_put("firmware_judge", Map.get(job, :firmware_judge))
    |> maybe_put("firmware_judge_budget_sec", Map.get(job, :firmware_judge_budget_sec))
  end

  # Only a firmware build (no mode) builds targets to put a world on.
  defp firmware_world(%{mode: mode}) when mode != nil, do: nil
  defp firmware_world(job), do: Map.get(job, :firmware_world)

  # A warm run fills the Nerves cache and a system ABI run reads system
  # releases; neither builds a package.
  defp job_package("warm_nerves", _args), do: nil
  defp job_package("system_abi", _args), do: nil

  defp job_package(_mode, args) do
    %{
      "name" => Map.fetch!(args, :package),
      "version" => Map.fetch!(args, :version),
      "source" => "hex"
    }
  end

  @doc """
  `job` with `:known_system_abi` added when it builds targets (a package
  build with no `mode`): every `"system@version"` with a library table in
  `catalog_system_abi`, which the worker then does not read again. One
  query per job; when it fails the list is left out, and the worker reads
  every release's table as it would without one.
  """
  @spec with_known_system_abi(map()) :: map()
  def with_known_system_abi(job) do
    if Map.get(job, :mode) == nil and Map.get(job, :package) != nil do
      case known_system_abi() do
        {:ok, known} -> Map.put(job, :known_system_abi, known)
        :error -> job
      end
    else
      job
    end
  end

  @known_system_abi """
  SELECT system_pkg || '@' || version FROM catalog_system_abi
  WHERE libs IS NOT NULL ORDER BY 1
  """

  # The statement is a module constant with no parameters.
  # sobelow_skip ["SQL.Query"]
  defp known_system_abi do
    %{rows: rows} = Portal.Repo.query!(@known_system_abi)
    {:ok, Enum.map(rows, fn [key] -> key end)}
  rescue
    error ->
      Logger.warning("Could not list the known system ABIs: #{Exception.message(error)}")
      :error
  end

  # work_dir is the run scratch directory constructed by build/2; input.json is fixed.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_worker_input(job, work_dir) do
    File.write!(Path.join(work_dir, "input.json"), Jason.encode_to_iodata!(worker_input(job)))
    :ok
  rescue
    e -> {:error, {:input_write_failed, Exception.message(e)}}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp run_container(job, work_dir, output_dir, files_dir, log_file, note, timeout_ms) do
    args = build_docker_args(job, work_dir, output_dir, files_dir)
    container_name = container_name(job.run_id)
    log_command(args, log_file, note)

    # A timeout has its own tag: `Portal.Workers.Build` records it as the
    # build's result rather than retrying it, and must not tell it apart from
    # other failures by matching on a message.
    case run_docker(args, log_file, container_name, timeout_ms) do
      {:ok, exit_code} -> {:ok, exit_code}
      {:timeout, seconds} -> {:error, {:build_timeout, seconds, container_name}}
    end
  end

  @doc false
  # Builds the docker run argument list. The flags, mounts and env are
  # `Compatibility.Builder.Argv`'s, shared with remote builders; this resolves
  # the host's configuration, paths and user into its input.
  @spec build_docker_args(map(), Path.t(), Path.t(), Path.t()) :: [String.t()]
  def build_docker_args(job, work_dir, output_dir, files_dir) do
    scratch = Path.dirname(work_dir)

    Argv.build(%{
      container_name: container_name(job.run_id),
      user: run_as_user(),
      image: image_ref(job),
      cpus: config(:cpus, nil),
      memory: memory_for(job),
      build_concurrency: Map.get(job, :build_concurrency) || config(:build_concurrency, nil),
      nerves_cache_mode: nerves_cache_mode(job),
      hex_cache_mode: Map.get_lazy(job, :hex_cache_mode, fn -> resolved_hex_cache_mode!(job) end),
      paths: %{
        work: work_dir,
        out: output_dir,
        files: files_dir,
        tmp: Path.join(scratch, "tmp"),
        cache: Path.join(scratch, "cache"),
        nerves_cache: nerves_cache(),
        hex_cache: hex_cache(),
        build_cache: build_cache_dir(job),
        relocate: relocate_dirs(job, scratch)
      }
    })
  end

  # S4: the second and third roots of a relocation
  # (`Compatibility.Relocation.bases/0`) are under `/home/ncc-relocate` and
  # `/Users`, per-run scratch dirs bound there only for a job that sends the
  # judge `relocate`.
  defp relocate_dirs(%{judge: %{"relocate" => true}}, scratch),
    do: %{second: Path.join(scratch, "relocate-home"), third: Path.join(scratch, "users")}

  defp relocate_dirs(_job, _scratch), do: nil

  defp relocate_list(nil), do: []
  defp relocate_list(%{second: second, third: third}), do: [second, third]

  @doc """
  How the container for `job` mounts the Nerves cache
  (`Compatibility.Builder.Argv`): read-write for a warm run, the cache's only
  writer; read-only for every other run, unless `NCC_NERVES_CACHE_RW=1`
  (`:nerves_cache_rw`) restores the pre-isolation read-write mount for one
  release.
  """
  @spec nerves_cache_mode(map()) :: :readonly | :warm | :rw
  def nerves_cache_mode(job) do
    cond do
      Map.get(job, :mode) == "warm_nerves" -> :warm
      config(:nerves_cache_rw, false) == true -> :rw
      true -> :readonly
    end
  end

  defp resolved_hex_cache_mode!(job) do
    case hex_cache_mode(job) do
      {:ok, mode} ->
        mode

      {:error, reason} ->
        raise ArgumentError, "cannot tell how to mount the Hex cache: #{inspect(reason)}"
    end
  end

  @doc """
  How the container for `job` mounts the Hex cache
  (`Compatibility.Builder.Argv.hex_cache_mode/2`): read-only, its downloads
  promoted by the host afterwards (`Portal.HexCache.promote/3`), when the
  image it runs carries the `ncc.hex-cache=seeded` label; read-write without
  telling the worker for an image without it, whose worker writes the cache
  itself; and read-write with `NCC_HEX_CACHE_RW=1` (`:hex_cache_rw`) for the
  one-release rollback. No marker is needed on the way back as the Nerves
  cache has: the worker never seeds the registry cache or `hex.config` from
  the shared dir, and Hex checks every tarball it takes from there against
  the signed registry, so what rw builds leave behind is never trusted.

  The label is read from the exact reference `docker run` is given. A
  digest-pinned one cannot change, so its answer is kept for the node's
  life; a tag can move, so it is asked about per build, one `docker image
  inspect` beside a build that takes minutes. Only an answer is kept: an
  inspect that fails (the image not pulled yet, the daemon hiccuping) says
  nothing about the image, so it is `{:error, {:hex_cache_label, ref}}`,
  never the read-write mount, and asked again next time.
  `:hex_cache_image_label` (a fixed label, or `fn ref -> {:ok, label} |
  :error end`) replaces the inspect in tests.
  """
  @spec hex_cache_mode(map()) :: {:ok, Argv.hex_cache_mode()} | {:error, term()}
  def hex_cache_mode(job) do
    if config(:hex_cache_rw, false) == true do
      {:ok, :rw}
    else
      ref = image_ref(job)

      case image_label(ref, :hex_cache) do
        {:ok, label} -> {:ok, Argv.hex_cache_mode(label, false)}
        :error -> {:error, {:hex_cache_label, ref}}
      end
    end
  end

  # `which` is `:hex_cache` (`Argv.hex_cache_label/0`) or `:relocate`
  # (`Argv.relocate_label/0`).
  defp image_label(ref, which) do
    key = {__MODULE__, which, ref}

    case String.contains?(ref, "@sha256:") && :persistent_term.get(key, :unknown) do
      {:ok, _label} = known ->
        known

      pinned ->
        ref |> read_image_label(which) |> keep_answer(key, pinned == :unknown)
    end
  end

  # Only an answer is kept, and only for a digest-pinned ref; a failure is
  # asked about again next time.
  defp keep_answer({:ok, _label} = answer, key, true) do
    :persistent_term.put(key, answer)
    answer
  end

  defp keep_answer({:ok, _label} = answer, _key, false), do: answer
  defp keep_answer(_failed, _key, _keep?), do: :error

  defp read_image_label(ref, :hex_cache),
    do: read_label(ref, :hex_cache_image_label, Argv.hex_cache_label())

  defp read_image_label(ref, :relocate),
    do: read_label(ref, :relocate_image_label, Argv.relocate_label())

  defp read_label(ref, config_key, label) do
    case config(config_key, &inspect_label(&1, label)) do
      fun when is_function(fun, 1) -> fun.(ref)
      value -> {:ok, value}
    end
  end

  # One argv, no shell; `ref` is the configured image and its digest, and
  # `label` one of `Argv`'s fixed label names.
  # sobelow_skip ["CI.System"]
  defp inspect_label(ref, label) do
    format = "{{index .Config.Labels \"#{label}\"}}"

    case docker_cmd(["image", "inspect", "--format", format, ref]) do
      {:ok, out, 0} -> {:ok, String.trim(out)}
      _ -> :error
    end
  end

  # Under the NCC_NERVES_CACHE_RW=1 rollback the container writes the Nerves
  # cache, so `Portal.NervesCache.trusted_marker/1` stops being true the moment
  # it starts. Removing it here, before any such container exists, makes the
  # next read-only deploy wipe the cache instead of trusting what rw builds
  # left, however the rollback ends (env unset plus restart, or a deploy). A
  # marker that cannot be removed refuses the build rather than run it rw.
  # The marker is the operator-configured cache root's fixed sibling.
  # sobelow_skip ["Traversal.FileModule"]
  defp distrust_rw_cache(job) do
    if nerves_cache_mode(job) == :rw do
      case File.rm(Portal.NervesCache.trusted_marker(nerves_cache())) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> {:error, {:nerves_cache_marker, reason}}
      end
    else
      :ok
    end
  end

  # The cache is mounted per worker image rather than as one flat directory.
  # Artifacts are only interchangeable between builds that used the same Elixir,
  # OTP and Nerves toolchain, and the image is what pins all three, so making it
  # part of the path means a rebuilt image starts from an empty cache instead of
  # inheriting entries it cannot vouch for. The worker's own cache key covers
  # everything below that line; this covers the line itself.
  #
  # Created here rather than by the deployment: the directory is per image, so
  # its name is not known until a build runs. A failure to create it disables the
  # cache for that build instead of failing it, since a cache that cannot be
  # written is a slowdown and not an error.
  # The operator owns the cache root; build_cache_slug_dir maps the image
  # digest to one component.
  # sobelow_skip ["Traversal.FileModule"]
  defp build_cache_dir(job) do
    case build_cache_slug_dir(job.image_digest || job.image_name) do
      nil ->
        nil

      dir ->
        case File.mkdir_p(dir) do
          :ok -> dir
          {:error, _reason} -> nil
        end
    end
  end

  # Before the container runs, pull what the shared L2 cache has for this
  # image that the local cache lacks (`Portal.BuildCache.L2.prefetch/3`),
  # bounded, so the build never waits on it for long. Never an error: the
  # cache is an optimisation. The summary line is logged and returned for
  # `runner.log`, where it follows the docker header; "" when L2 is off.
  defp prefetch_build_cache(job) do
    with dir when is_binary(dir) <- build_cache_dir(job),
         true <- L2.enabled?() do
      line =
        if prefetch_space?(dir) do
          prefetch_line(job.run_id, L2.prefetch(dir, Path.basename(dir)))
        else
          "Build cache L2 prefetch for #{job.run_id} skipped: low disk space on the build cache filesystem"
        end

      Logger.info(line)
      {:ok, line <> "\n\n"}
    else
      _ -> {:ok, ""}
    end
  end

  defp prefetch_line(run_id, %{list_failed: true}),
    do: "Build cache L2 prefetch for #{run_id} skipped: listing the bucket failed"

  defp prefetch_line(run_id, counts) do
    "Build cache L2 prefetch for #{run_id}: #{counts.downloaded} downloaded, " <>
      "#{counts.discarded} discarded, #{counts.failed} failed, #{counts.skipped} skipped " <>
      "of #{counts.candidates} candidates (#{counts.bytes} bytes)"
  end

  # `prefetch_min_free_bytes/0` before the prefetch starts; the prefetch
  # repeats it before every object. A cache root `df` cannot measure is not
  # refused.
  defp prefetch_space?(dir) do
    case free_bytes(dir) do
      nil -> true
      free -> free >= prefetch_min_free_bytes()
    end
  end

  # Local images (no registry slash) use the tag directly; remote images use
  # name@digest for reproducibility.
  defp image_ref(%{image_name: name, image_digest: digest}) do
    if String.contains?(name, "/"), do: "#{name}@#{digest}", else: name
  end

  @doc """
  The image reference `build/2` runs for the configured worker image at
  `image_digest`: what `Portal.BuildCache.Promotion` runs its copy in, so it
  uses the same image the build did.
  """
  @spec worker_image_ref(String.t()) :: String.t()
  def worker_image_ref(image_digest),
    do: image_ref(%{image_name: docker_image(), image_digest: image_digest})

  # Matching our own uid keeps bind-mounted output owned by us, and it is the
  # one user the build daemon's authorization policy lets a container run as.
  # `:run_as_user` (`NCC_BUILD_USER`) overrides it for a host whose daemon
  # maps users differently.
  @doc "The `--user` every container this module starts runs as."
  @spec run_as_user() :: String.t()
  def run_as_user do
    case config(:run_as_user, nil) do
      nil ->
        {uid, gid} = current_user()
        "#{uid}:#{gid}"

      value ->
        to_string(value)
    end
  end

  defp current_user do
    {uid, 0} = System.cmd("id", ["-u"])
    {gid, 0} = System.cmd("id", ["-g"])
    {String.trim(uid), String.trim(gid)}
  end

  # Docker container names must match [a-zA-Z0-9][a-zA-Z0-9_.-]*. The "ncc-"
  # prefix guarantees a valid leading char.
  defp container_name(run_id), do: "ncc-#{safe_name(run_id)}"

  # log_file is the fixed runner.log path under the run scratch directory from build/2.
  # `note` follows the header: `Portal.Catalog.LogSanitizer` strips the header
  # only when it opens the file.
  # sobelow_skip ["Traversal.FileModule"]
  defp log_command(args, log_file, note),
    do: File.write!(log_file, command_log_header(args) <> note)

  @doc false
  # Public only so `Portal.Catalog.LogSanitizer`'s tests can assert against the
  # real header instead of a hand-copied one. The sanitizer strips this block
  # before the excerpt reaches the public request page, and it carries the full
  # docker argv and the host mount paths.
  @spec command_log_header([String.t()]) :: String.t()
  def command_log_header(args) do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()

    """
    ================================================================================
    Portal.Builder - Docker Execution Log
    Started: #{timestamp}
    Command: docker #{Enum.join(args, " ")}
    ================================================================================

    """
  end

  # Only run_container/6 calls this with the runner.log path constructed by build/2.
  # sobelow_skip ["Traversal.FileModule"]
  defp run_docker(args, log_file, container_name, timeout_ms) do
    log_device = File.open!(log_file, [:append])
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    try do
      port = Cmd.open(System.find_executable("docker"), args)
      receive_docker_output(port, log_device, deadline, container_name, timeout_ms)
    after
      File.close(log_device)
    end
  end

  defp receive_docker_output(port, log_device, deadline, container_name, timeout_ms) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        IO.binwrite(log_device, data)
        receive_docker_output(port, log_device, deadline, container_name, timeout_ms)

      {^port, {:exit_status, status}} ->
        footer = """

        ================================================================================
        Docker exit status: #{status}
        Completed: #{DateTime.utc_now() |> DateTime.to_iso8601()}
        ================================================================================
        """

        IO.write(log_device, footer)
        {:ok, status}
    after
      remaining ->
        stop_timed_out(port, container_name, log_device)
        {:timeout, div(timeout_ms, 1000)}
    end
  end

  # How long a timed-out build waits for its container's stop, so the
  # caller's scratch cleanup does not race a container docker can kill.
  @stop_await_ms :timer.seconds(45)

  # Nothing here waits on docker beyond `@stop_await_ms`. A gVisor sandbox can hang so that `docker
  # kill` never returns, and a `System.cmd/3` of it once held this process,
  # the Oban job's, for thirteen hours: the job was rescued and retried
  # elsewhere while this node's producer still listed it as running, which
  # blocked the next deploy's drain. The `docker run` client is SIGKILLed
  # (closing its port alone leaves it blocked on the daemon), and the
  # container is stopped by `Portal.Builder.Stop` in a task of its own,
  # every docker call there under its own deadline; a stop that takes longer
  # than `@stop_await_ms` goes on without this process.
  defp stop_timed_out(port, container_name, log_device) do
    Cmd.kill(port)

    Logger.error(
      "Build container #{container_name} exceeded the wall clock; stopping it off the job's process"
    )

    try do
      IO.write(
        log_device,
        "\n[builder] Wall-clock timeout exceeded - stopping container #{container_name}\n"
      )
    rescue
      _ -> :ok
    end

    Stop.start(container_name, config(:stop_await_ms, @stop_await_ms))
  end

  # output_dir is constructed from the configured scratch root and a sanitized run ID.
  # Capped the same way the remote upload path is (`Portal.Builders.ResultJson`):
  # the container runs untrusted package code and writes this file directly
  # into a host-mounted directory, with no upload step to bound it first. Over
  # cap, too deep, or a symlink left by package code are all the same
  # "unreadable" outcome as a missing result.json.
  defp read_result_json(output_dir) do
    path = Path.join(output_dir, "result.json")

    case ResultJson.read(path) do
      {:ok, _bytes, parsed} -> parsed
      {:error, _reason} -> nil
    end
  end

  # Written by the worker into the same host-mounted `/out` as `result.json`,
  # so read the same bounded way; the honest file is a few hundred bytes.
  @resources_max_bytes 64 * 1024

  defp read_resources_json(output_dir) do
    case ResultJson.read(Path.join(output_dir, "resources.json"), @resources_max_bytes, 4) do
      {:ok, _bytes, parsed} when is_map(parsed) -> parsed
      _ -> nil
    end
  end

  # The tail, never the whole file. This runs on the ingest path, where the only
  # two consumers are a 16 KB sanitized excerpt and a `catalog_runs.log` column
  # nothing in the app reads — and `runner.log` is written by streaming docker's
  # output, so its size is decided by a third-party build rather than by us. A
  # package stuck in a retry loop can emit gigabytes; `File.read/1` allocated
  # every byte of that inside the ingest transaction, three at a time on a
  # three-wide ingest queue, only for both consumers to throw nearly all of it
  # away.
  #
  # 1 MB is far above any honest log — production averages ~41 KB per run — and
  # it is the end that matters: whatever killed the runner is the last thing it
  # printed.
  #
  # `lstat` before opening, so the file is refused rather than followed if it is
  # a symlink. `/out` is a read-write bind mount and the container runs as the
  # invoking host user, so package code can leave `runner.log` pointing at any
  # file that user can read.
  defp read_log(log_file) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(log_file),
         {:ok, fd} <- :file.open(log_file, [:read, :binary, :raw]) do
      try do
        offset = max(size - @log_tail_bytes, 0)

        case :file.pread(fd, offset, min(size, @log_tail_bytes)) do
          {:ok, content} -> content
          _ -> ""
        end
      after
        :file.close(fd)
      end
    else
      _ -> ""
    end
  end

  defp normalize_digest(digest) do
    case String.split(digest, ":", parts: 2) do
      ["sha256", hash] ->
        hash = String.slice(hash, 0, 64)

        if String.length(hash) == 64 and String.match?(hash, ~r/^[0-9a-f]+$/i) do
          "sha256:#{String.downcase(hash)}"
        else
          @zero_digest
        end

      _ ->
        @zero_digest
    end
  end
end
