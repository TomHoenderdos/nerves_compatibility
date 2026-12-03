defmodule PortalWeb.StatsLive do
  @moduledoc """
  `/stats`: the package counts, the pass rate per board (the home page's
  board cards, `PortalWeb.SiteComponents.board_card/1`) and a ledger table
  with one row per Nerves system version, all in board order
  (`Portal.Catalog.BoardOrder`).

  The counts and the board cards cover the latest run of every package; the
  table counts every result ever recorded, skipped targets included.
  """
  use PortalWeb, :live_view

  import PortalWeb.SiteComponents, only: [board_card: 1, board_cards: 1, last_run_label: 1]

  alias Portal.Catalog
  alias Portal.Catalog.{Architecture, BoardOrder}
  alias PortalWeb.PrecompiledHomeHTML

  @impl true
  def mount(_params, _session, socket) do
    stats = Catalog.stats_json()

    {:ok,
     socket
     |> assign(:page_title, "Stats")
     |> assign(
       :page_description,
       "Aggregate Nerves compatibility statistics: pass rates, failure categories, " <>
         "and coverage across every tracked Nerves system."
     )
     |> assign(:counts, Catalog.package_status_counts())
     |> assign(:boards, board_cards(Catalog.pass_rate_per_system()))
     |> assign(:by_system, by_system_rows(stats))
     |> assign(:last_run, stats[:last_run_finished_at])}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:stats} current_user={@current_user}>
      <div class="n-wrap n-section--tight">
        <div class="n-page">
          <div class="n-page__head">
            <span class="n-eyebrow">Statistics</span>
            <h1 class="n-h2">How the catalog builds</h1>
            <p class="n-lede">
              Aggregate compatibility results across the catalog, in the same board
              order as every grid on this site.
            </p>
          </div>

          <div id="stats-counts" class="n-stats-kpis">
            <div class="n-stats-kpis__row">
              <div class="n-stats-kpi">
                <b>{PrecompiledHomeHTML.delimit(@counts.unique)}</b>
                <span>packages checked</span>
              </div>
              <div class="n-stats-kpi n-stats-kpi--pass">
                <b>{PrecompiledHomeHTML.delimit(@counts.pass)}</b>
                <span>build on every board</span>
              </div>
              <div class="n-stats-kpi n-stats-kpi--fail">
                <b>{PrecompiledHomeHTML.delimit(@counts.fail)}</b>
                <span>fail on at least one board</span>
              </div>
              <div class="n-stats-kpi">
                <b>{PrecompiledHomeHTML.delimit(@counts.partial)}</b>
                <span>pass, some boards skipped</span>
              </div>
            </div>
            <div class="n-stats-kpis__foot">last run {last_run_label(@last_run)}</div>
          </div>

          <section id="stats-boards" class="n-page__block">
            <div class="n-section-head">
              <div class="n-page__titles">
                <span class="n-eyebrow">By target</span>
                <h2 class="n-h3">Pass rate per board</h2>
              </div>
              <p>
                Over the latest run of every package. A pass means the package compiled
                into firmware for that official Nerves system.
              </p>
            </div>

            <div class="n-boards">
              <.board_card
                :for={board <- @boards}
                id={"stats-board-#{board.system_pkg}"}
                board={board}
              />
            </div>
          </section>

          <section class="n-page__block">
            <div class="n-section-head">
              <div class="n-page__titles">
                <span class="n-eyebrow">By system</span>
                <h2 class="n-h3">Every result, by Nerves system</h2>
              </div>
              <p>
                Every build ever recorded, one row per system version, newest version
                first. Skipped targets count in the total.
              </p>
            </div>

            <div class="n-table-wrap">
              <table id="stats-systems" class="n-table n-stats-table">
                <thead>
                  <tr>
                    <th>Arch</th>
                    <th>Nerves system</th>
                    <th class="n-stats-num">Total</th>
                    <th class="n-stats-num">Pass</th>
                    <th class="n-stats-num">Fail</th>
                    <th class="n-stats-num">Error</th>
                    <th class="n-stats-num">Skipped</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={row <- @by_system} data-system={row.system} data-version={row.version}>
                    <td data-col="arch" class="n-table__mono">{row.arch}</td>
                    <td class="n-table__mono">
                      {row.system}<span :if={row.version != ""} class="n-stats-ver">{row.version}</span>
                    </td>
                    <td class="n-stats-num">{PrecompiledHomeHTML.delimit(row.total)}</td>
                    <td class="n-stats-num n-stats-num--pass">
                      {PrecompiledHomeHTML.delimit(row.pass)}
                    </td>
                    <td class="n-stats-num n-stats-num--fail">
                      {PrecompiledHomeHTML.delimit(row.fail)}
                    </td>
                    <td class="n-stats-num n-stats-num--error">
                      {PrecompiledHomeHTML.delimit(row.error)}
                    </td>
                    <td class="n-stats-num n-stats-num--skipped" data-col="skipped">
                      {PrecompiledHomeHTML.delimit(row.skipped)}
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>
        </div>
      </div>
    </Layouts.site>
    """
  end

  # stats_json().by_system is keyed "<system_pkg>@<system_version>" -> counts
  # map. Drop synthetic forced@ rows and assessments. Board order, then the
  # newest system version first; a system `BoardOrder` does not know (a
  # retired board) goes after every board it does, by name.
  defp by_system_rows(stats) do
    arch_labels = arch_labels()
    rank = BoardOrder.boards() |> Enum.with_index() |> Map.new(fn {b, i} -> {b.system_pkg, i} end)

    (stats[:by_system] || %{})
    |> Enum.map(fn {key, counts} ->
      [system | version] = key |> to_string() |> String.split("@", parts: 2)
      {system, Enum.join(version), counts}
    end)
    |> Enum.filter(fn {system, _version, _counts} -> Catalog.real_system?(system) end)
    |> Enum.map(fn {system, version, counts} ->
      c = normalize_counts(counts)

      %{
        arch: Map.get_lazy(arch_labels, system, fn -> Architecture.label(system) end),
        system: system,
        version: version,
        total: c.total,
        pass: c.pass,
        fail: c.fail,
        error: c.error,
        skipped: c.skipped
      }
    end)
    |> Enum.sort_by(&sort_version(&1.version), {:desc, Version})
    |> Enum.sort_by(&{Map.get(rank, &1.system, map_size(rank)), &1.system})
  end

  # `Enum.sort_by/3` is stable, so the board sort above keeps this order
  # inside each system. A version that does not parse sorts last.
  defp sort_version(version) do
    case Version.parse(version) do
      {:ok, parsed} -> parsed
      :error -> Version.parse!("0.0.0-unparsed")
    end
  end

  # Each board's group label ("arm32", "rv", "x86"), the one every grid
  # header uses; a system `BoardOrder` does not know keeps
  # `Architecture.label/1`'s.
  defp arch_labels do
    groups = Map.new(BoardOrder.groups(), &{&1.group, &1.label})
    Map.new(BoardOrder.boards(), &{&1.system_pkg, Map.fetch!(groups, &1.group)})
  end

  defp normalize_counts(counts) do
    get = fn keys -> Enum.find_value(keys, 0, &Map.get(counts, &1)) end
    pass = get.([:pass, "pass"])
    fail = get.([:fail, "fail"])
    error = get.([:error, "error"])
    # Skipped is counted: the worker skips the other targets once the host and
    # rpi4 have both failed, so leaving skips out would shrink every target's
    # Total but rpi4's and make the rows incomparable.
    skipped = get.([:skipped, "skipped"])

    %{
      pass: pass,
      fail: fail,
      error: error,
      skipped: skipped,
      total: pass + fail + error + skipped
    }
  end
end
