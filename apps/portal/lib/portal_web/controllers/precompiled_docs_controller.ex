defmodule PortalWeb.PrecompiledDocsController do
  @moduledoc """
  `/precompiled/docs` (the README) and `/precompiled/docs/:guide`: the
  guides of the newest `precompiled` release, from `Portal.PrecompiledDocs`.
  Self-contained documents like `/precompiled`, under its policy: no layout,
  no script of their own, no session.

  A guide is served only when it is one the portal knows
  (`Portal.PrecompiledDocs.Source.slugs/0`) and the release has it; the
  parameter is only ever a key into the release's pages. With no release
  read yet, every page answers 503 and points at HexDocs. Each page names
  its one URL as canonical, and `/precompiled/docs/readme` redirects to the
  README's.
  """

  use PortalWeb, :controller

  alias Portal.PrecompiledDocs
  alias Portal.PrecompiledDocs.Source
  alias PortalWeb.PrecompiledHomeController

  def index(conn, _params), do: serve(conn, "readme")

  # The README has one URL, `/precompiled/docs`, as Render's links say.
  def show(conn, %{"guide" => "readme"}) do
    conn
    |> put_status(:moved_permanently)
    |> redirect(to: ~p"/precompiled/docs")
  end

  def show(conn, %{"guide" => slug}), do: serve(conn, slug)

  # A slug the portal does not know is 404 before the store is asked, so a
  # junk URL never waits on, or starts, a Hex check.
  defp serve(conn, slug) do
    conn = PrecompiledHomeController.allow_analytics(conn)

    if slug in Source.slugs(), do: serve_known(conn, slug), else: not_found(conn, nil)
  end

  defp serve_known(conn, slug) do
    case PrecompiledDocs.current() do
      {:ok, %{pages: %{^slug => page}} = docs} ->
        conn
        |> put_resp_header("cache-control", "public, max-age=300")
        |> render(:show, docs: docs, slug: slug, page: page)

      {:ok, docs} ->
        not_found(conn, docs.version)

      {:error, :unavailable} ->
        conn
        |> put_status(:service_unavailable)
        |> render(:unavailable)
    end
  end

  defp not_found(conn, version) do
    conn
    |> put_status(:not_found)
    |> render(:not_found, version: version)
  end
end
