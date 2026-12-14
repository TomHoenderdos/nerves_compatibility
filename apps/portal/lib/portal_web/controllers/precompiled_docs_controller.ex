defmodule PortalWeb.PrecompiledDocsController do
  @moduledoc """
  `/precompiled/docs` (the README) and `/precompiled/docs/:guide`: the guides
  of the newest `precompiled` release (`Portal.PrecompiledDocs`), as
  self-contained documents under the `/precompiled` policy.

  A guide is served only when the portal knows its slug
  (`Portal.PrecompiledDocs.Source.slugs/0`) and the release has it; the
  parameter is only a key. With no release read yet, every page answers 503.
  """

  use PortalWeb, :controller

  alias Portal.PrecompiledDocs
  alias Portal.PrecompiledDocs.Source
  alias PortalWeb.PrecompiledHomeController

  def index(conn, _params), do: serve(conn, "readme")

  def show(conn, %{"guide" => "readme"}) do
    conn
    |> put_status(:moved_permanently)
    |> redirect(to: ~p"/precompiled/docs")
  end

  def show(conn, %{"guide" => slug}), do: serve(conn, slug)

  # 404 before the store is asked, so a junk URL never starts a Hex check.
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
