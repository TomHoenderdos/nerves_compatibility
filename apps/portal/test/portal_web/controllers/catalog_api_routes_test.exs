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
        "/api/precompiled/keys/signing.json",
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

  describe "GET /api/precompiled/keys/signing.json" do
    import Portal.PrecompiledTrust

    test "503 no-store before any list", %{conn: conn} do
      conn = get(conn, "/api/precompiled/keys/signing.json")
      assert conn.status == 503
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end

    test "the newest list's bytes, its sha256 ETag, and 304", %{conn: conn} do
      body =
        list_envelope(
          %{
            version: 7,
            issued: DateTime.utc_now(),
            expires: DateTime.add(DateTime.utc_now(), 30, :day),
            keys: [{p256_key(), "active"}]
          },
          [p256_key()]
        )

      store_list!(body)
      conn1 = get(conn, "/api/precompiled/keys/signing.json")
      assert conn1.status == 200 and conn1.resp_body == body
      [etag] = get_resp_header(conn1, "etag")
      assert get_resp_header(conn1, "cache-control") == ["public, max-age=60, must-revalidate"]

      conn2 =
        build_conn()
        |> put_req_header("if-none-match", etag)
        |> get("/api/precompiled/keys/signing.json")

      assert conn2.status == 304
    end
  end
end
