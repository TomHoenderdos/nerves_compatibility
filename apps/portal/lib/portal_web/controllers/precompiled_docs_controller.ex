defmodule PortalWeb.PrecompiledDocsController do
  @moduledoc """
  `/precompiled/docs` (the README) and `/precompiled/docs/:guide`: the
  guides of the newest `precompiled` release, from `Portal.PrecompiledDocs`.
  Self-contained documents like `/precompiled`, under its policy: no layout,
  no script of their own, no session.

  A guide is served only when it is one the portal knows
  (`Portal.PrecompiledDocs.Source.slugs/0`) and the release has it; the
  parameter is only ever a key into the release's pages. With no release
  read yet, every page answers 503 and points at HexDocs.
  """

  use PortalWeb, :controller

  alias Portal.PrecompiledDocs
  alias Portal.PrecompiledDocs.Source
  alias PortalWeb.PrecompiledHomeController

  def index(conn, _params), do: serve(conn, "readme")

  def show(conn, %{"guide" => slug}), do: serve(conn, slug)

  defp serve(conn, slug) do
    conn = PrecompiledHomeController.allow_analytics(conn)

    case PrecompiledDocs.current() do
      {:ok, %{pages: %{^slug => page}} = docs} ->
        if slug in Source.slugs() do
          conn
          |> put_resp_header("cache-control", "public, max-age=300")
          |> render(:show, docs: docs, slug: slug, page: page)
        else
          not_found(conn, docs)
        end

      {:ok, docs} ->
        not_found(conn, docs)

      {:error, :unavailable} ->
        conn
        |> put_status(:service_unavailable)
        |> render(:unavailable)
    end
  end

  defp not_found(conn, docs) do
    conn
    |> put_status(:not_found)
    |> render(:not_found, docs: docs)
  end
end
