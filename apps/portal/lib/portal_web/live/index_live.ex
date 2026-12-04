defmodule PortalWeb.IndexLive do
  use PortalWeb, :live_view

  import PortalWeb.SiteComponents

  alias Portal.Catalog.BoardOrder
  alias Portal.Catalog.Browse
  alias Portal.Catalog.Verdict

  # The catalog was ~2,500 packages. Streaming all of them rendered a 3.6 MB
  # document, and because the search form is `phx-change`, every keystroke sent
  # a full stream reset of the same 3.6 MB back down the socket. A page at a
  # time keeps both the first paint and each search cheap.
  @page_size 60

  # The `verdict` and `kind` URL params, mapped to the atoms
  # `Portal.Catalog.Browse.filters()` takes. Never `String.to_atom/1` on user
  # input: an unlisted value (a typo, an old link, a bot's fuzzing) falls
  # through `Map.get/2`'s default to `nil`, the same as no filter at all.
  @verdict_params %{"compatible" => :compatible, "issues" => :issues, "assumed" => :assumed}
  @kind_params %{
    "c" => :c,
    "rust" => :rust,
    "zig" => :zig,
    "native_deps" => :native_deps,
    "pure" => :pure
  }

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
     )
     # Independent of the search box and the current filter selection: how
     # many packages each verdict chip would match overall (with an empty
     # search and no kind filter), so every chip's count is visible at once.
     # `Browse.verdict_counts/0` derives them from the same cached buckets
     # the filter reads, so a count always agrees with what clicking it shows.
     |> assign(:verdict_counts, Browse.verdict_counts())}
  end

  # The search term and the verdict/kind filters live in the URL so a
  # filtered list can be linked, and so that returning from a package page
  # lands back on the search and filters that found it rather than on the
  # unfiltered catalog.
  #
  # This is the only source of `q`/`verdict`/`kind`: the form and the chip
  # links patch the URL and let the patch come back through here, so typed,
  # clicked and pasted-link filtering all take exactly the same path.
  @impl true
  def handle_params(params, _uri, socket) do
    filters = %{
      verdict: Map.get(@verdict_params, params["verdict"]),
      kind: Map.get(@kind_params, params["kind"])
    }

    {:noreply, search(socket, params["q"] || "", filters)}
  end

  # `replace: true`, not a new history entry. The form is `phx-change`, so this
  # fires per keystroke (debounced 200ms) -- pushing would bury the page the
  # user arrived from under one entry per letter typed, and make the back
  # button spell the query out backwards.
  #
  # Replacing still leaves `?q=` in the address bar to copy, and still restores
  # the search when the browser comes back to this entry from a package page,
  # which is what "shareable" needs. The cost is that back no longer undoes a
  # search in place; it leaves the page. The active filters ride along
  # unchanged, same as a chip click keeps the current search term.
  @impl true
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, push_patch(socket, to: filter_path(q, socket.assigns.filters), replace: true)}
  end

  # One page from Postgres per click; see `Portal.Catalog.Browse`.
  #
  # Paging by offset means a package added ahead of the window between two
  # clicks shifts it by one, so the last card already shown comes back. That
  # repeat is idempotent, because the stream keys on the package name. A
  # placeholder whose build lands keeps its name, and so its position.
  def handle_event("load_more", _params, socket) do
    shown = socket.assigns.shown_count
    {next, count} = entries(socket.assigns.q, shown, socket.assigns.filters)

    {:noreply,
     socket
     |> assign(:package_count, count)
     |> assign(:shown_count, shown + length(next))
     |> stream(:packages, next)}
  end

  defp search(socket, q, filters) do
    {page, count} = entries(q, 0, filters)

    socket
    |> assign(:q, q)
    |> assign(:filters, filters)
    |> assign(:package_count, count)
    |> assign(:shown_count, length(page))
    |> stream(:packages, page, reset: true)
  end

  # The URL for `q` and `filters` together: whichever of `q=`, `verdict=` and
  # `kind=` are non-blank, in that order, so a chip click keeps the current
  # search and the other filter, and a search keeps the current filters.
  defp filter_path(q, filters) do
    params =
      [q: blank(q), verdict: filters.verdict, kind: filters.kind]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    if params == [], do: ~p"/packages", else: ~p"/packages?#{params}"
  end

  defp filtered?(filters), do: filters.verdict != nil or filters.kind != nil

  defp blank(""), do: nil
  defp blank(q), do: q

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
            <div class="n-packages__aside">
              <p>
                {delimit(@package_count)} Hex packages. Native code is built into firmware for each board. Pure Elixir is assumed compatible without a build.
              </p>
              <%!-- The site's one standing link to the scan form besides the
                   footer: the header no longer carries it. --%>
              <p id="packages-request-scan" class="n-packages__ask">
                Missing a package?
                <a class="n-arrow" href={~p"/request-scan"}>
                  Request a scan <span aria-hidden="true">→</span>
                </a>
              </p>
            </div>
          </div>

          <form
            id="package-search"
            phx-change="search"
            phx-hook=".SlashFocus"
            class="n-packages__search"
          >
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
                aria-keyshortcuts="/"
              />
              <kbd class="n-kbd" aria-hidden="true">/</kbd>
            </div>
          </form>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".SlashFocus">
            // `/` focuses the search field, as the hint beside it says (and
            // keeps Firefox from opening its quick find). Not while the visitor
            // is typing in a field, and not with Ctrl, Alt or Meta held: those
            // are other shortcuts. Shift is allowed, because some keyboard
            // layouts need it to type `/` at all.
            export default {
              mounted() {
                this.onKey = e => {
                  if (e.key !== "/" || e.ctrlKey || e.altKey || e.metaKey) return
                  if (e.defaultPrevented || e.isComposing) return
                  const t = e.target
                  if (t instanceof Element && (t.matches("input, textarea, select") || t.isContentEditable)) return
                  const input = this.el.querySelector("input[type=search]")
                  if (!input) return
                  e.preventDefault()
                  input.focus()
                  input.select()
                }
                window.addEventListener("keydown", this.onKey)
              },
              destroyed() {
                window.removeEventListener("keydown", this.onKey)
              }
            }
          </script>

          <div class="n-filters">
            <div class="n-fgroup" role="group" aria-label="Verdict">
              <.link
                :for={chip <- verdict_chips(@q, @filters, @verdict_counts)}
                patch={chip.href}
                aria-current={chip.active? && "true"}
                class={["n-chip", chip.active? && "is-on"]}
              >
                {chip.label} <span class="n-chip__n">{delimit(chip.count)}</span>
              </.link>
            </div>
            <span class="n-fdivider" aria-hidden="true"></span>
            <div class="n-fgroup" role="group" aria-label="Kind">
              <.link
                :for={chip <- kind_chips(@q, @filters)}
                patch={chip.href}
                aria-current={chip.active? && "true"}
                class={["n-chip", chip.active? && "is-on"]}
              >
                {chip.label}
              </.link>
            </div>
          </div>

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

            <div :if={@package_count == 0} id="packages-empty" class="n-packages__empty">
              <span class="n-note">nothing on the bench for that</span>
              <p :if={@q == ""}>No package matches these filters.</p>
              <p :if={@q != ""}>
                No package matches “{@q}”<span :if={filtered?(@filters)}> with these filters</span>.
                If it is on Hex, request a scan.
              </p>
              <div class="n-packages__empty-actions">
                <a class="n-btn n-btn--sm" href={~p"/request-scan"}>Request a scan</a>
                <.link
                  :if={filtered?(@filters)}
                  patch={filter_path(@q, %{verdict: nil, kind: nil})}
                  class="n-btn n-btn--sm n-btn--ghost"
                >
                  Clear filters
                </.link>
              </div>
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

  # One ledger row, in one of four shapes (`row_shape/1`):
  #
  #   * `:grid`, a built package: its board grid, "Builds" score and verdict.
  #   * `:placeholder`, a name with a queued or failed first build and no
  #     catalog row: only a status pill, since it has no run to grid.
  #   * `:assumed`, a pure-Elixir or registry-assessed package: a "no native
  #     code" line in the grid's place, since there is no Nerves board to
  #     build it for.
  #   * `:tooling`, Nerves tooling (`Portal.Catalog.ToolingSkip`), never
  #     built: one "not checked" line, and no kind.
  #
  # The pill is the card's `Portal.Catalog.Verdict`, the same rule the
  # verdict filter sorts by.
  attr :id, :string, required: true
  attr :item, :map, required: true

  defp package_row(assigns) do
    shape = row_shape(assigns.item)
    cells = if shape == :grid, do: BoardOrder.cells(assigns.item.systems), else: []
    {passing, built} = if cells == [], do: {0, 0}, else: BoardOrder.score(cells)

    assigns =
      assigns
      |> assign(:shape, shape)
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
        <%= case @shape do %>
          <% :placeholder -> %>
          <% :assumed -> %>
            <span class="n-assumed">no native code · no firmware build needed</span>
          <% :tooling -> %>
            <span class="n-assumed n-assumed--neutral">Nerves tooling · not checked</span>
          <% :grid -> %>
            <.target_grid cells={@cells} bar_label={"#{@passing} of #{@built} boards build"} />
        <% end %>
      </span>
      <span class="n-prow__builds">{if @built > 0, do: "#{@passing}/#{@built}"}</span>
      <span class="n-prow__verdict">
        <%= if @shape == :placeholder do %>
          <.status_pill status={placeholder_status(@item)} label={placeholder_label(@item)} />
        <% else %>
          <.verdict_pill verdict={pill_verdict(@item.verdict)} />
        <% end %>
      </span>
      <span class="n-prow__checked">{@checked}</span>
    </div>
    """
  end

  # -- entries ---------------------------------------------------------------

  defp entries(q, offset, filters) do
    {entries, count} = Browse.page(q, offset, @page_size, filters)
    {Enum.map(entries, &Map.put(&1, :href, ~p"/packages/#{&1.name}")), count}
  end

  # -- filter chips ------------------------------------------------------------

  # id, label, and the chip's overall count (independent of @q and the
  # current filter selection -- see `verdict_counts/0`).
  @verdict_chip_defs [
    {nil, "All", :all},
    {:compatible, "Compatible", :compatible},
    {:issues, "Issues", :issues},
    {:assumed, "Assumed", :assumed}
  ]

  @kind_chip_defs [
    {nil, "Any kind"},
    {:c, "C NIF"},
    {:rust, "Rust NIF"},
    {:zig, "Zig NIF"},
    {:native_deps, "Native deps"},
    {:pure, "Pure Elixir"}
  ]

  defp verdict_chips(q, filters, counts) do
    for {id, label, count_key} <- @verdict_chip_defs do
      active? = filters.verdict == id

      %{
        label: label,
        count: Map.fetch!(counts, count_key),
        href: filter_path(q, %{filters | verdict: id}),
        active?: active?
      }
    end
  end

  defp kind_chips(q, filters) do
    for {id, label} <- @kind_chip_defs do
      active? = filters.kind == id

      %{
        label: label,
        href: filter_path(q, %{filters | kind: id}),
        active?: active?
      }
    end
  end

  # -- row helpers -------------------------------------------------------------

  # A placeholder's pill comes from its `summary_status` ("queued" or
  # "error"): it has no run, so there is no verdict or board grid to read.
  defp placeholder_status(%{summary_status: "error"}), do: "fail"
  defp placeholder_status(_item), do: "unknown"

  defp placeholder_label(%{summary_status: "error"}), do: "build failed"
  defp placeholder_label(_item), do: "in queue"

  # The row's layout comes from the package's basis, so a package with no
  # boards to build never draws an empty grid, whatever its verdict.
  defp row_shape(%{placeholder?: true}), do: :placeholder

  defp row_shape(item) do
    basis = Verdict.basis(item.native)

    cond do
      Verdict.assumed_basis?(basis) -> :assumed
      basis == "nerves_tooling" -> :tooling
      true -> :grid
    end
  end

  # A package with no results yet has nothing checked: the pill says so.
  defp pill_verdict(:none), do: :not_checked
  defp pill_verdict(verdict), do: verdict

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
