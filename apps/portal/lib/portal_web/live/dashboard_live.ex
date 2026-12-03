defmodule PortalWeb.DashboardLive do
  use PortalWeb, :live_view

  import PortalWeb.SiteComponents

  alias Portal.Catalog
  alias Portal.Catalog.BoardOrder
  alias PortalWeb.PrecompiledHomeHTML

  @impl true
  def mount(_params, _session, socket) do
    data = Catalog.dashboard(5, 10)

    {:ok,
     socket
     |> assign(:page_title, "Dashboard")
     |> assign(
       :page_description,
       "Live status of automated Nerves firmware builds across the Hex ecosystem: " <>
         "how many packages build, how many fail, and the most common reasons."
     )
     |> assign(:counts, data.counts)
     |> assign(:clusters, data.clusters)
     |> assign(:rates, data.rates)
     |> assign(:recent, data.recent)
     |> assign(:last_run, data.last_run)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :board_cards, board_cards(assigns.rates))
    assigns = assign(assigns, :max_cluster_systems, max_systems(assigns.clusters))

    ~H"""
    <Layouts.site flash={@flash} active={:home} current_user={@current_user} wide>
      <section id="home-hero" class="n-wrap n-home-hero-section">
        <div class="n-home-hero">
          <div class="n-home-hero__copy">
            <span class="n-note">checked on real firmware</span>
            <h1 class="n-home-hero__title">Will it build on <span class="n-hl">your board?</span></h1>
            <p class="n-home-hero__lede">
              Each Hex package is added to a fresh Nerves project and built into firmware
              for 13 boards.
            </p>
            <form
              role="search"
              id="home-search"
              action={~p"/packages"}
              method="get"
              class="n-home-search"
            >
              <label class="n-field">
                <.search_icon />
                <input
                  type="search"
                  name="q"
                  placeholder="Search Hex packages"
                  aria-label="Search packages"
                />
                <button type="submit" class="n-btn n-btn--sm">Search</button>
              </label>
              <div class="n-home-try">
                <span class="n-home-try__label">Try</span>
                <a class="n-chip" href={~p"/packages/explorer"}>explorer</a>
                <a class="n-chip" href={~p"/packages/circuits_gpio"}>circuits_gpio</a>
                <a class="n-chip" href={~p"/packages/vintage_net"}>vintage_net</a>
                <a class="n-chip" href={~p"/packages/exqlite"}>exqlite</a>
              </div>
            </form>
          </div>

          <div id="home-counts" class="n-home-kpi-card">
            <div class="n-home-kpis">
              <div class="n-home-kpi">
                <b>{PrecompiledHomeHTML.delimit(@counts.unique)}</b>
                <span>packages checked</span>
              </div>
              <div class="n-home-kpi n-home-kpi--pass">
                <b>{PrecompiledHomeHTML.delimit(@counts.pass)}</b>
                <span>build on every board</span>
              </div>
              <div class="n-home-kpi n-home-kpi--fail">
                <b>{PrecompiledHomeHTML.delimit(@counts.fail)}</b>
                <span>fail on at least one board</span>
              </div>
              <div class="n-home-kpi">
                <b>{PrecompiledHomeHTML.delimit(@counts.partial)}</b>
                <span>pass, some boards skipped</span>
              </div>
            </div>
            <div class="n-home-lastrun">last run {format_last_run(@last_run)}</div>
          </div>
        </div>
      </section>

      <section class="n-wrap n-home-latest-section">
        <div id="home-latest" class="n-ink-card">
          <div class="n-home-latest-head">
            <div class="n-home-head-titles">
              <span class="n-eyebrow">Recently checked</span>
              <h2 class="n-h3">Fresh off the bench</h2>
            </div>
          </div>

          <.grid_legend id="home-latest-legend" />

          <div class="n-home-row n-home-row--head">
            <span class="n-lab">Package</span>
            <.grid_header />
            <span class="n-lab">Verdict</span>
            <span class="n-lab n-home-row__time">UTC</span>
          </div>

          <.latest_row :for={row <- @recent} row={row} />

          <div class="n-home-latest-foot">
            <a class="n-arrow" href={~p"/packages"}>All packages <.arrow_icon /></a>
          </div>
        </div>
      </section>

      <section id="home-boards" class="n-home-boards-section">
        <div class="n-wrap">
          <div class="n-section-head">
            <div class="n-home-head-titles">
              <span class="n-eyebrow">By target</span>
              <h2 class="n-h2">Pass rate per board</h2>
            </div>
            <p>
              A pass means the package compiled into firmware for that official Nerves
              system. Same board order as the grid above.
            </p>
          </div>

          <div class="n-home-boards">
            <.board_card :for={board <- @board_cards} board={board} />
          </div>
        </div>
      </section>

      <section class="n-wrap n-home-causes-section">
        <div id="home-causes">
          <div class="n-section-head">
            <div class="n-home-head-titles">
              <span class="n-eyebrow">Why builds fail</span>
              <h2 class="n-h2">Top causes</h2>
            </div>
            <p>
              Failed builds grouped by likely root cause. A failure does not prove a
              package is unusable: a fix may be one config change away.
            </p>
          </div>

          <div class="n-card">
            <div class="n-home-cause-head">
              <span class="n-lab">Cause</span>
              <span class="n-lab n-home-cause-head__bar-label">Share of failures</span>
              <span class="n-lab" style="text-align: right">Failures</span>
              <span class="n-lab" style="text-align: right">Packages</span>
            </div>

            <.cause_row
              :for={cluster <- @clusters}
              cluster={cluster}
              max_systems={@max_cluster_systems}
            />

            <div class="n-home-causes-foot">
              <a class="n-arrow" href={~p"/failure_clusters"}>All failures <.arrow_icon /></a>
            </div>
          </div>
        </div>
      </section>

      <section class="n-wrap n-home-trio-section">
        <div class="n-home-trio">
          <div class="n-card n-home-trio-card">
            <h3>Missing or fixed?</h3>
            <p>Request a scan. Maintainers verified through Hex.pm or GitHub go first.</p>
            <span class="n-home-trio-card__action">
              <a class="n-arrow" href={~p"/request-scan"}>Request a scan <.arrow_icon /></a>
            </span>
          </div>

          <div class="n-card n-home-trio-card">
            <h3>Add the badge</h3>
            <p>It updates itself each time the package is checked again.</p>
            <span class="n-home-badge-row">
              <span class="n-home-badge-preview">
                <span class="n-home-badge-preview__nerves">nerves</span>
                <span class="n-home-badge-preview__status">compatible</span>
              </span>
              <a class="n-arrow" href={~p"/api/docs"}>Get the Markdown →</a>
            </span>
          </div>

          <div class="n-card n-home-trio-card">
            <h3>Skip the compile</h3>
            <p>The same builds, signed and served to any Elixir project by precompiled.</p>
            <span class="n-home-trio-card__action">
              <a class="n-arrow" href={~p"/precompiled"}>Meet precompiled <.arrow_icon /></a>
            </span>
          </div>
        </div>
      </section>
    </Layouts.site>
    """
  end

  # One row of `Catalog.recent_results/1`: the package name and version
  # (the name link's `::after` covers the whole row, styled in
  # `site-home.css`), its target grid, a verdict pill and when it finished.
  attr :row, :map, required: true

  defp latest_row(assigns) do
    cells = BoardOrder.cells(assigns.row.statuses)
    {passing, built} = BoardOrder.score(cells)

    assigns =
      assigns
      |> assign(:cells, cells)
      |> assign(:bar_label, "#{passing} of #{built} boards build")
      |> assign(:verdict, row_verdict(cells))
      |> assign(:time, row_time(assigns.row.finished_at))

    ~H"""
    <div class="n-home-row">
      <a class="n-home-row__name" href={~p"/packages/#{@row.package}"}>
        <span class="n-home-row__pkg">{@row.package}</span>
        <span class="n-home-row__ver">{@row.version}</span>
      </a>
      <span class="n-home-row__grid">
        <.target_grid cells={@cells} bar_label={@bar_label} />
      </span>
      <span><.verdict_pill verdict={@verdict} /></span>
      <span class="n-home-row__time">{@time}</span>
    </div>
    """
  end

  # `:compatible` when every board the package built for passed and it built
  # for at least one (`BoardOrder.score/1` returns `{n, n}`, `n > 0`);
  # `:issues` when any built board failed or errored. A row with no built
  # board at all -- an assessment (`pure_elixir`, `registry_deps`) or a
  # `nerves_tooling` skip, which `BoardOrder.score/1` never counts -- goes by
  # whether `host` passed instead.
  defp row_verdict(cells) do
    case BoardOrder.score(cells) do
      {n, n} when n > 0 ->
        :compatible

      {_passing, built} when built > 0 ->
        :issues

      _ ->
        case Enum.find(cells, &(&1.group == :host)) do
          %{status: :pass} -> :compatible
          _ -> :issues
        end
    end
  end

  # `HH:MM` for a result finished today (UTC), else the bare date (`3 Dec`):
  # a visitor scanning the list cares about "just now" versus "a while ago",
  # not the exact calendar day once it isn't today.
  defp row_time(%DateTime{} = dt) do
    if Date.compare(DateTime.to_date(dt), Date.utc_today()) == :eq do
      Calendar.strftime(dt, "%H:%M")
    else
      Calendar.strftime(dt, "%-d %b")
    end
  end

  defp format_last_run(nil), do: "n/a"

  defp format_last_run(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} ->
        Calendar.strftime(dt, "%-d %b %Y") <> " · " <> Calendar.strftime(dt, "%H:%M") <> " UTC"

      _ ->
        iso
    end
  end

  # Every board `BoardOrder` knows, in board order, except host -- each
  # paired with its `pass_rate_per_system/0` entry when the catalog has one.
  # A board with no result yet (nothing has been built for it) has no card,
  # the same way a target grid shows `not_built` rather than a phantom 0%.
  #
  # The arch label is `BoardOrder.groups/0`'s own short label ("arm32",
  # "arm64", "rv", "x86"), not the group atom stringified: `:riscv64` and
  # `:x86_64` would otherwise print as "riscv64" and "x86_64" instead of the
  # spec's "rv" and "x86".
  defp board_cards(rates) do
    by_pkg = Map.new(rates, &{&1.system_pkg, &1})
    arch_labels = Map.new(BoardOrder.groups(), &{&1.group, &1.label})

    for board <- BoardOrder.boards(),
        board.group != :host,
        rate = Map.get(by_pkg, board.system_pkg) do
      %{
        system_pkg: board.system_pkg,
        name: board.name,
        arch: Map.fetch!(arch_labels, board.group),
        pass: rate.pass,
        total: rate.total,
        rate: rate.rate
      }
    end
  end

  attr :board, :map, required: true

  defp board_card(assigns) do
    assigns = assign(assigns, :pct, pct(assigns.board.rate))

    ~H"""
    <div id={"home-board-#{@board.system_pkg}"} class="n-card n-home-board">
      <span class="n-home-board__head">
        <span class="n-home-board__name">{@board.name}</span>
        <span class="n-home-board__arch">{@board.arch}</span>
      </span>
      <span class="n-home-board__pct">{@pct}</span>
      <span class="n-home-board__track" role="img" aria-label={"#{@board.name}: #{@pct} pass"}>
        <span class="n-home-board__fill" style={"width: #{@pct}"}></span>
      </span>
      <span class="n-home-board__of">
        {PrecompiledHomeHTML.delimit(@board.pass)} of {PrecompiledHomeHTML.delimit(@board.total)} pass
      </span>
    </div>
    """
  end

  attr :cluster, :map, required: true
  attr :max_systems, :integer, required: true

  defp cause_row(assigns) do
    assigns = assign(assigns, :share, share(assigns.cluster.systems, assigns.max_systems))

    ~H"""
    <a class="n-home-cause-row" href={~p"/failure_clusters"}>
      <span class="n-home-cause-row__text">
        <span class="n-home-cause-row__title">{@cluster.title}</span>
        <span class="n-home-cause-row__hint">{@cluster.hint}</span>
      </span>
      <span class="n-home-cause-row__bar-track">
        <span class="n-home-cause-row__bar-fill" style={"width: #{@share}"}></span>
      </span>
      <span class="n-home-cause-row__num">{PrecompiledHomeHTML.delimit(@cluster.systems)}</span>
      <span class="n-home-cause-row__num n-home-cause-row__pkgs">
        {PrecompiledHomeHTML.delimit(@cluster.packages)}
      </span>
    </a>
    """
  end

  defp max_systems([]), do: 1
  defp max_systems(clusters), do: clusters |> Enum.map(& &1.systems) |> Enum.max()

  defp share(_systems, max) when max <= 0, do: pct(0)
  defp share(systems, max), do: pct(systems / max)

  defp pct(rate), do: PrecompiledHomeHTML.percent(rate * 100)

  defp search_icon(assigns) do
    ~H"""
    <svg width="20" height="20" viewBox="0 0 20 20" aria-hidden="true">
      <circle cx="9" cy="9" r="6" fill="none" stroke="currentColor" stroke-width="2" />
      <path d="m14 14 4 4" stroke="currentColor" stroke-width="2" stroke-linecap="round" />
    </svg>
    """
  end

  defp arrow_icon(assigns) do
    ~H"""
    <svg width="14" height="14" viewBox="0 0 14 14" aria-hidden="true">
      <path
        d="M2 7h10m-4-4 4 4-4 4"
        fill="none"
        stroke="currentColor"
        stroke-width="1.8"
        stroke-linecap="round"
        stroke-linejoin="round"
      />
    </svg>
    """
  end
end
