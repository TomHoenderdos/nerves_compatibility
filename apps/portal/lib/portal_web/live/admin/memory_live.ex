defmodule PortalWeb.Admin.MemoryLive do
  @moduledoc """
  Admin Memory tab: per package and kind, how much memory its worker
  containers used over the last 30 days and how often the OOM killer ended
  one (`Portal.Catalog.RunMemoryStats`), with the warm runs as one line.

  Read-only. `?kind=` and `?sort=` select the view, so a link to it is
  shareable; an unknown value falls back to the default.
  """
  use PortalWeb, :live_view

  import PortalWeb.AdminComponents
  import PortalWeb.AdminKit

  alias Portal.Catalog.RunMemoryStats
  alias PortalWeb.MemoryFormat

  @kinds %{"all" => :all, "firmware" => :firmware, "toolchain" => :toolchain}
  @sorts Map.new(RunMemoryStats.sorts(), &{Atom.to_string(&1), &1})

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: "Admin", page_description: "Administration.")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    kind = Map.get(@kinds, params["kind"], :all)
    sort = Map.get(@sorts, params["sort"], :peak)

    {:noreply,
     assign(socket,
       kind: kind,
       sort: sort,
       rows: RunMemoryStats.per_package(kind: kind, sort: sort),
       warm: RunMemoryStats.warm_summary()
     )}
  end

  defp view_path(kind, sort), do: ~p"/admin/memory?#{[kind: kind, sort: sort]}"

  @kind_options [{:all, "All"}, {:firmware, "Firmware"}, {:toolchain, "Toolchain"}]
  @sort_options [{:peak, "Max peak"}, {:oom, "OOM kills"}, {:runs, "Runs"}, {:name, "Package"}]

  # `PortalWeb.AdminKit.seg/1` in patch mode, with an id per option
  # (`memory-kind-<kind>`, `memory-sort-<sort>`), which the kit's options
  # do not take.
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true
  attr :current, :atom, required: true
  attr :path, :any, required: true, doc: "option -> patch path"

  defp memory_seg(assigns) do
    ~H"""
    <div class="n-mem__filter">
      <span class="n-lab" id={"#{@id}-label"}>{@label}</span>
      <div class="n-seg" role="group" aria-labelledby={"#{@id}-label"}>
        <.link
          :for={{value, text} <- @options}
          id={"#{@id}-#{value}"}
          patch={@path.(value)}
          class={["n-seg__opt", value == @current && "is-on"]}
          aria-current={if value == @current, do: "true"}
        >
          {text}
        </.link>
      </div>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, kind_options: @kind_options, sort_options: @sort_options)

    ~H"""
    <.admin_layout flash={@flash} current_user={@current_user} section={:memory} title="Memory">
      <:subtitle>Peak memory and OOM kills of the worker containers, last 30 days.</:subtitle>

      <div class="n-mem__filters">
        <.memory_seg
          id="memory-kind"
          label="Kind"
          options={@kind_options}
          current={@kind}
          path={&view_path(&1, @sort)}
        />
        <.memory_seg
          id="memory-sort"
          label="Sort"
          options={@sort_options}
          current={@sort}
          path={&view_path(@kind, &1)}
        />
      </div>

      <.panel id="admin-memory" title="Packages" body={false}>
        <:aside><span class="n-lab">30 days</span></:aside>
        <div class="n-tblbox">
          <table id="memory" class="n-lt">
            <thead>
              <tr>
                <th>Package</th>
                <th>Kind</th>
                <th class="n-lt__num">Runs</th>
                <th class="n-lt__num">OOM kills</th>
                <th class="n-lt__num">Last peak</th>
                <th class="n-lt__num">p90 peak</th>
                <th class="n-lt__num">Max peak</th>
                <th class="n-lt__num">Last limit</th>
                <th>Last run</th>
              </tr>
            </thead>
            <tbody id="memory-rows">
              <tr :if={@rows == []}>
                <td colspan="9" class="n-lt__empty">No container runs in the last 30 days.</td>
              </tr>
              <tr :for={row <- @rows} id={"memory-#{row.package}-#{row.kind}"}>
                <td>
                  <.link navigate={~p"/packages/#{row.package}"} class="n-lt__pkg">
                    {row.package}
                  </.link>
                </td>
                <td><span class="n-tag">{row.kind}</span></td>
                <td class="n-lt__num">{row.runs}</td>
                <td class="n-lt__num">
                  <span class={["n-pill", oom_pill(row.oom_kills)]}>{row.oom_kills}</span>
                </td>
                <td class="n-lt__num">{MemoryFormat.size(row.last_peak_used_bytes)}</td>
                <td class="n-lt__num">{MemoryFormat.size(row.p90_peak_used_bytes)}</td>
                <td class="n-lt__num">{MemoryFormat.size(row.max_peak_used_bytes)}</td>
                <td class="n-lt__num">{MemoryFormat.size(row.last_limit_bytes)}</td>
                <td>{format_datetime(row.last_finished_at)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <div class="n-mem__notes">
        <p id="memory-warm" class="n-panel__hint">
          warm runs: {@warm.runs}, max peak {MemoryFormat.size(@warm.max_peak_used_bytes)}
        </p>
        <p class="n-panel__hint">
          "Peak used" is the guest's used memory, sampled every 5 s from inside the container;
          OOM-killed runs show the limit they died at.
        </p>
      </div>
    </.admin_layout>
    """
  end

  defp oom_pill(0), do: "n-pill--skipped"
  defp oom_pill(_kills), do: "n-pill--fail"
end
