defmodule NccWorker.Systems do
  @moduledoc """
  The Nerves systems this worker knows how to build against.

  One list for two callers that must agree: `NccWorker.Project` passes the
  `target` names as `--target` to `mix nerves.new`, which decides the
  `nerves_system_*` deps in `mix.exs`, and `NccWorker.Worker` uses the `name`
  values for `MIX_TARGET` and result keys. A target missing from the project
  fails every build for that system with a missing dependency, which reads
  like a broken package. Targets are explicit because nerves_bootstrap's own
  `@default_targets` vary by release.

  This couples the list to the `nerves_bootstrap` archive in the worker image:
  `mix nerves.new` rejects an unknown target, which fails every run with exit
  10. `trellis` needs nerves_bootstrap >= 1.17.0, and the Dockerfile installs
  it unpinned, so check for a stale image first when every build errors.
  """

  @type t :: %{name: String.t(), target: String.t()}

  # Order is the order results come back in.
  @all [
    %{name: "nerves_system_bbb", target: "bbb"},
    %{name: "nerves_system_grisp2", target: "grisp2"},
    %{name: "nerves_system_mangopi_mq_pro", target: "mangopi_mq_pro"},
    %{name: "nerves_system_qemu_aarch64", target: "qemu_aarch64"},
    %{name: "nerves_system_rpi", target: "rpi"},
    %{name: "nerves_system_rpi0", target: "rpi0"},
    %{name: "nerves_system_rpi0_2", target: "rpi0_2"},
    %{name: "nerves_system_rpi2", target: "rpi2"},
    %{name: "nerves_system_rpi3", target: "rpi3"},
    %{name: "nerves_system_rpi3a", target: "rpi3a"},
    %{name: "nerves_system_rpi4", target: "rpi4"},
    %{name: "nerves_system_rpi5", target: "rpi5"},
    %{name: "nerves_system_trellis", target: "trellis"},
    %{name: "nerves_system_x86_64", target: "x86_64"}
  ]

  # Every ABI (arm64, x86_64, riscv64, armv7, armv6) plus every board people deploy: a board
  # without a build gets no precompiled results. Each one costs a full build per package.
  # grisp2 stays out: its release requires `nerves ~> 1.11`, and as all systems share one
  # mix.exs it would fail resolution for the whole run on Nerves 2. Add it once 2.0 support ships.
  @default [
    "nerves_system_bbb",
    "nerves_system_mangopi_mq_pro",
    "nerves_system_qemu_aarch64",
    "nerves_system_rpi",
    "nerves_system_rpi0",
    "nerves_system_rpi0_2",
    "nerves_system_rpi2",
    "nerves_system_rpi3",
    "nerves_system_rpi3a",
    "nerves_system_rpi4",
    "nerves_system_rpi5",
    "nerves_system_trellis",
    "nerves_system_x86_64"
  ]

  @doc "Every system this worker can build, in result order."
  @spec all() :: [t()]
  def all, do: @all

  @doc "The systems built when no filter is supplied."
  @spec default() :: [t()]
  def default, do: Enum.filter(@all, &(&1.name in @default))

  @doc """
  Resolves a caller-supplied filter to a system list.

  A `nil` filter means "use the defaults". A list filters `all/0` by system
  package name, preserving `all/0`'s order so results stay comparable across
  runs regardless of how the caller ordered its request. Names that match
  nothing are dropped.
  """
  @spec select([String.t()] | nil) :: [t()]
  def select(nil), do: default()

  def select(filter) when is_list(filter),
    do: Enum.filter(@all, &(&1.name in filter))

  @doc "Just the `--target` names for `mix nerves.new`."
  @spec targets([t()]) :: [String.t()]
  def targets(systems), do: Enum.map(systems, & &1.target)
end
