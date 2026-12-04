defmodule PortalWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use PortalWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @site_name "Nerves Compatibility"
  @title_suffix " · " <> @site_name
  @default_title "Catalog"

  @default_description "Which Hex packages actually build on Nerves. Every package is " <>
                         "built as real firmware against each Nerves system, with " <>
                         "per-system results and the full build log for failures."

  @doc """
  The suffix every page title carries, and the title used when a page sets none.

  Exposed as functions because `root.html.heex` passes them to `<.live_title>`
  while `head_meta/1` needs the same strings to build `og:title`. A literal in
  both places would drift.
  """
  def title_suffix, do: @title_suffix
  def default_title, do: @default_title

  @doc """
  Whether `conn` renders a public page (`site/1`, the nerves-project.org
  look) rather than an admin page (`app/1`, daisyUI). Both share
  `root.html.heex`; it adds the public-only head (the paper `theme-color`,
  the Nunito Sans preload) when this is true. Every admin page is under
  `/admin`.
  """
  @spec public_page?(Plug.Conn.t()) :: boolean()
  def public_page?(%Plug.Conn{request_path: "/admin"}), do: false
  def public_page?(%Plug.Conn{request_path: "/admin/" <> _}), do: false
  def public_page?(%Plug.Conn{}), do: true

  @umami_script_host "https://analytics.tomhoenderdos.nl"

  @doc """
  Origin of the Umami analytics tag `umami/1` renders.

  Exposed as a function for the same reason as `title_suffix/0`:
  `PortalWeb.Plugs.ContentSecurityPolicy` has to allow this exact origin in
  `script-src` whenever the tag can render, and a literal in both places
  would drift.
  """
  def umami_script_host, do: @umami_script_host

  @doc """
  The Umami analytics tag, when `:umami_website_id` is set; nothing
  otherwise. The root layout renders it, and so does `/precompiled`, which
  has no layout of its own.
  """
  def umami(assigns) do
    assigns = assign(assigns, :website_id, Application.get_env(:portal, :umami_website_id))

    ~H"""
    <%!-- data-cfasync="false" keeps Cloudflare Rocket Loader from rewriting the
         tag. Rocket Loader loads it through its own shim, which leaves
         document.currentScript null, and that is where the tracker reads its
         website id from, so every pageview would be dropped.
         data-performance="true" is opt-in per tag: without it the tracker
         never starts its PerformanceObserver, so ttfb/fcp/lcp/cls/inp stay
         empty and the Performance view in Umami shows nothing.
         async rather than defer only stops the tracker from delaying
         DOMContentLoaded; it still delays `load` either way. Umami's slow
         POST /api/send (0.13 / 0.47 / 2.1 s on 2026-10-07) never blocked the
         page: it is a keepalive fetch started after readyState "complete".
         document.currentScript is still set for an async classic script,
         so the website id is still read, and data-cfasync="false" still
         keeps Rocket Loader away. --%>
    <script
      :if={@website_id}
      async
      data-cfasync="false"
      src={umami_script_host() <> "/script.js"}
      data-website-id={@website_id}
      data-performance="true"
    >
    </script>
    """
  end

  @doc """
  The `<head>` metadata that is not the title: description, canonical URL, and
  Open Graph.

  Every page here is public and listed in `sitemap.xml`, so what a crawler or a
  chat client makes of a link is decided entirely by these tags. Without them a
  search engine invents its own snippet and a Slack or Discord unfurl is blank.

  The canonical URL is built from `conn.request_path`, which drops the query
  string. Mostly what the query string carries is tracking junk (`utm_*`,
  `fbclid`) appended by whoever shared the link, and without a canonical each
  variant becomes a separate, duplicate entry in the index.

  One page does put real state there: `PortalWeb.IndexLive` keeps its search
  term in `?q=` so a filtered catalog can be linked. Stripping it is still
  correct for that page -- `/packages?q=jason` is a view of `/packages`, not a
  page of its own, and letting a crawler index one URL per search term is how a
  2,500-package catalog turns into unbounded near-duplicate thin content. A
  page that encodes state the crawler should see as distinct (a numbered pager,
  say) has to set its own canonical rather than inherit this one.

  No `og:image`: the only brand asset is an SVG, and the major unfurlers
  (Slack, Discord, Twitter, iMessage) either ignore SVG or fail the card
  outright. A card with a title and a description beats a card with a broken
  image.
  """
  attr :conn, Plug.Conn, required: true, doc: "the request, for the canonical URL"
  attr :page_title, :string, default: nil, doc: "title without the site suffix"
  attr :page_description, :string, default: nil, doc: "one-sentence page summary"

  def head_meta(assigns) do
    canonical = PortalWeb.Endpoint.url() <> assigns.conn.request_path

    assigns =
      assigns
      |> assign(:title, (assigns.page_title || @default_title) <> @title_suffix)
      |> assign(:description, assigns.page_description || @default_description)
      |> assign(:canonical, canonical)
      |> assign(:site_name, @site_name)

    ~H"""
    <meta name="description" content={@description} />
    <link rel="canonical" href={@canonical} />
    <meta property="og:type" content="website" />
    <meta property="og:site_name" content={@site_name} />
    <meta property="og:title" content={@title} />
    <meta property="og:description" content={@description} />
    <meta property="og:url" content={@canonical} />
    <meta name="twitter:card" content="summary" />
    """
  end

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :active, :atom, default: nil, doc: "active nav item"
  attr :current_user, :any, default: nil, doc: "the signed-in user, if any"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <.site_nav active={@active} current_user={@current_user} />

    <main class="min-h-screen bg-base-100 text-base-content">
      <div class="mx-auto max-w-5xl px-4 py-10 sm:px-6 lg:px-8">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Renders the public-page layout, in the nerves-project.org look
  (`docs/DESIGN_SYSTEM.md`). Wraps every public page in `.n-site`
  (`assets/css/site.css`), with `PortalWeb.SiteHeader` and
  `PortalWeb.SiteFooter`. Light only, scoped so it never touches the admin
  layout (`app/1`, daisyUI, dark mode, Cinder).

  ## Examples

      <Layouts.site flash={@flash} active={:packages} current_user={@current_user}>
        <h1>Content</h1>
      </Layouts.site>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :active, :atom,
    default: nil,
    doc:
      "the active nav item: :home, :packages, :clusters, :failing, :stats, :api, " <>
        ":precompiled, :request_scan, :settings or :admin"

  attr :current_user, :any, default: nil, doc: "the signed-in user, if any"

  attr :wide, :boolean,
    default: false,
    doc: "content max-width 1440px instead of 1248px"

  slot :inner_block, required: true

  def site(assigns) do
    ~H"""
    <div
      id="n-site"
      class={["n-site", @wide && "n-site--wide"]}
      data-theme="light"
    >
      <PortalWeb.SiteHeader.site_header active={@active} current_user={@current_user} />
      <main id="main" class="n-main">
        {render_slot(@inner_block)}
      </main>
      <PortalWeb.SiteFooter.site_footer />
      <.flash_group flash={@flash} />
    </div>
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <%!--
      `show/1` is scoped by selector, but the `JS.remove_attribute` piped onto it is
      not: without a `to:` it targets the element carrying the binding. `hidden` is
      the only thing hiding these toasts, so an unscoped removal un-hid *both* of
      them on every disconnect -- a plain reload flashed "Something went wrong!"
      alongside the connection notice. Both halves have to name the same selector.
      --%>
      <.flash
        id="client-error"
        kind={:error}
        title="We can't find the internet"
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title="Something went wrong!"
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="theme-toggle card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 transition-[left]" />

      <button
        class="relative z-10 flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="relative z-10 flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="relative z-10 flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
