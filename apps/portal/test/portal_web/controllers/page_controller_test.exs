defmodule PortalWeb.PageControllerTest do
  use PortalWeb.ConnCase
  require Phoenix.LiveViewTest
  use Oban.Testing, repo: Portal.Repo

  # `add_test_passkey/1`: an admin without one is bounced to
  # `/settings/security` by `PortalWeb.Plugs.RequireAdmin`, so every admin
  # here that means to reach an admin page carries one. The gate itself is
  # covered in `PortalWeb.Plugs.RequireAdminTest`.
  import Portal.Test.AccountsFixtures, only: [add_test_passkey: 1]

  defmodule StubVersions do
    def latest_version(_package), do: {:ok, "1.0.0"}
  end

  setup do
    Application.put_env(:portal, :package_version_resolver, StubVersions)
    on_exit(fn -> Application.delete_env(:portal, :package_version_resolver) end)
    :ok
  end

  test "GET /request-scan", %{conn: conn} do
    conn = get(conn, ~p"/request-scan")
    assert html_response(conn, 200) =~ "Request scans for packages"
    assert html_response(conn, 200) =~ "Verify with Hex.pm"
    assert html_response(conn, 200) =~ "Verify with GitHub"
    assert html_response(conn, 200) =~ "Request manual review"
    assert html_response(conn, 200) =~ "data-package-picker"
  end

  test "logged-out header shows a sign-in link, not the settings/log-out one", %{conn: conn} do
    conn = get(conn, ~p"/login")
    html = html_response(conn, 200)

    assert html =~ ~s(<a class="n-header__signin" href="/login">Sign in</a>)
    refute html =~ ~s(href="/settings")
    refute html =~ "Log out"

    # In the menu the burger opens once the header no longer fits one row.
    doc = LazyHTML.from_document(html)
    assert LazyHTML.query(doc, ~s(#site-menu a[href="/login"])) |> Enum.count() == 1
  end

  test "POST /requests/anonymous creates a pending manual-review request", %{conn: conn} do
    conn = post(conn, ~p"/requests/anonymous", %{"package" => "anon_one"})

    assert html_response(conn, 200) =~ "pending human review"

    requests =
      Portal.ScanRequests.ScanRequest
      |> Ash.read!(domain: Portal.ScanRequests)

    assert Enum.any?(
             requests,
             &(&1.package_name == "anon_one" and &1.source == :anonymous_manual and
                 &1.status == :pending)
           )
  end

  test "POST /requests/anonymous accepts multiple package names", %{conn: conn} do
    conn = post(conn, ~p"/requests/anonymous", %{"packages" => "anon_two\nanon_three, anon_four"})

    assert html_response(conn, 200) =~ "Accepted anonymous 3 requests"

    package_names =
      Portal.ScanRequests.ScanRequest
      |> Ash.read!(domain: Portal.ScanRequests)
      |> Enum.map(& &1.package_name)

    assert "anon_two" in package_names
    assert "anon_three" in package_names
    assert "anon_four" in package_names
  end

  defp stored_request_names do
    Portal.ScanRequests.ScanRequest
    |> Ash.read!(domain: Portal.ScanRequests)
    |> Enum.map(& &1.package_name)
  end

  test "POST /requests/anonymous refuses names hex.pm does not know, storing nothing", %{
    conn: conn
  } do
    Process.put({:fake_hex_package, "not_on_hex"}, {:ok, false})
    Process.put({:fake_hex_package, "also_missing"}, {:ok, false})

    conn =
      post(conn, ~p"/requests/anonymous", %{
        "packages" => "real_pkg not_on_hex also_missing"
      })

    assert html_response(conn, 200) =~ "Not a Hex package: not_on_hex, also_missing."
    assert stored_request_names() == []
  end

  test "POST /requests/anonymous stores nothing when hex.pm cannot be reached", %{conn: conn} do
    Process.put({:fake_hex_package, "flaky_pkg"}, {:error, :hex_api_unavailable})

    conn = post(conn, ~p"/requests/anonymous", %{"packages" => "real_pkg flaky_pkg"})

    assert html_response(conn, 200) =~
             "Could not reach hex.pm to check the package names. Try again in a moment."

    assert stored_request_names() == []
  end

  test "POST /requests/anonymous refuses more than 25 names before looking any up", %{
    conn: conn
  } do
    names = Enum.map(1..26, &"capped_#{&1}")
    # Were any of them looked up, this answer would refuse the submission with
    # a different message.
    for name <- names, do: Process.put({:fake_hex_package, name}, {:ok, false})

    conn = post(conn, ~p"/requests/anonymous", %{"packages" => Enum.join(names, " ")})

    assert html_response(conn, 200) =~ "Request at most 25 packages at a time."
    assert stored_request_names() == []
  end

  test "POST /requests/anonymous accepts exactly 25 names", %{conn: conn} do
    names = Enum.map(1..25, &"capped_#{&1}")

    conn = post(conn, ~p"/requests/anonymous", %{"packages" => Enum.join(names, " ")})

    assert html_response(conn, 200) =~ "Accepted anonymous 25 requests"
  end

  test "POST /requests/anonymous accepts a name hex.pm knows", %{conn: conn} do
    Process.put({:fake_hex_package, "known_pkg"}, {:ok, true})

    conn = post(conn, ~p"/requests/anonymous", %{"packages" => "known_pkg"})

    assert html_response(conn, 200) =~ "pending human review"
    assert stored_request_names() == ["known_pkg"]
  end

  test "POST /requests/anonymous deduplicates open package requests", %{conn: conn} do
    _conn = post(conn, ~p"/requests/anonymous", %{"packages" => "anon_dedupe anon_dedupe"})
    _conn = post(conn, ~p"/requests/anonymous", %{"packages" => "anon_dedupe"})

    requests =
      Portal.ScanRequests.ScanRequest
      |> Ash.read!(domain: Portal.ScanRequests)
      |> Enum.filter(&(&1.package_name == "anon_dedupe" and &1.status == :pending))

    assert length(requests) == 1
  end

  test "submitting an anonymous request shows a confirmation panel linking to each request", %{
    conn: conn
  } do
    conn =
      post(conn, ~p"/requests/anonymous", %{
        "packages" => "coolpkg",
        "verification_method" => "anonymous"
      })

    body = html_response(conn, 200)
    assert body =~ "track progress"
    assert body =~ "coolpkg"

    # the package page is where its progress is shown
    assert body =~ ~s(href="/packages/coolpkg")
  end

  test "POST /auth/github/start reports unavailable without a configured GitHub client", %{
    conn: conn
  } do
    conn = post(conn, ~p"/auth/github/start", %{"packages" => "jason"})

    assert html_response(conn, 200) =~ "GitHub login is unavailable"
  end

  # An enrolled admin who signed in with a password does not land on `/admin`,
  # because `RequireAdmin` would refuse that session the moment it arrived --
  # a redirect, a second redirect and an error flash. The passkey landing is
  # pinned in `PortalWeb.PasskeyControllerTest` instead, on the path that can
  # actually reach it.
  test "signing in with a password does not land an enrolled admin on /admin", %{conn: conn} do
    {:ok, admin} =
      Portal.Accounts.seed_admin_user("landing_admin", "correct horse battery staple")

    add_test_passkey(admin)

    conn =
      post(conn, ~p"/login", %{
        "username" => admin.username,
        "password" => "correct horse battery staple"
      })

    assert redirected_to(conn) == ~p"/settings/security"
    assert get_session(conn, :login_method) == :password
  end

  test "an admin without a passkey lands on security settings instead", %{conn: conn} do
    # Otherwise every login is a redirect to `/admin`, an immediate second
    # redirect back out and an error flash -- the enrolment prompt reading as
    # a failure, on every login, forever.
    {:ok, _admin} =
      Portal.Accounts.seed_admin_user("landing_unenrolled", "correct horse battery staple")

    conn =
      post(conn, ~p"/login", %{
        "username" => "landing_unenrolled",
        "password" => "correct horse battery staple"
      })

    assert redirected_to(conn) == ~p"/settings/security"
  end

  test "signing in as an ordinary user still lands on the scan request form", %{conn: conn} do
    # The other half of the branch, and the reason it is a separate test: a
    # `landing_path/1` that ignored its argument and always returned `/admin`
    # would satisfy the admin case above while sending every visitor to a page
    # they are not allowed to see.
    {:ok, _user} =
      Portal.Accounts.register_user("landing_plain", "correct horse battery staple")

    conn =
      post(conn, ~p"/login", %{
        "username" => "landing_plain",
        "password" => "correct horse battery staple"
      })

    assert redirected_to(conn) == ~p"/request-scan"
  end

  test "a password login clears a stale pending provider identity", %{conn: conn} do
    # A provider sign-in abandoned at choose-username must not survive a
    # login by another route and later create an account from this session.
    {:ok, user} = Portal.Accounts.register_user("stale_pending", "correct horse battery staple")

    stale = %{
      "provider" => "hex",
      "uid" => "someone-else",
      "username" => "someone-else",
      "profile" => %{},
      "at" => System.system_time(:second)
    }

    conn =
      conn
      |> init_test_session(%{pending_identity: stale})
      |> post(~p"/login", %{
        "username" => "stale_pending",
        "password" => "correct horse battery staple"
      })

    assert get_session(conn, :user_id) == user.id
    refute get_session(conn, :pending_identity)
  end

  test "GET /admin redirects anonymous users", %{conn: conn} do
    conn = get(conn, ~p"/admin")

    assert redirected_to(conn) == ~p"/login"
  end

  test "GET /settings redirects anonymous users", %{conn: conn} do
    conn = get(conn, ~p"/settings")

    assert redirected_to(conn) == ~p"/login"
  end

  test "GET /settings shows the current username for signed-in users", %{conn: conn} do
    {:ok, user} = Portal.Accounts.register_user("settings_viewer", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> get(~p"/settings")

    body = html_response(conn, 200)
    assert body =~ "Account settings"
    assert body =~ "Change username"
    assert body =~ "Change password"
    assert body =~ "settings_viewer"
  end

  test "POST /settings updates the username", %{conn: conn} do
    {:ok, user} = Portal.Accounts.register_user("settings_rename", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> post(~p"/settings", %{"username" => "settings_renamed"})

    assert html_response(conn, 200) =~ "Account settings updated."

    assert {:ok, updated} = Portal.Accounts.get_user(user.id)
    assert updated.username == "settings_renamed"
  end

  test "POST /settings rejects a username taken by another user", %{conn: conn} do
    {:ok, other} = Portal.Accounts.register_user("settings_taken", "correct horse battery staple")
    {:ok, user} = Portal.Accounts.register_user("settings_thief", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> post(~p"/settings", %{"username" => other.username})

    assert html_response(conn, 200) =~ "That username is already registered."

    assert {:ok, unchanged} = Portal.Accounts.get_user(user.id)
    assert unchanged.username == "settings_thief"
  end

  test "POST /settings rejects an invalid username", %{conn: conn} do
    {:ok, user} =
      Portal.Accounts.register_user("settings_invalid", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> post(~p"/settings", %{"username" => "no"})

    assert html_response(conn, 200) =~ "Use a username with 3-40 letters"

    assert {:ok, unchanged} = Portal.Accounts.get_user(user.id)
    assert unchanged.username == "settings_invalid"
  end

  test "POST /settings keeping the same username succeeds", %{conn: conn} do
    {:ok, user} = Portal.Accounts.register_user("settings_same", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> post(~p"/settings", %{"username" => "settings_same"})

    assert html_response(conn, 200) =~ "Account settings updated."

    assert {:ok, updated} = Portal.Accounts.get_user(user.id)
    assert updated.username == "settings_same"
  end

  test "POST /settings changes the password with the correct current password", %{conn: conn} do
    {:ok, user} = Portal.Accounts.register_user("settings_pwd", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> post(~p"/settings", %{
        "current_password" => "correct horse battery staple",
        "new_password" => "another much longer secret"
      })

    assert html_response(conn, 200) =~ "Account settings updated."

    assert {:ok, updated} = Portal.Accounts.get_user(user.id)
    refute Argon2.verify_pass("correct horse battery staple", updated.password_hash)
    assert Argon2.verify_pass("another much longer secret", updated.password_hash)
  end

  test "POST /settings rejects a wrong current password", %{conn: conn} do
    {:ok, user} = Portal.Accounts.register_user("settings_badpwd", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> post(~p"/settings", %{
        "current_password" => "wrong horse battery staple",
        "new_password" => "another much longer secret"
      })

    assert html_response(conn, 200) =~ "Current password is incorrect."

    assert {:ok, unchanged} = Portal.Accounts.get_user(user.id)
    assert Argon2.verify_pass("correct horse battery staple", unchanged.password_hash)
    refute Argon2.verify_pass("another much longer secret", unchanged.password_hash)
  end

  test "POST /settings rejects a too-short new password", %{conn: conn} do
    {:ok, user} =
      Portal.Accounts.register_user("settings_shortpwd", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> post(~p"/settings", %{
        "current_password" => "correct horse battery staple",
        "new_password" => "short"
      })

    assert html_response(conn, 200) =~ "New password must be at least 12 characters."

    assert {:ok, unchanged} = Portal.Accounts.get_user(user.id)
    assert Argon2.verify_pass("correct horse battery staple", unchanged.password_hash)
  end

  test "signed-in nav links to the settings page", %{conn: conn} do
    {:ok, user} = Portal.Accounts.register_user("settings_nav", "correct horse battery staple")

    conn =
      conn
      |> init_test_session(user_id: user.id)
      |> get(~p"/settings")

    assert html_response(conn, 200) =~ ~r/href="\/settings">\s*Settings/
  end

  defp signed_in_admin(conn, username) do
    {:ok, admin} = Portal.Accounts.seed_admin_user(username, "correct horse battery staple")
    {init_test_session(conn, user_id: add_test_passkey(admin).id, login_method: :passkey), admin}
  end

  # Every one of these routes takes an action on the queue. `RequireAdmin` is
  # the only thing standing between them and the open internet, so each is
  # checked for the gate as well as for the action.
  test "the new admin routes are all closed to anonymous visitors", %{conn: conn} do
    for path <- [
          ~p"/admin/argus",
          ~p"/admin/maintenance/toolchain-sweep",
          ~p"/admin/maintenance/repair-file-modes",
          ~p"/admin/maintenance/system-abi-backfill"
        ] do
      assert redirected_to(post(recycle(conn), path)) == ~p"/login"
    end
  end

  test "POST /admin/argus saves the settings and shows them", %{conn: conn} do
    {conn, _admin} = signed_in_admin(conn, "admin_argus")

    conn =
      post(conn, ~p"/admin/argus", %{
        "argus" => %{
          "enabled" => "true",
          "analyses" => ["default", "unsafe_input"],
          "scope" => "all",
          "min_severity" => "error",
          "timeout_seconds" => "600"
        }
      })

    html = html_response(conn, 200)
    assert html =~ "Static analysis (argus)"
    assert html =~ "Saved argus settings."
    assert Portal.Settings.get().argus_analyses == [:default, :unsafe_input]
  end

  test "the argus switch in the panel head submits argus[enabled] with the form", %{conn: conn} do
    {_conn, admin} = signed_in_admin(conn, "admin_argus_switch")

    settings = fn enabled ->
      build_conn()
      |> init_test_session(user_id: admin.id, login_method: :passkey)
      |> post(~p"/admin/argus", %{
        "argus" => %{
          "enabled" => enabled,
          "analyses" => ["default"],
          "scope" => "all",
          "min_severity" => "warning",
          "timeout_seconds" => "300"
        }
      })
      |> html_response(200)
      |> LazyHTML.from_document()
    end

    doc = settings.("true")
    form = LazyHTML.query(doc, ~s(form#argus-settings-form[method="post"][action="/admin/argus"]))

    assert LazyHTML.query(form, "#argus-settings .n-panel__head input#argus-enabled")
           |> Enum.count() == 1

    switch = LazyHTML.query(form, ~s(input#argus-enabled[type="checkbox"][role="switch"]))
    assert LazyHTML.attribute(switch, "name") == ["argus[enabled]"]
    assert LazyHTML.attribute(switch, "checked") == [""]

    # The hidden "false" comes first, so an unticked switch posts false.
    assert LazyHTML.query(form, ~s(input[name="argus[enabled]"])) |> LazyHTML.attribute("value") ==
             ["false", "true"]

    assert LazyHTML.query(form, ~s(input[name="argus[scope]"][value="all"][checked]))
           |> Enum.count() == 1

    doc = settings.("false")
    assert LazyHTML.query(doc, "input#argus-enabled") |> LazyHTML.attribute("checked") == []
    refute Portal.Settings.get().argus_enabled
  end

  test "POST /admin/argus with no analyses flashes an error", %{conn: conn} do
    {conn, _admin} = signed_in_admin(conn, "admin_argus_bad")

    conn =
      post(conn, ~p"/admin/argus", %{
        "argus" => %{
          "enabled" => "true",
          "scope" => "firmware",
          "min_severity" => "warning",
          "timeout_seconds" => "300"
        }
      })

    assert html_response(conn, 200) =~ "Tick at least one analysis"
  end

  test "maintenance shows precompiled batch state", %{conn: conn} do
    {conn, _admin} = signed_in_admin(conn, "admin_precompiled_state")

    html = conn |> get(~p"/admin/maintenance") |> html_response(200)
    assert html =~ "Precompiled signing"
    assert html =~ "no signing key"
    assert html =~ "no batch yet"
  end

  test "maintenance shows the toolchain counts", %{conn: conn} do
    {:ok, _run} =
      Portal.Catalog.Ingestion.ingest(
        %{
          "package" => %{"name" => "portable", "version" => "1.0.0"},
          "finished_at" => "2026-10-20T10:00:00Z",
          "systems" => %{"host" => %{"status" => "pass"}}
        },
        %{
          package: "portable",
          version: "1.0.0",
          run_id: "portable-run",
          image_digest: "sha256:x",
          files_dir: System.tmp_dir!()
        }
      )

    {conn, _admin} = signed_in_admin(conn, "admin_toolchains")

    # The counts are slow on a large catalog (the backlog count runs the
    # sweep's candidate query per toolchain), so the page renders without
    # them and fills them in once the LiveView is connected.
    static = conn |> get(~p"/admin/maintenance") |> html_response(200)
    assert static =~ "Toolchains"
    assert static =~ "Run sweep now"
    assert static =~ ~s(id="toolchain-counts-loading")
    refute static =~ ~s(id="toolchain-1.19-28-backlog")

    {:ok, view, _html} = Phoenix.LiveViewTest.live(conn, ~p"/admin/maintenance")
    html = Phoenix.LiveViewTest.render_async(view)
    assert html =~ "1.19/28"
    assert html =~ "1.20/29"
    assert html =~ ~r/id="toolchain-1\.19-28-backlog"[^>]*>\s*1\s*</
    assert html =~ ~r/id="toolchain-1\.19-28-pass"[^>]*>\s*0\s*</
    refute html =~ ~s(id="toolchain-counts-loading")
  end

  test "toolchain-sweep enqueues a sweep and redirects", %{conn: conn} do
    {conn, _admin} = signed_in_admin(conn, "admin_toolchain_sweep")

    conn = post(conn, ~p"/admin/maintenance/toolchain-sweep")
    assert redirected_to(conn) == ~p"/admin/maintenance"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Toolchain sweep queued"
    assert [_job] = all_enqueued(worker: Portal.Workers.ToolchainSweep)

    conn = post(conn, ~p"/admin/maintenance/toolchain-sweep")
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "already queued"
    assert [_job] = all_enqueued(worker: Portal.Workers.ToolchainSweep)
  end

  test "repair-file-modes enqueues a repair and redirects", %{conn: conn} do
    {conn, _admin} = signed_in_admin(conn, "admin_repair_modes")

    assert html_response(get(conn, ~p"/admin/maintenance"), 200) =~
             ~s(action="/admin/maintenance/repair-file-modes")

    conn = post(conn, ~p"/admin/maintenance/repair-file-modes")
    assert redirected_to(conn) == ~p"/admin/maintenance"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "File mode repair queued"
    assert [_job] = all_enqueued(worker: Portal.Workers.ManifestModeRepair)

    conn = post(conn, ~p"/admin/maintenance/repair-file-modes")
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "already queued"
    assert [_job] = all_enqueued(worker: Portal.Workers.ManifestModeRepair)
  end

  test "system-abi-backfill enqueues a backfill and redirects", %{conn: conn} do
    {conn, _admin} = signed_in_admin(conn, "admin_system_abi")

    assert html_response(get(conn, ~p"/admin/maintenance"), 200) =~
             ~s(action="/admin/maintenance/system-abi-backfill")

    conn = post(conn, ~p"/admin/maintenance/system-abi-backfill")
    assert redirected_to(conn) == ~p"/admin/maintenance"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "System ABI backfill queued"
    assert [_job] = all_enqueued(worker: Portal.Workers.SystemAbiBackfill)

    conn = post(conn, ~p"/admin/maintenance/system-abi-backfill")
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "already queued"
    assert [_job] = all_enqueued(worker: Portal.Workers.SystemAbiBackfill)
  end

  test "revoke-run revokes and redirects", %{conn: conn} do
    result = Portal.PrecompiledFixtures.ingest_with_artifact()
    {conn, _admin} = signed_in_admin(conn, "admin_revoke_run")

    conn = post(conn, ~p"/admin/maintenance/revoke-run", %{"run_id" => result["run_id"]})
    assert redirected_to(conn) == ~p"/admin/maintenance"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "revoked"

    conn = post(conn, ~p"/admin/maintenance/revoke-run", %{"run_id" => "nope"})
    assert Phoenix.Flash.get(conn.assigns.flash, :error)
  end

  # Without a query long enough to search, the action answers without asking
  # Hex.pm, so these run offline. The shape of a non-empty answer is pinned by
  # the schema's example (`PortalWeb.ApiSpecTest`).
  describe "GET /api/packages/hex" do
    for path <- ["/api/packages/hex", "/api/packages/hex?query=a"] do
      test "#{path} answers the documented empty list", %{conn: conn} do
        conn = get(conn, unquote(path))

        assert json_response(conn, 200) == %{"packages" => []}
        PortalWeb.ApiSpecAssertions.assert_documented_response(conn, "searchHexPackages")
      end
    end
  end
end
