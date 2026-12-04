defmodule PortalWeb.Admin.BuildersLiveTest do
  use PortalWeb.ConnCase, async: false
  use Oban.Testing, repo: Portal.Repo

  import Phoenix.LiveViewTest
  import Portal.Test.AccountsFixtures, only: [add_test_passkey: 1]

  alias Portal.Builders
  alias Portal.Builders.{CA, Lease, Leases}

  @pw "correct horse battery staple"

  setup %{conn: conn} do
    dir = Path.join(System.tmp_dir!(), "ncc-ca-#{System.unique_integer([:positive])}")
    key_path = Path.join(dir, "ca-key.pem")
    previous = Application.get_env(:portal, CA, [])
    Application.put_env(:portal, CA, Keyword.put(previous, :key_path, key_path))
    {:ok, _} = CA.init(key_path)

    on_exit(fn ->
      Application.put_env(:portal, CA, previous)
      File.rm_rf(dir)
    end)

    {:ok, admin} = Portal.Accounts.seed_admin_user("builders_admin", @pw)
    admin = add_test_passkey(admin)
    %{conn: init_test_session(conn, user_id: admin.id, login_method: :passkey)}
  end

  defp enrol!(name) do
    {:ok, %{token: token}} = Builders.create_token(name, "test")
    csr = X509.CSR.new(X509.PrivateKey.new_ec(:secp256r1), "/CN=x") |> X509.CSR.to_pem()
    {:ok, %{builder: builder}} = Builders.enrol(token, csr, %{})
    builder
  end

  defp enqueue! do
    {:ok, _} =
      Leases.enqueue(%{
        package: "jason",
        version: "1.4.4",
        image_name: "i",
        image_digest: "sha256:d",
        args: %{},
        scan_request_id: nil,
        priority: 5
      })
  end

  describe "auto-paused queues" do
    test "says when no node has paused a queue by itself", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/admin/builders")
      assert view |> element("#auto-paused") |> render() =~ "No node has paused a build queue"
    end

    test "lists every queue a node paused by itself, with the reason", %{conn: conn} do
      server = Portal.AutoPauseStub.start!()

      send(
        server,
        {:notification, :ncc_auto_pause,
         %{
           "node" => "portal@builder-b",
           "held" => [
             %{
               "queue" => "toolchain",
               "reason" => "less than 5.0 GB free on the scratch disk",
               "since" => "2026-11-17T10:00:00Z"
             }
           ]
         }}
      )

      {:ok, view, _html} = live(conn, ~p"/admin/builders")
      html = view |> element("#auto-paused") |> render()

      assert html =~ "portal@builder-b"
      assert html =~ "toolchain"
      assert html =~ "less than 5.0 GB free on the scratch disk"
      refute html =~ "No node has paused"
    end
  end

  test "shows each builder's architecture and whether the image has it", %{conn: conn} do
    path = Path.join(System.tmp_dir!(), "images-#{System.unique_integer([:positive])}.json")
    previous = Application.get_env(:portal, Portal.Builders.Images, [])
    Application.put_env(:portal, Portal.Builders.Images, Keyword.put(previous, :path, path))

    on_exit(fn ->
      Application.put_env(:portal, Portal.Builders.Images, previous)
      File.rm(path)
    end)

    digest = "sha256:" <> String.duplicate("a", 64)

    File.write!(
      path,
      Jason.encode!(%{
        "images" => %{"ncc-worker" => %{"name" => "ghcr.io/x/ncc-worker", "digest" => digest}}
      })
    )

    {:ok, amd} = Builders.set_arch(enrol!("box-amd"), "x86_64")
    {:ok, arm} = Builders.set_arch(enrol!("box-arm"), "aarch64")
    unknown = enrol!("box-new")

    {:ok, view, _html} = live(conn, ~p"/admin/builders")
    assert view |> element("#builder-arch-#{amd.id}") |> render() =~ "x86_64"
    refute view |> element("#builder-arch-#{amd.id}") |> render() =~ "no image"

    assert view |> element("#builder-arch-#{arm.id}") |> render() =~
             ~r/aarch64\s*<span[^>]*>\s*\(no image\)/

    assert view |> element("#builder-arch-#{unknown.id}") |> render() =~ "-"
    assert has_element?(view, "#worker-image", "x86_64")
  end

  test "lists builders and leases and mints a token shown once", %{conn: conn} do
    builder = enrol!("box-ui")
    enqueue!()
    {:ok, view, _html} = live(conn, ~p"/admin/builders")
    assert has_element?(view, "#builders #builder-#{builder.id}")
    assert has_element?(view, "#leases", "jason")
    assert has_element?(view, "#remote-settings")

    view |> form("#new-token-form", %{"name" => "box-new"}) |> render_submit()
    assert has_element?(view, "#enrolment-token")

    token =
      view
      |> element("#enrolment-token")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()

    assert [_, _, _] = String.split(token, ".")
  end

  test "toggles publishing, revokes, requeues and saves the routing policy", %{conn: conn} do
    builder = enrol!("builder-act")
    enqueue!()
    {:ok, lease} = Leases.claim(builder)
    # A reaped attempt: unlike a non-Hex-dep rejection, worth a remote retry.
    {:ok, lease} = Leases.fail(lease, "builder went silent")

    {:ok, view, _} = live(conn, ~p"/admin/builders")
    assert has_element?(view, "#throughput-#{builder.id}", "0 done, 1 failed")

    view
    |> element("#builder-#{builder.id} button[phx-click=toggle_publishing]")
    |> render_click()

    assert {:ok, %{publishing: true}} = Builders.get_builder(builder.id)

    view |> element("#lease-#{lease.id} button[phx-click=requeue]") |> render_click()
    assert Ash.get!(Lease, lease.id, domain: Builders).state == :queued

    view
    |> form("#remote-settings-form", %{
      "remote" => %{"remote_mode" => "on", "remote_backlog_threshold" => "4"}
    })
    |> render_submit()

    assert %{remote_mode: :on, remote_backlog_threshold: 4} = Portal.Settings.get()

    view |> element("#builder-#{builder.id} button[phx-click=revoke]") |> render_click()
    assert {:ok, %{status: :revoked}} = Builders.get_builder(builder.id)
  end

  test "the publishing switch and the routing mode show their state", %{conn: conn} do
    builder = enrol!("box-switch")
    {:ok, view, _} = live(conn, ~p"/admin/builders")
    switch = "#toggle-publishing-#{builder.id}"

    assert has_element?(
             view,
             ~s(#{switch}[role=switch][aria-checked="false"][phx-value-publishing="true"])
           )

    view |> element(switch) |> render_click()

    assert has_element?(
             view,
             ~s(#{switch}[role=switch][aria-checked="true"][phx-value-publishing="false"])
           )

    mode = Atom.to_string(Portal.Settings.get().remote_mode)

    radios =
      ~s(#remote-settings-form [role=radiogroup] input[type=radio][name="remote[remote_mode]"])

    assert view |> render() |> LazyHTML.from_document() |> LazyHTML.query(radios) |> Enum.count() ==
             3

    assert has_element?(view, ~s(#{radios}[value="#{mode}"][checked]))

    view
    |> form("#remote-settings-form", %{
      "remote" => %{"remote_mode" => "off", "remote_backlog_threshold" => "7"}
    })
    |> render_submit()

    assert has_element?(view, ~s(#{radios}[value="off"][checked]))

    for other <- ["auto", "on"] do
      refute has_element?(view, ~s(#{radios}[value="#{other}"][checked]))
    end
  end

  test "requeues a failed lease locally and then offers no further requeue", %{conn: conn} do
    builder = enrol!("box-local")
    enqueue!()
    {:ok, lease} = Leases.claim(builder)
    {:ok, :rejected, lease} = Leases.complete(lease, 11)

    {:ok, view, _} = live(conn, ~p"/admin/builders")

    view |> element("#lease-#{lease.id} button[phx-click=requeue_local]") |> render_click()

    assert %{state: :failed, error: "requeued locally"} =
             Ash.get!(Lease, lease.id, domain: Builders)

    assert [job] = all_enqueued(worker: Portal.Workers.Build)
    assert job.args["package"] == "jason" and job.args["force"] == true
    refute has_element?(view, "#requeue-local-#{lease.id}")
    refute has_element?(view, "#requeue-#{lease.id}")
  end

  test "shows whether this node holds the builder port", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/admin/builders")
    assert html =~ ~s(id="builder-listener")
    # Tests start the endpoint without a listener.
    assert html =~ "Off on this node"
  end
end
