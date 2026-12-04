defmodule PortalWeb.Admin.QueueLive do
  @moduledoc """
  Admin Queue tab: queue a package by hand, review anonymous submissions and
  reorder the build queue, each list a Cinder table with bulk actions.

  The page follows the queue live: `Portal.ScanRequests` announces every new
  request and status change on `Portal.AdminEvents`' `:queue` topic, and both
  tables refetch through their own queries, at most once per throttle
  window, so a bulk rebuild that touches thousands of rows costs two
  refreshes, not thousands.

  Each click and each bulk action re-runs the admin policy against a freshly
  loaded user, as the controller actions this replaces did on every request:
  an admin demoted or stripped of their passkey while the page is open is
  refused on the next click, not when the socket happens to reconnect.

  A bulk action's per-row work (`Portal.Admin.bulk_approve/2` and friends,
  each a hex.pm lookup per selected row) runs under `Portal.TaskSupervisor`,
  off this process, so a slow or down hex.pm freezes neither this admin's
  tab nor anyone else's: `as_admin_bulk/4` re-checks the admin, starts the
  task and returns at once, which Cinder reports through `on_success` as a
  "working" flash; the task reports the finished summary itself, straight to
  this process, once it is done.
  """
  use PortalWeb, :live_view

  import PortalWeb.AdminComponents
  import PortalWeb.AdminKit
  import PortalWeb.Admin.LiveAuth, except: [as_admin_bulk: 4]

  require Ash.Query
  require Logger

  alias Portal.ScanRequests.ScanRequest
  alias PortalWeb.AdminMessages
  alias PortalWeb.Admin.LiveAuth

  @tables ["approvals", "queue"]

  # What the rows show, and no more: `error_log` alone can be 16 KB a row.
  @row_fields [:id, :package_name, :source, :status, :subject, :inserted_at]

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket), do: Portal.AdminEvents.subscribe(:queue)

    user_id = session["user_id"]
    login_method = session["login_method"]
    started_at = session["session_started_at"]

    # Oldest first, as the controller page listed both. Cinder takes the
    # query's sort as the table's default and drops it once a header sort is
    # chosen.
    oldest_first =
      ScanRequest
      |> Ash.Query.select(@row_fields)
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)

    {:ok,
     assign(socket,
       page_title: "Admin",
       page_description: "Administration.",
       user_id: user_id,
       login_method: login_method,
       session_started_at: started_at,
       queue_form: to_form(%{"package_name" => "", "force" => "false"}),
       approvals_query:
         Ash.Query.filter(oldest_first, source == :anonymous_manual and status == :pending),
       queue_query: Ash.Query.filter(oldest_first, status in [:accepted, :queued]),
       # Built once, here: each closes over the session the page was opened
       # with, so it can re-check the admin when the bulk bar calls it.
       bulk: %{
         approve: as_admin_bulk(&Portal.Admin.bulk_approve/2, user_id, login_method, started_at),
         reject: as_admin_bulk(&Portal.Admin.bulk_reject/2, user_id, login_method, started_at),
         move_up: as_admin_bulk(&Portal.Admin.bulk_move_up/2, user_id, login_method, started_at),
         move_down:
           as_admin_bulk(&Portal.Admin.bulk_move_down/2, user_id, login_method, started_at)
       }
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    {:noreply, Cinder.UrlSync.handle_params(sane_page(params), uri, socket)}
  end

  @impl true
  def handle_event("approve", params, socket) do
    as_admin(socket, fn socket, user ->
      case Portal.ScanRequests.approve_anonymous_request(string_param(params, "id"), user) do
        {:ok, request} ->
          done(socket, :info, "Approved anonymous request for #{request.package_name}.")

        {:error, reason} ->
          done(socket, :error, AdminMessages.error(reason))
      end
    end)
  end

  def handle_event("reject", params, socket) do
    as_admin(socket, fn socket, user ->
      case Portal.ScanRequests.reject_anonymous_request(string_param(params, "id"), user) do
        {:ok, request} ->
          done(socket, :info, "Rejected anonymous request for #{request.package_name}.")

        {:error, reason} ->
          done(socket, :error, AdminMessages.error(reason))
      end
    end)
  end

  def handle_event("reprioritise", params, socket) do
    as_admin(socket, fn socket, _user ->
      direction = if params["direction"] == "down", do: :down, else: :up

      case Portal.Admin.reprioritise(string_param(params, "id"), direction) do
        {:ok, priority} ->
          done(socket, :info, "Moved to priority #{priority}. Lower runs sooner.")

        {:error, reason} ->
          done(socket, :error, AdminMessages.error(reason))
      end
    end)
  end

  def handle_event("queue_package", params, socket) do
    as_admin(socket, fn socket, user ->
      force = params["force"] in ["true", "on", "1"]

      case Portal.Admin.queue_package(string_param(params, "package_name"), user, force: force) do
        {:ok, request} -> done(socket, :info, queued_message(request, force))
        {:error, reason} -> done(socket, :error, AdminMessages.error(reason))
      end
    end)
  end

  @impl true
  def handle_info({:admin_changed, :queue}, socket) do
    case Portal.AdminEvents.throttle(socket, :queue) do
      {:refresh, socket} -> {:noreply, Cinder.refresh_tables(socket, @tables)}
      {:skip, socket} -> {:noreply, socket}
    end
  end

  def handle_info({:admin_refresh, :queue}, socket),
    do: {:noreply, Cinder.refresh_tables(socket, @tables)}

  # Cinder's `on_success` fires the instant `as_admin_bulk/4` starts the
  # task, not when the task finishes -- see its moduledoc. `count` is what
  # Cinder itself counted off the selection, before the function ran.
  def handle_info({:bulk_done, %{count: count, result: :working}}, socket),
    do: {:noreply, put_flash(socket, :info, "Working on #{pluralize(count, "request")}…")}

  # The real summary, sent straight to this process by the task once it
  # finishes -- same texts a synchronous bulk action gave before the work
  # moved off this process (see `bulk_message/2`).
  def handle_info({:bulk_async_result, {:ok, %{ok: ok, failed: failed}}}, socket) do
    {kind, message} = bulk_message(ok, failed)
    {:noreply, socket |> put_flash(kind, message) |> Cinder.refresh_tables(@tables)}
  end

  def handle_info({:bulk_async_result, {:error, reason}}, socket),
    do: {:noreply, put_flash(socket, :error, AdminMessages.error(reason))}

  def handle_info({:bulk_failed, %{reason: {:refused, refusal}}}, socket),
    do: refuse(socket, refusal)

  def handle_info({:bulk_failed, %{reason: reason}}, socket),
    do: {:noreply, put_flash(socket, :error, AdminMessages.error(reason))}

  # Only the queue table syncs its state to the URL (see the template), so
  # only it sends this.
  def handle_info({:table_state_change, _table_id, encoded_state}, socket),
    do: table_state_change(socket, encoded_state)

  defp bulk_message(ok, []), do: {:info, "#{ok} done."}

  defp bulk_message(ok, failed) do
    reasons =
      failed
      |> Enum.map(fn {_id, reason} -> AdminMessages.error(reason) end)
      |> Enum.uniq()
      |> Enum.join(" ")

    {:error, "#{ok} done, #{length(failed)} refused: #{reasons}"}
  end

  defp pluralize(1, word), do: "1 #{word}"
  defp pluralize(count, word), do: "#{count} #{word}s"

  defp queued_message(request, true), do: "Queued a forced rebuild of #{request.package_name}."
  defp queued_message(request, false), do: "Queued #{request.package_name}."

  # Cinder calls a bulk action as `fun.(query, opts)`, with the actor it was
  # rendered with. That actor is a snapshot from the mount, so the admin is
  # re-checked here, synchronously, before anything else happens: a refusal
  # comes back as `{:error, {:refused, refusal}}` and Cinder hands it to
  # `{:bulk_failed, _}`, which redirects the way a click would, having
  # started no work and changed nothing.
  #
  # Once the actor checks out, the freshly loaded user goes in its place and
  # `bulk_fun` -- `Portal.Admin.bulk_approve/2` and friends, each a per-row
  # hex.pm lookup -- runs under `Portal.TaskSupervisor` instead of inline
  # here: this function returns at once, so a slow or down hex.pm never
  # blocks the socket that is about to render the "working" flash. The task
  # reports its result straight to this process; `handle_info/2` above turns
  # both messages into the flash the admin sees.
  defp as_admin_bulk(bulk_fun, user_id, login_method, started_at) do
    LiveAuth.as_admin_bulk(
      fn query, opts -> start_bulk_task(bulk_fun, query, opts) end,
      user_id,
      login_method,
      started_at
    )
  end

  defp start_bulk_task(bulk_fun, query, opts) do
    live_view = self()

    {:ok, _pid} =
      Task.Supervisor.start_child(Portal.TaskSupervisor, fn ->
        send(live_view, {:bulk_async_result, run_bulk(bulk_fun, query, opts)})
      end)

    {:ok, :working}
  end

  # `bulk_fun` already rescues per row (`Portal.Admin.each_request/3`), but a
  # crash above that loop -- the read of the query itself, say -- must still
  # reach the page as a message rather than leave its "working" flash
  # standing forever with the task simply gone. `catch` covers an `exit` or
  # `throw` the same way: either would otherwise kill this task silently,
  # with nothing left to tell the page it is gone.
  defp run_bulk(bulk_fun, query, opts) do
    bulk_fun.(query, opts)
  rescue
    e ->
      log_bulk_failure(:error, e, __STACKTRACE__)
      {:error, Exception.message(e)}
  catch
    kind, reason ->
      log_bulk_failure(kind, reason, __STACKTRACE__)
      {:error, :error}
  end

  defp log_bulk_failure(kind, reason, stacktrace) do
    Logger.error("Bulk action crashed: " <> Exception.format(kind, reason, stacktrace))
  end

  defp done(socket, kind, message) do
    {:noreply, socket |> put_flash(kind, message) |> Cinder.refresh_tables(@tables)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.admin_layout flash={@flash} current_user={@current_user} section={:queue} title="Queue">
      <:subtitle>Queue a scan, review anonymous submissions and reorder accepted requests.</:subtitle>

      <.panel id="queue-new" title="Queue a scan">
        <:aside><span class="n-lab">Admin</span></:aside>
        <p class="n-panel__hint">
          Goes straight into the queue at the highest priority. No approval step.
        </p>

        <.form for={@queue_form} id="queue-package" phx-submit="queue_package" class="n-adm__form">
          <label class="n-adm__field n-queue__name" for={@queue_form[:package_name].id}>
            <span class="n-lab">Package name</span>
            <input
              type="text"
              id={@queue_form[:package_name].id}
              name={@queue_form[:package_name].name}
              value={@queue_form[:package_name].value}
              autocomplete="off"
              spellcheck="false"
              placeholder="nerves_system_rpi4"
              class="n-input"
            />
          </label>
          <button type="submit" class="n-btn">Queue scan</button>
          <label class="n-queue__force" for={@queue_form[:force].id}>
            <input type="hidden" name={@queue_form[:force].name} value="false" />
            <input
              type="checkbox"
              id={@queue_form[:force].id}
              name={@queue_form[:force].name}
              value="true"
              checked={Phoenix.HTML.Form.normalize_value("checkbox", @queue_form[:force].value)}
            />
            <span>
              Force a rebuild even if this version was already built. Costs a full firmware build.
            </span>
          </label>
        </.form>
      </.panel>

      <.panel id="queue-approvals" title="Anonymous approvals" body={false}>
        <:aside><span class="n-lab">Manual review</span></:aside>
        <div class="n-panel__body">
          <p class="n-panel__hint">These requests need a human check before queue promotion.</p>
        </div>

        <%!-- Cinder draws its bulk bar over the table; here it shows only
             while rows are selected (`site-admin.css`, queue block). --%>
        <div id="approvals-table" class="n-queue__approvals">
          <Cinder.collection
            id="approvals"
            query={@approvals_query}
            actor={@current_user}
            selectable
            page_size={25}
            empty_message="No anonymous requests are waiting for approval."
          >
            <:col :let={r} field="package_name" label="Package" filter sort class="n-lt__pkg">
              {r.package_name}
            </:col>
            <:col :let={r} field="subject" label="Requested by" class="n-lt__mono">
              {r.subject || "anonymous"}
            </:col>
            <:col :let={r} field="inserted_at" label="Submitted" sort>
              {format_datetime(r.inserted_at)}
            </:col>
            <:col :let={r} label="Action" class="n-lt__num">
              <div class="n-queue__actions">
                <button
                  id={"approve-#{r.id}"}
                  type="button"
                  phx-click="approve"
                  phx-value-id={r.id}
                  class="n-btn n-btn--xs"
                >
                  Approve
                </button>
                <button
                  id={"reject-#{r.id}"}
                  type="button"
                  phx-click="reject"
                  phx-value-id={r.id}
                  class="n-btn n-btn--xs n-btn--ghost"
                >
                  Reject
                </button>
              </div>
            </:col>
            <:bulk_action
              action={@bulk.approve}
              label="Approve ({count})"
              variant={:primary}
              on_success={:bulk_done}
              on_error={:bulk_failed}
            />
            <:bulk_action
              action={@bulk.reject}
              label="Reject ({count})"
              variant={:secondary}
              confirm="Reject {count} requests?"
              on_success={:bulk_done}
              on_error={:bulk_failed}
            />
          </Cinder.collection>
        </div>
      </.panel>

      <.panel id="queue-current" title="Current queue" body={false}>
        <:aside><span class="n-lab">Accepted</span></:aside>
        <div class="n-panel__body">
          <p class="n-panel__hint">
            Accepted portal requests are shown oldest first. Pending anonymous requests stay out of this list until approved.
            Only queued requests can be selected for a bulk move: an accepted one has no build job yet.
          </p>
        </div>

        <%!-- Only this table gets `url_state`: Cinder 0.17 has no per-table
             URL prefix, so two tables would share `page`, `sort` and the
             `package_name` filter. Its bulk bar sits under the table, "With
             selected" (`site-admin.css`, queue block). --%>
        <div id="queue-table" class="n-queue__current">
          <Cinder.collection
            id="queue"
            query={@queue_query}
            actor={@current_user}
            url_state={@url_state}
            selectable={&(&1.status == :queued)}
            page_size={50}
            query_opts={[load: [:queue_position]]}
            empty_message="No accepted portal requests are currently queued."
          >
            <:col :let={r} field="package_name" label="Package" filter sort class="n-lt__pkg">
              {r.package_name}
            </:col>
            <:col
              :let={r}
              field="source"
              label="Verification"
              filter={[type: :select, options: source_options()]}
            >
              <span class={["n-pill", verification_pill(r.source)]}>
                {verification_label(r.source)}
              </span>
            </:col>
            <:col
              :let={r}
              field="status"
              label="Status"
              filter={[type: :select, options: [{"Accepted", "accepted"}, {"Queued", "queued"}]]}
            >
              <span class={["n-pill", status_pill(r.status)]}>{request_status_label(r.status)}</span>
            </:col>
            <:col :let={r} field="subject" label="Subject" filter class="n-lt__mono">
              {r.subject || "-"}
            </:col>
            <:col :let={r} field="inserted_at" label="Submitted" sort>
              {format_datetime(r.inserted_at)}
            </:col>
            <:col :let={r} label="Queue position" class="n-lt__num">
              <div :if={r.queue_position} class="n-queue__actions">
                <span class="n-tag" title={r.queue_position.state}>
                  P{r.queue_position.priority}
                </span>
                <button
                  id={"move-up-#{r.id}"}
                  type="button"
                  phx-click="reprioritise"
                  phx-value-id={r.id}
                  phx-value-direction="up"
                  class="n-btn n-btn--xs n-btn--ghost"
                  disabled={not r.queue_position.adjustable? or r.queue_position.priority == 0}
                  title="Run sooner"
                >
                  &uarr;
                </button>
                <button
                  id={"move-down-#{r.id}"}
                  type="button"
                  phx-click="reprioritise"
                  phx-value-id={r.id}
                  phx-value-direction="down"
                  class="n-btn n-btn--xs n-btn--ghost"
                  disabled={not r.queue_position.adjustable? or r.queue_position.priority == 9}
                  title="Run later"
                >
                  &darr;
                </button>
              </div>
              <span :if={!r.queue_position} class="n-pill n-pill--info">building</span>
            </:col>
            <:bulk_action
              action={@bulk.move_up}
              label="Move up ({count})"
              variant={:secondary}
              on_success={:bulk_done}
              on_error={:bulk_failed}
            />
            <:bulk_action
              action={@bulk.move_down}
              label="Move down ({count})"
              variant={:secondary}
              on_success={:bulk_done}
              on_error={:bulk_failed}
            />
          </Cinder.collection>
        </div>
      </.panel>
    </.admin_layout>
    """
  end

  # Who the request was verified as: an owner, a repository or an admin is
  # checked; an anonymous request is not.
  defp verification_pill(source) when source in [:hex_owner, :github_repo, :admin_manual],
    do: "n-pill--pass"

  defp verification_pill(_source), do: "n-pill--warn"

  defp status_pill(:queued), do: "n-pill--skipped"
  defp status_pill(_status), do: "n-pill--unknown"

  defp source_options do
    ScanRequest
    |> Ash.Resource.Info.attribute(:source)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
    |> Enum.map(&{verification_label(&1), to_string(&1)})
  end
end
