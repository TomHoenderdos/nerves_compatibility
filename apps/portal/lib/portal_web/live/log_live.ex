defmodule PortalWeb.LogLive do
  @moduledoc """
  One build log, for one system of a package's latest run.

  Deep-linkable, so a maintainer can paste the URL into an issue.

  Two rules govern this page, and both come from the content being compile
  output from an unreviewed third-party Hex package:

    * The filter is a case-insensitive substring, never a regex. A
      user-supplied pattern is a ReDoS against this LiveView process.
    * Nothing here uses `raw/1`. HEEx escapes every interpolation, and that is
      the only thing standing between a package's log and the browser.

  Every line that names an error (`PortalWeb.SiteComponents.log_hit?/2`) is
  marked in the `--night` panel (`.n-log`, `site.css`), not only the first:
  this is the full log and the reader filters it down. The mark is worked
  out once per line at mount, with the downcased copy the filter uses.
  """

  use PortalWeb, :live_view

  import PortalWeb.SiteComponents, only: [status_pill: 1, log_hit?: 2, log_hit_pattern: 0]

  alias Portal.Catalog

  @impl true
  def mount(%{"name" => name, "system" => system}, _session, socket) do
    case Catalog.system_log(name, system) do
      {:ok, log} ->
        lines = number_lines(log.body)

        {:ok,
         socket
         |> assign(:page_title, "#{name} build log — #{system}")
         |> assign(
           :page_description,
           "Full Nerves firmware build log for #{name} on #{system}."
         )
         |> assign(:name, name)
         |> assign(:log, log)
         |> assign(:filter, "")
         |> assign(:lines, lines)
         |> assign(:line_count, length(lines))
         |> assign(:number_width, number_width(length(lines)))
         |> assign(:first_hit, first_hit(lines))
         |> assign(:visible, lines)}

      :error ->
        {:ok,
         socket
         |> put_flash(:error, "No stored build log for that system")
         |> push_navigate(to: ~p"/packages/#{name}")}
    end
  end

  @impl true
  def handle_event("filter", %{"filter" => query}, socket) when is_binary(query) do
    visible = filter_lines(socket.assigns.lines, query)

    {:noreply,
     socket
     |> assign(:filter, query)
     |> assign(:visible, visible)
     |> assign(:first_hit, first_hit(visible))}
  end

  # `phx-change` payloads are decoded by `Plug.Conn.Query`, so `filter[a]=b`
  # arrives as a map and `filter` can be missing entirely. Without this clause
  # the crash remounts the view, which re-runs the queries and re-splits a log
  # body of up to 800 KB into ~16k line tuples — an unauthenticated loop the
  # caller controls.
  def handle_event("filter", _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:packages} current_user={@current_user} wide>
      <div class="n-wrap n-section--tight">
        <div class="n-page">
          <div id="log-head" class="n-page__head">
            <a href={~p"/packages/#{@name}"} class="n-arrow n-page__back">
              <span aria-hidden="true">←</span> {@name}
            </a>
            <span class="n-eyebrow">Build log</span>
            <h1 class="n-h2 n-logpage__title">{@log.system_pkg}</h1>
            <p class="n-logpage__meta">
              <span>{@name} {@log.version_tested}</span>
              <span aria-hidden="true">·</span>
              <.status_pill status={@log.status} />
              <span aria-hidden="true">·</span>
              <span>run {@log.run_id}</span>
            </p>
          </div>

          <div :if={@log.truncated} id="log-truncation-banner" class="n-logpage__trunc">
            The original log was {megabytes(@log.byte_size)}. Showing the first and last 400 KB;
            the middle is marked where it was elided.
          </div>

          <div class="n-page__block">
            <div class="n-logpage__tools">
              <form
                id="log-filter-form"
                phx-change="filter"
                phx-submit="filter"
                class="n-logpage__filter"
              >
                <label class="n-form-field" for="log-filter">
                  <span class="n-form-label">Filter lines</span>
                  <input
                    type="text"
                    id="log-filter"
                    name="filter"
                    value={@filter}
                    class="n-input"
                    placeholder="substring, case-insensitive"
                    autocomplete="off"
                    spellcheck="false"
                    phx-debounce="300"
                  />
                </label>
              </form>
              <p id="log-line-count" class="n-logpage__count">
                {length(@visible)} of {@line_count} lines
              </p>
            </div>

            <div class="n-log" style={"--n-log-no: #{@number_width}"}>
              <div class="n-log__head">
                <span>log · {@log.system_pkg}</span>
                <a :if={@first_hit} href={"#log-L#{@first_hit}"}>
                  Jump to the first error, line {@first_hit}
                </a>
              </div>
              <pre class="n-log__body"><code id="log-body"><span :for={{text, _downcased, number, hit} <- @visible} class="n-log__ln" {hit_attrs(hit, number)}><span class="n-log__no">{number}</span>{text}</span></code></pre>
            </div>
          </div>
        </div>
      </div>
    </Layouts.site>
    """
  end

  # A marked line's attributes, or none: one dynamic per line either way, and
  # an empty one for every line that is not marked. The id is the target of
  # the "jump to the first error" link, which `first_hit/1` points at the
  # first marked line still shown, so a filter never leaves it dead.
  defp hit_attrs(false, _number), do: []
  defp hit_attrs(true, number), do: [id: "log-L#{number}", "data-hit": true]

  # The widest line number, in `ch`, so the text column never shifts (`.n-log__no`).
  defp number_width(count), do: "#{count |> Integer.digits() |> length() |> max(3)}ch"

  # The number of the first marked line of `lines` (the shown ones), or nil.
  defp first_hit(lines) do
    Enum.find_value(lines, fn {_text, _downcased, number, hit} -> hit && number end)
  end

  # Decimal megabytes, as `docs/DESIGN_SYSTEM.md` section 4 shows sizes.
  defp megabytes(bytes) when is_integer(bytes),
    do: "#{:erlang.float_to_binary(bytes / 1_000_000, decimals: 1)} MB"

  defp megabytes(_bytes), do: "larger than shown"

  # Each line carries a downcased copy built once here rather than on every
  # keystroke. Re-downcasing a 16k-line log per debounced change threw away
  # ~800 KB of garbage each time to recompute a string that never changes.
  # The mark is worked out here too, with one compiled pattern for the log.
  defp number_lines(body) do
    pattern = log_hit_pattern()

    body
    |> String.split("\n")
    |> drop_trailing_blank()
    |> Enum.with_index(1)
    |> Enum.map(fn {text, number} ->
      {text, String.downcase(text), number, log_hit?(text, pattern)}
    end)
  end

  # A newline-terminated log splits into a final "" that is not a line. It was
  # being counted and rendered as a blank numbered row, so a 200-line log
  # reported "201 lines".
  defp drop_trailing_blank(lines) do
    case List.last(lines) do
      "" -> Enum.drop(lines, -1)
      _ -> lines
    end
  end

  defp filter_lines(lines, ""), do: lines

  defp filter_lines(lines, query) do
    needle = String.downcase(query)

    Enum.filter(lines, fn {_text, downcased, _number, _hit} ->
      String.contains?(downcased, needle)
    end)
  end
end
