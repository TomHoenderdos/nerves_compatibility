defmodule PortalWeb.Admin.BuildersLive do
  @moduledoc """
  Admin Builders tab: the remote routing policy, enrolment tokens, the
  enrolled builders with their publishing switch and revoke, the queues a
  node paused by itself (`Portal.Builder.AutoPause`), and the recent
  remote leases with, for the failed ones, a requeue to the remote queue and
  a "Requeue locally" that builds the package on this host instead.

  The page follows the builders live: `Portal.Builders.Leases` and
  `Portal.Admin` announce changes on `Portal.AdminEvents`' `:builders` topic
  and the page refetches, at most once per throttle window.

  Each click re-runs the admin policy against a freshly loaded user, as
  `PortalWeb.Admin.QueueLive` does: an admin demoted or stripped of their
  passkey while the page is open is refused on the next click.
  """
  use PortalWeb, :live_view

  import PortalWeb.AdminComponents
  import PortalWeb.AdminKit
  import PortalWeb.Admin.LiveAuth, except: [as_admin: 2]

  alias Portal.Builders
  alias Portal.Builders.{Images, Leases, Routing}
  alias PortalWeb.AdminMessages

  @recent_leases 50

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket), do: Portal.AdminEvents.subscribe(:builders)

    {:ok,
     socket
     |> assign(
       page_title: "Admin",
       page_description: "Administration.",
       user_id: session["user_id"],
       login_method: session["login_method"],
       session_started_at: session["session_started_at"],
       token: nil,
       token_form: to_form(%{"name" => ""})
     )
     |> assign_remote_form()
     |> load()}
  end

  # The form is set from the stored settings on mount and after a save only,
  # so a refresh from another admin's change does not wipe what is typed.
  defp assign_remote_form(socket) do
    settings = Portal.Settings.get()

    assign(socket,
      remote_form:
        to_form(
          %{
            "remote_mode" => Atom.to_string(settings.remote_mode),
            "remote_backlog_threshold" => Integer.to_string(settings.remote_backlog_threshold)
          },
          as: :remote
        )
    )
  end

  defp load(socket) do
    builders = Builders.list_builders()

    # Revoked builders too: `Portal.Builders.revoke/1` commits the status
    # before revoking the runs, so one that failed partway is revoked with
    # runs still open, and gets its button back to finish the job.
    previews = Map.new(builders, &{&1.id, Builders.revoke_preview(&1)})

    assign(socket,
      builders: builders,
      builder_names: Map.new(builders, &{&1.id, &1.name}),
      previews: previews,
      runs: Builders.runs_count(),
      throughput: Builders.throughput_24h(),
      leases: Leases.recent(@recent_leases),
      counts: Leases.counts(),
      settings: Portal.Settings.get(),
      remote: %{
        enabled?: Routing.remote_enabled?(),
        backlog: Routing.local_backlog(),
        image: Images.worker_image()
      },
      listener: PortalWeb.BuilderEndpoint.Starter.status(),
      auto_paused: Portal.Builder.AutoPause.cluster(),
      now: DateTime.utc_now()
    )
  end

  @impl true
  def handle_event("new_token", params, socket) do
    as_admin(socket, fn socket, user ->
      name = string_param(params, "name")

      case Portal.Admin.create_builder_token(name, user) do
        {:ok, %{token: token, record: record}} ->
          socket
          |> assign(
            token: %{name: record.name, value: token},
            token_form: to_form(%{"name" => ""})
          )
          |> done(:info, "Enrolment token for #{record.name} minted. It is valid for 24 hours.")

        {:error, reason} ->
          socket
          |> assign(token_form: to_form(%{"name" => name}))
          |> done(:error, error_message(reason))
      end
    end)
  end

  # The button carries the state it offers to switch to, which is what the
  # admin saw: a second click on a stale page repeats the same intent rather
  # than flipping it back.
  def handle_event("toggle_publishing", params, socket) do
    as_admin(socket, fn socket, user ->
      publishing = params["publishing"] == "true"

      case Portal.Admin.set_builder_publishing(string_param(params, "id"), publishing, user) do
        {:ok, builder} -> done(socket, :info, publishing_message(builder))
        {:error, reason} -> done(socket, :error, error_message(reason))
      end
    end)
  end

  def handle_event("revoke", params, socket) do
    as_admin(socket, fn socket, user ->
      case Portal.Admin.revoke_builder(string_param(params, "id"), user) do
        {:ok, %{builder: builder, runs_revoked: runs, packages: packages}} ->
          done(
            socket,
            :info,
            "Revoked #{builder.name}: #{runs} runs revoked, " <>
              "#{length(packages)} packages queued for a local rebuild."
          )

        {:error, reason} ->
          done(socket, :error, error_message(reason))
      end
    end)
  end

  def handle_event("requeue", params, socket) do
    as_admin(socket, fn socket, _user ->
      case Portal.Admin.requeue_lease(string_param(params, "id")) do
        {:ok, lease} -> done(socket, :info, "Requeued #{lease.package} #{lease.version}.")
        {:error, reason} -> done(socket, :error, error_message(reason))
      end
    end)
  end

  def handle_event("requeue_local", params, socket) do
    as_admin(socket, fn socket, user ->
      case Portal.Admin.requeue_lease_locally(string_param(params, "id"), user) do
        {:ok, job} ->
          done(
            socket,
            :info,
            "Queued a local build of #{job.args["package"]} #{job.args["version"]}."
          )

        {:error, reason} ->
          done(socket, :error, error_message(reason))
      end
    end)
  end

  def handle_event("save_remote", params, socket) do
    as_admin(socket, fn socket, _user ->
      remote = if is_map(params["remote"]), do: params["remote"], else: %{}

      case Portal.Admin.update_remote_settings(remote) do
        {:ok, _setting} ->
          socket |> assign_remote_form() |> done(:info, "Remote routing saved.")

        {:error, reason} ->
          socket
          |> assign(remote_form: to_form(remote, as: :remote))
          |> done(:error, error_message(reason))
      end
    end)
  end

  @impl true
  def handle_info({:admin_changed, :builders}, socket) do
    case Portal.AdminEvents.throttle(socket, :builders) do
      {:refresh, socket} -> {:noreply, load(socket)}
      {:skip, socket} -> {:noreply, socket}
    end
  end

  def handle_info({:admin_refresh, :builders}, socket), do: {:noreply, load(socket)}

  defp as_admin(socket, fun) do
    PortalWeb.Admin.LiveAuth.as_admin(socket, fn socket, user ->
      # A token is shown for the action that minted it only.
      fun.(assign(socket, :token, nil), user)
    end)
  end

  defp done(socket, kind, message) do
    {:noreply, socket |> put_flash(kind, message) |> load()}
  end

  # `:not_found` reads "Request was not found." on the queue page; here the
  # id is a builder's or a lease's.
  defp error_message(:not_found), do: "That builder or lease no longer exists."
  defp error_message(reason), do: AdminMessages.error(reason)

  defp revoke_confirm(builder, %{runs: runs, packages: packages}),
    do:
      "Revoke #{builder.name}? #{runs} runs will be revoked and " <>
        "#{length(packages)} packages rebuilt locally."

  defp mib(bytes), do: Float.round(bytes / 1_048_576, 1)

  # A builder whose architecture the deployed worker image has no platform
  # digest for claims nothing (`PortalWeb.Builder.JobController.claim/2`).
  defp no_image_for?(nil, _arch), do: false
  defp no_image_for?(_image, nil), do: false
  defp no_image_for?(image, arch), do: is_nil(Images.platform_digest(image, arch))

  defp age(nil, _now), do: "-"

  defp age(%DateTime{} = at, now) do
    seconds = max(DateTime.diff(now, at, :second), 0)

    cond do
      seconds < 60 -> "#{seconds}s ago"
      seconds < 3600 -> "#{div(seconds, 60)}m ago"
      seconds < 86_400 -> "#{div(seconds, 3600)}h ago"
      true -> "#{div(seconds, 86_400)}d ago"
    end
  end

  defp lease_pill(:queued), do: "n-pill--skipped"
  defp lease_pill(:leased), do: "n-pill--info"
  defp lease_pill(:uploading), do: "n-pill--info"
  defp lease_pill(:done), do: "n-pill--pass"
  defp lease_pill(:failed), do: "n-pill--fail"

  # "ok" is the only status that lets a builder claim work
  # (`Portal.Builders.Routing`); no report yet reads as unknown.
  defp egress_pill("ok"), do: "n-pill--pass"
  defp egress_pill(nil), do: "n-pill--unknown"
  defp egress_pill(_status), do: "n-pill--warn"

  @impl true
  def render(assigns) do
    ~H"""
    <.admin_layout flash={@flash} current_user={@current_user} section={:builders} title="Builders">
      <:subtitle>Remote builders, their enrolment and the jobs leased to them.</:subtitle>

      <div class="n-bld-pair n-bld-pair--top">
        <.panel id="remote-settings" title="Remote routing">
          <:aside>
            <span class="n-lab">Remote builds now</span>
            <span
              id="remote-enabled"
              class={["n-pill", if(@remote.enabled?, do: "n-pill--info", else: "n-pill--skipped")]}
            >
              {if @remote.enabled?, do: "On", else: "Off"}
            </span>
          </:aside>

          <.form
            for={@remote_form}
            id="remote-settings-form"
            phx-submit="save_remote"
            class="n-adm__form"
          >
            <div class="n-adm__field">
              <span id="remote-mode-label" class="n-lab">Mode</span>
              <div class="n-seg n-bld-seg" role="radiogroup" aria-labelledby="remote-mode-label">
                <label
                  :for={{label, value} <- remote_modes()}
                  for={"#{@remote_form[:remote_mode].id}_#{value}"}
                  class="n-seg__opt"
                >
                  <input
                    type="radio"
                    id={"#{@remote_form[:remote_mode].id}_#{value}"}
                    name={@remote_form[:remote_mode].name}
                    value={value}
                    checked={to_string(@remote_form[:remote_mode].value) == value}
                  />
                  {label}
                </label>
              </div>
            </div>
            <label class="n-adm__field" for={@remote_form[:remote_backlog_threshold].id}>
              <span class="n-lab">Backlog threshold</span>
              <input
                type="number"
                min="0"
                id={@remote_form[:remote_backlog_threshold].id}
                name={@remote_form[:remote_backlog_threshold].name}
                value={@remote_form[:remote_backlog_threshold].value}
                class="n-input n-bld-threshold"
              />
            </label>
            <button id="save-remote" type="submit" class="n-btn">Save</button>
          </.form>

          <dl class="n-bld-facts">
            <div>
              <dt class="n-lab">Local backlog</dt>
              <dd id="local-backlog">
                {@remote.backlog} jobs (threshold {@settings.remote_backlog_threshold})
              </dd>
            </div>
            <div>
              <dt class="n-lab">Builder port (this node)</dt>
              <dd id="builder-listener">
                <%= case @listener do %>
                  <% :bound -> %>
                    Listening
                  <% :off -> %>
                    Off on this node
                  <% {:waiting, since} -> %>
                    <span class="n-pill n-pill--warn">
                      Waiting for the port since {Calendar.strftime(since, "%H:%M:%S")} UTC
                    </span>
                <% end %>
              </dd>
            </div>
            <div class="n-bld-facts__wide">
              <dt class="n-lab">Worker image</dt>
              <dd id="worker-image">
                <%= if @remote.image do %>
                  <span class="n-bld-digest">{@remote.image.name}</span>
                  <span
                    :for={{arch, digest} <- Enum.sort(@remote.image.platforms)}
                    class="n-bld-digest"
                  >
                    {arch}: {digest}
                  </span>
                <% else %>
                  <span class="n-pill n-pill--warn">Unknown; remote builds stay off.</span>
                <% end %>
              </dd>
            </div>
          </dl>
        </.panel>

        <.panel id="new-token" title="New enrolment token">
          <.form for={@token_form} id="new-token-form" phx-submit="new_token" class="n-adm__form">
            <label class="n-adm__field n-bld-name" for={@token_form[:name].id}>
              <span class="n-lab">Builder name</span>
              <input
                type="text"
                id={@token_form[:name].id}
                name={@token_form[:name].name}
                value={@token_form[:name].value}
                autocomplete="off"
                spellcheck="false"
                placeholder="build-box-1"
                class="n-input"
              />
            </label>
            <button id="mint-token" type="submit" class="n-btn n-btn--ghost">
              Mint token
            </button>
          </.form>
          <p class="n-panel__hint">
            A one-time token a new machine enrols with, valid for 24 hours.
          </p>
        </.panel>
      </div>

      <.panel :if={@token} id="enrolment-token-box" label="Enrolment token" strong>
        <p>
          Enrolment token for <b>{@token.name}</b>. Copy it now; it is not stored.
        </p>
        <code id="enrolment-token" class="n-bld-token" phx-no-format>{@token.value}</code>
      </.panel>

      <.panel id="admin-builders" title="Builders" body={false}>
        <div class="n-tblbox">
          <table id="builders" class="n-lt">
            <thead>
              <tr>
                <th>Name</th>
                <th>Status</th>
                <th class="n-lt__num">Slots</th>
                <th>Last seen</th>
                <th>Agent</th>
                <th>Arch</th>
                <th>Egress</th>
                <th>Publishing</th>
                <th>Cert expires</th>
                <th class="n-lt__num">Runs</th>
                <th>Last 24 h</th>
                <th></th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@builders == []}>
                <td colspan="12" class="n-lt__empty">No builders are enrolled.</td>
              </tr>
              <tr :for={b <- @builders} id={"builder-#{b.id}"}>
                <td class="n-lt__pkg">{b.name}</td>
                <td>
                  <span class={[
                    "n-pill",
                    if(b.status == :revoked, do: "n-pill--fail", else: "n-pill--pass")
                  ]}>
                    {b.status}
                  </span>
                </td>
                <td class="n-lt__num n-lt__mono">{b.slots}</td>
                <td>{age(b.last_seen_at, @now)}</td>
                <td class="n-lt__mono">{b.last_version || "-"}</td>
                <td id={"builder-arch-#{b.id}"} class="n-lt__mono">
                  {b.arch || "-"}
                  <span :if={no_image_for?(@remote.image, b.arch)} class="n-pill n-pill--warn">
                    (no image)
                  </span>
                </td>
                <td>
                  <span class={["n-pill", egress_pill(b.egress_status)]}>
                    {b.egress_status || "unknown"}
                  </span>
                </td>
                <td>
                  <.switch
                    id={"toggle-publishing-#{b.id}"}
                    checked={b.publishing}
                    label={"Publish files from #{b.name}"}
                    phx-click="toggle_publishing"
                    phx-value-id={b.id}
                    phx-value-publishing={to_string(!b.publishing)}
                    disabled={b.status == :revoked}
                  />
                </td>
                <td>{format_datetime(b.cert_expires_at)}</td>
                <td class="n-lt__num n-lt__mono">{Map.get(@runs, b.id, 0)}</td>
                <td id={"throughput-#{b.id}"}>{throughput_line(Map.get(@throughput, b.id))}</td>
                <td class="n-lt__num">
                  <button
                    :if={b.status != :revoked or @previews[b.id].runs > 0}
                    id={"revoke-#{b.id}"}
                    type="button"
                    phx-click="revoke"
                    phx-value-id={b.id}
                    data-confirm={revoke_confirm(b, Map.fetch!(@previews, b.id))}
                    class="n-btn n-btn--xs n-btn--danger"
                  >
                    {if b.status == :revoked, do: "Finish revoke", else: "Revoke"}
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.panel>

      <div class="n-bld-pair n-bld-pair--bottom">
        <.panel id="auto-paused" title="Auto-paused queues" body={false}>
          <div class="n-panel__body">
            <p class="n-panel__hint">
              Queues a node took itself off because a host check failed. Each resumes on its own once the check passes; a queue an operator or a deploy paused is not listed.
            </p>
            <p :if={@auto_paused == []} class="n-panel__hint">
              No node has paused a build queue by itself.
            </p>
          </div>
          <div :if={@auto_paused != []} class="n-tblbox">
            <table class="n-lt">
              <thead>
                <tr>
                  <th>Node</th>
                  <th>Queue</th>
                  <th>Reason</th>
                  <th>Since</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={p <- @auto_paused}>
                  <td class="n-lt__mono">{p.node}</td>
                  <td class="n-lt__mono">{p.queue}</td>
                  <td class="n-lt__wrap">{p.reason}</td>
                  <td>{age(p.since, @now)}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </.panel>

        <.panel id="admin-leases" title="Recent leases" body={false}>
          <:aside>
            <span id="lease-counts" class="n-lab">
              {@counts.queued} queued, {@counts.leased} leased, {@counts.uploading} uploading, {@counts.done} done, {@counts.failed} failed.
            </span>
          </:aside>
          <div class="n-tblbox">
            <table id="leases" class="n-lt">
              <thead>
                <tr>
                  <th>Package</th>
                  <th>State</th>
                  <th>Phase</th>
                  <th>Builder</th>
                  <th class="n-lt__num">Attempt</th>
                  <th class="n-lt__num">Uploaded</th>
                  <th>Heartbeat</th>
                  <th>Log</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :if={@leases == []}>
                  <td colspan="9" class="n-lt__empty">No remote leases yet.</td>
                </tr>
                <tr :for={l <- @leases} id={"lease-#{l.id}"}>
                  <td>
                    <span class="n-lt__pkg">{l.package}</span>
                    <span class="n-lt__mono n-bld-version">{l.version}</span>
                  </td>
                  <td>
                    <span class={["n-pill", lease_pill(l.state)]}>{l.state}</span>
                  </td>
                  <td class="n-lt__mono">{l.phase || "-"}</td>
                  <td class="n-lt__mono">{Map.get(@builder_names, l.builder_id, "-")}</td>
                  <td class="n-lt__num n-lt__mono">{l.attempt}/{l.max_attempts}</td>
                  <td class="n-lt__num n-lt__mono">{mib(l.bytes_uploaded)} MiB</td>
                  <td>{age(l.heartbeat_at, @now)}</td>
                  <td class="n-lt__wrap">
                    <details :if={l.log_tail || l.error} id={"lease-log-#{l.id}"} class="n-bld-log">
                      <summary>{l.error || "log"}</summary>
                      <pre :if={l.log_tail}>{l.log_tail}</pre>
                    </details>
                  </td>
                  <td class="n-lt__num">
                    <div
                      :if={l.state in [:failed, :queued] and l.error != Leases.requeued_locally()}
                      class="n-bld-actions"
                    >
                      <button
                        :if={l.state == :failed and l.error != "non-Hex dep"}
                        id={"requeue-#{l.id}"}
                        type="button"
                        phx-click="requeue"
                        phx-value-id={l.id}
                        class="n-btn n-btn--xs n-btn--ghost"
                      >
                        Requeue
                      </button>
                      <button
                        id={"requeue-local-#{l.id}"}
                        type="button"
                        phx-click="requeue_local"
                        phx-value-id={l.id}
                        class="n-btn n-btn--xs n-btn--ghost"
                      >
                        Requeue locally
                      </button>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </.panel>
      </div>
    </.admin_layout>
    """
  end

  # The options the routing form offers, in the order the select had them.
  defp remote_modes, do: [{"Auto (above the backlog)", "auto"}, {"On", "on"}, {"Off", "off"}]

  defp throughput_line(nil), do: "-"
  defp throughput_line(%{done: done, failed: failed}), do: "#{done} done, #{failed} failed"

  defp publishing_message(builder) do
    verb = if builder.publishing, do: "now publishes", else: "no longer publishes"
    "#{builder.name} #{verb} its files."
  end
end
