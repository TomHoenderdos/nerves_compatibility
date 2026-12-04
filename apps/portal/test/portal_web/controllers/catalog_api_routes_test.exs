defmodule PortalWeb.CatalogApiRoutesTest do
  use PortalWeb.ConnCase, async: true

  # The schema-v2 catalog JSON API, the precompiled API and badges are all
  # served by `CatalogApiController`.
  for path <- [
        "/api/packages",
        "/api/packages/no_such_package",
        "/api/stats",
        "/api/precompiled/manifests/no_such_package.json",
        "/api/precompiled/manifests/by-sha/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json",
        "/api/precompiled/systems/by-sha/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json",
        "/api/precompiled/release-index/by-sha/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json",
        "/api/precompiled/root.json",
        "/api/precompiled/roots/1.json",
        "/api/precompiled/batch.json",
        "/api/precompiled/batches/1.json",
        "/badge/no_such_package.svg"
      ] do
    test "#{path} is routed to the catalog API controller", %{conn: conn} do
      conn = get(conn, unquote(path))
      assert conn.private[:phoenix_controller] == PortalWeb.CatalogApiController
    end
  end

  # One manifest format, served under `manifests/` only: the paths the
  # retired second format had are no routes at all.
  for path <- [
        "/api/precompiled/v2/manifests/jason.json",
        "/api/precompiled/v2/manifests/by-sha/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json"
      ] do
    test "#{path} is not routed", %{conn: conn} do
      conn = get(conn, unquote(path))
      assert conn.status == 404
      refute conn.private[:phoenix_controller] == PortalWeb.CatalogApiController
    end
  end
end
