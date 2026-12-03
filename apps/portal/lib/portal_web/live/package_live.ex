defmodule PortalWeb.PackageLive do
  use PortalWeb, :live_view

  alias Portal.Catalog
  alias Portal.Catalog.Architecture
  alias Portal.Catalog.BoardOrder
  alias Portal.Catalog.FindingTriage
  alias Portal.Catalog.TargetTriples
  alias Portal.Catalog.Verdict
  alias PortalWeb.Plugs.RequireAdmin
  alias PortalWeb.SiteComponents

  # Both snippets and the on-page <img> must agree: this is the text that ends
  # up in someone else's README, where a broken badge shows the alt and nothing
  # else.
  @badge_alt "Nerves compatibility"

  @impl true
  def mount(%{"name" => name}, session, socket) do
    case Catalog.latest_by_pkg_json(name) do
      %{packages: %{^name => package}} ->
        systems = systems(package, name)
        base = PortalWeb.Endpoint.url()
        badge_url = "#{base}/badge/#{name}.svg"
        page_url = "#{base}/packages/#{name}"

        hex_meta = Catalog.package_hex_meta(name) || %{links: %{}, owners: [], fetched_at: nil}

        {:ok,
         socket
         |> assign(:page_title, name)
         |> assign(:page_description, describe(name, package, systems))
         |> assign(:name, name)
         |> assign(:package, package)
         |> assign(:systems, systems)
         |> assign(:row_filter, :all)
         |> assign(:run_id, Enum.find_value(systems, & &1.run_id))
         |> assign(
           :failure_footer_date,
           systems |> footer_failure_date(package.last_run_at) |> format_date()
         )
         |> assign(:verdict, verdict(systems))
         |> assign(:failure_groups, failure_groups(systems, evidence(package)))
         |> assign(:badge_alt, @badge_alt)
         |> assign(:hex_url, "https://hex.pm/packages/#{name}")
         |> assign(:docs_url, "https://hexdocs.pm/#{name}")
         |> assign(:github_url, github_url(hex_meta.links))
         |> assign(:owners, hex_meta.owners)
         |> assign(
           :memory_line,
           PortalWeb.MemoryFormat.package_line(
             Portal.Catalog.RunMemoryStats.latest_for_package(name)
           )
         )
         |> assign_progress(Portal.ScanRequests.package_progress(name))
         |> assign_argus(name, session)
         |> assign(:badge_url, badge_url)
         |> assign(:badge_markdown, "[![#{@badge_alt}](#{badge_url})](#{page_url})")
         |> assign(
           :badge_html,
           ~s(<a href="#{page_url}"><img src="#{badge_url}" alt="#{@badge_alt}"></a>)
         )}

      _ ->
        mount_without_build(name, socket)
    end
  end

  # A package someone asked for but that has no build yet still gets a page, so
  # a link shared the moment it was requested is not a "Package not found".
  defp mount_without_build(name, socket) do
    case Portal.ScanRequests.package_progress(name) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "Package not found")
         |> push_navigate(to: ~p"/packages")}

      progress ->
        {:ok,
         socket
         |> assign(:page_title, name)
         |> assign(:page_description, pending_description(name, progress.state))
         |> assign(:name, name)
         |> assign(:package, nil)
         |> assign_progress(progress)
         |> assign(:hex_url, "https://hex.pm/packages/#{name}")}
    end
  end

  defp pending_description(name, :failed),
    do: "The first Nerves compatibility build of #{name} failed."

  defp pending_description(name, :review),
    do: "#{name} is waiting for review before its first Nerves compatibility build."

  defp pending_description(name, _state),
    do: "#{name} is waiting for its first Nerves compatibility build."

  # The build pipeline announces each stage on `request:<id>`
  # (`Portal.Workers.Progress`). Only the shown request is followed: it is the
  # one whose progress the page renders.
  defp assign_progress(socket, progress) do
    socket
    |> assign(:progress, progress)
    |> assign_new(:live_stage, fn -> nil end)
    |> watch(progress && progress.request_id)
  end

  defp watch(%{assigns: %{watching: id}} = socket, id), do: socket

  # A stage heard from the previous request says nothing about the new one.
  defp watch(socket, id) do
    if connected?(socket), do: resubscribe(socket.assigns[:watching], id)
    assign(socket, watching: id, live_stage: nil)
  end

  defp resubscribe(old, new) do
    if old, do: Phoenix.PubSub.unsubscribe(Portal.PubSub, "request:#{old}")
    if new, do: Phoenix.PubSub.subscribe(Portal.PubSub, "request:#{new}")
  end

  @impl true
  # The build's results are now the page, so it is loaded again from the top
  # rather than patched in piece by piece.
  def handle_info({:build_progress, :done, _payload}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/packages/#{socket.assigns.name}")}
  end

  # Without results the request was the whole page, and it is gone. A package
  # with results keeps its page; the refresh below drops the card.
  def handle_info({:build_progress, :rejected, _payload}, %{assigns: %{package: nil}} = socket) do
    {:noreply,
     socket
     |> put_flash(:error, "This request was not accepted.")
     |> push_navigate(to: ~p"/packages")}
  end

  def handle_info({:build_progress, stage, _payload}, socket) do
    case Portal.ScanRequests.package_progress(socket.assigns.name) do
      # Gone for some other reason: let mount decide what the page is now.
      nil when is_nil(socket.assigns.package) ->
        {:noreply, push_navigate(socket, to: ~p"/packages/#{socket.assigns.name}")}

      progress ->
        heard_from = socket.assigns.watching
        socket = assign_progress(socket, progress)

        # Only the request the message came from may move the stage list.
        socket =
          if socket.assigns.watching == heard_from and PortalWeb.BuildProgress.staged?(stage),
            do: assign(socket, :live_stage, stage),
            else: socket

        {:noreply, assign(socket, :progress, advance(progress, socket.assigns.live_stage))}
    end
  end

  # The row says `queued` from approval until ingestion finishes, and the build
  # job's state cannot tell ingesting from done. The broadcast stage can, so it
  # moves the stage list on -- forward only, and only for a build still open.
  defp advance(%{state: state} = progress, stage) when not is_nil(stage) do
    if PortalWeb.BuildProgress.staged?(state),
      do: %{progress | state: PortalWeb.BuildProgress.later_stage(state, stage)},
      else: progress
  end

  defp advance(progress, _stage), do: progress

  @impl true
  def handle_event("filter_rows", %{"filter" => filter}, socket)
      when filter in ["all", "failing", "passing"] do
    {:noreply, assign(socket, :row_filter, String.to_existing_atom(filter))}
  end

  # An unrecognised value (never sent by this page's own chips, but
  # `phx-click`/`phx-value-*` are plain client-sendable params) leaves the
  # current filter in place rather than crashing the LiveView.
  def handle_event("filter_rows", _params, socket), do: {:noreply, socket}

  @impl true
  def render(%{package: nil} = assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:packages} current_user={@current_user}>
      <section id="package-pending" class="n-wrap n-section--tight n-pkg-pending">
        <a href={~p"/packages"} class="n-pkg-back">← All packages</a>

        <div class="n-pkg-pending__head">
          <h1 class="n-display">{@name}</h1>
          <p class="n-lede">No build results yet.</p>
          <.upstream_link href={@hex_url} label="Hex" />
        </div>

        <div class="n-ink-card n-pkg-progress">
          <PortalWeb.BuildProgress.build_progress progress={@progress} />
        </div>
      </section>
    </Layouts.site>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:packages} current_user={@current_user}>
      <section class="n-wrap n-section--tight n-pkg-top">
        <a href={~p"/packages"} class="n-pkg-back">← All packages</a>

        <div id="package-head" class="n-pkg-head">
          <div class="n-pkg-head__main">
            <h1 class="n-display">{@name}</h1>
            <p class="n-lede">{@package.description || "No description"}</p>

            <%!--
            Both URLs are derived from the package name rather than stored, because
            hex.pm and hexdocs.pm both mint them that way for every published
            package. `rel="noopener noreferrer"` on `target="_blank"`: without
            `noopener` the opened tab gets a live `window.opener` handle back to
            this one; `noreferrer` also drops the `Referer` header this page's own
            URL would otherwise send to every external link below.
            --%>
            <div class="n-pkg-head__links">
              <.upstream_link href={@hex_url} label="Hex" />
              <.upstream_link href={@docs_url} label="Docs" />
              <.upstream_link :if={@github_url} href={@github_url} label="GitHub" />

              <%!--
              Rendered only when hex.pm listed someone. An empty list is both "we
              have not fetched this package yet" and "hex.pm returned no owners", and
              neither is worth a line that says nobody maintains it.
              --%>
              <span :if={@owners != []} class="n-pkg-head__owners">
                Maintained on Hex by
                <span :for={{owner, index} <- Enum.with_index(@owners)}>
                  <span :if={index > 0}>, </span><a
                    href={"https://hex.pm/users/#{owner}"}
                    target="_blank"
                    rel="noopener noreferrer"
                  >{owner}</a>
                </span>
              </span>
            </div>
          </div>
          <div class="n-pkg-head__badge">
            <img src={@badge_url} alt={"#{@name} #{@badge_alt} badge"} />
          </div>
        </div>

        <section
          :if={@progress}
          id="package-new-build"
          class="n-ink-card n-pkg-progress"
        >
          <h2 class="n-h3">New build</h2>
          <PortalWeb.BuildProgress.build_progress progress={@progress} first_build?={false} />
        </section>

        <div id="package-stats" class="n-card n-pkg-stats">
          <div class="n-pkg-stat">
            <span class="n-lab">Latest version</span>
            <b class="n-pkg-stat__val">{@package.latest_version || "unknown"}</b>
          </div>
          <div class="n-pkg-stat">
            <span class="n-lab">Last run</span>
            <b class="n-pkg-stat__val">{format_last_run(@package.last_run_at)}</b>
          </div>
          <div class="n-pkg-stat">
            <span class="n-lab">Checks</span>
            <b class="n-pkg-stat__val">{length(@systems)}</b>
          </div>
          <div :if={@memory_line} class="n-pkg-stat">
            <span class="n-lab">Memory peak</span>
            <b
              id="package-memory"
              class="n-pkg-stat__val n-pkg-stat__val--mem"
              title={@memory_line}
            >{@memory_line}</b>
          </div>
        </div>

        <%!--
        Issue #42: someone arriving from a badge, who may not know Nerves or
        this site, should learn in one sentence what the result means. Built
        results only; the assessment paragraphs below already say what they
        assumed, in their own words.
        --%>
        <div
          :if={@verdict in [:compatible, :issues, :not_checked]}
          id="compatibility-verdict"
          class={[
            "n-pkg-verdict",
            @verdict == :compatible && "n-pkg-verdict--pass",
            @verdict == :issues && "n-pkg-verdict--fail",
            @verdict == :not_checked && "n-pkg-verdict--neutral"
          ]}
        >
          <div class="n-pkg-verdict__row">
            <SiteComponents.verdict_pill verdict={@verdict} />
            <% {verdict_lead, verdict_rest} = split_lead(verdict_text(@verdict, @systems)) %>
            <p class="n-pkg-verdict__text"><strong>{verdict_lead}</strong> {verdict_rest}</p>
          </div>
          <details id="compatibility-explainer" class="n-pkg-verdict__details">
            <summary>What does Nerves compatibility mean?</summary>
            <div class="n-pkg-verdict__explain">
              <p>
                <a href="https://nerves-project.org" target="_blank" rel="noopener noreferrer">
                  Nerves
                </a>
                builds Elixir firmware for embedded devices such as the Raspberry Pi and
                BeagleBone. This site adds each Hex package to a fresh Nerves project and builds
                firmware for a set of common boards, the targets listed below.
              </p>
              <p>
                A package that compiles for every target is very likely to work on a device. A
                failure usually comes from native code (C, Rust or Zig) that does not
                cross-compile, or from something the build expects on a desktop machine. It does
                not prove the package is unusable: a fix may be a configuration change away.
              </p>
            </div>
          </details>
        </div>

        <p
          :if={Enum.any?(@systems, &(&1.system_pkg == "pure_elixir"))}
          id="compatibility-assumption"
          class="n-card n-pkg-assumption"
        >
          Assumed compatible: this package and its resolved dependencies passed host compilation
          and were identified as pure Elixir. No firmware targets were built.
        </p>

        <p
          :if={Enum.any?(@systems, &(&1.system_pkg == "registry_deps"))}
          id="compatibility-assumption"
          class="n-card n-pkg-assumption"
        >
          Assumed compatible: no package in this release's dependency closure on hex.pm uses
          native code. Nothing was compiled.
        </p>
      </section>

      <section class="n-wrap n-section--tight n-pkg-results">
        <div class="n-section-head n-pkg-results__head">
          <div>
            <span class="n-eyebrow">Results</span>
            <h2 class="n-h2">Per target</h2>
          </div>
          <div class="n-pkg-chips" role="group" aria-label="Show">
            <button
              type="button"
              class={["n-chip", @row_filter == :all && "is-on"]}
              phx-click="filter_rows"
              phx-value-filter="all"
              aria-pressed={to_string(@row_filter == :all)}
            >
              All {length(@systems)}
            </button>
            <button
              type="button"
              class={["n-chip", @row_filter == :failing && "is-on"]}
              phx-click="filter_rows"
              phx-value-filter="failing"
              aria-pressed={to_string(@row_filter == :failing)}
            >
              Failing {Enum.count(@systems, &failing?/1)}
            </button>
            <button
              type="button"
              class={["n-chip", @row_filter == :passing && "is-on"]}
              phx-click="filter_rows"
              phx-value-filter="passing"
              aria-pressed={to_string(@row_filter == :passing)}
            >
              Passing {length(@systems) - Enum.count(@systems, &failing?/1)}
            </button>
          </div>
        </div>

        <div id="package-results" class="n-ink-card n-pkg-table-wrap">
          <table class="n-pkg-table">
            <thead>
              <tr>
                <th class="n-lab">Target / check</th>
                <th class="n-lab">Status</th>
                <th class="n-lab">Result</th>
                <th class="n-lab n-pkg-table__log">Log</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={system <- visible_systems(@systems, @row_filter)}
                id={"system-#{dom_id(system.system_pkg)}"}
                class="n-pkg-row"
              >
                <td>
                  <div class="n-pkg-row__sys">{system_label(system.system_pkg)}</div>
                  <div :if={sub_line(system)} class="n-pkg-row__sub">{sub_line(system)}</div>
                  <%!-- The Log column's link again, shown only below 720px,
                       where the Result and Log columns are hidden. --%>
                  <.link
                    :if={system.status in ["fail", "error"]}
                    id={"log-link-sm-#{dom_id(system.system_pkg)}"}
                    navigate={~p"/packages/#{@name}/log/#{system.system_pkg}"}
                    class="n-arrow n-pkg-row__log-sm"
                  >
                    View log →
                  </.link>
                </td>
                <td><SiteComponents.status_pill status={system.status} /></td>
                <td class="n-pkg-row__result">
                  <% {result_title, result_detail} = result_text(system) %>
                  <span
                    :if={result_title}
                    class={[
                      "n-pkg-row__title",
                      system.status == "error" && "n-pkg-row__title--error"
                    ]}
                  >
                    {result_title}
                  </span>
                  <span class="n-pkg-row__detail">{result_detail}</span>
                </td>
                <td class="n-pkg-table__log">
                  <.link
                    :if={system.status in ["fail", "error"]}
                    id={"log-link-#{dom_id(system.system_pkg)}"}
                    navigate={~p"/packages/#{@name}/log/#{system.system_pkg}"}
                    class="n-arrow"
                  >
                    View log →
                  </.link>
                </td>
              </tr>
            </tbody>
          </table>

          <div :if={@failure_footer_date} class="n-pkg-footer">
            <span class="n-pkg-footer__text">
              The failing boards were last built on {@failure_footer_date}. Fixed since then?
              <a href={~p"/request-scan"} class="n-pkg-footer__cta">Request a new scan →</a>
            </span>
            <span class="n-pkg-footer__run">run {@run_id}</span>
          </div>
        </div>
      </section>

      <%!--
      Built only from stored data: one card per failure category among the
      failed and errored rows (`failure_groups/2`). Log lines, evidence and
      triples are untrusted build output, so they reach the page through
      HEEx interpolation only.
      --%>
      <section :if={@failure_groups != []} id="why-it-fails" class="n-pkg-why">
        <div class="n-wrap n-pkg-why__wrap">
          <div class="n-pkg-why__head">
            <div class="n-pkg-why__heading">
              <span class="n-eyebrow">Why it fails</span>
              <h2 class="n-pkg-why__h2">{why_heading(@failure_groups)}</h2>
            </div>
            <span class="n-pkg-why__note">
              grouped by failure category · log from the first board in each group
            </span>
          </div>
          <.why_card :for={group <- @failure_groups} group={group} name={@name} />
        </div>
      </section>

      <section :if={@argus} id="argus" class="n-wrap n-section--tight">
        <div class="n-card n-pkg-argus">
          <div>
            <div class="n-pkg-argus__title">
              <h2 class="n-h3">OTP analysis</h2>
              <span class="n-tag">admins only</span>
            </div>
            <%!-- One line per text node: a line break inside the <a> renders as a space before the full stop. --%>
            <p class="n-pkg-argus__by">
              Static analysis of the compiled beams, advisory — by <a
                href="https://hex.pm/packages/argus_beam"
                target="_blank"
                rel="noopener noreferrer"
              >argus_beam {@argus["version"]}</a>.
              It does not affect the compatibility result.
            </p>
          </div>

          <%= cond do %>
            <% @argus["status"] == "error" -> %>
              <p class="n-pkg-argus__note">Analysis could not run for this version.</p>
              <p class="n-pkg-argus__err">{@argus["error"]}</p>
            <% @argus["status"] == "skipped" -> %>
              <p class="n-pkg-argus__note">
                Analysis was skipped: {argus_skip_label(@argus["reason"])}.
              </p>
            <% true -> %>
              <% visible = visible_findings(@argus["findings"], @argus_floor) %>
              <p :if={visible == []} class="n-pkg-argus__note">
                No findings at {@argus_floor} or above for: {Enum.join(
                  List.wrap(@argus["analyses"]),
                  ", "
                )}
              </p>
              <% {ignored, shown} = Enum.split_with(visible, & &1["ignored?"]) %>
              <ul :if={shown != []} class="n-pkg-argus__list">
                <.argus_finding
                  :for={{finding, i} <- Enum.with_index(shown)}
                  id={"argus-finding-#{i}"}
                  finding={finding}
                />
              </ul>
              <details :if={ignored != []} id="argus-ignored" class="n-pkg-argus__ignored">
                <summary>{length(ignored)} ignored</summary>
                <ul class="n-pkg-argus__list n-pkg-argus__list--ignored">
                  <.argus_finding
                    :for={{finding, i} <- Enum.with_index(ignored)}
                    id={"argus-ignored-#{i}"}
                    finding={finding}
                  />
                </ul>
              </details>
              <p :if={@argus["truncated"]} class="n-pkg-argus__note">
                Showing the first 200 findings argus reported.
              </p>
          <% end %>
        </div>
      </section>

      <section id="badge" class="n-wrap n-section--tight n-pkg-badge">
        <div class="n-pkg-badge__grid">
          <div class="n-pkg-badge__about">
            <span class="n-eyebrow">Badge</span>
            <h2 class="n-h2">Add this badge to your README</h2>
            <p class="n-lede">
              It updates itself as {@name}'s compatibility is reassessed.
            </p>
            <img src={@badge_url} alt={"#{@name} #{@badge_alt} badge"} />
          </div>
          <div class="n-pkg-badge__snippets">
            <span class="n-lab">Markdown</span>
            <SiteComponents.cmd
              id="copy-markdown"
              value={@badge_markdown}
              label="Copy the Markdown badge snippet"
            />
            <span class="n-lab">HTML</span>
            <SiteComponents.cmd
              id="copy-html"
              value={@badge_html}
              label="Copy the HTML badge snippet"
            />
          </div>
        </div>
      </section>

      <.copy_to_clipboard_hook />
    </Layouts.site>
    """
  end

  # The script that `SiteComponents.cmd/1`'s copy button carries by default
  # (`phx-hook="PortalWeb.PackageLive.CopyToClipboard"`). A colocated hook's
  # dot-prefixed `name` expands to the module whose template defines it, so
  # it has to live in a template this module itself renders -- markup only,
  # rendered once regardless of how many `cmd/1`s are on the page.
  defp copy_to_clipboard_hook(assigns) do
    ~H"""
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyToClipboard">
      export default {
        mounted() {
          this.el.addEventListener("click", async () => {
            const targetId = this.el.dataset.copyTarget
            const input = targetId && document.getElementById(targetId)
            if (!input) return

            const original = this.el.getAttribute("aria-label")

            try {
              await navigator.clipboard.writeText(input.value)
              this.el.setAttribute("aria-label", "Copied")
            } catch {
              // Insecure context, or the user denied clipboard access. The
              // input beside the button is still selectable, so the fallback
              // does that instead of failing silently.
              input.select()
              this.el.setAttribute("aria-label", "Select and copy")
            }

            clearTimeout(this.resetTimer)
            this.resetTimer = setTimeout(
              () => this.el.setAttribute("aria-label", original),
              2000
            )
          })
        },
        destroyed() {
          clearTimeout(this.resetTimer)
        }
      }
    </script>
    """
  end

  # The package author's declared links arrive as a free-form label-to-URL map,
  # so the label is not dependable -- "GitHub", "Github", "Source", "Repo" and
  # "repository" all occur in the wild. The host is, so that is what is matched.
  #
  # `Portal.HexPm.package_metadata/1` has already filtered these to absolute
  # http/https URLs; this only picks one out.
  #
  # A package often declares several github.com links -- the repository, a
  # changelog, an issues page. The shallowest path wins, because that is the
  # repository root: `/owner/repo` beats `/owner/repo/blob/main/CHANGELOG.md`,
  # whatever the author happened to label either of them.
  defp github_url(links) when is_map(links) do
    links
    |> Enum.sort()
    |> Enum.flat_map(fn {_label, url} ->
      github_candidate(url)
    end)
    |> case do
      [] -> nil
      candidates -> candidates |> Enum.min() |> elem(2)
    end
  end

  defp github_url(_links), do: nil

  defp path_depth(nil), do: 0

  defp path_depth(path) do
    path |> String.split("/", trim: true) |> length()
  end

  attr :id, :string, required: true
  attr :finding, :map, required: true

  defp argus_finding(assigns) do
    ~H"""
    <li id={@id} class="n-pkg-argus__finding">
      <div class="n-pkg-argus__finding-head">
        <span class={["n-tag", severity_class(@finding["severity"])]}>
          {@finding["severity"]}
        </span>
        <span class="n-pkg-argus__finding-title">{@finding["title"]}</span>
        <span class="n-tag">{@finding["analysis"]}</span>
      </div>
      <div :if={finding_location(@finding)} class="n-pkg-argus__finding-loc">
        {finding_location(@finding)}
      </div>
      <details class="n-pkg-argus__finding-details">
        <summary>Details</summary>
        <p :if={@finding["at_label"]}>{@finding["at_label"]}</p>
        <p :if={@finding["detail"]}>{@finding["detail"]}</p>
        <ul :if={@finding["help"] not in [nil, []]}>
          <li :for={hint <- List.wrap(@finding["help"])}>{hint}</li>
        </ul>
        <ul :if={is_list(@finding["related"]) and @finding["related"] != []}>
          <li :for={rel <- @finding["related"]}>
            {rel["label"]} — {finding_location(rel)}
          </li>
        </ul>
      </details>
    </li>
    """
  end

  attr :group, :map, required: true
  attr :name, :string, required: true

  # One "Why it fails" cause: what it means and where it hit on the left, the
  # first board's last log lines on the right, in the site's one log panel
  # (`.n-log`, wrapping in this narrow column). The lines sit on one template
  # line inside `<pre>`, so the only whitespace in the panel is the log's own.
  defp why_card(assigns) do
    ~H"""
    <article
      id={"why-#{@group.slug}"}
      class={["n-card n-pkg-why__card", is_nil(@group.log) && "n-pkg-why__card--nolog"]}
    >
      <div class="n-pkg-why__body">
        <div class="n-pkg-why__cause">
          <h3 class="n-pkg-why__title">{@group.title}</h3>
          <div id={"why-#{@group.slug}-boards"} class="n-pkg-why__boards">
            <span :for={board <- @group.boards} class="n-tag">{board}</span>
          </div>
        </div>
        <p class="n-pkg-why__text">{@group.hint}</p>
        <p :if={@group.evidence != []} id={"why-#{@group.slug}-evidence"} class="n-pkg-why__text">
          <strong class="n-pkg">{@name}</strong> · {Enum.join(@group.evidence, " · ")}
        </p>
        <div :if={@group.triples != []} class="n-pkg-why__maint">
          <span class="n-lab">For maintainers</span>
          <span class="n-pkg-why__maint-text">
            Add these to the <code>targets:</code> list of RustlerPrecompiled:
          </span>
          <SiteComponents.cmd
            id={"why-#{@group.slug}-triples"}
            value={triples_line(@group.triples)}
            label="Copy the missing target triples"
          />
        </div>
      </div>
      <div :if={@group.log} id={"why-#{@group.slug}-log"} class="n-log n-log--wrap">
        <div class="n-log__head">
          <span id={"why-#{@group.slug}-log-source"}>{@group.log.system_pkg} · last lines</span>
          <.link
            id={"why-#{@group.slug}-log-link"}
            navigate={~p"/packages/#{@name}/log/#{@group.log.system_pkg}"}
          >
            Full log →
          </.link>
        </div>
        <pre class="n-log__body"><code><span :for={{text, hit} <- @group.log.lines} class="n-log__ln" data-hit={hit}>{text}</span></code></pre>
      </div>
    </article>
    """
  end

  attr :href, :string, required: true
  attr :label, :string, required: true

  defp upstream_link(assigns) do
    ~H"""
    <a href={@href} target="_blank" rel="noopener noreferrer" class="n-btn n-btn--sm n-btn--ghost">
      {@label}
      <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true">
        <path
          d="M4 2h6v6m0-6L3 9"
          fill="none"
          stroke="currentColor"
          stroke-width="1.6"
          stroke-linecap="round"
          stroke-linejoin="round"
        />
      </svg>
    </a>
    """
  end

  # This page is ~2,500 of the site's indexed URLs, so its description is the
  # one that most affects what a search result actually says. A single shared
  # sentence would make every package page look identical to a crawler; the
  # counts and the version make each one specific.
  #
  # Capped at 155 characters because that is roughly where Google truncates,
  # and a sentence cut mid-word reads worse than one that ends early.
  @description_limit 155

  defp describe(name, package, systems) do
    version = package.latest_version

    head =
      case basis(systems) do
        "registry_deps" ->
          "#{name} #{version} is assumed Nerves-compatible: no native code in its dependency closure on hex.pm; not compiled."

        "pure_elixir" ->
          "#{name} #{version} is assumed Nerves-compatible after pure-Elixir inspection and host compilation."

        "nerves_tooling" ->
          "#{name} is part of the Nerves tooling and is not checked for Nerves compatibility."

        nil ->
          build_summary(name, version, systems)
      end

    case package.description do
      blurb when is_binary(blurb) and blurb != "" -> truncate(head <> " " <> blurb)
      _ -> head
    end
  end

  defp build_summary(name, version, systems) do
    case {length(systems), Enum.count(systems, &(&1.status == "pass"))} do
      {0, _} -> "#{name} has not been built against any Nerves system yet."
      {total, total} -> "#{name} #{version} builds on all #{total} tracked Nerves systems."
      {total, 0} -> "#{name} #{version} fails on all #{total} tracked Nerves systems."
      {total, pass} -> "#{name} #{version} builds on #{pass} of #{total} tracked Nerves systems."
    end
  end

  defp basis(systems) do
    Enum.find_value(systems, fn system ->
      if assessment?(system.system_pkg), do: system.system_pkg
    end)
  end

  # Checks that are verdicts rather than builds: they have no system version to
  # show and read differently in the summary.
  defp assessment?(system_pkg), do: Catalog.assessment_system?(system_pkg)

  defp system_label("pure_elixir"), do: "Pure Elixir"
  defp system_label("registry_deps"), do: "Pure Elixir (dependency check)"
  defp system_label("nerves_tooling"), do: "Nerves tooling"
  defp system_label(system_pkg), do: system_pkg

  defp truncate(text) do
    if String.length(text) <= @description_limit do
      text
    else
      text
      |> String.slice(0, @description_limit)
      |> String.replace(~r/\s+\S*$/u, "")
      |> Kernel.<>("...")
    end
  end

  # `Portal.Catalog.Verdict`: the badge's rule (`PortalWeb.CatalogApiController`),
  # so the page never contradicts the image at its top, and the one the home
  # page and `/packages` show. `:assumed` covers the two assessments that pass
  # without a firmware build; they have their own copy.
  defp verdict(systems), do: Verdict.of(Enum.map(systems, & &1.status), basis(systems))

  defp verdict_text(:compatible, _systems),
    do: "This package compiles cleanly for all tested hardware using Nerves."

  defp verdict_text(:issues, _systems),
    do:
      "This package did not compile cleanly for all tested hardware. " <>
        "It may still work with Nerves. See the per-target results below."

  defp verdict_text(:not_checked, systems) do
    if basis(systems) == "nerves_tooling",
      do:
        "This package is part of the Nerves tooling, so it is not checked: building it " <>
          "into a Nerves project for every board says nothing about whether it works.",
      else: "This release was not checked. The result below says why."
  end

  # Splits a verdict sentence after its first full stop, question mark or
  # exclamation point, so the template can set the lead sentence in bold the
  # way the rest of the paragraph is not. A one-sentence verdict has nothing
  # left over.
  defp split_lead(text) do
    case String.split(text, ~r/(?<=[.!?])\s+/, parts: 2) do
      [lead, rest] -> {lead, rest}
      [only] -> {only, ""}
    end
  end

  # `package.systems` comes from the schema-v2 JSON shape
  # (`Portal.Catalog.latest_by_pkg_json/1`), which does not carry
  # `carried_from_run_id`, `failure_category` or `log_tail` -- those columns
  # are only on `latest_system_results/1`, read separately here so the public
  # JSON API keeps its documented shape. The source runs' `finished_at` dates
  # the carried rows, one query for all.
  defp systems(package, name) do
    latest =
      name
      |> Catalog.latest_system_results()
      |> List.wrap()
      |> Map.new(&{&1.system_pkg, &1})

    finished_at =
      latest
      |> Map.values()
      |> Enum.map(& &1.carried_from_run_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Catalog.runs_finished_at()

    # Read beside the JSON for the same reason: the run's architecture is
    # not part of the public API's shape.
    arch =
      package.systems
      |> Map.values()
      |> Enum.map(& &1.run_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Catalog.runs_arch()

    package.systems
    |> Map.values()
    |> Enum.map(fn system ->
      extra = Map.get(latest, system.system_pkg)
      source = extra && extra.carried_from_run_id

      system
      |> Map.put(:carried_from_run_id, source)
      |> Map.put(:carried_at, Map.get(finished_at, source))
      |> Map.put(:arch, Map.get(arch, system.run_id))
      |> Map.put(:failure_category, extra && extra.failure_category)
      |> Map.put(:log_tail, extra && extra.log_tail)
    end)
    |> sort_rows()
  end

  # Board order, the order of every target grid on the site: an assessment
  # row (`pure_elixir`, `registry_deps`, `nerves_tooling`) first, since it is
  # the verdict rather than a build, then the boards in `BoardOrder` order
  # (host first), then any system `BoardOrder` does not list, by name
  # (`board_rank/2`, which "Why it fails" sorts its boards by too).
  defp sort_rows(systems) do
    boards =
      BoardOrder.boards()
      |> Enum.with_index()
      |> Map.new(fn {board, index} -> {board.system_pkg, {index, board.name}} end)

    Enum.sort_by(systems, fn %{system_pkg: pkg} ->
      if assessment?(pkg), do: {0, pkg}, else: {1, board_rank(boards, pkg)}
    end)
  end

  defp failing?(%{status: status}), do: status in ["fail", "error"]

  defp visible_systems(systems, :failing), do: Enum.filter(systems, &failing?/1)
  defp visible_systems(systems, :passing), do: Enum.reject(systems, &failing?/1)
  defp visible_systems(systems, _all), do: systems

  # The Target/check column's second line: the system version, or, for the
  # host row, which architecture the run built on (`system.arch`, from
  # `Portal.Catalog.runs_arch/1`) -- nothing when that was not recorded. An
  # assessment row (`pure_elixir`, `registry_deps`, `nerves_tooling`) has no
  # version of its own, so it gets no second line either.
  defp sub_line(%{system_pkg: "host", arch: arch}) when is_binary(arch), do: "built on #{arch}"
  defp sub_line(%{system_pkg: "host"}), do: nil

  defp sub_line(system) do
    if assessment?(system.system_pkg), do: nil, else: system.system_version
  end

  # The Result column: a failed or errored row gets its failure's title
  # (fail ink in the template) and one plain sentence from
  # `Portal.Catalog.failure_summary/2`, so the reason sits beside the row
  # instead of only in its log. A passing firmware row (`nerves_system_*`)
  # reads "Firmware builds"; a passing row that built nothing against a
  # target -- the host, or an assessment (`pure_elixir`/`registry_deps`) --
  # reads "Compiles on the build machine", since no firmware was built. A
  # `skipped` row (e.g. `nerves_tooling`, `Portal.Catalog.ToolingSkip`)
  # reads "Skipped", its status pill's word: "Not built" is the grid
  # legend's word for a board with no result in the run. Anything else (a
  # status this table doesn't otherwise name) reads "Not checked yet".
  defp result_text(%{status: status} = system) when status in ["fail", "error"] do
    summary =
      Catalog.failure_summary(system.failure_category, Architecture.label(system.system_pkg))

    {summary.title, summary.short}
  end

  defp result_text(%{status: "pass", system_pkg: "nerves_system_" <> _}),
    do: {nil, "Firmware builds"}

  defp result_text(%{status: "pass"}), do: {nil, "Compiles on the build machine"}
  defp result_text(%{status: "skipped"}), do: {nil, "Skipped"}
  defp result_text(_system), do: {nil, "Not checked yet"}

  # The table footer's date: the oldest `carried_at` among the failing or
  # errored rows (the oldest build any of them is still showing), or, when
  # none of them are carried, the run's own date. `nil` when nothing fails,
  # which is also when the template leaves the footer out.
  defp footer_failure_date(systems, run_last_run_at) do
    case Enum.filter(systems, &failing?/1) do
      [] ->
        nil

      failing_rows ->
        failing_rows
        |> Enum.map(& &1.carried_at)
        |> Enum.reject(&is_nil/1)
        |> case do
          [] -> parse_date(run_last_run_at)
          carried_ats -> Enum.min(carried_ats, DateTime)
        end
    end
  end

  defp parse_date(nil), do: nil
  defp parse_date(%DateTime{} = dt), do: dt

  defp parse_date(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp format_date(nil), do: nil
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d, %Y")

  @other_category "Other / unclassified"
  @missing_nif_category "Precompiled NIF missing for target"
  @log_excerpt_lines 14

  # "Why it fails": the failed and errored rows, one group per failure
  # category. Groups, and the boards inside each, follow the board order every
  # target grid uses (`BoardOrder`; a board it does not list comes after, by
  # name). A row without a category counts as "Other / unclassified", the
  # title `failure_summary/2` gives it. The package's `evidence` lines (what
  # native code it carries) go on the missing-NIF card only: there they
  # explain the cause, on other cards they do not.
  defp failure_groups(systems, evidence) do
    boards =
      BoardOrder.boards()
      |> Enum.with_index()
      |> Map.new(fn {board, index} -> {board.system_pkg, {index, board.name}} end)

    failing =
      systems
      |> Enum.filter(&failing?/1)
      |> Enum.sort_by(&board_rank(boards, &1.system_pkg))

    failing
    |> Enum.map(&failure_category/1)
    |> Enum.uniq()
    |> Enum.map(fn category ->
      rows = Enum.filter(failing, &(failure_category(&1) == category))

      summary =
        Catalog.failure_summary(category, Architecture.label(hd(rows).system_pkg))

      %{
        slug: slug(category),
        title: summary.title,
        hint: summary.hint,
        boards: Enum.map(rows, &board_name(boards, &1.system_pkg)),
        evidence: if(category == @missing_nif_category, do: evidence, else: []),
        triples: missing_triples(category, rows),
        log: log_excerpt(rows)
      }
    end)
  end

  defp failure_category(system), do: system.failure_category || @other_category

  defp board_rank(boards, pkg) do
    case boards do
      %{^pkg => {index, _name}} -> {0, index}
      _ -> {1, pkg}
    end
  end

  defp board_name(boards, pkg) do
    case boards do
      %{^pkg => {_index, name}} -> name
      _ -> String.replace_prefix(pkg, "nerves_system_", "")
    end
  end

  defp slug(category) do
    category
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  defp missing_triples(@missing_nif_category, rows),
    do: rows |> Enum.map(& &1.log_tail) |> TargetTriples.missing()

  defp missing_triples(_category, _rows), do: []

  # The last lines of the first board in the group that has a stored log, with
  # the first line that reads like the error marked. `nil` when none has one.
  defp log_excerpt(rows) do
    Enum.find_value(rows, fn
      %{system_pkg: pkg, log_tail: tail} when is_binary(tail) ->
        case tail |> String.trim_trailing() |> String.split(["\r\n", "\n"]) do
          [""] ->
            nil

          lines ->
            %{
              system_pkg: pkg,
              lines: SiteComponents.mark_first_hit(Enum.take(lines, -@log_excerpt_lines))
            }
        end

      _row ->
        nil
    end)
  end

  defp triples_line(triples), do: Enum.map_join(triples, ", ", &~s("#{&1}"))

  defp why_heading(groups) do
    boards = groups |> Enum.map(&length(&1.boards)) |> Enum.sum()
    "#{count_noun(length(groups), "cause")} on #{count_noun(boards, "board")}"
  end

  defp count_noun(1, noun), do: "1 #{noun}"
  defp count_noun(count, noun), do: "#{count} #{noun}s"

  # `native_components` is the worker's stored detection blob, written by
  # whichever worker version built the run, so `evidence` is narrowed to its
  # strings here; anything that is not a list of them gives no line.
  defp evidence(%{native_components: %{"evidence" => lines}}) when is_list(lines),
    do: Enum.filter(lines, &(is_binary(&1) and &1 != ""))

  defp evidence(_package), do: []

  defp dom_id(value), do: value |> String.replace("_", "-") |> String.replace("@", "-")

  defp format_last_run(nil), do: "not run"

  defp format_last_run(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> relative_time(dt)
      _ -> iso
    end
  end

  defp format_last_run(%DateTime{} = dt), do: relative_time(dt)
  defp format_last_run(other), do: to_string(other)

  defp relative_time(dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 0 -> Calendar.strftime(dt, "%b %-d, %Y %H:%M UTC")
      diff < 60 -> "just now"
      diff < 3600 -> "#{div(diff, 60)} min ago"
      diff < 86_400 -> "#{div(diff, 3600)} hr ago"
      diff < 2_592_000 -> "#{div(diff, 86_400)} days ago"
      true -> Calendar.strftime(dt, "%b %-d, %Y")
    end
  end

  defp github_candidate(url) do
    case URI.new(url) do
      {:ok, %URI{host: host, path: path}} when is_binary(host) ->
        if host == "github.com" or String.ends_with?(host, ".github.com"),
          do: [{path_depth(path), String.length(url), url}],
          else: []

      _ ->
        []
    end
  end

  @severity_rank %{"error" => 3, "warning" => 2, "info" => 1}

  # argus findings are internal for now: only an admin signed in with a
  # passkey -- the /admin gate, `RequireAdmin.check/2` -- sees the section, and
  # nobody else pays for the queries behind it.
  defp assign_argus(socket, name, session) do
    case RequireAdmin.check(socket.assigns[:current_user], session["login_method"]) do
      {:ok, _admin} ->
        socket
        |> assign(
          :argus,
          argus_view(Catalog.latest_argus(name), name, Catalog.ignored_fingerprints(name))
        )
        |> assign(:argus_floor, Portal.Settings.get().argus_min_severity)

      {:error, _} ->
        assign(socket, argus: nil, argus_floor: nil)
    end
  end

  # Well-formed `ok`, `error` and `skipped` results render. Anything else --
  # a run from before argus, a map missing its findings -- renders nothing.
  # Findings triaged as ignored are flagged so the template can tuck them away.
  defp argus_view(%{"status" => "ok", "findings" => findings} = argus, name, ignored)
       when is_list(findings) do
    %{
      argus
      | "findings" =>
          for(
            %{"severity" => s} = f <- findings,
            Map.has_key?(@severity_rank, s),
            do:
              f
              |> finding()
              |> Map.put("ignored?", MapSet.member?(ignored, FindingTriage.fingerprint(name, f)))
          )
    }
    |> Map.put(
      "analyses",
      argus |> Map.get("analyses") |> List.wrap() |> Enum.filter(&is_binary/1)
    )
  end

  defp argus_view(%{"status" => "error"} = argus, _name, _ignored), do: argus
  defp argus_view(%{"status" => "skipped"} = argus, _name, _ignored), do: argus
  defp argus_view(_, _name, _ignored), do: nil

  # Short, admin-facing label for why a skipped run has no findings -- see
  # `NccWorker.Argus.run/6` for what sets each reason.
  defp argus_skip_label("disabled"), do: "argus is disabled"
  defp argus_skip_label("not_requested"), do: "not requested for this package"
  defp argus_skip_label("host_compile_failed"), do: "the host build did not pass"
  defp argus_skip_label("no_beams"), do: "no compiled code to analyze"

  defp argus_skip_label("deps_get_failed"),
    do: "the package's own dependencies could not be fetched"

  defp argus_skip_label(_), do: "not run for this version"

  # Stored findings outlive the argus version that wrote them, so every field
  # the template prints is narrowed to the type it expects. Anything else is
  # dropped rather than allowed to raise during render.
  defp finding(f) do
    %{
      "severity" => f["severity"],
      "analysis" => text(f["analysis"]),
      "title" => text(f["title"]),
      "at_label" => text(f["at_label"]),
      "detail" => text(f["detail"]),
      "file" => text(f["file"]),
      "line" => if(is_integer(f["line"]), do: f["line"]),
      "help" => f["help"] |> List.wrap() |> Enum.filter(&is_binary/1),
      "related" =>
        for(
          %{} = r <- List.wrap(f["related"]),
          do: %{
            "label" => text(r["label"]),
            "file" => text(r["file"]),
            "line" => if(is_integer(r["line"]), do: r["line"])
          }
        )
    }
  end

  defp text(value) when is_binary(value), do: value
  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(_), do: nil

  defp visible_findings(findings, floor) do
    min = Map.fetch!(@severity_rank, Atom.to_string(floor))

    findings
    |> Enum.filter(&(is_map(&1) and Map.get(@severity_rank, &1["severity"], 0) >= min))
    |> Enum.sort_by(&(-Map.get(@severity_rank, &1["severity"], 0)))
  end

  defp finding_location(%{"file" => file, "line" => line})
       when is_binary(file) and is_integer(line),
       do: "#{file}:#{line}"

  defp finding_location(%{"file" => file}) when is_binary(file), do: file
  defp finding_location(_), do: nil

  defp severity_class("error"), do: "n-tag--error"
  defp severity_class("warning"), do: "n-tag--warning"
  defp severity_class(_), do: nil
end
