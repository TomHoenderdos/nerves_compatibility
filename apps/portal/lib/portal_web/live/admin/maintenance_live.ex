defmodule PortalWeb.Admin.MaintenanceLive do
  @moduledoc """
  Admin Maintenance tab: the hex.pm update check, bulk rebuilds with their
  sweeps in a Cinder table, precompiled signing, the toolchain backlog and
  how much of the most downloaded packages the toolchain builds cover
  (`Portal.Catalog.Coverage`) and the two coverage metrics over every
  package (`Portal.Catalog.CoverageMetrics`), as the last
  `Portal.Workers.CoverageRefresh` stored them: the page and its buttons ask Hex nothing, and the refresh button
  only queues that job.

  The sweeps' counts follow along live from two `Portal.AdminEvents` topics.
  On `:sweeps`, `Portal.BulkRebuild` announces a sweep that starts or is
  cancelled, and `Portal.AdminEvents.SweepTelemetry` each sweep job attempt
  Oban records. On `:builders`, `Portal.Builders.Leases` announces each
  lease state change: a remote build's job completes once it has written its
  lease, so from then on `Portal.BulkRebuild.status/1` counts it by that
  lease alone. Both topics share one throttle window, so the table refetches
  at most once per window however the events mix, and a sweep of thousands
  of jobs costs two refreshes a second, not thousands.

  Each click and each bulk action re-runs the admin policy against a freshly
  loaded user, as the controller actions this replaces did on every request.

  Revoking a run, repairing file modes and the toolchain sweep stay plain
  forms posting to `PortalWeb.PageController`, which redirects back here.
  """
  use PortalWeb, :live_view

  import PortalWeb.AdminComponents
  import PortalWeb.AdminKit
  import PortalWeb.Admin.LiveAuth

  require Logger

  alias Portal.BulkRebuild
  alias Portal.Catalog.Coverage
  alias Portal.Catalog.CoverageMetrics
  alias Portal.Workers.CoverageRefresh
  alias PortalWeb.AdminMessages

  @tables ["sweeps"]

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket) do
      Portal.AdminEvents.subscribe(:sweeps)
      Portal.AdminEvents.subscribe(:builders)
    end

    user_id = session["user_id"]
    login_method = session["login_method"]
    started_at = session["session_started_at"]

    {:ok,
     socket
     |> assign(
       page_title: "Admin",
       page_description: "Administration.",
       user_id: user_id,
       login_method: login_method,
       session_started_at: started_at,
       bulk_targets: BulkRebuild.targets(),
       counts_version: 0,
       # Newest first, as `Portal.BulkRebuild.recent/1` listed them. Cinder
       # takes the query's sort as the table's default and drops it once a
       # header sort is chosen.
       sweeps_query: Ash.Query.sort(Portal.Catalog.BulkSweep, inserted_at: :desc, id: :desc),
       # Built once, here: it closes over the session the page was opened
       # with, so it can re-check the admin when the bulk bar calls it.
       bulk_cancel: as_admin_bulk(&BulkRebuild.bulk_cancel/2, user_id, login_method, started_at)
     )
     |> load_panels()}
  end

  # What the cards above and below the sweeps show. Read on mount and again
  # after the update check is queued, as the controller page read it on every
  # render.
  defp load_panels(socket) do
    assign(socket,
      update_check: Portal.Admin.update_check_status(),
      precompiled: %{
        key_loaded?: match?({:ok, _}, Portal.Precompiled.Keys.load_all()),
        batch: Portal.Precompiled.Batches.latest(),
        health: Portal.Precompiled.Health.status()
      },
      toolchains: toolchain_settings(),
      # The stored report: computing it asks Hex about every ranked
      # package, which a page load must not (`Portal.Workers.CoverageRefresh`).
      coverage: Coverage.latest(),
      coverage_metrics: CoverageMetrics.latest(),
      build_cache_l2: Portal.BuildCache.L2.status()
    )
    |> load_toolchain_counts()
  end

  # The per-toolchain counts are slow on a large catalog: the backlog count
  # runs the sweep's candidate query once per toolchain (tens of seconds in
  # production). The page renders without them and fills them in once the
  # LiveView is connected, so neither the HTTP render nor the socket mount
  # waits for them.
  defp load_toolchain_counts(socket) do
    if connected?(socket) do
      start_async(socket, :toolchain_counts, &toolchain_count_rows/0)
    else
      socket
    end
  end

  # The cheap part of the Toolchains card: the settings and the configured
  # worlds. `rows` stays `nil` until `toolchain_count_rows/0` answers.
  defp toolchain_settings do
    %{
      builder_version: Portal.Toolchains.builder_version(),
      worlds_enabled: Portal.Settings.get().world_variants_enabled,
      firmware_world_enabled: Portal.Settings.get().firmware_world_enabled,
      host_native_enabled: Portal.Settings.get().host_native_enabled,
      deterministic_enabled: Portal.Settings.get().deterministic_builds_enabled,
      foreign_priv_enabled: Portal.Settings.get().foreign_priv_enabled,
      relocated_enabled: Portal.Settings.get().relocated_enabled,
      relocate_builds_enabled: Portal.Settings.get().relocate_builds_enabled,
      rebuild_per_sweep: Portal.Settings.get().rebuild_per_sweep,
      worlds: Portal.Toolchains.worlds(),
      world_top_packages: Portal.Toolchains.world_top_packages(),
      rows: nil
    }
  end

  # In configured order, which a map of counts would lose.
  defp toolchain_count_rows do
    counts = Portal.Catalog.toolchain_counts()
    worlds = Portal.Catalog.toolchain_world_counts()

    for %{toolchain: toolchain} <- Portal.Toolchains.images() do
      counts
      |> Map.fetch!(toolchain)
      |> Map.merge(%{toolchain: toolchain, world: Map.fetch!(worlds, toolchain)})
    end
  end

  @impl true
  def handle_async(:toolchain_counts, {:ok, rows}, socket) do
    {:noreply, update(socket, :toolchains, &Map.put(&1, :rows, rows))}
  end

  def handle_async(:toolchain_counts, {:exit, reason}, socket) do
    Logger.warning("admin maintenance: toolchain counts failed: #{inspect(reason, limit: 5)}")
    {:noreply, update(socket, :toolchains, &Map.put(&1, :rows, :error))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    {:noreply, Cinder.UrlSync.handle_params(sane_page(params), uri, socket)}
  end

  # No redirect after these, unlike the controller actions they replace: a
  # LiveView event is not re-sent when the page reloads, so a refresh cannot
  # start a second sweep of forced builds.
  @impl true
  def handle_event("bulk_rebuild", params, socket) do
    as_admin(socket, fn socket, user ->
      bulk_rebuild(socket, BulkRebuild.opts_from_params(params, user.username))
    end)
  end

  def handle_event("cancel_sweep", params, socket) do
    as_admin(socket, fn socket, _user ->
      case Ecto.UUID.cast(string_param(params, "id")) do
        {:ok, sweep_id} ->
          {:ok, n} = BulkRebuild.cancel(sweep_id)
          done(socket, :info, "Cancelled #{n} waiting jobs.")

        :error ->
          done(socket, :error, "That sweep id is not valid.")
      end
    end)
  end

  def handle_event("refresh_coverage", _params, socket) do
    as_admin(socket, fn socket, _user ->
      case CoverageRefresh.enqueue() do
        {:ok, _job} ->
          done(socket, :info, "Coverage refresh queued. Reload the page once it has run.")

        {:error, reason} ->
          done(socket, :error, AdminMessages.error(reason))
      end
    end)
  end

  # The button carries the state it offers to switch to, which is what the
  # admin saw: a second click on a stale page repeats the same intent rather
  # than flipping it back.
  def handle_event("toggle_world_variants", params, socket) do
    as_admin(socket, fn socket, user ->
      enabled = params["enabled"] == "true"

      case Portal.Admin.set_world_variants_enabled(enabled, user) do
        {:ok, _setting} ->
          {:noreply,
           socket
           |> put_flash(:info, "World builds turned #{if enabled, do: "on", else: "off"}.")
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("set_rebuild_per_sweep", params, socket) do
    as_admin(socket, fn socket, user ->
      case Portal.Admin.set_rebuild_per_sweep(params["rebuild_per_sweep"], user) do
        {:ok, setting} ->
          {:noreply,
           socket
           |> put_flash(:info, "Rebuilds per sweep set to #{setting.rebuild_per_sweep}.")
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("toggle_firmware_world", params, socket) do
    as_admin(socket, fn socket, user ->
      enabled = params["enabled"] == "true"

      case Portal.Admin.set_firmware_world_enabled(enabled, user) do
        {:ok, _setting} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             "Firmware world builds turned #{if enabled, do: "on", else: "off"}."
           )
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("toggle_host_native", params, socket) do
    as_admin(socket, fn socket, user ->
      enabled = params["enabled"] == "true"

      case Portal.Admin.set_host_native_enabled(enabled, user) do
        {:ok, _setting} ->
          {:noreply,
           socket
           |> put_flash(:info, "Host-native builds turned #{if enabled, do: "on", else: "off"}.")
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("toggle_deterministic", params, socket) do
    as_admin(socket, fn socket, user ->
      enabled = params["enabled"] == "true"

      case Portal.Admin.set_deterministic_builds_enabled(enabled, user) do
        {:ok, _setting} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             "Deterministic builds turned #{if enabled, do: "on", else: "off"}."
           )
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("toggle_relocate_builds", params, socket) do
    as_admin(socket, fn socket, user ->
      enabled = params["enabled"] == "true"

      case Portal.Admin.set_relocate_builds_enabled(enabled, user) do
        {:ok, _setting} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             "Relocation in builds turned #{if enabled, do: "on", else: "off"}."
           )
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("toggle_relocated", params, socket) do
    as_admin(socket, fn socket, user ->
      enabled = params["enabled"] == "true"

      case Portal.Admin.set_relocated_enabled(enabled, user) do
        {:ok, _setting} ->
          {:noreply,
           socket
           |> put_flash(:info, "Relocated builds turned #{if enabled, do: "on", else: "off"}.")
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("toggle_foreign_priv", params, socket) do
    as_admin(socket, fn socket, user ->
      enabled = params["enabled"] == "true"

      case Portal.Admin.set_foreign_priv_enabled(enabled, user) do
        {:ok, _setting} ->
          {:noreply,
           socket
           |> put_flash(:info, "Foreign priv builds turned #{if enabled, do: "on", else: "off"}.")
           |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  def handle_event("update_check", params, socket) do
    as_admin(socket, fn socket, _user ->
      dry_run = params["mode"] == "dry_run"

      case Portal.Admin.request_update_check(dry_run: dry_run) do
        {:ok, _job} ->
          {:noreply, socket |> put_flash(:info, update_check_message(dry_run)) |> load_panels()}

        {:error, reason} ->
          {:noreply, socket |> put_flash(:error, AdminMessages.error(reason)) |> load_panels()}
      end
    end)
  end

  defp bulk_rebuild(socket, opts) do
    if opts[:what] == :no_targets do
      done(socket, :error, "Pick at least one target, or choose all targets or argus only.")
    else
      case {opts[:dry_run], BulkRebuild.run(opts)} do
        {true, {:ok, %{selected: n}}} ->
          done(socket, :info, "Dry run: would rebuild #{n} packages.")

        {false, {:ok, %{selected: n}}} ->
          done(socket, :info, "Bulk rebuild queued: #{pluralize(n, "package")}.")

        {_, {:error, reason}} ->
          done(socket, :error, AdminMessages.error(reason))
      end
    end
  end

  # A lease change is throttled under `:sweeps` too, so a lease storm and a
  # job storm share one window and its single trailing
  # `{:admin_refresh, :sweeps}`.
  @impl true
  def handle_info({:admin_changed, topic}, socket) when topic in [:sweeps, :builders] do
    case Portal.AdminEvents.throttle(socket, :sweeps) do
      {:refresh, socket} -> {:noreply, refresh_sweeps(socket)}
      {:skip, socket} -> {:noreply, socket}
    end
  end

  def handle_info({:admin_refresh, :sweeps}, socket),
    do: {:noreply, refresh_sweeps(socket)}

  # Cinder sends the action's own `{:ok, result}` unwrapped, as `result`.
  # Cancelling cannot refuse a sweep, so this reads as the single cancel does.
  def handle_info({:bulk_done, %{result: %{ok: n}}}, socket),
    do: done(socket, :info, "Cancelled #{n} waiting jobs.")

  def handle_info({:bulk_failed, %{reason: {:refused, refusal}}}, socket),
    do: refuse(socket, refusal)

  def handle_info({:bulk_failed, %{reason: reason}}, socket),
    do: {:noreply, put_flash(socket, :error, AdminMessages.error(reason))}

  def handle_info({:table_state_change, _table_id, encoded_state}, socket),
    do: table_state_change(socket, encoded_state)

  defp update_check_message(true),
    do: "Dry run queued. It reports what it would rebuild and queues nothing."

  defp update_check_message(false), do: "Update check queued."

  defp pluralize(1, word), do: "1 #{word}"
  defp pluralize(count, word), do: "#{count} #{word}s"

  defp format_percent(percent), do: :erlang.float_to_binary(percent, decimals: 1) <> "%"

  defp version_source("registry"),
    do: "Each package is counted at the version a fresh mix deps.get resolves on Hex."

  defp version_source("runs"),
    do: "Each package is counted at its newest run's version: the Hex registry could not be read."

  defp gap_reason(:no_host_build), do: "No build of any version"
  defp gap_reason(:no_build_for_version), do: "No build of this version"
  defp gap_reason(:relocated), do: "Relocated build only (client 0.9+)"
  defp gap_reason(:failed), do: "Build failed"
  defp gap_reason(:no_optional_deps_build), do: "Built without optional deps"

  # Cinder renders its rows with a `:for`, and LiveView re-renders only the
  # rows whose record changed. `:counts` is loaded fresh on every refetch, so
  # a sweep whose jobs moved already renders as a different `BulkSweep`; the
  # counter is kept anyway; it costs nothing and guards against any case
  # where Ash returns an `==` struct despite changed job state underneath.
  defp refresh_sweeps(socket) do
    socket
    |> update(:counts_version, &(&1 + 1))
    |> Cinder.refresh_tables(@tables)
  end

  defp toolchain_rows_list(%{rows: rows}) when is_list(rows), do: rows
  defp toolchain_rows_list(_toolchains), do: []

  defp world_dom_key(key), do: key |> Atom.to_string() |> String.replace("_", "-")

  defp done(socket, kind, message) do
    {:noreply, socket |> put_flash(kind, message) |> refresh_sweeps()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.admin_layout
      flash={@flash}
      current_user={@current_user}
      section={:maintenance}
      title="Maintenance"
    >
      <:subtitle>
        Scheduled jobs. Every job is also visible on the <.link href={~p"/admin/oban"}>Oban dashboard</.link>.
      </:subtitle>

      <.panel id="hex-update-check" title="hex.pm update check" body={false}>
        <:aside>
          <span class={[
            "n-pill",
            if(@update_check.enabled?, do: "n-pill--pass", else: "n-pill--fail")
          ]}>
            {if @update_check.enabled?, do: "Scheduled", else: "Schedule off"}
          </span>
          <.form for={%{}} id="update-check" phx-submit="update_check" class="n-mnt-actions">
            <button
              type="submit"
              name="mode"
              value="run"
              class="n-btn n-btn--xs"
              disabled={@update_check.pending?}
            >
              Run now
            </button>
            <button type="submit" name="mode" value="dry_run" class="n-btn n-btn--xs n-btn--ghost">
              Dry run
            </button>
          </.form>
        </:aside>

        <%= if @update_check.last_run do %>
          <% meta = @update_check.last_run.meta %>
          <.kpis cols={3}>
            <.kpi value={to_string(meta["seen"])} label="On hex" />
            <.kpi value={to_string(meta["moved"])} label="Worth rebuilding" />
            <.kpi value={to_string(meta["enqueued"])} label="Queued" />
          </.kpis>
        <% end %>

        <div class="n-panel__body n-mnt-body">
          <p class="n-panel__hint">
            Runs hourly, compares tracked packages against the hex.pm registry, and queues every eligible update. Pure-Elixir packages skip firmware builds after host checks.
          </p>
          <%= if @update_check.last_run do %>
            <p class="n-panel__hint">
              Last run {format_datetime(@update_check.last_run.completed_at)}
              <%= if @update_check.last_run.meta["dry_run"] do %>
                , as a dry run -- nothing was queued
              <% end %>.
            </p>
          <% else %>
            <p class="n-panel__hint">No run has recorded any numbers yet.</p>
          <% end %>
          <p class="n-panel__hint">
            <%= if @update_check.pending? do %>
              A check is already queued.
            <% else %>
              Either runs even while the schedule is off. A dry run queues nothing.
            <% end %>
          </p>
        </div>
      </.panel>

      <.panel id="bulk-rebuild-panel" title="Bulk rebuild" body={false}>
        <div class="n-panel__body">
          <p class="n-panel__hint">
            Rebuilds packages that were built before, at the lowest priority. Use it after a worker
            or argus change. Systems a partial rebuild leaves out keep their previous result.
            Packages with a release newer than their last build are rebuilt in full.
          </p>

          <.form for={%{}} id="bulk-rebuild" phx-submit="bulk_rebuild" class="n-mnt-bulkform">
            <div class="n-adm__form">
              <label class="n-adm__field">
                <span class="n-lab">Limit</span>
                <input
                  type="number"
                  name="limit"
                  value="100"
                  min="1"
                  max="20000"
                  class="n-input n-mnt-w-sm"
                />
              </label>

              <label class="n-adm__field">
                <span class="n-lab">Order</span>
                <select name="order" class="n-select n-mnt-w-md">
                  <option value="stalest">Stalest first</option>
                  <option value="catalog">Catalog order</option>
                </select>
              </label>

              <label class="n-adm__field">
                <span class="n-lab">Result</span>
                <select name="status" class="n-select n-mnt-w-md">
                  <option value="">Any result</option>
                  <option value="pass">Passing</option>
                  <option value="fail">Failing</option>
                  <option value="error">Errored</option>
                </select>
              </label>
            </div>

            <%!-- app.js reads the checked radio's label text into the
                 confirm question, so each radio stays inside its label. --%>
            <fieldset class="n-mnt-what">
              <legend class="n-lab">What to rebuild</legend>
              <div class="n-mnt-choices">
                <label class="n-mnt-choice">
                  <input type="radio" name="what" value="full" checked /> All targets + argus
                </label>
                <label class="n-mnt-choice">
                  <input type="radio" name="what" value="argus_only" /> Argus only
                </label>
                <label class="n-mnt-choice">
                  <input type="radio" name="what" value="targets" /> Selected targets
                </label>
              </div>
              <div class="n-mnt-targets">
                <label :for={target <- @bulk_targets} class="n-mnt-choice">
                  <input type="checkbox" name="systems[]" value={target} />
                  <span class="n-mnt-mono">{target}</span>
                </label>
              </div>
            </fieldset>

            <div class="n-mnt-actions">
              <button type="submit" name="mode" value="dry_run" class="n-btn n-btn--ghost">
                Dry run
              </button>
              <%!-- app.js rewrites the question from the form's current limit and
                   scope before phoenix_html asks it; this is the text without JS
                   changes, for the defaults. --%>
              <button
                type="submit"
                name="mode"
                value="run"
                class="n-btn"
                data-bulk-confirm
                data-confirm="Queue forced Docker builds for up to 100 packages (All targets + argus)?"
              >
                Start
              </button>
            </div>
          </.form>
        </div>

        <div id="sweeps-table" class="n-mnt-sweeps">
          <Cinder.collection
            id="sweeps"
            query={@sweeps_query}
            query_opts={[load: [:counts]]}
            actor={@current_user}
            url_state={@url_state}
            selectable
            page_size={10}
            empty_message="No bulk rebuild has been started yet."
          >
            <:col :let={s} field="inserted_at" label="Started" sort>
              {format_datetime(s.inserted_at)}
            </:col>
            <:col
              :let={s}
              field="what"
              label="What"
              filter={[type: :select, options: what_options()]}
            >
              {what_label(s)}
            </:col>
            <:col :let={s} label="Counts">
              <.sweep_counts sweep={s} version={@counts_version} />
            </:col>
            <:col :let={s} label="">
              <span :if={s.cancelled_at} class="n-pill n-pill--skipped">Cancelled</span>
              <button
                :if={!s.cancelled_at}
                id={"cancel-sweep-#{s.id}"}
                type="button"
                phx-click="cancel_sweep"
                phx-value-id={s.id}
                data-confirm="Cancel this sweep's waiting jobs?"
                class="n-btn n-btn--xs n-btn--ghost"
              >
                Cancel
              </button>
            </:col>
            <:bulk_action
              action={@bulk_cancel}
              label="Cancel ({count})"
              variant={:danger}
              confirm="Cancel {count} sweeps?"
              on_success={:bulk_done}
              on_error={:bulk_failed}
            />
          </Cinder.collection>
        </div>

        <div class="n-panel__body n-mnt-body">
          <p class="n-panel__hint">
            Done, Failed and Cancelled count the finished jobs Oban still keeps, so they drop once
            its pruner removes old jobs; Remaining is exact. Cancelled also includes builds stopped
            by a policy violation and packages missing from hex.pm.
          </p>
        </div>
      </.panel>

      <div class="n-mnt-pair">
        <.panel id="precompiled-signing" title="Precompiled signing">
          <p class="n-panel__hint">
            Batches are signed on a schedule and name every package with precompiled files.
            Revoking a run drops the files it built from the next batch, everywhere they were carried.
          </p>

          <dl class="n-mnt-facts">
            <div>
              <dt class="n-lab">Signing key</dt>
              <dd>
                {if @precompiled.key_loaded?,
                  do: "loaded",
                  else: "no signing key (PRECOMPILED_SIGNING_KEY unset, or a key unreadable)"}
              </dd>
            </div>
            <div>
              <dt class="n-lab">Latest batch</dt>
              <dd>
                <%= if @precompiled.batch do %>
                  sequence {@precompiled.batch.sequence}, {@precompiled.batch.manifest_count} manifests,
                  issued {format_datetime(@precompiled.batch.issued_at)},
                  expires {format_datetime(@precompiled.batch.expires_at)}
                <% else %>
                  no batch yet
                <% end %>
              </dd>
            </div>
            <div>
              <dt class="text-sm text-base-content/60">Served root</dt>
              <dd class="text-sm">
                <%= if @precompiled.health.root_version do %>
                  version {@precompiled.health.root_version}, expires {format_datetime(
                    @precompiled.health.root_expires
                  )}
                <% else %>
                  none
                <% end %>
                <span :for={{_level, text} <- @precompiled.health.problems} class="block">{text}</span>
              </dd>
            </div>
          </dl>

          <%!-- These three post to the controller, which redirects back here;
               `<.form>` with an `action` adds the CSRF token. --%>
          <.form
            for={%{}}
            id="revoke-run-form"
            action={~p"/admin/maintenance/revoke-run"}
            method="post"
            class="n-adm__form"
          >
            <label class="n-adm__field">
              <span class="n-lab">Revoke run</span>
              <input
                type="text"
                name="run_id"
                placeholder="run id"
                required
                class="n-input n-mnt-runid"
              />
            </label>
            <button type="submit" class="n-btn n-btn--danger">Revoke</button>
          </.form>

          <.form
            for={%{}}
            id="repair-file-modes-form"
            action={~p"/admin/maintenance/repair-file-modes"}
            method="post"
            class="n-mnt-oneoff"
          >
            <button
              type="submit"
              id="repair-file-modes-button"
              class="n-btn n-btn--xs n-btn--ghost"
            >
              Repair published file modes
            </button>
            <span class="n-panel__hint">
              Copies each file's real mode from its run's footprint into the published manifests. One-off; safe to repeat.
            </span>
          </.form>

          <.form
            for={%{}}
            id="system-abi-backfill-form"
            action={~p"/admin/maintenance/system-abi-backfill"}
            method="post"
            class="n-mnt-oneoff"
          >
            <button
              type="submit"
              id="system-abi-backfill-button"
              class="n-btn n-btn--xs n-btn--ghost"
            >
              Backfill system ABI
            </button>
            <span class="n-panel__hint">
              Reads the ELF facts of older published target builds, fills their toolchain and OTP, and queues library reads for their system releases. Safe to repeat.
            </span>
          </.form>
        </.panel>

        <.panel id="build-cache-l2" title="Build cache L2" body={false} class="n-mnt-l2">
          <:aside>
            <span class={[
              "n-pill",
              case @build_cache_l2.state do
                :on -> "n-pill--pass"
                :incomplete -> "n-pill--fail"
                :off -> "n-pill--skipped"
              end
            ]}>
              {case @build_cache_l2.state do
                :on -> "On"
                :incomplete -> "Incomplete config"
                :off -> "Off"
              end}
            </span>
          </:aside>
          <div class="n-panel__body">
            <p class="n-panel__hint">
              The shared S3 layer behind the local dependency build cache: read before every
              build, written after every promotion. Counters are this node's ({@build_cache_l2.node})
              since it booted.
            </p>
            <p :if={@build_cache_l2.state == :on} class="n-panel__hint">
              <span class="n-mnt-mono">{@build_cache_l2.endpoint}/{@build_cache_l2.bucket}</span>
              <%= if @build_cache_l2.read_only? do %>
                , read-only
              <% end %>.
              Last upload {if @build_cache_l2.last_upload,
                do: format_datetime(@build_cache_l2.last_upload),
                else: "never"},
              last download {if @build_cache_l2.last_download,
                do: format_datetime(@build_cache_l2.last_download),
                else: "never"}.
              <%= if @build_cache_l2.max_bytes do %>
                Above 90% of {div(@build_cache_l2.max_bytes, 1_000_000_000)} GB the oldest objects
                are deleted, down to 75%, at most hourly.
              <% end %>
            </p>
          </div>
          <.kpis :if={@build_cache_l2.state == :on} cols={2}>
            <.kpi
              text
              label="Uploads"
              value={"#{@build_cache_l2.counters.uploads} (#{@build_cache_l2.counters.upload_failures} failed)"}
            />
            <.kpi
              text
              label="Downloads"
              value={"#{@build_cache_l2.counters.downloads} (#{@build_cache_l2.counters.download_failures} failed, #{@build_cache_l2.counters.refused} refused)"}
            />
            <.kpi text label="Bytes up" value={to_string(@build_cache_l2.counters.bytes_up)} />
            <.kpi text label="Bytes down" value={to_string(@build_cache_l2.counters.bytes_down)} />
            <.kpi
              text
              label="Evictions"
              value={"#{@build_cache_l2.counters.evictions} (#{@build_cache_l2.counters.evicted_bytes} bytes)"}
            />
          </.kpis>
        </.panel>
      </div>

      <.panel id="toolchains" title="Toolchains" body={false}>
        <:aside>
          <.form
            for={%{}}
            id="toolchain-sweep-form"
            action={~p"/admin/maintenance/toolchain-sweep"}
            method="post"
          >
            <button type="submit" id="toolchain-sweep-button" class="n-btn n-btn--xs">
              Run sweep now
            </button>
          </.form>
        </:aside>

        <div class="n-panel__body">
          <p class="n-panel__hint">
            Pure-BEAM packages built per Elixir/OTP toolchain for
            <code class="n-inline-code">Mix.install</code>
            users, at builder version {@toolchains.builder_version}. The sweep runs daily and
            queues the backlog onto the single-slot toolchain queue.
          </p>
        </div>

        <div class="n-tblbox n-mnt-ruled">
          <table class="n-lt">
            <thead>
              <tr>
                <th>Toolchain</th>
                <th class="n-lt__num">Pass</th>
                <th class="n-lt__num">Skipped</th>
                <th class="n-lt__num">Fail</th>
                <th class="n-lt__num">Error</th>
                <th class="n-lt__num">Backlog</th>
              </tr>
            </thead>
            <tbody>
              <tr :if={@toolchains.rows == nil} id="toolchain-counts-loading">
                <td colspan="6" class="n-lt__empty">Loading counts…</td>
              </tr>
              <tr :if={@toolchains.rows == :error} id="toolchain-counts-error">
                <td colspan="6" class="n-lt__empty n-mnt-error">The counts could not be loaded.</td>
              </tr>
              <tr :for={row <- toolchain_rows_list(@toolchains)}>
                <td class="n-lt__mono">{row.toolchain}</td>
                <td
                  :for={key <- [:pass, :skipped, :fail, :error, :backlog]}
                  id={"toolchain-#{toolchain_dom_id(row.toolchain)}-#{key}"}
                  class="n-lt__num"
                >
                  {Map.fetch!(row, key)}
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <.setting
          id="world-builds"
          title="World builds"
          toggle_id="world-variants-toggle"
          event="toggle_world_variants"
          on={@toolchains.worlds_enabled}
        >
          <span id="world-variants-state">
            World builds are {if @toolchains.worlds_enabled, do: "on", else: "off"}.
          </span>
          Worlds {Enum.join(@toolchains.worlds, ", ")}, for the {@toolchains.world_top_packages ||
            "all"} most downloaded packages. Served only as
          <code class="n-inline-code">closure_only</code>
          builds.
          Turn on only once every node, toolchain builders included, runs this release.
          Candidates count what the backlog wants, on or off.
        </.setting>

        <div id="rebuild-per-sweep" class="n-mnt-setting">
          <div class="n-mnt-setting__text">
            <h3 class="n-mnt-h3">Rebuild of frozen builds</h3>
            <p class="n-panel__hint">
              <span id="rebuild-per-sweep-state">
                <%= if @toolchains.rebuild_per_sweep == 0 do %>
                  Rebuilds are off.
                <% else %>
                  Each sweep queues up to {@toolchains.rebuild_per_sweep} rebuilds.
                <% end %>
              </span>
              Builds of an older builder version (now {@toolchains.builder_version}) with no
              verdict at this one are built again at priority 9, after all other toolchain work,
              served builds and the most downloaded first. At most this many wait at once.
            </p>
          </div>
          <.form
            for={%{}}
            id="rebuild-per-sweep-form"
            phx-submit="set_rebuild_per_sweep"
            class="n-mnt-actions"
          >
            <input
              type="number"
              name="rebuild_per_sweep"
              value={@toolchains.rebuild_per_sweep}
              min="0"
              max="1000"
              aria-label="Rebuilds per sweep"
              class="n-input n-mnt-w-sm"
            />
            <button type="submit" class="n-btn n-btn--xs">Save</button>
          </.form>
        </div>

        <.setting
          id="firmware-world-builds"
          title="Firmware world builds"
          toggle_id="firmware-world-toggle"
          event="toggle_firmware_world"
          on={@toolchains.firmware_world_enabled}
        >
          <span id="firmware-world-state">
            Firmware world builds are {if @toolchains.firmware_world_enabled,
              do: "on",
              else: "off"}.
          </span>
          Each firmware build also compiles the package per passing target with the
          optional deps a default <code class="n-inline-code">mix nerves.new</code>
          app has (<code class="n-inline-code">world_nerves</code>), served only as
          <code class="n-inline-code">closure_only</code>
          builds.
          Turn on only once every firmware builder runs a worker image that builds it.
        </.setting>

        <.setting
          id="host-native-builds"
          title="Host-native builds"
          toggle_id="host-native-toggle"
          event="toggle_host_native"
          on={@toolchains.host_native_enabled}
        >
          <span id="host-native-state">
            Host-native builds are {if @toolchains.host_native_enabled, do: "on", else: "off"}.
          </span>
          NIF packages built for a glibc Linux triple on the toolchain images, queued,
          listed with <code class="n-inline-code">target: "host_native"</code>
          and their files served only while
          this is on. A client takes an exact build by default, any other only with <code class="n-inline-code">host_native: true</code>.
        </.setting>

        <.setting
          id="deterministic-builds"
          title="Deterministic builds"
          toggle_id="deterministic-toggle"
          event="toggle_deterministic"
          on={@toolchains.deterministic_enabled}
        >
          <span id="deterministic-state">
            Deterministic builds are {if @toolchains.deterministic_enabled,
              do: "on",
              else: "off"}.
          </span>
          Each toolchain build, and each passing firmware target's build, is compiled again with
          <code class="n-inline-code">ERL_COMPILER_OPTIONS=deterministic</code>
          and judged, and these siblings are listed under a version's
          <code class="n-inline-code">deterministic</code>
          key and their files served, only while this is on. Only clients whose project sets
          exactly that option use them.
        </.setting>

        <.setting
          id="foreign-priv-builds"
          title="Foreign priv builds"
          toggle_id="foreign-priv-toggle"
          event="toggle_foreign_priv"
          on={@toolchains.foreign_priv_enabled}
        >
          <span id="foreign-priv-state">
            Foreign priv builds are {if @toolchains.foreign_priv_enabled,
              do: "on",
              else: "off"}.
          </span>
          Writers that pack Kino.JS assets into kino's priv, and kino's own builds, for
          clients 0.8.0 and later. Off withdraws every one at the next batch, and no build
          job asks for the judge's foreign priv rule.
        </.setting>

        <.setting
          id="relocate-builds"
          title="Relocation in builds"
          toggle_id="relocate-builds-toggle"
          event="toggle_relocate_builds"
          on={@toolchains.relocate_builds_enabled}
        >
          <span id="relocate-builds-state">
            Relocation in builds is {if @toolchains.relocate_builds_enabled,
              do: "on",
              else: "off"}.
          </span>
          Toolchain builds whose beams hold their build's paths, and their dependents, are
          built again at two more roots and, when every root proves, stored as relocated
          builds. It serves nothing by itself; relocated builds below decides that.
        </.setting>

        <.setting
          id="relocated-builds"
          title="Relocated builds"
          toggle_id="relocated-toggle"
          event="toggle_relocated"
          on={@toolchains.relocated_enabled}
        >
          <span id="relocated-state">
            Relocated builds are {if @toolchains.relocated_enabled, do: "on", else: "off"}.
          </span>
          Builds whose beams hold their build's deps or build path, rewritten to the
          project's own paths at install by clients 0.9.0 and later. Off withdraws every
          one at the next batch.
        </.setting>

        <%!-- Folded by default. The LiveView re-renders this panel on every
             toggle and every async count, so `open` stays the visitor's. --%>
        <details
          id="world-builds-fold"
          class="n-mnt-fold"
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary class="n-mnt-fold__summary">
            <h3 class="n-mnt-h3">World build counts</h3>
          </summary>

          <div class="n-tblbox n-mnt-ruled">
            <table class="n-lt">
              <thead>
                <tr>
                  <th>Toolchain</th>
                  <th class="n-lt__num">Pass</th>
                  <th class="n-lt__num">Skipped</th>
                  <th class="n-lt__num">Same closure</th>
                  <th class="n-lt__num">Fail</th>
                  <th class="n-lt__num">Error</th>
                  <th class="n-lt__num">Candidates</th>
                </tr>
              </thead>
              <tbody>
                <tr :if={@toolchains.rows == nil} id="toolchain-world-counts-loading">
                  <td colspan="7" class="n-lt__empty">Loading counts…</td>
                </tr>
                <tr :for={row <- toolchain_rows_list(@toolchains)}>
                  <td class="n-lt__mono">{row.toolchain}</td>
                  <td
                    :for={key <- [:pass, :skipped, :same_closure, :fail, :error, :candidates]}
                    id={"toolchain-#{toolchain_dom_id(row.toolchain)}-world-#{world_dom_key(key)}"}
                    class="n-lt__num"
                  >
                    {Map.fetch!(row.world, key)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </details>

        <details id="coverage" class="n-mnt-fold" phx-mounted={JS.ignore_attributes("open")}>
          <summary class="n-mnt-fold__summary">
            <h3 class="n-mnt-h3">Precompiled coverage</h3>
            <span class="n-lab">{coverage_summary(@coverage, @coverage_metrics)}</span>
          </summary>

          <div class="n-panel__body">
            <div class="n-mnt-row">
              <p class="n-panel__hint">
                Of the most downloaded packages on hex.pm, how many have a served build of their
                latest stable version per toolchain, and how many of those builds carry the
                package's optional dependencies. Recomputed hourly.
              </p>
              <button
                type="button"
                id="coverage-refresh"
                phx-click="refresh_coverage"
                class="n-btn n-btn--xs"
              >
                Refresh now
              </button>
            </div>

            <div id="coverage-metrics" class="n-mnt-sub">
              <h4 class="n-mnt-h3">All packages</h4>
              <p class="n-panel__hint">
                Every package at the newest stable release on Hex: the share of recent downloads
                served, and the share of the packages that compile. Nerves tooling and packages
                with nothing to compile are left out. A build whose closure is withheld counts as
                served; a compile failure is a failed toolchain compile (not one a signal killed),
                or, with no toolchain build, a failed host compile in the firmware project.
                Gleam packages leave the second share too: no Elixir before 1.22 compiles them.
                A relocated pass is counted apart and in neither share: it serves only a client
                of 0.9.0 or later, and only while relocated builds are served.
              </p>
              <p :if={@coverage_metrics == nil} id="coverage-metrics-none" class="n-panel__hint">
                No metrics yet. The hourly refresh computes them, or queue it now.
              </p>
              <p :if={@coverage_metrics} id="coverage-metrics-computed-at" class="n-panel__hint">
                Computed
                <time datetime={DateTime.to_iso8601(@coverage_metrics.computed_at)}>
                  {Calendar.strftime(@coverage_metrics.computed_at, "%Y-%m-%d %H:%M UTC")}
                </time>
              </p>
              <div :if={@coverage_metrics} class="n-tblbox">
                <table class="n-lt">
                  <thead>
                    <tr>
                      <th>Toolchain</th>
                      <th class="n-lt__num">Packages</th>
                      <th class="n-lt__num">Served</th>
                      <th class="n-lt__num">Relocated</th>
                      <th
                        class="n-lt__num"
                        title="Served only by builds the newest client installs (relocated, config_all or probe inputs)"
                      >
                        Newest client only
                      </th>
                      <th class="n-lt__num">Download-weighted</th>
                      <th class="n-lt__num">Of packages that compile</th>
                      <th class="n-lt__num">Compile failures</th>
                      <th class="n-lt__num">Nothing to compile</th>
                      <th class="n-lt__num">Gleam</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr
                      :for={row <- @coverage_metrics.metrics.toolchains}
                      data-toolchain={row.toolchain}
                    >
                      <td class="n-lt__mono">{row.toolchain}</td>
                      <td class="n-lt__num">{row.packages}</td>
                      <td class="n-lt__num">{row.served}</td>
                      <td data-column="relocated" class="n-lt__num">{row.relocated}</td>
                      <td data-column="newest_only" class="n-lt__num">{row.newest_only}</td>
                      <td data-column="download_percent" class="n-lt__num">
                        {format_percent(row.download_percent)}
                      </td>
                      <td data-column="compile_percent" class="n-lt__num">
                        {format_percent(row.compile_percent)}
                      </td>
                      <td class="n-lt__num">{row.compile_failures}</td>
                      <td class="n-lt__num">{row.nothing_to_compile}</td>
                      <td data-column="gleam" class="n-lt__num">{row.gleam}</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </div>

            <div class="n-mnt-sub">
              <h4 class="n-mnt-h3">Most downloaded packages</h4>

              <p :if={@coverage == nil} id="coverage-none" class="n-panel__hint">
                No coverage report yet. The hourly refresh computes one, or queue it now.
              </p>

              <p :if={@coverage} id="coverage-computed-at" class="n-panel__hint">
                Top {@coverage.report.top_n} packages, computed
                <time datetime={DateTime.to_iso8601(@coverage.computed_at)}>
                  {Calendar.strftime(@coverage.computed_at, "%Y-%m-%d %H:%M UTC")}
                </time>
              </p>

              <p
                :if={@coverage && @coverage.report.version_source}
                id="coverage-version-source"
                data-source={@coverage.report.version_source}
                class="n-panel__hint"
              >
                {version_source(@coverage.report.version_source)}
              </p>

              <div :if={@coverage} class="n-tblbox">
                <table class="n-lt">
                  <thead>
                    <tr>
                      <th>Toolchain</th>
                      <th class="n-lt__num">Ranked</th>
                      <th class="n-lt__num">Covered</th>
                      <th class="n-lt__num">With optional deps</th>
                      <th
                        class="n-lt__num"
                        title="Only builds a client at or past the 2026-12-09 OTP compiler fix takes"
                      >
                        Fixed compiler
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={row <- @coverage.report.toolchains} data-toolchain={row.toolchain}>
                      <td class="n-lt__mono">{row.toolchain}</td>
                      <td class="n-lt__num">{row.total}</td>
                      <td data-column="covered" class="n-lt__num">
                        {row.covered} ({format_percent(row.percent)})
                      </td>
                      <td data-column="covered_with_optional" class="n-lt__num">
                        {row.covered_with_optional} ({format_percent(row.percent_with_optional)})
                      </td>
                      <td data-column="covered_fixed" class="n-lt__num">
                        <%= if row.covered_fixed do %>
                          {row.covered_fixed} ({format_percent(row.percent_fixed)})
                        <% else %>
                          –
                        <% end %>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>

              <details
                :for={row <- if(@coverage, do: @coverage.report.toolchains, else: [])}
                :if={row.gaps != []}
                id={"coverage-gaps-#{toolchain_dom_id(row.toolchain)}"}
                class="n-mnt-gaps"
                phx-mounted={JS.ignore_attributes("open")}
              >
                <summary>
                  <span class="n-mnt-mono">{row.toolchain}</span>: {pluralize(length(row.gaps), "gap")}
                </summary>
                <div class="n-tblbox">
                  <table class="n-lt">
                    <thead>
                      <tr>
                        <th>Package</th>
                        <th>Version</th>
                        <th class="n-lt__num">Recent downloads</th>
                        <th>Reason</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr
                        :for={gap <- row.gaps}
                        data-gap={gap.package}
                        data-toolchain={row.toolchain}
                        data-reason={gap.reason}
                      >
                        <td class="n-lt__mono n-lt__pkg">{gap.package}</td>
                        <td class="n-lt__mono">{gap.version || "-"}</td>
                        <td class="n-lt__num">{gap.downloads}</td>
                        <td>{gap_reason(gap.reason)}</td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </details>
            </div>
          </div>
        </details>
      </.panel>
    </.admin_layout>
    """
  end

  # One on/off setting in the world builds fold: what it does, and a switch
  # that sends the state it offers to switch to (see the toggle events).
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :toggle_id, :string, required: true
  attr :event, :string, required: true
  attr :on, :boolean, required: true
  slot :inner_block, required: true

  defp setting(assigns) do
    ~H"""
    <div id={@id} class="n-mnt-setting">
      <div class="n-mnt-setting__text">
        <h3 class="n-mnt-h3">{@title}</h3>
        <p class="n-panel__hint">{render_slot(@inner_block)}</p>
      </div>
      <.switch
        id={@toggle_id}
        checked={@on}
        label={@title}
        phx-click={@event}
        phx-value-enabled={to_string(not @on)}
      />
    </div>
    """
  end

  defp coverage_summary(nil, nil), do: "no report yet"

  defp coverage_summary(coverage, metrics) do
    %{computed_at: at} = metrics || coverage
    "computed " <> Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  end

  @counts [
    selected: "Selected",
    remaining: "Remaining",
    intake: "Intake",
    queued: "Queued",
    building: "Building",
    done: "Done",
    failed: "Failed",
    cancelled: "Cancelled"
  ]

  attr :sweep, :any, required: true
  # Unused in the markup; see `refresh_sweeps/1`.
  attr :version, :integer, required: true

  # `:counts` is loaded once for the whole page by `Cinder.collection`'s
  # `query_opts` (`Portal.Catalog.Calculations.SweepCounts`), not called here
  # per row. Remaining is the one number that is exact, so it stands out, as
  # its column did in the controller page's table.
  defp sweep_counts(assigns) do
    assigns =
      assign(assigns,
        counts: @counts,
        values: Map.put(assigns.sweep.counts, :selected, assigns.sweep.selected)
      )

    ~H"""
    <dl class="n-mnt-counts">
      <div :for={{key, label} <- @counts} class={key == :remaining && "is-key"}>
        <dt>{label}</dt>
        <dd id={"sweep-#{@sweep.id}-#{key}"}>{Map.fetch!(@values, key)}</dd>
      </div>
    </dl>
    """
  end

  defp what_options,
    do: [{"All targets", "full"}, {"Argus only", "argus_only"}, {"Selected targets", "targets"}]

  defp what_label(%{what: "full"}), do: "all targets"
  defp what_label(%{what: "argus_only"}), do: "argus only"
  defp what_label(sweep), do: Enum.join(sweep.systems || [], ", ")
end
