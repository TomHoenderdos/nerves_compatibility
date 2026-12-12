defmodule Portal.Toolchains do
  @moduledoc """
  The Elixir/OTP toolchains the portal builds packages on, each with the
  worker image that carries it.

  A toolchain is written `"<elixir major.minor>/<otp major>"`, e.g.
  `"1.19/28"`. The images are built by `make build-toolchains` (the Makefile's
  `TOOLCHAIN_IMAGES`), each on the oldest Elixir patch the client's audience
  runs and the newest OTP patch of its major. The firmware image
  `ncc-worker:local` is none of them: its OTP comes from its Nerves base.
  Configured under `config :portal, Portal.Toolchains`; `config/runtime.exs`
  replaces `images` from `NCC_TOOLCHAINS` (see `parse/1`).

  `builder_version/0` names the build recipe. Bumping it freezes every
  toolchain and pinned build of an older version: a job or a result of an
  older version is cancelled or not ingested (`stale?/1`), so no
  row of it is written again, and its builds stay served as they are. The
  sweep's backlog leaves out an identity that has an older verdict (a pass,
  fail or skipped row) and no verdict at the current version
  (`Portal.Catalog.toolchain_backlog/3`), so a bump does not queue every
  old build again ahead of new releases. Nothing builds such an identity
  at the new version yet; an identity whose older rows are all errors is
  built as a new one. From
  `fixed_compiler_from/0` on, a result whose compiler is not on the fixed
  side of the OTP compiler floor is stored as an `error`
  (`Portal.Catalog.Ingestion`).
  """

  alias Compatibility.ConfigVariants
  alias Compatibility.Worlds

  @toolchain ~r/^\d+\.\d+\/\d+$/

  @type image :: %{toolchain: String.t(), image: String.t()}

  @doc "The configured toolchains and their images, in configured order."
  @spec images() :: [image()]
  def images, do: Keyword.fetch!(config(), :images)

  @doc "The current toolchain build recipe version."
  @spec builder_version() :: pos_integer()
  def builder_version, do: Keyword.fetch!(config(), :builder_version)

  @doc """
  Whether a job or result of `builder_version` is stale: an integer below
  the current `builder_version/0`. A stale job is cancelled before anything
  runs and a stale result is not ingested, so no row of an older version is
  written again.
  """
  @spec stale?(term()) :: boolean()
  def stale?(version), do: is_integer(version) and version < builder_version()

  @doc "The cancel reason and log line for a stale `version` against `current`."
  @spec stale_message(integer(), integer()) :: String.t()
  def stale_message(version, current \\ builder_version()),
    do: "builder_version #{version} is older than #{current}"

  @doc """
  Reads the `builder_version:` option of an operator lever
  (`Portal.Precompiled.ToolchainRevocation`,
  `Portal.Precompiled.PureElixirWithdrawal`): `:all` (the default) is nil,
  every version; a positive integer or a non-empty list of them is that
  list. Raises `ArgumentError` for anything else.
  """
  @spec builder_versions!(:all | pos_integer() | [pos_integer()]) :: [pos_integer()] | nil
  def builder_versions!(:all), do: nil
  def builder_versions!(version) when is_integer(version) and version > 0, do: [version]

  def builder_versions!([_ | _] = versions) do
    if Enum.all?(versions, &(is_integer(&1) and &1 > 0)),
      do: versions,
      else: invalid_builder_versions!(versions)
  end

  def builder_versions!(other), do: invalid_builder_versions!(other)

  defp invalid_builder_versions!(value),
    do:
      raise(
        ArgumentError,
        "builder_version must be :all, a positive integer or a list of them, got: " <>
          inspect(value)
      )

  @doc """
  The first `builder_version` whose toolchain and pinned `pure_elixir`
  results must have been compiled on the fixed side of the OTP compiler
  floor (`Portal.Precompiled.OtpFloors.side/2` `:with`, or a major without a
  floor); any other is stored as an `error` with no files
  (`Portal.Catalog.Ingestion`). Read from `config :portal,
  Portal.Toolchains` as `fixed_compiler_from`; without it, the version after
  the current one, so the guard is off.
  """
  @spec fixed_compiler_from() :: pos_integer()
  def fixed_compiler_from,
    do: Keyword.get_lazy(config(), :fixed_compiler_from, fn -> builder_version() + 1 end)

  @doc "How many toolchain builds one `Portal.Workers.ToolchainSweep` enqueues, at most."
  @spec max_per_run() :: pos_integer()
  def max_per_run, do: Keyword.get(config(), :max_per_run, 300)

  @doc """
  The `Portal.Workers.ToolchainSweep` cron's top-up guard: an unforced
  run that finds at least this many `Portal.Workers.ToolchainBuild` jobs
  already `available`, `scheduled` or `retryable` on the `:toolchain` queue
  skips the backlog query and every Hex call and logs one line instead.
  Read from `config :portal, Portal.Toolchains` as `sweep_skip_when_queued`,
  default `max_per_run/0` itself. The manual/admin trigger
  (`Portal.Workers.ToolchainSweep.enqueue/0`) always bypasses this guard.
  """
  @spec sweep_skip_when_queued() :: pos_integer()
  def sweep_skip_when_queued,
    do: Keyword.get(config(), :sweep_skip_when_queued, max_per_run())

  @doc """
  The `:toolchain_big` queue's own bound in `Portal.Workers.ToolchainSweep`:
  while at least this many of its `Portal.Workers.ToolchainBuild` jobs wait
  there, a run holds back the refreshes, old releases, reopens and world
  builds it would send there; new builds still go there. Read from
  `config :portal, Portal.Toolchains` as `sweep_hold_big_when_queued`,
  default a quarter of `sweep_skip_when_queued/0`, at least 1.
  """
  @spec sweep_hold_big_when_queued() :: pos_integer()
  def sweep_hold_big_when_queued do
    Keyword.get_lazy(config(), :sweep_hold_big_when_queued, fn ->
      max(div(sweep_skip_when_queued(), 4), 1)
    end)
  end

  @doc """
  The most of a `Portal.Workers.ToolchainSweep` run's new default builds that
  older Hex releases (`Portal.Catalog.VersionBackfill`) may take, as a
  fraction of those slots: `backfill_share` under `config :portal,
  Portal.Toolchains`, default a third. Slots the other defaults leave free
  go to the backfill anyway.
  """
  @spec backfill_share() :: number()
  def backfill_share, do: Keyword.get(config(), :backfill_share, 1 / 3)

  @doc """
  The worlds the toolchain backlog builds (`Compatibility.Worlds`), in
  pinned order: every known one unless `config :portal, Portal.Toolchains,
  worlds:` lists a subset. Nothing is proposed for any of them while the
  `world_variants_enabled` setting is off (`world_variants/0`).
  """
  @spec worlds() :: [String.t()]
  def worlds do
    case Keyword.get(config(), :worlds, :all) do
      :all -> Worlds.names()
      list when is_list(list) -> Enum.filter(Worlds.names(), &(&1 in list))
    end
  end

  @doc """
  The world variants (`:world_<name>`) the backlog proposes now: those of
  `worlds/0` while the `world_variants_enabled` setting (`Portal.Settings`)
  is on, none while it is off.
  """
  @spec world_variants() :: [atom()]
  def world_variants do
    if Portal.Settings.get().world_variants_enabled do
      for name <- worlds(), {:ok, variant} <- [Worlds.variant(name)], do: variant
    else
      []
    end
  end

  @doc """
  World builds are wanted only for versions of the `world_top_packages`
  packages with the most hex.pm recent downloads (`config :portal,
  Portal.Toolchains`, default 500); nil wants them for every package.
  """
  @spec world_top_packages() :: pos_integer() | nil
  def world_top_packages, do: Keyword.get(config(), :world_top_packages, 500)

  @doc """
  The most of a `Portal.Workers.ToolchainSweep` run's slots that world
  builds may take, as a fraction of the cap: `world_share` under `config
  :portal, Portal.Toolchains`, default a quarter. Slots they leave free go
  to the other builds, and slots every other build leaves free go to them.
  """
  @spec world_share() :: number()
  def world_share, do: Keyword.get(config(), :world_share, 0.25)

  @doc """
  How far back the toolchain backlog reaches into a popular package's Hex
  releases (`Portal.Catalog.VersionBackfill`): the `top_packages` packages
  with the most hex.pm recent downloads get their last `top_versions`
  releases, the `packages` most downloaded get their last `versions`. Read
  from `config :portal, Portal.Toolchains` as `backfill_top_versions_packages`
  (default 100), `backfill_top_versions` (10), `backfill_packages` (500) and
  `backfill_versions` (4). A zero turns a tier off.
  """
  @spec version_backfill() :: %{
          top_packages: non_neg_integer(),
          top_versions: non_neg_integer(),
          packages: non_neg_integer(),
          versions: non_neg_integer()
        }
  def version_backfill do
    config = config()

    %{
      top_packages: Keyword.get(config, :backfill_top_versions_packages, 100),
      top_versions: Keyword.get(config, :backfill_top_versions, 10),
      packages: Keyword.get(config, :backfill_packages, 500),
      versions: Keyword.get(config, :backfill_versions, 4)
    }
  end

  @doc """
  The named config variants the sweep builds (`Compatibility.ConfigVariants`),
  in pinned order: every one unless `config :portal, Portal.Toolchains,
  config_variants:` lists a subset (`NCC_CONFIG_VARIANTS`, `parse_config_variants/1`).
  Builds already made of a variant left out stay served.
  """
  @spec config_variants() :: [String.t()]
  def config_variants do
    case Keyword.get(config(), :config_variants, :all) do
      :all -> ConfigVariants.names()
      list when is_list(list) -> Enum.filter(ConfigVariants.names(), &(&1 in list))
    end
  end

  @doc "Parses `NCC_CONFIG_VARIANTS`: `all`, `none`, or comma-separated names. Raises on an unknown name."
  @spec parse_config_variants(String.t()) :: :all | [String.t()]
  def parse_config_variants(value) do
    case value |> String.trim() |> String.downcase() do
      v when v in ["", "all"] ->
        :all

      "none" ->
        []

      list ->
        list |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.map(&known!/1)
    end
  end

  defp known!(name) do
    if name in ConfigVariants.names(),
      do: name,
      else: raise(ArgumentError, "NCC_CONFIG_VARIANTS lists an unknown variant: #{inspect(name)}")
  end

  @doc """
  The toolchain string for the Elixir and OTP versions a build reports, e.g.
  `"1.19/28"` for Elixir `"1.19.1"` on OTP `"28"`. Only the Elixir
  major.minor and the OTP major count, as in the configured toolchains. Nil
  when either is not a version string.
  """
  @spec from_versions(term(), term()) :: String.t() | nil
  def from_versions(elixir, otp) when is_binary(elixir) and is_binary(otp) do
    with [major, minor | _] <- String.split(elixir, "."),
         [otp_major | _] <- String.split(otp, "."),
         toolchain = "#{major}.#{minor}/#{otp_major}",
         true <- Regex.match?(@toolchain, toolchain) do
      toolchain
    else
      _ -> nil
    end
  end

  def from_versions(_elixir, _otp), do: nil

  @doc """
  Parse `NCC_TOOLCHAINS`: comma-separated `toolchain=image` pairs, e.g.
  `"1.20/29=ncc-worker:elixir-1.20-otp-29,1.19/28=ncc-worker:elixir-1.19-otp-28"`.

  Raises `ArgumentError` naming the offending pair when a pair has no `=`, an
  empty image, a toolchain not shaped like `1.19/28`, or repeats a toolchain,
  and when the list is empty. It runs at boot, so a typo stops the release
  rather than quietly building on fewer toolchains.
  """
  @spec parse(String.t()) :: [image()]
  def parse(value) when is_binary(value) do
    images =
      value
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&parse_pair/1)

    if images == [] do
      raise ArgumentError, "NCC_TOOLCHAINS lists no toolchains, got: #{inspect(value)}"
    end

    images
    |> Enum.frequencies_by(& &1.toolchain)
    |> Enum.find(fn {_toolchain, count} -> count > 1 end)
    |> case do
      nil -> images
      {toolchain, _} -> raise ArgumentError, "NCC_TOOLCHAINS lists #{toolchain} twice"
    end
  end

  defp parse_pair(pair) do
    with [toolchain, image] <- String.split(pair, "=", parts: 2),
         toolchain = String.trim(toolchain),
         image = String.trim(image),
         true <- Regex.match?(@toolchain, toolchain),
         true <- image != "" do
      %{toolchain: toolchain, image: image}
    else
      _ ->
        raise ArgumentError,
              "NCC_TOOLCHAINS entries must look like `1.19/28=image`, got: #{inspect(pair)}"
    end
  end

  defp config, do: Application.fetch_env!(:portal, __MODULE__)
end
