defmodule PortalWeb.LogLive do
  @moduledoc """
  One build log, for one system of a package's latest run. Deep-linkable, so a
  maintainer can paste the URL into an issue.

  The log is output from an unreviewed third-party package, so:

    * the filter is a case-insensitive substring, never a regex (ReDoS);
    * nothing uses `raw/1`: HEEx escaping is the only thing between the log
      and the browser.

  Every line that names an error (`PortalWeb.SiteComponents.log_hit?/2`) is
  marked, worked out once per line at mount.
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

  # A malformed payload must not crash: each remount re-splits an 800 KB log,
  # an unauthenticated loop the caller controls.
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

  defp hit_attrs(false, _number), do: []
  defp hit_attrs(true, number), do: [id: "log-L#{number}", "data-hit": true]

  defp number_width(count), do: "#{count |> Integer.digits() |> length() |> max(3)}ch"

  defp first_hit(lines) do
    Enum.find_value(lines, fn {_text, _downcased, number, hit} -> hit && number end)
  end

  defp megabytes(bytes) when is_integer(bytes),
    do: "#{:erlang.float_to_binary(bytes / 1_000_000, decimals: 1)} MB"

  defp megabytes(_bytes), do: "larger than shown"

  # Downcased once here, not on every keystroke.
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
