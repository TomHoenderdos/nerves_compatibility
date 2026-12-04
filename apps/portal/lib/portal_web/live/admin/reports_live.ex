defmodule PortalWeb.Admin.ReportsLive do
  @moduledoc """
  Admin Reports tab: the miss and fail reports testers send with
  `mix precompiled.report`, and the top reason codes behind them
  (`Portal.Reports.Report`, `Portal.Reports.Line`, `Portal.Reports.Summary`;
  see `Portal.Reports.Payload` for what a report may carry).

  Read-only. Nothing here mutates, so no event re-checks the admin the way a
  write would on another tab -- the `on_mount` hooks already guard every
  connect and reconnect, and that is the whole check this page needs.
  `?report=` opens one report's lines; an id nobody has, or that is not a
  UUID, renders the list with nothing selected, the same as an unmatched
  filter on the Not precompiled tab.

  `contact` and `reporter_key` never reach this page: `@report_fields` and
  `@line_fields` name everything a query here is allowed to select, and
  nothing outside that list is shown.
  """
  use PortalWeb, :live_view

  import PortalWeb.AdminComponents
  import PortalWeb.AdminKit
  import PortalWeb.Admin.LiveAuth, only: [sane_page: 1, table_state_change: 2]

  require Ash.Query

  alias Portal.Reports.{Line, Report, Requeue, Summary}

  @report_fields [
    :id,
    :received_at,
    :client,
    :elixir,
    :otp,
    :os_family,
    :os_arch,
    :target,
    :system,
    :system_version,
    :seen_count,
    :hit_count,
    :miss_count,
    :fail_count
  ]

  @line_fields [
    :id,
    :package,
    :version,
    :status,
    :reason_code,
    :reason_args,
    :reason,
    :requeue,
    :inserted_at
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Admin",
       page_description: "Administration.",
       reports_query:
         Report
         |> Ash.Query.select(@report_fields)
         |> Ash.Query.sort(received_at: :desc)
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket = Cinder.UrlSync.handle_params(sane_page(params), uri, socket)
    selected = selected_report(params["report"])

    {:noreply,
     assign(socket,
       selected: selected,
       lines: if(selected, do: lines_of(selected.id), else: []),
       reason_summary: Summary.by_reason_code()
     )}
  end

  @impl true
  def handle_info({:table_state_change, _table_id, encoded_state}, socket),
    do: table_state_change(socket, encoded_state)

  defp selected_report(id) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        Report
        |> Ash.Query.select(@report_fields)
        |> Ash.Query.filter(id == ^uuid)
        |> Ash.read_one!(domain: Portal.Reports)

      :error ->
        nil
    end
  end

  defp selected_report(_id), do: nil

  defp lines_of(report_id) do
    Line
    |> Ash.Query.select(@line_fields)
    |> Ash.Query.filter(report_id == ^report_id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read!(domain: Portal.Reports)
  end

  # Only `codes/0` are ever decided; any other code stays nil forever, which
  # would otherwise read as a report still waiting.
  defp requeue_label(nil, reason_code) do
    if reason_code in Requeue.codes(), do: "pending", else: "not eligible"
  end

  defp requeue_label(value, _reason_code), do: value

  defp system_label(%{system: nil}), do: "-"
  defp system_label(%{system: system, system_version: version}), do: "#{system} #{version}"

  defp number(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.admin_layout flash={@flash} current_user={@current_user} section={:reports} title="Reports">
      <:subtitle>
        Miss and fail reports from testers running <code>mix precompiled.report</code>, with the reason codes behind them.
      </:subtitle>

      <.panel id="reports-reasons" title="Top reason codes" body={false}>
        <div class="n-panel__body">
          <p class="n-panel__hint">Last 30 days, most lines first.</p>
        </div>
        <div class="n-tblbox">
          <table class="n-lt">
            <thead>
              <tr>
                <th>Reason code</th>
                <th class="n-lt__num">Lines</th>
                <th class="n-lt__num">Reports</th>
                <th class="n-lt__num">Reporters</th>
                <th>First seen</th>
                <th>Last seen</th>
                <th class="n-lt__num">Queued</th>
                <th class="n-lt__num">Skipped</th>
                <th class="n-lt__num">Open</th>
              </tr>
            </thead>
            <tbody id="reason-rows">
              <tr :if={@reason_summary == []}>
                <td colspan="9" class="n-lt__empty">No reports in the last 30 days.</td>
              </tr>
              <tr :for={row <- @reason_summary} id={"reason-#{row.reason_code}"}>
                <td class="n-lt__mono">{row.reason_code}</td>
                <td class="n-lt__num">{number(row.count)}</td>
                <td class="n-lt__num">{number(row.reports)}</td>
                <td class="n-lt__num">{number(row.reporters)}</td>
                <td>{format_datetime(row.first_seen)}</td>
                <td>{format_datetime(row.last_seen)}</td>
                <td class="n-lt__num">{number(row.queued)}</td>
                <td class="n-lt__num">{number(row.skipped)}</td>
                <td class="n-lt__num">
                  <span class={["n-pill", if(row.open > 0, do: "n-pill--warn", else: "n-pill--pass")]}>
                    {number(row.open)}
                  </span>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <.panel id="reports-recent" title="Recent reports" body={false}>
        <div class="n-panel__body">
          <p class="n-panel__hint">Newest first. Open one to see its lines.</p>
        </div>
        <div id="reports-table">
          <Cinder.collection
            id="reports"
            query={@reports_query}
            actor={@current_user}
            url_state={@url_state}
            page_size={25}
            empty_message="No reports yet."
          >
            <:col :let={r} field="received_at" label="Received" sort>
              {format_datetime(r.received_at)}
            </:col>
            <:col :let={r} field="client" label="Client" filter sort class="n-lt__mono">
              {r.client}
            </:col>
            <:col :let={r} label="Elixir/OTP" class="n-lt__mono">{r.elixir}/{r.otp}</:col>
            <:col :let={r} field="target" label="Target" filter>
              <span class="n-tag">{r.target}</span>
            </:col>
            <:col :let={r} label="System">{system_label(r)}</:col>
            <:col :let={r} label="OS">{r.os_family}/{r.os_arch}</:col>
            <:col :let={r} field="hit_count" label="Hits" sort class="n-lt__num">
              {r.hit_count}
            </:col>
            <:col :let={r} field="miss_count" label="Misses" sort class="n-lt__num">
              {r.miss_count}
            </:col>
            <:col :let={r} field="fail_count" label="Fails" sort class="n-lt__num">
              {r.fail_count}
            </:col>
            <:col :let={r} label="">
              <.link id={"report-view-#{r.id}"} patch={~p"/admin/reports?report=#{r.id}"}>
                View
              </.link>
            </:col>
          </Cinder.collection>
        </div>
      </.panel>

      <.panel :if={@selected} id="report-detail" title="Report lines" body={false}>
        <:aside><.link patch={~p"/admin/reports"}>Close</.link></:aside>
        <div class="n-panel__body">
          <dl class="n-rpt__facts">
            <div>
              <dt class="n-lab">Received</dt>
              <dd>{format_datetime(@selected.received_at)}</dd>
            </div>
            <div>
              <dt class="n-lab">Client</dt>
              <dd class="n-rpt__mono">{@selected.client}</dd>
            </div>
            <div>
              <dt class="n-lab">Elixir/OTP</dt>
              <dd class="n-rpt__mono">{@selected.elixir}/{@selected.otp}</dd>
            </div>
            <div>
              <dt class="n-lab">OS</dt>
              <dd>{@selected.os_family}/{@selected.os_arch}</dd>
            </div>
            <div>
              <dt class="n-lab">Target</dt>
              <dd class="n-rpt__mono">{@selected.target}</dd>
            </div>
            <div>
              <dt class="n-lab">System</dt>
              <dd>{system_label(@selected)}</dd>
            </div>
            <div>
              <dt class="n-lab">Hit/miss/fail</dt>
              <dd>{@selected.hit_count}/{@selected.miss_count}/{@selected.fail_count}</dd>
            </div>
            <div>
              <dt class="n-lab">Seen</dt>
              <dd>{@selected.seen_count} time(s)</dd>
            </div>
          </dl>
        </div>

        <div class="n-tblbox">
          <table class="n-lt">
            <thead>
              <tr>
                <th>Package</th>
                <th>Version</th>
                <th>Status</th>
                <th>Reason code</th>
                <th>Reason</th>
                <th>Requeue</th>
              </tr>
            </thead>
            <tbody id="report-lines">
              <tr :if={@lines == []}>
                <td colspan="6" class="n-lt__empty">No miss or fail lines.</td>
              </tr>
              <tr :for={line <- @lines} id={"report-line-#{line.id}"}>
                <td class="n-lt__pkg">
                  <.link navigate={~p"/packages/#{line.package}"}>{line.package}</.link>
                </td>
                <td class="n-lt__mono">{line.version}</td>
                <td>
                  <span class={[
                    "n-pill",
                    if(line.status == :fail, do: "n-pill--fail", else: "n-pill--warn")
                  ]}>
                    {line.status}
                  </span>
                </td>
                <td class="n-lt__mono">{line.reason_code}</td>
                <td class="n-lt__wrap">
                  {line.reason || "-"}
                  <span :if={line.reason_args != []} class="n-rpt__args">
                    {Enum.join(line.reason_args, ", ")}
                  </span>
                </td>
                <td>{requeue_label(line.requeue, line.reason_code)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>
    </.admin_layout>
    """
  end
end
