defmodule Portal.Catalog.BoardOrder do
  @moduledoc """
  The one board order every target grid on the public pages uses: host,
  then 32-bit ARM, 64-bit ARM, RISC-V and x86. A column always means the
  same board. Systems outside the list (retired boards, forced runs, new
  systems not added here yet) are left out of grids rather than shifting
  them.
  """

  @boards [
    {"host", "host", :host},
    {"nerves_system_rpi", "rpi", :arm32},
    {"nerves_system_rpi0", "rpi0", :arm32},
    {"nerves_system_rpi2", "rpi2", :arm32},
    {"nerves_system_rpi3", "rpi3", :arm32},
    {"nerves_system_rpi3a", "rpi3a", :arm32},
    {"nerves_system_bbb", "bbb", :arm32},
    {"nerves_system_trellis", "trellis", :arm32},
    {"nerves_system_rpi0_2", "rpi0_2", :arm64},
    {"nerves_system_rpi4", "rpi4", :arm64},
    {"nerves_system_rpi5", "rpi5", :arm64},
    {"nerves_system_qemu_aarch64", "qemu_aarch64", :arm64},
    {"nerves_system_mangopi_mq_pro", "mangopi_mq_pro", :riscv64},
    {"nerves_system_x86_64", "x86_64", :x86_64}
  ]

  @groups [
    host: {"host", "host · mix compile on the build machine, no firmware"},
    arm32: {"arm32", "arm32 · rpi, rpi0, rpi2, rpi3, rpi3a, bbb, trellis"},
    arm64: {"arm64", "arm64 · rpi0_2, rpi4, rpi5, qemu_aarch64"},
    riscv64: {"rv", "rv · RISC-V 64-bit · mangopi_mq_pro"},
    x86_64: {"x86", "x86 · 64-bit PCs and VMs · x86_64"}
  ]

  @type status :: :pass | :fail | :error | :skipped | :unknown | :not_built
  @type cell :: %{
          system_pkg: String.t(),
          name: String.t(),
          group: atom(),
          status: status(),
          first_in_group?: boolean(),
          tip: String.t()
        }

  @doc "Boards in display order."
  @spec boards() :: [%{system_pkg: String.t(), name: String.t(), group: atom()}]
  def boards,
    do:
      Enum.map(@boards, fn {pkg, name, group} -> %{system_pkg: pkg, name: name, group: group} end)

  @doc "Header groups: label, tooltip and how many boards each spans."
  @spec groups() :: [%{group: atom(), label: String.t(), tip: String.t(), size: pos_integer()}]
  def groups do
    sizes = Enum.frequencies_by(@boards, &elem(&1, 2))

    for {group, {label, tip}} <- @groups,
        do: %{group: group, label: label, tip: tip, size: Map.fetch!(sizes, group)}
  end

  @doc """
  One cell per board for a map of `system_pkg => status` (strings or atoms,
  keys with or without an `@version` suffix). Boards missing from the map are
  `:not_built`.
  """
  @spec cells(%{optional(String.t()) => String.t() | atom()}) :: [cell()]
  def cells(statuses) do
    by_pkg =
      Map.new(statuses, fn {key, status} ->
        {key |> to_string() |> String.split("@") |> hd(), normalize(status)}
      end)

    {cells, _} =
      Enum.map_reduce(@boards, nil, fn {pkg, name, group}, prev ->
        status = Map.get(by_pkg, pkg, :not_built)

        cell = %{
          system_pkg: pkg,
          name: name,
          group: group,
          status: status,
          first_in_group?: prev != nil and prev != group,
          tip: tip(name, group, status)
        }

        {cell, group}
      end)

    cells
  end

  @doc "Boards that build, of the Nerves boards built (host, skipped and not built left out)."
  @spec score([cell()]) :: {non_neg_integer(), non_neg_integer()}
  def score(cells) do
    built = Enum.filter(cells, &(&1.group != :host and &1.status in [:pass, :fail, :error]))
    {Enum.count(built, &(&1.status == :pass)), length(built)}
  end

  defp normalize(s) when s in [:pass, :fail, :error, :skipped, :unknown], do: s
  defp normalize("pass"), do: :pass
  defp normalize("fail"), do: :fail
  defp normalize("error"), do: :error
  defp normalize("skipped"), do: :skipped
  defp normalize(_), do: :unknown

  @words %{
    pass: "builds",
    fail: "fails",
    error: "our build errored",
    skipped: "skipped",
    unknown: "not checked yet",
    not_built: "not built in this run"
  }

  @group_labels Map.new(@groups, fn {group, {label, _tip}} -> {group, label} end)

  @doc """
  What a cell's status means, in the words its tooltip uses ("builds",
  "not built in this run"): a mark's `aria-label` says the same.
  """
  @spec status_word(status()) :: String.t()
  def status_word(status), do: Map.fetch!(@words, status)

  # The group by the header's label ("rv", "x86"), not its atom.
  defp tip("host", :host, status), do: "host build · " <> status_word(status)

  defp tip(name, group, status),
    do: "#{name} · #{Map.fetch!(@group_labels, group)} · #{status_word(status)}"
end
