defmodule PortalWeb.PrecompiledHomeHTML do
  @moduledoc """
  The `/precompiled` page (`PortalWeb.PrecompiledHomeController`): one
  document with its own styles and no layout, apart from the site's.

  Its head (with the fonts, tokens and base styles), header and footer are
  components the docs pages (`PortalWeb.PrecompiledDocsHTML`) share.
  """

  use PortalWeb, :html

  embed_templates "precompiled_home_html/*"

  @doc """
  The `<head>` contents both `/precompiled` and its docs open with: meta
  tags, favicon, the site's Umami tag and the shared styles. A page adds its
  own `<style>` after it.
  """
  attr :title, :string, required: true
  attr :description, :string, required: true
  def precompiled_head(assigns)

  @doc """
  The precompiled header. `current: :docs` marks Docs as the current section.

  It folds like `PortalWeb.SiteHeader`: GitHub drops its word, then a burger
  takes the links into a menu. The burger is a `<details>`, because no
  script runs under these pages' CSP (`docs/DESIGN_SYSTEM.md` section 10).
  """
  attr :current, :atom, default: nil
  attr :wide, :boolean, default: false, doc: "the docs' wider page width"
  def precompiled_header(assigns)

  # The header's four links, once for the row and once for the menu, with
  # `position` telling Umami which copy was clicked. GitHub keeps its name
  # (`aria-label`) when step 1 hides its word. The menu leaves Docs out: the
  # bar keeps its own Docs link once the row folds.
  attr :current, :atom, required: true
  attr :position, :string, required: true
  attr :docs, :boolean, default: true

  # The GitHub mark, as `PortalWeb.SiteHeader` draws it.
  @github_icon "M8 0a8 8 0 0 0-2.53 15.59c.4.07.55-.17.55-.38v-1.49c-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82a7.6 7.6 0 0 1 4 0c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48v2.2c0 .21.15.46.55.38A8 8 0 0 0 8 0z"

  defp header_links(assigns) do
    assigns = assign(assigns, :github_icon, @github_icon)

    ~H"""
    <a
      :if={@docs}
      data-umami-event="precompiled-docs"
      data-umami-event-position={@position}
      class={@current == :docs && "on"}
      aria-current={@current == :docs && "true"}
      href={external(:docs)}
    >Docs</a>
    <a
      data-umami-event="precompiled-packages"
      data-umami-event-position={@position}
      href={~p"/packages"}
    >Packages ↗</a>
    <a
      data-umami-event="discord-join"
      data-umami-event-position={@position}
      href={external(:discord)}
    >Discord ↗</a>
    <a
      data-umami-event="precompiled-github"
      data-umami-event-position={@position}
      class="header-gh"
      aria-label="GitHub"
      href={external(:github)}
    >
      <svg width="18" height="18" viewBox="0 0 16 16" aria-hidden="true">
        <path fill="currentColor" d={@github_icon} />
      </svg>
      <span class="header-ghlabel">GitHub ↗</span>
    </a>
    """
  end

  @doc "The precompiled footer."
  attr :wide, :boolean, default: false, doc: "the docs' wider page width"
  def precompiled_footer(assigns)

  @doc """
  Where the `precompiled` docs, source, community and sponsors live. The
  docs are this portal's own pages (`PortalWeb.PrecompiledDocsController`).
  `:sponsor` is nil when no sponsor page is configured.
  """
  def external(:docs), do: ~p"/precompiled/docs"
  def external(:setup), do: ~p"/precompiled/docs/setup"
  def external(:github), do: Application.fetch_env!(:portal, :precompiled_client_url)
  def external(:sponsor), do: Application.get_env(:portal, :sponsor_url)
  def external(:nerves), do: "https://nerves-project.org"
  def external(:discord), do: "https://discord.gg/TRGeamPf6"

  def external(:discord_channel),
    do: "https://discord.com/channels/1407675970240122880/1558538178518851635"

  @doc "An integer with thousands separators: `14572` is `\"14,572\"`."
  def delimit(number) when is_integer(number) do
    number
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  @doc "A percentage with one decimal: `94.44` is `\"94.4%\"`."
  def percent(value), do: :erlang.float_to_binary(value / 1, decimals: 1) <> "%"

  @doc "Seconds as the race labels them: `27` is `\"27 s\"`, `3.8` is `\"3.8 s\"`."
  def seconds(value), do: "#{value} s"

  @doc "A measurement date: `~D[2026-11-29]` is `\"29 Nov 2026\"`."
  def measured_on(date), do: Calendar.strftime(date, "%-d %b %Y")

  @doc """
  The precompiled mark (`docs/design/precompiled-mark.svg`): two filled
  paths, dark under light, for the header and the footer. `height` sets the
  rendered height in pixels; width follows the mark's own aspect ratio.
  """
  attr :height, :integer, default: 30

  def mark(assigns) do
    assigns = assign(assigns, :width, round(assigns.height * 472 / 659))

    ~H"""
    <svg width={@width} height={@height} viewBox="36 1 472 659" aria-hidden="true">
      <path
        fill="#023641"
        d="M333.2 3L482.2 3A18 18 0 0 1 496.6 31.8L332 252L300 346L105 619L204.2 397L56.7 397A18 18 0 0 1 42.3 368.2L304.4 17.5A36 36 0 0 1 333.2 3Z"
      />
      <path
        fill="#17a5c4"
        d="M258.3 251.5L488.2 251.5A18 18 0 0 1 500.9 282.3L129.5 650A18 18 0 0 1 100.3 630.2L105 619L300 346L181.8 346L258.3 251.5Z"
      />
    </svg>
    """
  end

  @doc """
  The favicon as a `data:` URL for `<link rel="icon">`: the mark alone, which
  stays readable at tab size.
  """
  def favicon do
    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="36 1 472 659">) <>
        ~s(<path fill="#023641" d="M333.2 3L482.2 3A18 18 0 0 1 496.6 31.8L332 252L300 346L105 619L204.2 397L56.7 397A18 18 0 0 1 42.3 368.2L304.4 17.5A36 36 0 0 1 333.2 3Z"/>) <>
        ~s(<path fill="#17a5c4" d="M258.3 251.5L488.2 251.5A18 18 0 0 1 500.9 282.3L129.5 650A18 18 0 0 1 100.3 630.2L105 619L300 346L181.8 346L258.3 251.5Z"/></svg>)

    "data:image/svg+xml," <> URI.encode(svg, &URI.char_unreserved?/1)
  end
end
