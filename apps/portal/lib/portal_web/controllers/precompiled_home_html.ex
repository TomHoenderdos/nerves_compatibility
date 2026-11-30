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

  @doc "The mark: a bolt on a tile, for the header and the footer."
  attr :size, :integer, required: true

  def mark(assigns) do
    ~H"""
    <svg width={@size} height={@size} viewBox="0 0 24 24" aria-hidden="true">
      <rect x="2" y="2" width="20" height="20" rx="5" fill="#42a7c6" />
      <path
        d="M13 5.5 6.9 13.4h4.8l-.7 5.1 6.1-7.9h-4.8z"
        fill="#062530"
        stroke="#062530"
        stroke-width="1"
        stroke-linejoin="round"
      />
    </svg>
    """
  end

  @doc """
  The favicon as a `data:` URL for `<link rel="icon">`: the bolt alone, which
  stays readable at tab size where the tile would shrink it.
  """
  def favicon do
    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">) <>
        ~s(<path d="M13.5 2.5 4.5 14h7l-1 7.5 9-11.5h-7z" fill="#42a7c6" ) <>
        ~s(stroke="#42a7c6" stroke-width="1.5" stroke-linejoin="round"/></svg>)

    "data:image/svg+xml," <> URI.encode(svg, &URI.char_unreserved?/1)
  end
end
