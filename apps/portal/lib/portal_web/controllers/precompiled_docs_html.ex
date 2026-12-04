defmodule PortalWeb.PrecompiledDocsHTML do
  @moduledoc """
  The docs pages (`PortalWeb.PrecompiledDocsController`): documents with the
  head, header and footer of `/precompiled` (`PortalWeb.PrecompiledHomeHTML`)
  and styles of their own (`docs_style/1`).

  A guide's HTML comes only from `Portal.PrecompiledDocs.Render`, which
  escaped it; everything else on the page goes through HEEx's escaping. The
  layout's own ids start with `pc-`, so a heading id from the Markdown
  (`## Main` is `main`) does not collide with them.
  """

  use PortalWeb, :html

  import PortalWeb.PrecompiledHomeHTML,
    only: [precompiled_head: 1, precompiled_header: 1, precompiled_footer: 1, external: 1]

  alias Portal.PrecompiledDocs

  embed_templates "precompiled_docs_html/*"

  @hexdocs "https://hexdocs.pm/precompiled"

  @doc "The guide list: the version, the groups of `docs`'s pages and the API reference."
  attr :docs, :map, required: true
  attr :slug, :string, required: true

  def guide_nav(assigns) do
    ~H"""
    <span class="version">v{@docs.version}</span>
    <div :for={group <- groups(@docs)} class="guide-group">
      <span class="lab">{group.group}</span>
      <a
        :for={slug <- group.slugs}
        href={path(slug)}
        aria-current={slug == @slug && "page"}
      >{label(@docs, slug)}</a>
    </div>
    <div class="api-ref">
      <a
        data-umami-event="precompiled-hexdocs"
        data-umami-event-position="nav"
        href={api_reference(@docs.version)}
      >API reference on HexDocs ↗</a>
      <span>Modules and functions stay on HexDocs.</span>
    </div>
    """
  end

  @doc "`Portal.PrecompiledDocs.nav/0`'s groups, each with only the pages `docs` has."
  def groups(docs) do
    Enum.flat_map(PrecompiledDocs.nav(), fn %{group: group, slugs: slugs} ->
      case Enum.filter(slugs, &Map.has_key?(docs.pages, &1)) do
        [] -> []
        present -> [%{group: group, slugs: present}]
      end
    end)
  end

  @doc "The group `slug` is listed under."
  def group(slug) do
    Enum.find_value(PrecompiledDocs.nav(), fn %{group: group, slugs: slugs} ->
      if slug in slugs, do: group
    end)
  end

  @doc """
  A page's title: its own `h1`, or for a page that failed to render, its name
  in the guide list (the README's is Overview, a guide's is its slug's).
  """
  def title(docs, slug) do
    case Map.fetch!(docs.pages, slug) do
      %{title: title} -> title
      :failed -> fallback_title(slug)
    end
  end

  defp fallback_title("readme"), do: "Overview"

  defp fallback_title(slug),
    do: slug |> String.split(["-", "_"]) |> Enum.map_join(" ", &String.capitalize/1)

  @doc "A page's name in the guide list: the README's is Overview."
  def label(_docs, "readme"), do: "Overview"
  def label(docs, slug), do: title(docs, slug)

  @doc """
  The pages before and after `slug` in the guide list's order, as pager
  links; none for a slug the list does not have.
  """
  def pager(docs, slug) do
    order = docs |> groups() |> Enum.flat_map(& &1.slugs)

    case Enum.find_index(order, &(&1 == slug)) do
      nil -> []
      index -> neighbours(docs, order, index)
    end
  end

  defp neighbours(docs, order, index) do
    previous = if index > 0, do: Enum.at(order, index - 1)
    next = Enum.at(order, index + 1)

    [
      previous &&
        %{rel: "prev", label: "Previous", title: "← " <> label(docs, previous), slug: previous},
      next && %{rel: "next", label: "Next", title: label(docs, next) <> " →", slug: next}
    ]
    |> Enum.filter(& &1)
  end

  @doc "The table of contents of a page; none for one that failed to render."
  def toc(%{toc: toc}), do: toc
  def toc(:failed), do: []

  @doc "A page's path; the README's is `/precompiled/docs`."
  def path("readme"), do: ~p"/precompiled/docs"
  def path(slug), do: ~p"/precompiled/docs/#{slug}"

  @doc """
  The page's one URL, whatever spelling of it the request used (a trailing
  slash, `//`): the endpoint's configured host and `path/1`.
  """
  def canonical(slug), do: PortalWeb.Endpoint.url() <> path(slug)

  @doc "The page's source file at the release's tag on GitHub (from config, never from the release)."
  def edit_url(version, slug), do: "#{external(:github)}/blob/v#{version}/#{file(slug)}"

  defp file("readme"), do: "README.md"
  defp file("changelog"), do: "CHANGELOG.md"
  defp file(slug), do: "guides/#{slug}.md"

  @doc "The page on HexDocs at the release's version."
  def hexdocs_url(version, slug), do: "#{@hexdocs}/#{version}/#{slug}.html"

  def hexdocs, do: @hexdocs

  def api_reference(version), do: "#{@hexdocs}/#{version}/api-reference.html"
end
