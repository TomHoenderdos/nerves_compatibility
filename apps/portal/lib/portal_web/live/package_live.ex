defmodule PortalWeb.PackageLive do
  use PortalWeb, :live_view

  alias Portal.Catalog
  alias Portal.Catalog.FindingTriage
  alias PortalWeb.Plugs.RequireAdmin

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
         |> assign(:verdict, verdict(systems))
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
  def render(%{package: nil} = assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:packages} current_user={@current_user}>
      <section id="package-pending" class="space-y-8">
        <a
          href={~p"/packages"}
          class="inline-flex items-center gap-1.5 text-sm font-medium text-base-content/60 transition hover:text-base-content"
        >
          <.icon name="hero-chevron-left-mini" class="size-4" /> All packages
        </a>

        <PortalWeb.UI.page_header title={@name}>
          <:subtitle>No build results yet.</:subtitle>
          <:actions>
            <.upstream_link href={@hex_url} label="Hex" />
          </:actions>
        </PortalWeb.UI.page_header>

        <div class="rounded-2xl border border-base-300 bg-base-100 p-5 shadow-sm">
          <PortalWeb.BuildProgress.build_progress progress={@progress} />
        </div>
      </section>
    </Layouts.site>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:packages} current_user={@current_user}>
      <section class="space-y-8">
        <a
          href={~p"/packages"}
          class="inline-flex items-center gap-1.5 text-sm font-medium text-base-content/60 transition hover:text-base-content"
        >
          <.icon name="hero-chevron-left-mini" class="size-4" /> All packages
        </a>

        <PortalWeb.UI.page_header title={@name}>
          <:subtitle>{@package.description || "No description"}</:subtitle>
          <:actions>
            <img src={@badge_url} alt={"#{@name} #{@badge_alt} badge"} class="h-6" />
          </:actions>
        </PortalWeb.UI.page_header>

        <%!--
        Both URLs are derived from the package name rather than stored, because
        hex.pm and hexdocs.pm both mint them that way for every published
        package. `rel="noopener"` on `target="_blank"`: without it the opened tab
        gets a live `window.opener` handle back to this one.
        --%>
        <div class="flex flex-wrap items-center gap-2">
          <.upstream_link href={@hex_url} label="Hex" />
          <.upstream_link href={@docs_url} label="Docs" />
          <.upstream_link :if={@github_url} href={@github_url} label="GitHub" />
        </div>

        <%!--
        Rendered only when hex.pm listed someone. An empty list is both "we
        have not fetched this package yet" and "hex.pm returned no owners", and
        neither is worth a line that says nobody maintains it.
        --%>
        <p :if={@owners != []} class="text-sm text-base-content/60">
          Maintained on Hex by
          <span :for={{owner, index} <- Enum.with_index(@owners)}>
            <span :if={index > 0}>, </span><a
              href={"https://hex.pm/users/#{owner}"}
              target="_blank"
              rel="noopener"
              class="font-medium text-base-content/80 hover:text-primary hover:underline"
            >{owner}</a>
          </span>
        </p>

        <p :if={@memory_line} id="package-memory" class="text-sm text-base-content/60">
          {@memory_line}
        </p>

        <section
          :if={@progress}
          id="package-new-build"
          class="space-y-4 rounded-2xl border border-base-300 bg-base-100 p-5 shadow-sm"
        >
          <h2 class="text-sm font-semibold text-base-content">New build</h2>
          <PortalWeb.BuildProgress.build_progress progress={@progress} first_build?={false} />
        </section>

        <div class="grid gap-3 sm:grid-cols-3">
          <PortalWeb.UI.stat_card label="Latest version" value={@package.latest_version || "unknown"} />
          <PortalWeb.UI.stat_card label="Last run" value={format_last_run(@package.last_run_at)} />
          <PortalWeb.UI.stat_card label="Checks" value={to_string(length(@systems))} />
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
            "space-y-2 rounded-xl border p-4 text-sm",
            @verdict == :compatible && "border-success/30 bg-success/5",
            @verdict == :issues && "border-warning/30 bg-warning/5",
            @verdict == :not_checked && "border-base-300 bg-base-200/50"
          ]}
        >
          <p class="font-medium text-base-content">{verdict_text(@verdict, @systems)}</p>
          <details id="compatibility-explainer" class="text-base-content/70">
            <summary class="cursor-pointer text-xs font-medium text-base-content/60 hover:text-base-content">
              What does Nerves compatibility mean?
            </summary>
            <div class="mt-2 space-y-2">
              <p>
                <a href="https://nerves-project.org" target="_blank" rel="noopener" class="link">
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
          class="rounded-xl border border-base-300 bg-base-200/50 p-4 text-sm text-base-content/80"
        >
          Assumed compatible: this package and its resolved dependencies passed host compilation
          and were identified as pure Elixir. No firmware targets were built.
        </p>

        <p
          :if={Enum.any?(@systems, &(&1.system_pkg == "registry_deps"))}
          id="compatibility-assumption"
          class="rounded-xl border border-base-300 bg-base-200/50 p-4 text-sm text-base-content/80"
        >
          Assumed compatible: no package in this release's dependency closure on hex.pm uses
          native code. Nothing was compiled.
        </p>

        <div
          id="package-results"
          class="overflow-hidden rounded-2xl border border-base-300 bg-base-100 shadow-sm"
        >
          <table class="w-full text-left text-sm">
            <thead class="border-b border-base-300 bg-base-200/60 text-xs uppercase tracking-wide text-base-content/60">
              <tr>
                <th class="px-5 py-3">Target / check</th>
                <th class="px-5 py-3">Status</th>
                <th class="px-5 py-3">Firmware size</th>
                <th class="px-5 py-3">Run</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-base-200">
              <tr
                :for={system <- @systems}
                id={"system-#{dom_id(system.system_pkg)}"}
                class="transition hover:bg-base-200/40"
              >
                <td class="px-5 py-4">
                  <div class="font-mono font-medium text-base-content">
                    {system_label(system.system_pkg)}
                  </div>
                  <div :if={not assessment?(system.system_pkg)} class="text-base-content/50">
                    {system.system_version || "host"}
                  </div>
                  <div
                    :if={system.carried_from_run_id}
                    class="text-xs text-base-content/50"
                    title="This target was not rebuilt in the latest run; the result is from an earlier build of the same version."
                  >
                    {carried_label(system.carried_at)}
                  </div>
                  <.link
                    :if={system.status in ["fail", "error"]}
                    id={"log-link-#{dom_id(system.system_pkg)}"}
                    navigate={~p"/packages/#{@name}/log/#{system.system_pkg}"}
                    class="mt-1 inline-flex items-center gap-1 text-xs font-medium text-primary hover:underline"
                  >
                    <.icon name="hero-document-text-mini" class="size-3.5" /> View log
                  </.link>
                </td>
                <td class="px-5 py-4">
                  <PortalWeb.UI.status_badge status={system.status} />
                </td>
                <td class="px-5 py-4 font-mono text-base-content/70">
                  {system.firmware_size_bytes || "—"}
                </td>
                <td class="px-5 py-4 font-mono text-xs text-base-content/40">
                  <div>{system.run_id}</div>
                  <div :if={system.arch} title="The architecture this run built on">
                    {system.arch}
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <section
          :if={@argus}
          id="argus"
          class="space-y-4 rounded-2xl border border-base-300 bg-base-100 p-5 shadow-sm"
        >
          <div>
            <div class="flex items-center gap-2">
              <h2 class="text-sm font-semibold text-base-content">OTP analysis</h2>
              <span class="badge badge-sm badge-ghost">admins only</span>
            </div>
            <%!-- One line per text node: a line break inside the <a> renders as a space before the full stop. --%>
            <p class="mt-1 text-sm text-base-content/60">
              Static analysis of the compiled beams, advisory — by <a
                href="https://hex.pm/packages/argus_beam"
                target="_blank"
                rel="noopener"
                class="link"
              >argus_beam {@argus["version"]}</a>.
              It does not affect the compatibility result.
            </p>
          </div>

          <%= cond do %>
            <% @argus["status"] == "error" -> %>
              <p class="text-sm text-base-content/70">Analysis could not run for this version.</p>
              <p class="font-mono text-xs text-base-content/50">{@argus["error"]}</p>
            <% @argus["status"] == "skipped" -> %>
              <p class="text-sm text-base-content/70">
                Analysis was skipped: {argus_skip_label(@argus["reason"])}.
              </p>
            <% true -> %>
              <% visible = visible_findings(@argus["findings"], @argus_floor) %>
              <p :if={visible == []} class="text-sm text-base-content/70">
                No findings at {@argus_floor} or above for: {Enum.join(
                  List.wrap(@argus["analyses"]),
                  ", "
                )}
              </p>
              <% {ignored, shown} = Enum.split_with(visible, & &1["ignored?"]) %>
              <ul :if={shown != []} class="divide-y divide-base-200">
                <.argus_finding
                  :for={{finding, i} <- Enum.with_index(shown)}
                  id={"argus-finding-#{i}"}
                  finding={finding}
                />
              </ul>
              <details :if={ignored != []} id="argus-ignored" class="text-sm">
                <summary class="cursor-pointer text-xs text-base-content/50">
                  {length(ignored)} ignored
                </summary>
                <ul class="divide-y divide-base-200 opacity-60">
                  <.argus_finding
                    :for={{finding, i} <- Enum.with_index(ignored)}
                    id={"argus-ignored-#{i}"}
                    finding={finding}
                  />
                </ul>
              </details>
              <p :if={@argus["truncated"]} class="text-xs text-base-content/50">
                Showing the first 200 findings argus reported.
              </p>
          <% end %>
        </section>

        <div class="space-y-4 rounded-2xl border border-base-300 bg-base-100 p-5 shadow-sm">
          <div>
            <h2 class="text-sm font-semibold text-base-content">Add this badge to your README</h2>
            <p class="mt-1 text-sm text-base-content/60">
              It updates itself as {@name}'s compatibility is reassessed.
            </p>
          </div>

          <img src={@badge_url} alt={"#{@name} #{@badge_alt} badge"} class="h-6" />

          <.badge_snippet label="Markdown" snippet={@badge_markdown} />
          <.badge_snippet label="HTML" snippet={@badge_html} />
        </div>
      </section>
    </Layouts.site>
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
    <li
      id={@id}
      class="py-3"
    >
      <div class="flex flex-wrap items-center gap-2">
        <span class={["badge badge-sm", severity_class(@finding["severity"])]}>
          {@finding["severity"]}
        </span>
        <span class="font-medium text-base-content">{@finding["title"]}</span>
        <span class="badge badge-sm badge-outline font-mono">{@finding["analysis"]}</span>
      </div>
      <div
        :if={finding_location(@finding)}
        class="mt-1 font-mono text-xs text-base-content/60"
      >
        {finding_location(@finding)}
      </div>
      <details class="mt-1 text-sm text-base-content/70">
        <summary class="cursor-pointer text-xs">Details</summary>
        <p :if={@finding["at_label"]}>{@finding["at_label"]}</p>
        <p :if={@finding["detail"]} class="mt-1">{@finding["detail"]}</p>
        <ul :if={@finding["help"] not in [nil, []]} class="mt-1 list-disc pl-5">
          <li :for={hint <- List.wrap(@finding["help"])}>{hint}</li>
        </ul>
        <ul
          :if={is_list(@finding["related"]) and @finding["related"] != []}
          class="mt-1 font-mono text-xs"
        >
          <li :for={rel <- @finding["related"]}>
            {rel["label"]} — {finding_location(rel)}
          </li>
        </ul>
      </details>
    </li>
    """
  end

  attr :href, :string, required: true
  attr :label, :string, required: true

  defp upstream_link(assigns) do
    ~H"""
    <a
      href={@href}
      target="_blank"
      rel="noopener"
      class="inline-flex items-center gap-1.5 rounded-lg border border-base-300 bg-base-100 px-3 py-1.5 text-sm font-medium text-base-content/70 transition hover:border-primary hover:text-primary"
    >
      {@label}
      <.icon name="hero-arrow-top-right-on-square-mini" class="size-3.5" />
    </a>
    """
  end

  attr :label, :string, required: true
  attr :snippet, :string, required: true

  defp badge_snippet(assigns) do
    ~H"""
    <div class="space-y-1.5">
      <div class="flex items-center justify-between gap-3">
        <span class="text-xs font-medium uppercase tracking-wide text-base-content/50">
          {@label}
        </span>
        <button
          type="button"
          phx-hook=".CopyToClipboard"
          id={"copy-#{String.downcase(@label)}"}
          data-copy={@snippet}
          class="inline-flex items-center gap-1.5 rounded-lg border border-base-300 px-2.5 py-1 text-xs font-medium text-base-content/70 transition hover:border-primary hover:text-primary"
        >
          <span data-copy-label>Copy</span>
        </button>
      </div>
      <%!--
      `readonly` rather than a <pre>: it keeps the text selectable and
      keyboard-copyable for anyone the clipboard hook cannot serve -- no JS, an
      insecure context, or a denied clipboard permission. Selecting it all on
      click used to be a plain `onclick="this.select()"` attribute, but CSP's
      `script-src` has no `nonce` mechanism for inline event-handler
      attributes (only for `<script>` elements), so a strict policy blocks it
      outright; `.SelectOnClick` below does the same thing from the bundle.
      --%>
      <input
        type="text"
        readonly
        value={@snippet}
        phx-hook=".SelectOnClick"
        id={"snippet-#{String.downcase(@label)}"}
        class="w-full rounded-lg border border-base-300 bg-base-200/50 px-3 py-2 font-mono text-xs text-base-content/80 outline-none focus:border-primary"
      />
    </div>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyToClipboard">
      export default {
        mounted() {
          const label = this.el.querySelector("[data-copy-label]")
          const original = label.textContent

          this.el.addEventListener("click", async () => {
            try {
              await navigator.clipboard.writeText(this.el.dataset.copy)
              label.textContent = "Copied"
            } catch {
              // Insecure context, or the user denied clipboard access. The
              // input beside the button is still selectable, so say what to do
              // rather than failing silently.
              label.textContent = "Select and copy"
            }
            clearTimeout(this.resetTimer)
            this.resetTimer = setTimeout(() => (label.textContent = original), 2000)
          })
        },
        destroyed() {
          clearTimeout(this.resetTimer)
        }
      }
    </script>

    <script :type={Phoenix.LiveView.ColocatedHook} name=".SelectOnClick">
      export default {
        mounted() {
          this.el.addEventListener("click", () => this.el.select())
        }
      }
    </script>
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

  # Same three-way split as the badge (`PortalWeb.CatalogApiController`), so
  # the page never contradicts the image at its top. `:assumed` covers the two
  # assessments that pass without a firmware build; they have their own copy.
  defp verdict(systems) do
    statuses = Enum.map(systems, & &1.status)

    cond do
      statuses == [] -> :none
      Enum.all?(statuses, &(&1 == "skipped")) -> :not_checked
      basis(systems) in ["pure_elixir", "registry_deps"] -> :assumed
      Enum.all?(statuses, &(&1 == "pass")) -> :compatible
      true -> :issues
    end
  end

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

  # `package.systems` comes from the schema-v2 JSON shape
  # (`Portal.Catalog.latest_by_pkg_json/1`), which does not carry
  # `carried_from_run_id` -- that column is only on `latest_system_results/1`,
  # read separately here so the public JSON API keeps its documented shape.
  # The source runs' `finished_at` dates the carried rows, one query for all.
  defp systems(package, name) do
    carried_from =
      name
      |> Catalog.latest_system_results()
      |> List.wrap()
      |> Map.new(&{&1.system_pkg, &1.carried_from_run_id})

    finished_at =
      carried_from
      |> Map.values()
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
      source = Map.get(carried_from, system.system_pkg)

      system
      |> Map.put(:carried_from_run_id, source)
      |> Map.put(:carried_at, Map.get(finished_at, source))
      |> Map.put(:arch, Map.get(arch, system.run_id))
    end)
    |> Enum.sort_by(& &1.system_pkg)
  end

  # A calendar date, not `relative_time/1`: "from the 3 days ago build" does
  # not read, and the date is what tells two carried results apart.
  defp carried_label(%DateTime{} = dt),
    do: "from the #{Calendar.strftime(dt, "%b %-d, %Y")} build"

  defp carried_label(_unknown), do: "from an earlier build"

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

  defp severity_class("error"), do: "badge-error"
  defp severity_class("warning"), do: "badge-warning"
  defp severity_class(_), do: "badge-ghost"
end
