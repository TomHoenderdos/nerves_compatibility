defmodule PortalWeb.CatalogApiControllerTest do
  use PortalWeb.ConnCase, async: false

  alias Portal.Catalog.Ingestion
  alias Portal.ArtifactStore
  alias Portal.Test.ArtifactRemoteEnv

  import Portal.PrecompiledFixtures
  import PortalWeb.ApiSpecAssertions

  @fixture Path.join([__DIR__, "..", "..", "support", "fixtures", "result.json"])

  defp ingest_fixture do
    dir = Path.join(System.tmp_dir!(), "catalog-api-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    result = @fixture |> File.read!() |> Jason.decode!()

    {:ok, _run} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: "catalog-api-jason-1.4.1",
        image_digest: "sha256:api",
        files_dir: dir,
        scan_request_id: nil,
        log: "api log"
      })

    :ok
  end

  defp result_fixture, do: @fixture |> File.read!() |> Jason.decode!() |> keyed()

  # The builds of `target` the manifest lists for `version`.
  defp target_builds(body, version, target) do
    body["versions"][version]["builds"] |> Enum.filter(&(&1["target"] == target))
  end

  test "unknown badge names are escaped as XML text", %{conn: conn} do
    name = "</title><script>window.badge_marker=1</script><title>&"
    path = "/badge/" <> URI.encode(name, &URI.char_unreserved?/1)
    conn = get(conn, path)
    body = response(conn, 404)

    assert get_resp_header(conn, "content-type") == ["image/svg+xml; charset=utf-8"]

    assert body =~
             "&lt;/title&gt;&lt;script&gt;window.badge_marker=1&lt;/script&gt;&lt;title&gt;&amp;"

    refute body =~ "<script>"
  end

  defp ingest_fixture_with_artifact(result \\ result_fixture()) do
    _result = ingest_with_artifact(result)
    "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
  end

  test "GET /api/packages returns schema-v2 latest_by_pkg shape", %{conn: conn} do
    ingest_fixture()

    conn = get(conn, "/api/packages")
    body = json_response(conn, 200)
    assert_documented_response(conn, "listPackages")

    assert body["schema"] == 2
    assert is_binary(body["generated_at"])
    assert %{"jason" => jason} = body["packages"]
    assert jason["description"] == "A blazing fast JSON parser and generator in pure Elixir."
    assert jason["latest_version"] == "1.4.1"
    assert %{"nerves_system_rpi4@1.24.0" => rpi4} = jason["systems"]
    assert rpi4["status"] == "pass"
    assert rpi4["run_id"] == "catalog-api-jason-1.4.1"
  end

  test "GET /api/packages/:name returns one package in the same schema-v2 shape", %{conn: conn} do
    ingest_fixture()

    conn = get(conn, "/api/packages/jason")
    body = json_response(conn, 200)
    assert_documented_response(conn, "getPackage")

    assert body["schema"] == 2
    assert Map.keys(body["packages"]) == ["jason"]
  end

  test "GET /api/packages/:name is a documented 404 for an unknown package", %{conn: conn} do
    conn = get(conn, "/api/packages/no_such_package")

    assert %{"error" => "package not found"} = json_response(conn, 404)
    assert_documented_response(conn, "getPackage")
  end

  # Assessed packages carry `native_components` with only a basis, and a
  # `registry_deps` entry with no system version: both must still conform.
  test "an assessed package conforms to the documented shape", %{conn: conn} do
    {:ok, _run} = Portal.Catalog.RegistryAssessment.record("tiny_pure", "1.2.0", nil)

    conn = get(conn, "/api/packages/tiny_pure")
    assert json_response(conn, 200)
    assert_documented_response(conn, "getPackage")
  end

  test "GET /api/stats returns schema-v2 aggregate counts", %{conn: conn} do
    ingest_fixture()

    conn = get(conn, "/api/stats")
    body = json_response(conn, 200)
    assert_documented_response(conn, "getStats")

    assert body["schema"] == 2
    assert body["counts"]["total"] == 3
    assert body["counts"]["pass"] == 2
    assert body["counts"]["fail"] == 1
    assert body["by_system"]["nerves_system_x86_64@1.24.0"]["fail"] == 1
    assert is_binary(body["last_run_finished_at"])
  end

  test "GET /api/stats does not list assessments as systems", %{conn: conn} do
    ingest_fixture()
    {:ok, _run} = Portal.Catalog.RegistryAssessment.record("tiny_pure", "1.2.0", nil)

    body = conn |> get("/api/stats") |> json_response(200)

    systems = body["by_system"] |> Map.keys() |> Enum.map(&(&1 |> String.split("@") |> hd()))
    refute "registry_deps" in systems
    assert "nerves_system_x86_64" in systems
    # The global counts still include it: it is a result, just not a system.
    assert body["counts"]["total"] == 4
  end

  test "GET /badge/:name.svg returns an SVG badge from latest system results", %{conn: conn} do
    ingest_fixture()

    conn = get(conn, "/badge/jason.svg")

    assert response_content_type(conn, :svg) =~ "image/svg+xml"
    body = response(conn, 200)
    assert body =~ ~s(<svg)
    assert body =~ "jason Nerves compatibility"
    assert body =~ ">compatibility issues<"
    assert body =~ "#eab308"
    refute body =~ "passing"
  end

  test "GET /badge/:name.svg shows a registry-assessed package as compatible", %{conn: conn} do
    {:ok, _run} = Portal.Catalog.RegistryAssessment.record("tiny_pure", "1.2.0", nil)

    conn = get(conn, "/badge/tiny_pure.svg")

    body = response(conn, 200)
    assert body =~ ">compatible<"
    assert body =~ "#22c55e"
  end

  # The badge is embedded in other people's READMEs, so it is fetched once per
  # reader of those pages rather than by a client polling for fresh data. The
  # JSON endpoints keep their minute; this one is pinned separately because the
  # two have opposite traffic shapes and a shared helper would silently couple
  # them.
  test "GET /badge/:name.svg is cached for an hour, not a minute", %{conn: conn} do
    ingest_fixture()

    conn = get(conn, "/badge/jason.svg")

    assert ["public, max-age=3600" <> _] = get_resp_header(conn, "cache-control")
  end

  test "the JSON API is still cached by the minute", %{conn: conn} do
    ingest_fixture()

    conn = get(conn, "/api/packages/jason")

    assert ["public, max-age=60"] = get_resp_header(conn, "cache-control")
  end

  test "GET /api/precompiled/manifests/:package.json returns precompiled manifest", %{conn: conn} do
    sha = ingest_fixture_with_artifact()

    conn = get(conn, "/api/precompiled/manifests/jason.json")
    body = json_response(conn, 200)
    assert_documented_response(conn, "getManifest")

    assert body["format"] == 3
    assert is_binary(body["updated_at"])
    assert [rpi4] = target_builds(body, "1.4.1", "nerves_system_rpi4")
    assert [%{"path" => "ebin/jason.beam", "sha256" => ^sha}] = rpi4["ebin"]
    assert rpi4["priv"] == []
  end

  # A client may use an entry only when it was built with exactly its own
  # Elixir, OTP and Nerves system, so each entry names them, and the run and
  # image that produced it.
  test "each manifest entry says what it was built with", %{conn: conn} do
    ingest_fixture_with_artifact()

    body = conn |> get("/api/precompiled/manifests/jason.json") |> json_response(200)
    assert [rpi4] = target_builds(body, "1.4.1", "nerves_system_rpi4")

    assert rpi4["build"] == %{
             "elixir" => "1.16.0",
             "otp" => "26",
             "dep_env" => "prod",
             "mix_target" => "rpi4",
             "system_version" => "1.24.0",
             "run_id" => "fixture-jason-1.4.1",
             "image_digest" => "sha256:precompiled",
             "deps" => %{},
             "compile_env" => [],
             "package_checksum" => "outer",
             "native" => false,
             "portable" => true
           }
  end

  test "the build block publishes compile_env and package_checksum", %{conn: conn} do
    result =
      result_fixture()
      |> Map.put("package_checksum", "deadbeef")
      |> update_in(["systems", "nerves_system_rpi4"], fn sys ->
        Map.put(sys, "compile_env", [
          %{"app" => "sample", "path" => ["mode"], "value" => "g2gCZAACb2tkAARmYXN0"}
        ])
      end)

    ingest_fixture_with_artifact(result)

    resp = get(conn, "/api/precompiled/manifests/#{result["package"]["name"]}.json")
    body = json_response(resp, 200)
    assert_documented_response(resp, "getManifest")

    assert [%{"build" => build}] =
             target_builds(body, result["package"]["version"], "nerves_system_rpi4")

    assert build["package_checksum"] == "deadbeef"

    assert build["compile_env"] == [
             %{"app" => "sample", "path" => ["mode"], "value" => "g2gCZAACb2tkAARmYXN0"}
           ]
  end

  # A client cannot match a build without its compile_env, so the manifest
  # lists none: the run's only passing target leaves the package without one.
  test "a malformed compile_env entry stores none and lists no build", %{conn: conn} do
    result =
      result_fixture()
      |> update_in(
        ["systems", "nerves_system_rpi4"],
        &Map.put(&1, "compile_env", [%{"app" => 1}])
      )

    ingest_fixture_with_artifact(result)

    assert %{rows: [[nil]]} =
             Portal.Repo.query!(
               "SELECT compile_env FROM catalog_system_results WHERE system_pkg = $1",
               ["nerves_system_rpi4"]
             )

    assert conn
           |> get("/api/precompiled/manifests/#{result["package"]["name"]}.json")
           |> json_response(404)
  end

  # Dependencies' macros are expanded into the package's BEAMs, so an entry is
  # only reusable against the exact dependency tree it was built with.
  test "each manifest entry names the dependency lock it was built against", %{conn: conn} do
    sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    _ = File.rm(ArtifactStore.blob_path(sha))
    dir = Path.join(System.tmp_dir!(), "catalog-api-deps-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, sha), "precompiled-beam")
    on_exit(fn -> File.rm_rf(dir) end)

    deps_lock = %{"decimal" => %{"version" => "2.3.0", "checksum" => "abc"}}

    {:ok, _} =
      Ingestion.ingest(Map.put(result_fixture(), "deps_lock", deps_lock), %{
        package: "jason",
        version: "1.4.1",
        run_id: "deps",
        image_digest: "sha256:deps",
        files_dir: dir,
        log: "l"
      })

    resp = get(conn, "/api/precompiled/manifests/jason.json")
    body = json_response(resp, 200)
    assert_documented_response(resp, "getManifest")

    assert [%{"build" => %{"deps" => ^deps_lock}}] =
             target_builds(body, "1.4.1", "nerves_system_rpi4")
  end

  # The per-target optional-dependency pass can leave a passing target with
  # its own lock (the run's plus the optional deps it kept), which a client
  # must match against instead of the run's. (A system with none still falls
  # back to the run's, as asserted above.)
  test "a system's own deps_lock wins over the run's", %{conn: conn} do
    sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    _ = File.rm(ArtifactStore.blob_path(sha))

    dir =
      Path.join(System.tmp_dir!(), "catalog-api-sysdeps-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, sha), "precompiled-beam")
    on_exit(fn -> File.rm_rf(dir) end)

    run_lock = %{"decimal" => %{"version" => "2.3.0", "checksum" => "abc"}}

    system_lock = %{
      "decimal" => %{"version" => "2.3.0", "checksum" => "abc"},
      "jason" => %{"version" => "1.4.4", "checksum" => "xyz"}
    }

    result =
      result_fixture()
      |> Map.put("deps_lock", run_lock)
      |> update_in(["systems", "nerves_system_rpi4"], &Map.put(&1, "deps_lock", system_lock))

    {:ok, _} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: "sysdeps",
        image_digest: "sha256:sysdeps",
        files_dir: dir,
        log: "l"
      })

    body = conn |> get("/api/precompiled/manifests/jason.json") |> json_response(200)

    assert [%{"build" => %{"deps" => ^system_lock}}] =
             target_builds(body, "1.4.1", "nerves_system_rpi4")
  end

  # A partial run copies the systems it did not rebuild from the previous run.
  # Those files were built by that earlier run, under its toolchain, image and
  # dependency lock, so the entry has to describe that run and not the one that
  # carried it.
  test "a carried-forward entry describes the run that built it", %{conn: conn} do
    old_sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    new_sha = :crypto.hash(:sha256, "x86-beam") |> Base.encode16(case: :lower)
    old_lock = %{"decimal" => %{"version" => "2.3.0", "checksum" => "old"}}
    new_lock = %{"decimal" => %{"version" => "2.3.1", "checksum" => "new"}}

    for sha <- [old_sha, new_sha] do
      _ = File.rm(ArtifactStore.blob_path(sha))
    end

    first =
      result_fixture()
      |> Map.merge(%{"finished_at" => "2026-01-01T00:00:00Z", "deps_lock" => old_lock})

    second =
      result_fixture()
      |> Map.merge(%{
        "finished_at" => "2026-06-01T00:00:00Z",
        "scope" => "targets",
        "deps_lock" => new_lock,
        "toolchain" => %{"elixir" => "1.18.4", "erlang" => "27"}
      })
      |> Map.put("systems", %{
        "nerves_system_x86_64" =>
          result_fixture()["systems"]["nerves_system_rpi4"]
          |> put_in(
            ["beam_scan", "footprint", "file_manifest", "ebin"],
            [%{"path" => "ebin/jason.beam", "sha256" => new_sha, "mode" => 0o100644}]
          )
      })

    for {run_id, digest, result, sha, bytes} <- [
          {"builder", "sha256:first", first, old_sha, "precompiled-beam"},
          {"carrier", "sha256:second", second, new_sha, "x86-beam"}
        ] do
      dir =
        Path.join(System.tmp_dir!(), "catalog-api-carry-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      File.write!(Path.join(dir, sha), bytes)
      on_exit(fn -> File.rm_rf(dir) end)

      {:ok, _} =
        Ingestion.ingest(result, %{
          package: result["package"]["name"],
          version: result["package"]["version"],
          run_id: run_id,
          image_digest: digest,
          files_dir: dir,
          log: "l"
        })
    end

    body = conn |> get("/api/precompiled/manifests/jason.json") |> json_response(200)
    assert [rpi4] = target_builds(body, "1.4.1", "nerves_system_rpi4")

    assert rpi4["build"] == %{
             "elixir" => "1.16.0",
             "otp" => "26",
             "dep_env" => "prod",
             "mix_target" => "rpi4",
             "system_version" => "1.24.0",
             "run_id" => "builder",
             "image_digest" => "sha256:first",
             "deps" => old_lock,
             "compile_env" => [],
             "package_checksum" => "outer",
             "native" => false,
             "portable" => true
           }

    assert [x86_64] = target_builds(body, "1.4.1", "nerves_system_x86_64")
    assert x86_64["build"]["run_id"] == "carrier"
    assert x86_64["build"]["elixir"] == "1.18.4"
    assert x86_64["build"]["deps"] == new_lock
  end

  # Runs are read newest first; merging each older one over the result made
  # the oldest build of a version win.
  test "a version is published from its newest run", %{conn: conn} do
    sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    _ = File.rm(ArtifactStore.blob_path(sha))

    for {run_id, finished_at} <- [
          {"old-run", "2026-01-01T00:00:00Z"},
          {"new-run", "2026-06-01T00:00:00Z"}
        ] do
      dir =
        Path.join(System.tmp_dir!(), "catalog-api-order-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      File.write!(Path.join(dir, sha), "precompiled-beam")
      on_exit(fn -> File.rm_rf(dir) end)

      result = result_fixture() |> Map.put("finished_at", finished_at)

      {:ok, _} =
        Ingestion.ingest(result, %{
          package: result["package"]["name"],
          version: result["package"]["version"],
          run_id: run_id,
          image_digest: "sha256:x",
          files_dir: dir,
          log: "l"
        })
    end

    body = conn |> get("/api/precompiled/manifests/jason.json") |> json_response(200)

    assert [%{"build" => %{"run_id" => "new-run"}}] =
             target_builds(body, "1.4.1", "nerves_system_rpi4")
  end

  # Builders ingest into the shared database but keep blobs in their own
  # store; the web host pulls them minutes later. Until then the file endpoint
  # answers 404, and a client given the entry would install a partial package.
  test "an entry whose blob is not in this host's store is not published", %{conn: conn} do
    sha = ingest_fixture_with_artifact()
    File.rm!(ArtifactStore.blob_path(sha))

    assert conn |> get("/api/precompiled/files/#{sha}") |> response(404)
    assert conn |> get("/api/precompiled/manifests/jason.json") |> json_response(404)
  end

  # The store tier: a file this host no longer has is fetched from a content origin.
  describe "GET /api/precompiled/files/:sha256 with an object store" do
    defp bucket_only_file do
      sha = ingest_fixture_with_artifact()
      File.rm!(ArtifactStore.blob_path(sha))
      ArtifactRemoteEnv.mark_verified(sha)
      sha
    end

    test "a published bucket-only file redirects to the first content origin while serving",
         %{conn: conn} do
      ArtifactRemoteEnv.put(:serve, "https://cdn.example,https://mirror.example")
      sha = bucket_only_file()

      conn = get(conn, "/api/precompiled/files/#{sha}")

      assert response(conn, 302) == ""
      assert get_resp_header(conn, "location") == ["https://cdn.example/files/#{sha}"]
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert_documented_response(conn, "getFile")
    end

    test "a local file is sent, not redirected, while serving", %{conn: conn} do
      ArtifactRemoteEnv.put(:serve)
      sha = ingest_fixture_with_artifact()
      ArtifactRemoteEnv.mark_verified(sha)

      conn = get(conn, "/api/precompiled/files/#{sha}")

      assert response(conn, 200) == File.read!(ArtifactStore.blob_path(sha))
      assert get_resp_header(conn, "location") == []
    end

    test "at upload level a bucket-only file is 404", %{conn: conn} do
      ArtifactRemoteEnv.put(:upload)
      sha = bucket_only_file()

      assert conn |> get("/api/precompiled/files/#{sha}") |> response(404)
    end

    test "while serving with no content origin a bucket-only file is 404", %{conn: conn} do
      ArtifactRemoteEnv.put(:serve, nil)
      sha = bucket_only_file()

      assert conn |> get("/api/precompiled/files/#{sha}") |> response(404)
    end

    test "an unpublished verified file is 404", %{conn: conn} do
      ArtifactRemoteEnv.put(:serve)
      sha = bucket_only_file()
      Portal.Repo.query!("DELETE FROM catalog_artifact_memberships")

      assert conn |> get("/api/precompiled/files/#{sha}") |> response(404)
    end

    test "a content origin with a path keeps it", %{conn: conn} do
      ArtifactRemoteEnv.put(:serve, "https://cdn.example/api/precompiled")
      sha = bucket_only_file()

      conn = get(conn, "/api/precompiled/files/#{sha}")

      assert get_resp_header(conn, "location") ==
               ["https://cdn.example/api/precompiled/files/#{sha}"]
    end
  end

  # A partial entry is worse than none, so one missing file drops the whole
  # entry rather than just that file.
  test "an entry with one of its files missing is not published", %{conn: conn} do
    here = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    pending = :crypto.hash(:sha256, "pending-beam") |> Base.encode16(case: :lower)

    dir =
      Path.join(System.tmp_dir!(), "catalog-api-partial-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    for {sha, bytes} <- [{here, "precompiled-beam"}, {pending, "pending-beam"}] do
      _ = File.rm(ArtifactStore.blob_path(sha))
      File.write!(Path.join(dir, sha), bytes)
    end

    result =
      put_in(
        result_fixture(),
        ["systems", "nerves_system_rpi4", "beam_scan", "footprint", "file_manifest", "ebin"],
        [
          %{"path" => "ebin/jason.beam", "sha256" => here, "mode" => 0o100644},
          %{"path" => "ebin/Elixir.Jason.Pending.beam", "sha256" => pending, "mode" => 0o100644}
        ]
      )

    {:ok, _} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: "partial",
        image_digest: "sha256:x",
        files_dir: dir,
        log: "l"
      })

    File.rm!(ArtifactStore.blob_path(pending))

    assert conn |> get("/api/precompiled/manifests/jason.json") |> json_response(404)
  end

  # Non-vacuity: the two runs must not share a blob, or deleting the newer
  # one's file would take the older entry down with it.
  test "a version falls back to its newest run whose files are all here", %{conn: conn} do
    old_sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    new_sha = :crypto.hash(:sha256, "newer-beam") |> Base.encode16(case: :lower)

    for {run_id, finished_at, sha, bytes} <- [
          {"old-run", "2026-01-01T00:00:00Z", old_sha, "precompiled-beam"},
          {"new-run", "2026-06-01T00:00:00Z", new_sha, "newer-beam"}
        ] do
      _ = File.rm(ArtifactStore.blob_path(sha))

      dir =
        Path.join(System.tmp_dir!(), "catalog-api-pending-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      File.write!(Path.join(dir, sha), bytes)
      on_exit(fn -> File.rm_rf(dir) end)

      result =
        result_fixture()
        |> Map.put("finished_at", finished_at)
        |> put_in(
          ["systems", "nerves_system_rpi4", "beam_scan", "footprint", "file_manifest", "ebin"],
          [%{"path" => "ebin/jason.beam", "sha256" => sha, "mode" => 0o100644}]
        )

      {:ok, _} =
        Ingestion.ingest(result, %{
          package: result["package"]["name"],
          version: result["package"]["version"],
          run_id: run_id,
          image_digest: "sha256:x",
          files_dir: dir,
          log: "l"
        })
    end

    File.rm!(ArtifactStore.blob_path(new_sha))

    body = conn |> get("/api/precompiled/manifests/jason.json") |> json_response(200)
    assert [rpi4] = target_builds(body, "1.4.1", "nerves_system_rpi4")
    assert rpi4["build"]["run_id"] == "old-run"
    assert [%{"sha256" => ^old_sha}] = rpi4["ebin"]
  end

  # `path` and `mode` come from JSON the build container wrote, so a package
  # under test controls them. A client writes files at `path` with `mode`.
  test "a system owning entries with unsafe paths or modes is not published", %{conn: conn} do
    sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    _ = File.rm(ArtifactStore.blob_path(sha))
    dir = Path.join(System.tmp_dir!(), "catalog-api-unsafe-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, sha), "precompiled-beam")
    on_exit(fn -> File.rm_rf(dir) end)

    entries = [
      %{"path" => "ebin/jason.beam", "sha256" => sha, "mode" => 0o100644},
      %{"path" => "ebin/../../evil.beam", "sha256" => sha, "mode" => 0o100644},
      %{"path" => "/etc/evil", "sha256" => sha, "mode" => 0o100644},
      %{"path" => "lib/elsewhere.beam", "sha256" => sha, "mode" => 0o100644},
      %{"path" => "priv/suid.so", "sha256" => sha, "mode" => 0o104755}
    ]

    result =
      put_in(
        result_fixture(),
        ["systems", "nerves_system_rpi4", "beam_scan", "footprint", "file_manifest", "ebin"],
        entries
      )

    {:ok, _} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: "unsafe",
        image_digest: "sha256:x",
        files_dir: dir,
        log: "l"
      })

    # Each unsafe entry is owned by the build, so the system is left out whole
    # rather than published without its files.
    assert conn |> get("/api/precompiled/manifests/jason.json") |> json_response(404)
  end

  # A pure Elixir package builds no firmware; its host-built files fit every
  # target and are published under `pure_elixir`, which clients fall back to.
  test "a pure Elixir run publishes its host-built files under pure_elixir", %{conn: conn} do
    sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    _ = File.rm(ArtifactStore.blob_path(sha))
    dir = Path.join(System.tmp_dir!(), "catalog-api-pure-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, sha), "precompiled-beam")
    on_exit(fn -> File.rm_rf(dir) end)

    fixture = result_fixture()
    pure = Map.put(fixture["systems"]["nerves_system_rpi4"], "system_version", nil)

    result =
      Map.put(fixture, "systems", %{
        "host" => fixture["systems"]["host"],
        "pure_elixir" => pure
      })

    {:ok, _} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: "pure",
        image_digest: "sha256:x",
        files_dir: dir,
        log: "l"
      })

    resp = get(conn, "/api/precompiled/manifests/jason.json")
    body = json_response(resp, 200)
    assert_documented_response(resp, "getManifest")
    assert [entry] = target_builds(body, "1.4.1", "pure_elixir")
    assert [%{"path" => "ebin/jason.beam", "sha256" => ^sha}] = entry["ebin"]
    assert entry["build"]["elixir"] == "1.16.0"
    assert entry["build"]["mix_target"] == "host"
  end

  # The bug this guards: a `.beam` is routinely byte-identical across targets,
  # and `catalog_artifacts` is keyed by sha alone. When ownership lived on that
  # table, the second system to be ingested recorded nothing and published an
  # empty manifest. Measured on production before the fix, that was 72% of all
  # stored manifest entries.
  #
  # Non-vacuity: both systems must list the file. Reverting the membership
  # lookup in `Portal.Catalog.manifest_shas_for_system_results/1` leaves
  # whichever system ingested second with `ebin == []`.
  test "a blob shared by two systems is published for both", %{conn: conn} do
    sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
    _ = File.rm(ArtifactStore.blob_path(sha))
    dir = Path.join(System.tmp_dir!(), "catalog-api-shared-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, sha), "precompiled-beam")
    on_exit(fn -> File.rm_rf(dir) end)

    result =
      result_fixture()
      |> update_in(["systems", "nerves_system_x86_64"], fn sys ->
        sys
        |> Map.put("status", "pass")
        |> Map.put(
          "beam_scan",
          get_in(result_fixture(), ["systems", "nerves_system_rpi4", "beam_scan"])
        )
      end)

    {:ok, _run} =
      Ingestion.ingest(result, %{
        package: result["package"]["name"],
        version: result["package"]["version"],
        run_id: "catalog-api-shared-jason-1.4.1",
        image_digest: "sha256:shared",
        files_dir: dir,
        scan_request_id: nil,
        log: "api log"
      })

    body =
      conn
      |> get("/api/precompiled/manifests/jason.json")
      |> json_response(200)

    for system <- ["nerves_system_rpi4", "nerves_system_x86_64"] do
      assert [build] = target_builds(body, "1.4.1", system)
      assert [%{"path" => "ebin/jason.beam", "sha256" => ^sha}] = build["ebin"]
    end
  end

  test "GET /api/precompiled/manifests/:package.json lists a toolchain build", %{conn: conn} do
    ingest_toolchain_build("jason", "1.4.1")

    resp = get(conn, "/api/precompiled/manifests/jason.json")
    body = json_response(resp, 200)
    assert_documented_response(resp, "getManifest")

    assert body["format"] == 3
    assert is_binary(body["updated_at"])
    assert %{"1.4.1" => %{"builds" => [%{"target" => "pure_elixir"} = build]}} = body["versions"]
    assert build["build"]["dep_env"] == "prod"
  end

  test "GET /api/precompiled/manifests/:package.json documents a named config variant", %{
    conn: conn
  } do
    drop_legacy_identity_index!()
    ingest_toolchain_build("jason", "1.4.1", compile_env: lv_default_env(), compile_env_rule: 1)

    ingest_toolchain_build("jason", "1.4.1",
      config_variant: "phx_prod",
      compile_env: overlay_env("phx_prod"),
      compile_env_rule: 1
    )

    resp = get(conn, "/api/precompiled/manifests/jason.json")
    body = json_response(resp, 200)
    assert_documented_response(resp, "getManifest")

    assert %{"1.4.1" => %{"builds" => builds}} = body["versions"]

    assert builds |> Enum.map(& &1["build"]["config_variant"]) |> Enum.sort() == [
             nil,
             "phx_prod"
           ]
  end

  # A run without a package checksum or a target's compile_env has no build a
  # client can match.
  test "GET /api/precompiled/manifests is 404 for a run with no build to list", %{conn: conn} do
    ingest_fixture_with_artifact(@fixture |> File.read!() |> Jason.decode!())

    resp = get(conn, "/api/precompiled/manifests/jason.json")
    assert json_response(resp, 404)
    assert_documented_response(resp, "getManifest")
  end

  test "GET /api/precompiled/manifests is a documented 404 for an unknown package", %{
    conn: conn
  } do
    resp = get(conn, "/api/precompiled/manifests/no_such_package.json")
    assert json_response(resp, 404)
    assert_documented_response(resp, "getManifest")
  end

  test "GET /api/precompiled/files/:sha256 serves artifact blob", %{conn: conn} do
    sha = ingest_fixture_with_artifact()

    conn = get(conn, "/api/precompiled/files/#{sha}")

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "application/octet-stream"
    assert response(conn, 200) == "precompiled-beam"
    assert_documented_response(conn, "getFile")
  end

  # Static priv data is published now, and a package can ship HTML or SVG as
  # priv. Served from this origin it must never render: a download, in a
  # sandbox that runs no script, whatever its bytes.
  test "a precompiled file is a download that can never render", %{conn: conn} do
    sha = ingest_fixture_with_artifact()
    conn = get(conn, "/api/precompiled/files/#{sha}")

    assert response(conn, 200) == "precompiled-beam"
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ ~r/\Aattachment\b/
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ ~r/(\A|;\s*)sandbox(\s*;|\z)/
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "a precompiled file is immutable and revalidates by its sha", %{conn: conn} do
    sha = ingest_fixture_with_artifact()
    resp = get(conn, "/api/precompiled/files/#{sha}")
    assert response(resp, 200) == "precompiled-beam"
    assert get_resp_header(resp, "cache-control") == ["public, max-age=31536000, immutable"]
    assert get_resp_header(resp, "etag") == [~s("#{sha}")]

    again =
      build_conn()
      |> put_req_header("if-none-match", ~s("#{sha}"))
      |> get("/api/precompiled/files/#{sha}")

    assert response(again, 304) == ""
    assert_documented_response(again, "getFile")
  end

  # Absent now (rsync lag, a builder not publishing yet) may be present in a
  # minute: a CDN must not remember the 404.
  test "every precompiled 404 is no-store", %{conn: conn} do
    unknown = String.duplicate("a", 64)

    for path <- [
          "/api/precompiled/files/#{unknown}",
          "/api/precompiled/files/not-a-digest",
          "/api/precompiled/manifests/no_such_package.json",
          "/api/precompiled/manifests/by-sha/#{unknown}.json"
        ] do
      resp = get(conn, path)
      assert resp.status == 404, path
      assert get_resp_header(resp, "cache-control") == ["no-store"], path
    end
  end

  test "the live render before a batch is private too", %{conn: conn} do
    ingest_fixture_with_artifact()
    resp = get(conn, "/api/precompiled/manifests/jason.json")
    assert json_response(resp, 200)
    assert get_resp_header(resp, "cache-control") == ["private, max-age=60"]
  end

  test "artifact download refuses symlinks", %{conn: conn} do
    sha = ingest_fixture_with_artifact()
    path = ArtifactStore.blob_path(sha)
    target = path <> ".target"
    File.rename!(path, target)
    File.ln_s!(target, path)

    on_exit(fn ->
      File.rm(path)
      File.rm(target)
    end)

    assert conn |> get("/api/precompiled/files/#{sha}") |> response(404) == "Not Found"
  end

  test "invalid blob names return 404", %{conn: conn} do
    resp = get(conn, "/api/precompiled/files/not-a-digest")
    assert response(resp, 404) == "Not Found"
    assert_documented_response(resp, "getFile")
  end

  test "revoking the newest run falls back to the previous run", %{conn: conn} do
    first = ingest_with_artifact()
    name = first["package"]["name"]
    second = first |> Map.put("run_id", "run-2") |> Map.put("finished_at", "2026-10-21T12:00:00Z")
    ingest_with_artifact(second)
    version = first["package"]["version"]
    body = conn |> get("/api/precompiled/manifests/#{name}.json") |> json_response(200)

    assert [%{"build" => %{"run_id" => "run-2"}}] =
             target_builds(body, version, "nerves_system_rpi4")

    assert {:ok, _} = Portal.Catalog.revoke_run("run-2")
    body = conn |> get("/api/precompiled/manifests/#{name}.json") |> json_response(200)
    first_run = first["run_id"]

    assert [%{"build" => %{"run_id" => ^first_run}}] =
             target_builds(body, version, "nerves_system_rpi4")

    assert {:ok, _} = Portal.Catalog.revoke_run(first["run_id"])
    assert conn |> get("/api/precompiled/manifests/#{name}.json") |> json_response(404)
    refute name in Portal.Catalog.packages_with_precompiled_files()
  end

  test "revoking an unknown run is not_found" do
    assert {:error, :not_found} = Portal.Catalog.revoke_run("nope")
  end

  # A partial run that did not rebuild a system carries the prior run's result
  # forward under its own run_id, keeping the true builder in
  # carried_from_run_id. Revoking that builder must hide the files everywhere
  # they were carried to, not just on the run that built them.
  test "revoking a carried-forward builder hides its files everywhere", %{conn: conn} do
    first = ingest_with_artifact()
    name = first["package"]["name"]
    version = first["package"]["version"]

    {:ok, _run_b} =
      Ingestion.ingest(
        %{
          "package" => %{"name" => name, "version" => version},
          "finished_at" => "2026-10-21T12:00:00Z",
          "scope" => "targets",
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          package: name,
          version: version,
          run_id: "run-b",
          image_digest: "sha256:b",
          files_dir: System.tmp_dir!(),
          log: "l"
        }
      )

    body = conn |> get("/api/precompiled/manifests/#{name}.json") |> json_response(200)

    first_run = first["run_id"]

    assert [%{"build" => %{"run_id" => ^first_run}}] =
             target_builds(body, version, "nerves_system_rpi4")

    assert {:ok, _} = Portal.Catalog.revoke_run(first["run_id"])

    assert conn |> get("/api/precompiled/manifests/#{name}.json") |> json_response(404)
    refute name in Portal.Catalog.packages_with_precompiled_files()
  end

  test "browser pages restrict embedding and base URL changes", %{conn: conn} do
    conn = get(conn, "/packages")
    assert [policy] = get_resp_header(conn, "content-security-policy")
    assert policy =~ "base-uri 'self'"
    assert policy =~ "object-src 'none'"
    assert policy =~ "frame-ancestors 'self'"
  end

  describe "trust endpoints" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      %{key: key} = Portal.PrecompiledTrust.signing_key!(dir)

      expires = DateTime.add(DateTime.utc_now(), 365, :day)

      v1 =
        Portal.PrecompiledTrust.root_envelope(
          %{version: 1, expires: expires, root: [key], batch: [key], issued: false},
          [key]
        )

      v2 =
        Portal.PrecompiledTrust.root_envelope(
          %{version: 2, expires: expires, root: [key], batch: [key]},
          [key]
        )

      roots = Path.join(dir, "roots")
      Portal.PrecompiledTrust.write_roots!(roots, [v1, v2])
      %{key: key, v1: v1, v2: v2, roots: roots}
    end

    test "root.json serves the highest committed root", %{conn: conn, key: key, v2: v2} do
      resp = conn |> get("/api/precompiled/root.json")
      raw = response(resp, 200)
      assert raw == v2
      assert_documented_response(resp, "getRoot")
      expected_sha = Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
      assert get_resp_header(resp, "etag") == [~s("#{expected_sha}")]

      assert {:ok, payload} =
               Portal.Precompiled.Envelope.verify_legacy(
                 JSON.decode!(raw),
                 %{key.keyid => key.public},
                 1
               )

      assert_api_schema(JSON.decode!(payload), "RootPayload")
    end

    test "roots/N.json serves each version, as signed", %{conn: conn, v1: v1, v2: v2} do
      for {path, bytes} <- [
            {"/api/precompiled/roots/1.json", v1},
            {"/api/precompiled/roots/2.json", v2}
          ] do
        resp = get(conn, path)
        assert response(resp, 200) == bytes
        assert_documented_response(resp, "getRootVersion")
        assert get_resp_header(resp, "cache-control") == ["public, max-age=60, must-revalidate"]
        [etag] = get_resp_header(resp, "etag")
        again = build_conn() |> put_req_header("if-none-match", etag) |> get(path)
        assert response(again, 304) == ""
      end
    end

    # As `batches/{sequence}`: the `.json` suffix is optional, the bytes the same.
    test "roots/N without .json serves the same bytes", %{conn: conn, v2: v2} do
      resp = get(conn, "/api/precompiled/roots/2")
      assert response(resp, 200) == v2
      assert_documented_response(resp, "getRootVersion")
    end

    test "roots/N.json is 404, not cacheable, for any other N", %{conn: conn} do
      for n <- ["3.json", "0.json", "01.json", "-1.json", "abc.json", "1.5.json", "9999999.json"] do
        resp = get(conn, "/api/precompiled/roots/#{n}")
        assert response(resp, 404), n
        assert get_resp_header(resp, "cache-control") == ["no-store"], n
      end

      assert_documented_response(get(conn, "/api/precompiled/roots/3.json"), "getRootVersion")
    end

    test "root.json does not depend on the signing key", %{conn: conn, v2: v2} do
      Portal.PrecompiledTrust.key_paths!([])
      assert response(get(conn, "/api/precompiled/root.json"), 200) == v2
    end

    test "root.json is 404 when the committed chain is broken", %{roots: roots} do
      File.rm!(Path.join(roots, "1.json"))
      resp = build_conn() |> get("/api/precompiled/root.json")
      assert response(resp, 404)
      assert get_resp_header(resp, "cache-control") == ["no-store"]
      assert_documented_response(resp, "getRoot")
    end

    test "HEAD root.json answers the GET headers with no body", %{conn: conn} do
      get_resp = get(conn, "/api/precompiled/root.json")
      head_resp = build_conn() |> head("/api/precompiled/root.json")

      assert head_resp.status == 200
      assert head_resp.resp_body == ""
      assert get_resp_header(head_resp, "etag") == get_resp_header(get_resp, "etag")

      assert get_resp_header(head_resp, "cache-control") ==
               get_resp_header(get_resp, "cache-control")
    end

    test "batch.json is 503 before any batch and the newest after", %{conn: conn, key: key} do
      empty = get(conn, "/api/precompiled/batch.json")
      assert response(empty, 503)
      assert get_resp_header(empty, "cache-control") == ["no-store"]
      assert_documented_response(empty, "getLatestBatch")
      ingest_with_artifact()
      {:ok, b1} = Portal.BatchHooks.build_and_sign()

      old = Application.get_env(:portal, :precompiled_content_origins)
      on_exit(fn -> Application.put_env(:portal, :precompiled_content_origins, old) end)
      Application.put_env(:portal, :precompiled_content_origins, "https://cdn.example")
      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      resp = conn |> get("/api/precompiled/batch.json")

      assert {:ok, payload} =
               Portal.Precompiled.Envelope.verify_legacy(
                 json_response(resp, 200),
                 %{key.keyid => key.public},
                 1
               )

      assert_documented_response(resp, "getLatestBatch")
      assert_api_schema(JSON.decode!(payload), "BatchPayload")
      assert JSON.decode!(payload)["sequence"] == b2.sequence
      raw = response(resp, 200)
      assert get_resp_header(resp, "etag") == [PortalWeb.PrecompiledHTTP.etag(raw)]
      assert get_resp_header(resp, "cache-control") == ["public, max-age=60, must-revalidate"]
      hist_resp = get(conn, "/api/precompiled/batches/#{b1.sequence}.json")
      hist = json_response(hist_resp, 200)
      assert_documented_response(hist_resp, "getBatch")

      assert {:ok, p1} =
               Portal.Precompiled.Envelope.verify_legacy(hist, %{key.keyid => key.public}, 1)

      assert JSON.decode!(p1)["sequence"] == b1.sequence
      missing = get(conn, "/api/precompiled/batches/999.json")
      assert response(missing, 404)
      assert get_resp_header(missing, "cache-control") == ["no-store"]
      assert_documented_response(missing, "getBatch")
    end

    test "batch.json payload with content conforms to BatchPayload", %{key: key} do
      old = Application.get_env(:portal, :precompiled_content_origins)
      on_exit(fn -> Application.put_env(:portal, :precompiled_content_origins, old) end)
      Application.put_env(:portal, :precompiled_content_origins, "https://cdn.example")
      ingest_with_artifact()
      {:ok, _} = Portal.BatchHooks.build_and_sign()

      resp = build_conn() |> get("/api/precompiled/batch.json")

      {:ok, payload} =
        Portal.Precompiled.Envelope.verify_legacy(
          json_response(resp, 200),
          %{key.keyid => key.public},
          1
        )

      assert JSON.decode!(payload)["content"] == ["https://cdn.example"]
      assert_api_schema(JSON.decode!(payload), "BatchPayload")
    end

    test "root.json answers 304 to its own etag", %{conn: conn} do
      first = get(conn, "/api/precompiled/root.json")
      [etag] = get_resp_header(first, "etag")
      assert get_resp_header(first, "cache-control") == ["public, max-age=60, must-revalidate"]

      again =
        build_conn() |> put_req_header("if-none-match", etag) |> get("/api/precompiled/root.json")

      assert response(again, 304) == ""
      assert get_resp_header(again, "etag") == [etag]
      assert get_resp_header(again, "cache-control") == ["public, max-age=60, must-revalidate"]
      assert_documented_response(again, "getRoot")
    end

    test "batch.json etag is stable, answers 304, and moves with a new batch" do
      ingest_with_artifact()
      {:ok, _} = Portal.BatchHooks.build_and_sign()

      a = build_conn() |> get("/api/precompiled/batch.json")
      b = build_conn() |> get("/api/precompiled/batch.json")
      [etag] = get_resp_header(a, "etag")
      assert get_resp_header(b, "etag") == [etag]
      assert etag == PortalWeb.PrecompiledHTTP.etag(response(a, 200))

      for inm <- [etag, "W/" <> etag, ~s("nope", #{etag})] do
        resp =
          build_conn()
          |> put_req_header("if-none-match", inm)
          |> get("/api/precompiled/batch.json")

        assert response(resp, 304) == ""
        assert_documented_response(resp, "getLatestBatch")
      end

      # The tag a client cached before this change names no current bytes.
      old_style =
        build_conn()
        |> put_req_header("if-none-match", ~s("batch-1"))
        |> get("/api/precompiled/batch.json")

      assert response(old_style, 200) != ""

      {:ok, _} = Portal.BatchHooks.build_and_sign()

      newer =
        build_conn()
        |> put_req_header("if-none-match", etag)
        |> get("/api/precompiled/batch.json")

      body = response(newer, 200)
      refute get_resp_header(newer, "etag") == [etag]
      assert get_resp_header(newer, "etag") == [PortalWeb.PrecompiledHTTP.etag(body)]
    end

    test "batches/<n>.json answers 304 to its own etag" do
      ingest_with_artifact()
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      path = "/api/precompiled/batches/#{b1.sequence}.json"
      [etag] = build_conn() |> get(path) |> get_resp_header("etag")

      resp = build_conn() |> put_req_header("if-none-match", etag) |> get(path)
      assert response(resp, 304) == ""
      assert get_resp_header(resp, "cache-control") == ["public, max-age=60, must-revalidate"]
      assert_documented_response(resp, "getBatch")
    end

    test "manifest endpoint serves the batch's bytes after a new ingest", %{conn: conn} do
      first = ingest_with_artifact()
      name = first["package"]["name"]
      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = Portal.Precompiled.Batches.manifests(batch)[name]

      ingest_with_artifact(
        first
        |> Map.put("run_id", "run-2")
        |> Map.put("finished_at", "2026-10-21T12:00:00Z")
      )

      resp = conn |> get("/api/precompiled/manifests/#{name}.json")
      assert Base.encode16(:crypto.hash(:sha256, response(resp, 200)), case: :lower) == sha
      assert get_resp_header(resp, "etag") == [~s("#{sha}")]
      assert_documented_response(resp, "getManifest")
    end

    test "a toolchain build's manifest is served as the batch signed it", %{conn: conn} do
      name = "tc_api_#{System.unique_integer([:positive])}"
      ingest_toolchain_build(name, "0.3.0")
      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = Portal.Precompiled.Batches.manifests(batch)[name]
      assert is_binary(sha)

      # A newer build after the batch: the endpoint still serves what was signed.
      ingest_toolchain_build(name, "0.3.0", finished_at: "2026-10-25T10:00:00Z")

      resp = conn |> get("/api/precompiled/manifests/#{name}.json")
      assert Base.encode16(:crypto.hash(:sha256, response(resp, 200)), case: :lower) == sha
      assert get_resp_header(resp, "etag") == [~s("#{sha}")]
      assert json_response(resp, 200)["format"] == 3
      assert_documented_response(resp, "getManifest")
    end

    test "a per-name manifest is private to the client and answers 304 by its sha" do
      first = ingest_with_artifact()
      name = first["package"]["name"]
      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = Portal.Precompiled.Batches.manifests(batch)[name]
      path = "/api/precompiled/manifests/#{name}.json"

      resp = build_conn() |> get(path)
      assert get_resp_header(resp, "cache-control") == ["private, max-age=60"]
      assert get_resp_header(resp, "etag") == [~s("#{sha}")]

      again = build_conn() |> put_req_header("if-none-match", ~s("#{sha}")) |> get(path)
      assert response(again, 304) == ""
      assert_documented_response(again, "getManifest")
    end

    defp sha_of(body), do: Base.encode16(:crypto.hash(:sha256, body), case: :lower)

    # Production manifests average over 128 KiB, one zstd stream chunk; the
    # store compresses them, and both routes must serve the exact bytes.
    test "a manifest larger than one zstd stream chunk is served exactly by name and by sha" do
      name = "tc_big_#{System.unique_integer([:positive])}"

      deps_lock =
        for n <- 1..4_000, into: %{} do
          {"dep_#{n}", %{"version" => "1.0.#{n}", "checksum" => sha_of("#{name}-#{n}")}}
        end

      ingest_toolchain_build(name, "0.3.0", deps_lock: deps_lock)
      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = Portal.Precompiled.Batches.manifests(batch)[name]
      assert is_binary(sha)

      on_disk = File.read!(ArtifactStore.blob_path(sha))
      assert <<0x28, 0xB5, 0x2F, 0xFD, _::binary>> = on_disk
      assert {:ok, decoded_size} = Portal.ArtifactStore.Zstd.content_size(on_disk)
      assert decoded_size > 300 * 1024

      by_name = build_conn() |> get("/api/precompiled/manifests/#{name}.json")
      by_sha = build_conn() |> get("/api/precompiled/manifests/by-sha/#{sha}.json")

      for resp <- [by_name, by_sha] do
        body = response(resp, 200)
        assert byte_size(body) == decoded_size
        assert sha_of(body) == sha
        assert get_resp_header(resp, "etag") == [~s("#{sha}")]
      end
    end

    test "a manifest by sha: the batch's bytes, immutable, 304 on its etag" do
      name = ingest_with_artifact()["package"]["name"]
      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = Portal.Precompiled.Batches.manifests(batch)[name]
      path = "/api/precompiled/manifests/by-sha/#{sha}.json"

      resp = build_conn() |> get(path)
      assert sha_of(response(resp, 200)) == sha
      assert json_response(resp, 200)["format"] == 3
      assert get_resp_header(resp, "cache-control") == ["public, max-age=31536000, immutable"]
      assert get_resp_header(resp, "etag") == [~s("#{sha}")]
      assert_documented_response(resp, "getManifestBySha")

      again = build_conn() |> put_req_header("if-none-match", ~s("#{sha}")) |> get(path)
      assert response(again, 304) == ""
      assert_documented_response(again, "getManifestBySha")
    end

    # Older batches also recorded the shas of a retired document shape, under
    # another `format` in `precompiled_manifest_refs`. Their bytes are still
    # in the store, but no client reads them: by sha they answer as a sha no
    # batch named.
    test "a sha recorded only for a retired format is not served" do
      for {format, bytes} <- [
            {1, ~s({"versions":{"1.0.0":{"nerves_system_rpi4":{"ebin":[],"priv":[]}}}})},
            {2, ~s({"format":2,"versions":{"1.0.0":{"builds":[]}},"updated_at":null})}
          ] do
        {:ok, sha} = Portal.Precompiled.Manifests.store(bytes)

        Portal.Repo.query!(
          "INSERT INTO precompiled_manifest_refs (sha256, format, first_sequence) " <>
            "VALUES ($1, $2, 1)",
          [sha, format]
        )

        resp = build_conn() |> get("/api/precompiled/manifests/by-sha/#{sha}.json")
        assert response(resp, 404), inspect(format)
        assert get_resp_header(resp, "cache-control") == ["no-store"]
        assert get_resp_header(resp, "etag") == []
        assert_documented_response(resp, "getManifestBySha")
      end
    end

    test "a manifest an older batch named stays servable by sha" do
      first = ingest_with_artifact()
      name = first["package"]["name"]
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      old = Portal.Precompiled.Batches.manifests(b1)[name]

      ingest_with_artifact(
        first
        |> Map.put("run_id", "run-2")
        |> Map.put("finished_at", "2026-10-21T12:00:00Z")
      )

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      refute Portal.Precompiled.Batches.manifests(b2)[name] == old
      resp = build_conn() |> get("/api/precompiled/manifests/by-sha/#{old}.json")
      assert sha_of(response(resp, 200)) == old
    end

    # `Portal.Workers.BatchRetention` deletes batches older than seven days.
    # A deleted sequence answers exactly as one never signed, and every sha
    # the deleted batch named stays servable by sha: the refs and the stored
    # bytes are not the batch's rows.
    test "a batch retention deleted is a 404 like an unknown one; what it named stays by sha",
         %{conn: conn, key: key} do
      first = ingest_with_artifact()
      name = first["package"]["name"]
      tc_name = "tc_retention_#{System.unique_integer([:positive])}"
      ingest_toolchain_build(tc_name, "0.3.0")
      {:ok, b1} = Portal.BatchHooks.build_and_sign()
      old = Portal.Precompiled.Batches.manifests(b1)[name]
      old_tc = Portal.Precompiled.Batches.manifests(b1)[tc_name]
      assert is_binary(old) and is_binary(old_tc)

      # A newer build of each, so that b2 names neither of b1's shas and
      # only the deleted batch ever named them.
      ingest_with_artifact(
        first
        |> Map.put("run_id", "run-2")
        |> Map.put("finished_at", "2026-10-21T12:00:00Z")
      )

      ingest_toolchain_build(tc_name, "0.3.0", finished_at: "2026-10-25T10:00:00Z")

      {:ok, b2} = Portal.BatchHooks.build_and_sign()
      new = Portal.Precompiled.Batches.manifests(b2)[name]
      new_tc = Portal.Precompiled.Batches.manifests(b2)[tc_name]
      refute new == old
      assert is_binary(new_tc)
      refute new_tc == old_tc

      Portal.Repo.query!(
        "UPDATE precompiled_batches SET inserted_at = inserted_at - interval '8 days' " <>
          "WHERE sequence = $1",
        [b1.sequence]
      )

      assert %{deleted: 1} = Portal.Workers.BatchRetention.run(pause_ms: 0)
      assert Portal.Precompiled.Batches.get(b1.sequence) == nil

      gone = get(conn, "/api/precompiled/batches/#{b1.sequence}.json")
      unknown = build_conn() |> get("/api/precompiled/batches/999.json")
      assert json_response(gone, 404) == json_response(unknown, 404)
      assert get_resp_header(gone, "cache-control") == ["no-store"]
      assert get_resp_header(gone, "etag") == []
      assert_documented_response(gone, "getBatch")

      kept = build_conn() |> get("/api/precompiled/batches/#{b2.sequence}.json")

      assert {:ok, p2} =
               Portal.Precompiled.Envelope.verify_legacy(
                 json_response(kept, 200),
                 %{key.keyid => key.public},
                 1
               )

      assert JSON.decode!(p2)["sequence"] == b2.sequence

      latest = build_conn() |> get("/api/precompiled/batch.json")

      assert {:ok, pl} =
               Portal.Precompiled.Envelope.verify_legacy(
                 json_response(latest, 200),
                 %{key.keyid => key.public},
                 1
               )

      assert JSON.decode!(pl)["sequence"] == b2.sequence

      for sha <- [old, new, old_tc, new_tc] do
        resp = build_conn() |> get("/api/precompiled/manifests/by-sha/#{sha}.json")
        assert sha_of(response(resp, 200)) == sha
      end

      per_name = build_conn() |> get("/api/precompiled/manifests/#{name}.json")
      assert get_resp_header(per_name, "etag") == [~s("#{new}")]
    end

    test "the systems table a batch names, by sha" do
      ingest_toolchain_build("tc_systems_#{System.unique_integer([:positive])}", "0.3.0")

      {:ok, _row} =
        Portal.Catalog.SystemAbi.observe(%{
          system_pkg: "nerves_system_rpi4",
          version: "2.2.2",
          source: "lock",
          toolchain_pkg: "nerves_toolchain_aarch64_nerves_linux_gnu",
          toolchain_version: "15.3.1",
          otp: "28.1.2",
          libs: %{"libc.so.6" => ["GLIBC_2.17"]}
        })

      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = JSON.decode!(batch.payload)["systems"]
      path = "/api/precompiled/systems/by-sha/#{sha}.json"

      resp = build_conn() |> get(path)
      assert sha_of(response(resp, 200)) == sha
      assert ["application/json" <> _] = get_resp_header(resp, "content-type")
      assert get_resp_header(resp, "cache-control") == ["public, max-age=31536000, immutable"]
      assert get_resp_header(resp, "etag") == [~s("#{sha}")]

      assert %{"format" => 1, "systems" => %{"nerves_system_rpi4" => %{"2.2.2" => _}}} =
               assert_documented_response(resp, "getSystemsBySha")

      again = build_conn() |> put_req_header("if-none-match", ~s("#{sha}")) |> get(path)
      assert response(again, 304) == ""

      # Without the suffix, an unknown sha, or a manifest's sha: 404, no-store.
      manifest_sha = Portal.Precompiled.Batches.manifests(batch) |> Map.values() |> hd()

      for raw <- [sha, "#{String.duplicate("a", 64)}.json", "#{manifest_sha}.json"] do
        miss = build_conn() |> get("/api/precompiled/systems/by-sha/#{raw}")
        assert response(miss, 404), raw
        assert get_resp_header(miss, "cache-control") == ["no-store"], raw
        assert get_resp_header(miss, "etag") == [], raw
        assert_documented_response(miss, "getSystemsBySha")
      end
    end

    # The store holds file blobs too; by-sha must not serve one past the
    # files route's publication gate.
    test "a file blob is not a manifest" do
      ingest_with_artifact()
      {:ok, _} = Portal.BatchHooks.build_and_sign()
      file_sha = "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"
      assert Portal.ArtifactStore.present?(file_sha)

      resp = build_conn() |> get("/api/precompiled/manifests/by-sha/" <> file_sha <> ".json")
      assert response(resp, 404)
      assert get_resp_header(resp, "cache-control") == ["no-store"]
      assert get_resp_header(resp, "etag") == []
    end

    test "bytes that no longer hash to the name are never served" do
      name = ingest_with_artifact()["package"]["name"]
      {:ok, batch} = Portal.BatchHooks.build_and_sign()
      sha = Portal.Precompiled.Batches.manifests(batch)[name]
      File.write!(Portal.ArtifactStore.blob_path(sha), ~s({"versions":{}}))

      resp = build_conn() |> get("/api/precompiled/manifests/by-sha/#{sha}.json")
      assert response(resp, 404)
      assert get_resp_header(resp, "cache-control") == ["no-store"]
      assert get_resp_header(resp, "etag") == []
    end

    test "malformed names are 404 no-store" do
      upper = String.duplicate("A", 64)
      short = String.duplicate("a", 63)
      ok = String.duplicate("a", 64)

      for raw <- [
            "#{upper}.json",
            "#{short}.json",
            ok,
            "#{ok}.json.json",
            "#{ok}.JSON",
            "..%2F#{ok}.json"
          ] do
        resp = build_conn() |> get("/api/precompiled/manifests/by-sha/#{raw}")
        assert resp.status == 404, raw
        assert get_resp_header(resp, "cache-control") == ["no-store"], raw
        assert get_resp_header(resp, "etag") == [], raw
      end
    end

    # Hex names match ^[a-z][a-z0-9_]*$, so no package is called "by-sha";
    # the per-name route still owns that one-segment path regardless.
    test "the by-sha prefix does not shadow the per-name route" do
      resp = build_conn() |> get("/api/precompiled/manifests/by-sha.json")
      assert resp.private[:phoenix_action] == :precompiled_manifest
      assert response(resp, 404)
    end
  end

  describe "signing key list endpoint" do
    @describetag :tmp_dir
    import Portal.PrecompiledTrust

    setup %{tmp_dir: dir} do
      [ra, i1, s1] = [key(), p256_key(), p256_key()]
      now = DateTime.utc_now()

      v1 =
        tiered_root_envelope(
          %{version: 1, expires: DateTime.add(now, 300, :day), root: [ra], intermediate: [i1]},
          [ra]
        )

      write_roots!(Path.join(dir, "roots"), [v1])

      list = fn signer ->
        list_envelope(
          %{
            version: 1,
            issued: now,
            expires: DateTime.add(now, 30, :day),
            keys: [{s1, "active"}]
          },
          [signer]
        )
      end

      %{i1: i1, list: list}
    end

    test "503 before any list, as documented", %{conn: conn} do
      resp = get(conn, "/api/precompiled/keys/signing.json")
      assert response(resp, 503)
      assert_documented_response(resp, "getSigningKeys")
    end

    test "the stored bytes, as documented, when the served root's intermediate key signed them",
         %{conn: conn, i1: i1, list: list} do
      body = list.(i1)
      store_list!(body)
      resp = get(conn, "/api/precompiled/keys/signing.json")
      assert response(resp, 200) == body
      assert_documented_response(resp, "getSigningKeys")
      [etag] = get_resp_header(resp, "etag")
      again = build_conn() |> put_req_header("if-none-match", etag) |> get(resp.request_path)
      assert response(again, 304) == ""
      assert_documented_response(again, "getSigningKeys")
    end

    test "503, not a list clients refuse, when the served root's intermediate key did not sign it",
         %{conn: conn, list: list} do
      store_list!(list.(p256_key()))
      resp = get(conn, "/api/precompiled/keys/signing.json")
      assert response(resp, 503)
      assert get_resp_header(resp, "cache-control") == ["no-store"]
    end
  end

  describe "GET /api/failing" do
    # The fixture's latest run fails on one system, so `jason` is a top failing package.
    test "?limit=1 returns one package, cached by the minute", %{conn: conn} do
      ingest_fixture()

      conn = get(conn, "/api/failing?limit=1")
      body = json_response(conn, 200)
      assert_documented_response(conn, "listFailing")

      assert ["public, max-age=60"] = get_resp_header(conn, "cache-control")
      assert body["schema"] == 1
      assert body["sort"] == "recent"
      assert is_binary(body["generated_at"])
      assert [package] = body["packages"]
      assert package["name"] == "jason"
      assert package["status"] in ["fail", "error"]
      assert [%{"system" => system, "status" => status} | _] = package["failing_targets"]
      assert system =~ "@"
      assert status in ["fail", "error"]
    end

    test "invalid params fall back to defaults instead of erroring", %{conn: conn} do
      ingest_fixture()

      resp = get(conn, "/api/failing?sort=bogus&limit=nope&system=")
      body = json_response(resp, 200)
      assert_documented_response(resp, "listFailing")

      assert body["sort"] == "recent"
      assert [%{"name" => "jason"}] = body["packages"]
    end

    test "?sort=all is echoed back", %{conn: conn} do
      assert %{"sort" => "all", "packages" => []} =
               conn |> get("/api/failing?sort=all") |> json_response(200)
    end
  end
end
