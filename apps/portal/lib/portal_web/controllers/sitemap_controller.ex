defmodule PortalWeb.SitemapController do
  @moduledoc """
  `/sitemap.xml` and `/robots.txt`. Package pages are only reachable through
  deep pagination, so the sitemap lists each one. `robots.txt` is served here
  so its absolute `Sitemap:` URL comes from the endpoint's host.
  """

  use PortalWeb, :controller

  alias Portal.Catalog

  # No `changefreq`/`priority`: major crawlers ignore them.
  @static_paths ["/", "/packages", "/failure_clusters", "/stats", "/precompiled"]

  @max_age 3600

  # The XML holds only our URL, constant paths, escaped names and timestamps.
  # sobelow_skip ["XSS.SendResp"]
  def index(conn, _params) do
    base = PortalWeb.Endpoint.url()

    body =
      [
        ~s(<?xml version="1.0" encoding="UTF-8"?>),
        ~s(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">),
        Enum.map(@static_paths ++ precompiled_docs_paths(), &url_entry(base <> &1, nil)),
        Enum.map(Catalog.package_slugs(), fn pkg ->
          url_entry(base <> "/packages/" <> escape(pkg.name), pkg.last_run_at)
        end),
        ~s(</urlset>)
      ]
      |> IO.iodata_to_binary()

    conn
    |> put_resp_content_type("application/xml")
    |> put_resp_header("cache-control", "public, max-age=#{@max_age}")
    |> send_resp(200, body)
  end

  def robots(conn, _params) do
    base = PortalWeb.Endpoint.url()

    body = """
    User-agent: *
    Disallow: /admin
    Disallow: /login
    Disallow: /register
    Disallow: /settings
    Disallow: /auth/
    Disallow: /api/

    Sitemap: #{base}/sitemap.xml
    """

    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("cache-control", "public, max-age=#{@max_age}")
    |> send_resp(200, body)
  end

  defp precompiled_docs_paths do
    Enum.map(Portal.PrecompiledDocs.Source.slugs(), &PortalWeb.PrecompiledDocsHTML.path/1)
  end

  defp url_entry(loc, nil), do: ["<url><loc>", loc, "</loc></url>"]

  defp url_entry(loc, %DateTime{} = lastmod) do
    ["<url><loc>", loc, "</loc><lastmod>", DateTime.to_iso8601(lastmod), "</lastmod></url>"]
  end

  # A row that bypassed Hex must not emit malformed XML.
  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
