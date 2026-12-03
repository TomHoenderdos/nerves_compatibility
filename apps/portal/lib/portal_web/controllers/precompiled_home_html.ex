defmodule PortalWeb.PrecompiledHomeHTML do
  @moduledoc """
  The `/precompiled` page (`PortalWeb.PrecompiledHomeController`): one
  document with its own styles and no layout, apart from the site's.
  """

  use PortalWeb, :html

  embed_templates "precompiled_home_html/*"

  @doc """
  Where the `precompiled` docs, source, community and sponsors live.
  `:sponsor` is nil when no sponsor page is configured.
  """
  def external(:docs), do: "https://hexdocs.pm/precompiled"
  def external(:setup), do: "https://hexdocs.pm/precompiled/setup.html"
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
