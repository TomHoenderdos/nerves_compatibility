defmodule PortalWeb.TopFailingLive do
  @moduledoc """
  `/failing`: packages whose latest run fails, ranked by hex.pm downloads, so a
  contributor can pick the fix that helps the most people. Rows come from
  `Portal.Catalog.TopFailing.list/1`; the same list is `GET /api/failing`.

  Sort and target live in the URL (`?sort=recent|all&system=<system_pkg>`) so a
  filtered view can be linked. "Rank by" is a pair of radio chips and the
  target a select, all in one form, so either change sends both values.
  """
  use PortalWeb, :live_view

  import PortalWeb.SiteComponents, only: [failures_switch: 1, status_pill: 1]

  alias Portal.Catalog
  alias Portal.Catalog.TopFailing
  alias PortalWeb.PrecompiledHomeHTML

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Top failing")
     |> assign(
       :page_description,
       "Nerves build failures ranked by hex.pm downloads: the failing packages " <>
         "whose fix would help the most projects."
     )
     |> assign(:systems, systems())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    opts = TopFailing.opts_from_params(params)

    {:noreply,
     socket
     |> assign(:sort, Keyword.fetch!(opts, :sort))
     |> assign(:system, Keyword.get(opts, :system))
     |> assign(:rows, TopFailing.list(opts))}
  end

  @impl true
  def handle_event("filter", params, socket) do
    query =
      params
      |> Map.take(["sort", "system"])
      |> Enum.reject(fn {key, value} ->
        value in [nil, ""] or {key, value} == {"sort", "recent"}
      end)

    {:noreply, push_patch(socket, to: ~p"/failing?#{query}")}
  end

  # Real Nerves systems that have results, for the target filter.
  defp systems do
    (Catalog.stats_json()[:by_system] || %{})
    |> Map.keys()
    |> Enum.map(&(&1 |> to_string() |> String.split("@") |> hd()))
    |> Enum.filter(&Catalog.real_system?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:failing} current_user={@current_user}>
      <div class="n-wrap n-section--tight">
        <div class="n-page">
          <div class="n-page__head">
            <span class="n-eyebrow">Failures</span>
            <h1 class="n-h2">Top failing</h1>
            <p class="n-lede">
              Failing packages, most-downloaded first. Fixing one near the top helps the
              most projects.
            </p>
            <.failures_switch active={:failing} />
          </div>

          <div class="n-failing">
            <form id="top-failing-filters" phx-change="filter" class="n-failing__filters">
              <div class="n-failing__rank" role="radiogroup" aria-labelledby="top-failing-rank">
                <span id="top-failing-rank" class="n-lab">Rank by</span>
                <label class={["n-chip", @sort == :recent && "is-on"]}>
                  <input
                    type="radio"
                    name="sort"
                    value="recent"
                    checked={@sort == :recent}
                    class="n-chip__radio"
                  /> Recent downloads (90 days)
                </label>
                <label class={["n-chip", @sort == :all && "is-on"]}>
                  <input
                    type="radio"
                    name="sort"
                    value="all"
                    checked={@sort == :all}
                    class="n-chip__radio"
                  /> All-time downloads
                </label>
              </div>
              <label class="n-failing__target">
                <span class="n-lab">Target</span>
                <select name="system" class="n-select">
                  <option value="" selected={is_nil(@system)}>All targets</option>
                  <option :for={system <- @systems} value={system} selected={system == @system}>
                    {system}
                  </option>
                </select>
              </label>
              <a href="/api/failing" class="n-arrow n-failing__json">JSON</a>
            </form>

            <p :if={@system && @rows != []} id="system-filter-note" class="n-failing__note">
              Showing packages failing on {@system}. Counts and top failure cover every failing target of each package's latest run.
            </p>

            <p :if={@rows == []} class="n-card n-page__empty">
              No failing packages{if @system, do: " on #{@system}"}.
            </p>

            <div :if={@rows != []} class="n-table-wrap">
              <table id="top-failing-table" class="n-table n-failing__table">
                <thead>
                  <tr>
                    <th class="n-failing__num">#</th>
                    <th>Package</th>
                    <th class="n-failing__num">Recent downloads</th>
                    <th class="n-failing__num">All downloads</th>
                    <th>{if @system, do: "Failing targets (all)", else: "Failing targets"}</th>
                    <th>{if @system, do: "Top failure (all targets)", else: "Top failure"}</th>
                    <th>Version tested</th>
                    <th>Last run</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={{row, rank} <- Enum.with_index(@rows, 1)}>
                    <td class="n-failing__num n-failing__rankno">{rank}</td>
                    <td>
                      <a href={~p"/packages/#{row.name}"} class="n-failing__name">{row.name}</a>
                    </td>
                    <td class="n-failing__num">{count(row.downloads_recent)}</td>
                    <td class="n-failing__num n-table__dim">{count(row.downloads_all)}</td>
                    <td>
                      <.status_pill
                        status={row.status}
                        label={"#{row.failing_count}/#{row.total_targets}"}
                        role="img"
                        aria-label={failing_label(row)}
                      />
                    </td>
                    <td class="n-table__dim">{top_category(row.failing_targets)}</td>
                    <td class="n-table__mono">{row.version_tested || "-"}</td>
                    <td class="n-failing__date">{date(row.last_run_at)}</td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>
        </div>
      </div>
    </Layouts.site>
    """
  end

  # What the failing-targets pill says in words: its glyph and "3/9" alone
  # do not. An `:error` row has at least one target our build could not
  # judge among the failing ones.
  defp failing_label(%{status: :error} = row),
    do: "#{row.failing_count} of #{row.total_targets} targets fail or error"

  defp failing_label(row), do: "#{row.failing_count} of #{row.total_targets} targets fail"

  defp count(nil), do: "-"
  defp count(n) when is_integer(n), do: PrecompiledHomeHTML.delimit(n)

  # The category most of the failing targets share; ties go to the one that
  # sorts first, so the column is stable between renders.
  defp top_category(targets) do
    targets
    |> Enum.map(& &1.failure_category)
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {category, n} -> {-n, category} end)
    |> case do
      [{category, _n} | _] -> category
      [] -> "-"
    end
  end

  defp date(%DateTime{} = datetime), do: Calendar.strftime(datetime, "%Y-%m-%d")
  defp date(_datetime), do: "-"
end
