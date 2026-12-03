defmodule PortalWeb.IndexLive do
  use PortalWeb, :live_view

  import PortalWeb.SiteComponents

  alias Portal.Catalog.BoardOrder
  alias Portal.Catalog.Browse

  # The catalog was ~2,500 packages. Streaming all of them rendered a 3.6 MB
  # document, and because the search form is `phx-change`, every keystroke sent
  # a full stream reset of the same 3.6 MB back down the socket. A page at a
  # time keeps both the first paint and each search cheap.
  @page_size 60

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> stream_configure(:packages,
       dom_id: fn entry ->
         if entry.placeholder?, do: "placeholder-#{entry.name}", else: "package-#{entry.name}"
       end
     )
     |> assign(:page_title, "Packages")
     |> assign(
       :page_description,
       "Search every Hex package built against Nerves systems and see, per system, " <>
         "whether it produces working firmware."
     )}
  end

  # The search term lives in the URL so a filtered list can be linked, and so
  # that returning from a package page lands back on the search that found it
  # rather than on the unfiltered catalog.
  #
  # This is the only source of `q`: the form handler patches the URL and lets
  # the patch come back through here, so a typed search and a pasted link take
  # exactly the same path.
  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, search(socket, params["q"] || "")}
  end

  # `replace: true`, not a new history entry. The form is `phx-change`, so this
  # fires per keystroke (debounced 200ms) -- pushing would bury the page the
  # user arrived from under one entry per letter typed, and make the back
  # button spell the query out backwards.
  #
  # Replacing still leaves `?q=` in the address bar to copy, and still restores
  # the search when the browser comes back to this entry from a package page,
  # which is what "shareable" needs. The cost is that back no longer undoes a
  # search in place; it leaves the page.
  @impl true
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, push_patch(socket, to: path_for(q), replace: true)}
  end

  # One page from Postgres per click; see `Portal.Catalog.Browse`.
  #
  # Paging by offset means a package added ahead of the window between two
  # clicks shifts it by one, so the last card already shown comes back. That
  # repeat is idempotent, because the stream keys on the package name. A
  # placeholder whose build lands keeps its name, and so its position.
  def handle_event("load_more", _params, socket) do
    shown = socket.assigns.shown_count
    {next, count} = entries(socket.assigns.q, shown)

    {:noreply,
     socket
     |> assign(:package_count, count)
     |> assign(:shown_count, shown + length(next))
     |> stream(:packages, next)}
  end

  defp search(socket, q) do
    {page, count} = entries(q, 0)

    socket
    |> assign(:q, q)
    |> assign(:package_count, count)
    |> assign(:shown_count, length(page))
    |> stream(:packages, page, reset: true)
  end

  defp path_for(""), do: ~p"/packages"
  defp path_for(q), do: ~p"/packages?#{[q: q]}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:packages} current_user={@current_user}>
      <div class="n-wrap n-section">
        <div class="n-packages">
          <div class="n-section-head">
            <div class="n-packages__head">
              <span class="n-eyebrow">Catalog</span>
              <h1 class="n-h2">Packages</h1>
            </div>
            <p class="n-packages__aside">
              {delimit(@package_count)} Hex packages. Native code is built into firmware for each board. Pure Elixir is assumed compatible without a build.
            </p>
          </div>

          <form id="package-search" phx-change="search" class="n-packages__search">
            <label for="q" class="sr-only">Search packages</label>
            <div class="n-field">
              <svg width="20" height="20" viewBox="0 0 20 20" aria-hidden="true">
                <circle cx="9" cy="9" r="6" fill="none" stroke="currentColor" stroke-width="2" />
                <path d="m14 14 4 4" stroke="currentColor" stroke-width="2" stroke-linecap="round" />
              </svg>
              <input
                id="q"
                name="q"
                value={@q}
                type="search"
                phx-debounce="200"
                placeholder="Search packages by name"
              />
              <span class="n-kbd">/</span>
            </div>
          </form>

          <div id="packages-card" class="n-ink-card n-packages__card">
            <.grid_legend id="packages-legend" />

            <div class="n-prow n-prow--head">
              <span class="n-lab">Package</span>
              <span class="n-lab n-prow__kind">Kind</span>
              <.grid_header />
              <span
                class="n-lab n-tip n-tip--label n-prow__builds"
                data-tip="Boards that build, of the boards built"
              >
                Builds
              </span>
              <span class="n-lab">Verdict</span>
              <span class="n-lab n-prow__checked">Checked</span>
            </div>

            <%!--
            Scrolling to the bottom of the table loads the next page. LiveView's
            InfiniteScroll hook throttles this itself, at a hardcoded 500ms --
            `phx-throttle` is not read on this path, so do not add one and expect
            it to matter.

            The button below is not redundant. The hook only fires from a scroll
            event, so a window tall enough to show the whole page never triggers
            it, and it needs JS at all; the button is what those cases and
            keyboard users get.
            --%>
            <div
              id="packages"
              phx-update="stream"
              phx-viewport-bottom={@shown_count < @package_count && "load_more"}
            >
              <.package_row :for={{id, item} <- @streams.packages} id={id} item={item} />
            </div>
          </div>

          <div class="n-packages__footer">
            <span class="n-lab">
              Showing <span>{@shown_count}</span> of <span>{@package_count}</span>
            </span>
            <button
              :if={@shown_count < @package_count}
              type="button"
              phx-click="load_more"
              class="n-btn n-btn--ghost"
            >
              Load more <span class="n-packages__left">({@package_count - @shown_count} left)</span>
            </button>
          </div>
        </div>
      </div>
    </Layouts.site>
    """
  end

  # One ledger row: a catalog package's board grid, "Builds" score and verdict,
  # or a placeholder's status pill (Ruling R2), or an assumed-compatible
  # package's "no native code" tag in the grid's place (no Nerves board to
  # build for a pure-Elixir or registry-assessed package).
  attr :id, :string, required: true
  attr :item, :map, required: true

  defp package_row(assigns) do
    assumed? = pure_elixir?(assigns.item.native)

    cells =
      if assigns.item.placeholder? or assumed?,
        do: [],
        else: BoardOrder.cells(assigns.item.systems)

    {passing, built} = if cells == [], do: {0, 0}, else: BoardOrder.score(cells)

    assigns =
      assigns
      |> assign(:assumed?, assumed?)
      |> assign(:cells, cells)
      |> assign(:passing, passing)
      |> assign(:built, built)
      |> assign(:checked, format_checked(assigns.item.checked_at))

    ~H"""
    <div id={@id} class="n-prow n-prow--body">
      <div class="n-prow__name">
        <span class="n-prow__title">
          <a class="n-pname" href={@item.href} title={@item.name}>{@item.name}</a>
          <span :if={@item.version} class="n-pversion">{@item.version}</span>
        </span>
        <span class="n-pdesc">{@item.description}</span>
      </div>
      <span class="n-prow__kind"><.kind_tag native={@item.native} /></span>
      <span class="n-prow__grid">
        <%= cond do %>
          <% @item.placeholder? -> %>
          <% @assumed? -> %>
            <span class="n-assumed">no native code · no firmware build needed</span>
          <% true -> %>
            <.target_grid cells={@cells} bar_label={"#{@passing} of #{@built} boards build"} />
        <% end %>
      </span>
      <span class="n-prow__builds">{if @built > 0, do: "#{@passing}/#{@built}"}</span>
      <span class="n-prow__verdict">
        <%= if @item.placeholder? do %>
          <.status_pill status={placeholder_status(@item)} label={placeholder_label(@item)} />
        <% else %>
          <.verdict_pill verdict={verdict_for(@item, @assumed?)} />
        <% end %>
      </span>
      <span class="n-prow__checked">{@checked}</span>
    </div>
    """
  end

  # -- entries ---------------------------------------------------------------

  defp entries(q, offset) do
    {entries, count} = Browse.page(q, offset, @page_size)
    {Enum.map(entries, &Map.put(&1, :href, ~p"/packages/#{&1.name}")), count}
  end

  # -- row helpers -------------------------------------------------------------

  # Ruling R2: a placeholder's pill comes from its `summary_status` ("queued"
  # or "error"), not from a board grid it has no run to compute.
  defp placeholder_status(%{summary_status: "error"}), do: "fail"
  defp placeholder_status(_item), do: "unknown"

  defp placeholder_label(%{summary_status: "error"}), do: "build failed"
  defp placeholder_label(_item), do: "in queue"

  # Pure Elixir and registry-assessed packages are assumed compatible without
  # a firmware build, the same basis values `kind_tag/1` reads as "pure
  # Elixir".
  defp pure_elixir?(native) when is_map(native),
    do: native["compatibility_basis"] in ["pure_elixir", "registry_deps"]

  defp pure_elixir?(_native), do: false

  defp verdict_for(_item, true), do: :assumed
  defp verdict_for(%{summary_status: "pass"}, false), do: :compatible
  defp verdict_for(%{summary_status: status}, false) when status in ["fail", "error"], do: :issues
  defp verdict_for(_item, false), do: :not_checked

  defp format_checked(nil), do: nil
  defp format_checked(%DateTime{} = dt), do: Calendar.strftime(dt, "%-d %b")

  # Thousands separators for the package count in the aside ("23,600 Hex
  # packages"), with no dependency pulled in just for this.
  defp delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
