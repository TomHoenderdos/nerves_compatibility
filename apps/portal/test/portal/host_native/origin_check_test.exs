defmodule Portal.HostNative.OriginCheckTest do
  # B1, the "origin changes" residual: GitHub release assets are mutable, so
  # the archive a served build's selection names may change or disappear
  # upstream, after which a user's own compile fails its checksum check (or
  # elixir_make builds from source) while the portal still serves the
  # pinned bytes. The portal fetches each served archive again from its
  # recorded URL and revokes every build of it on another sum or a missing
  # asset; a fetch that fails otherwise changes nothing.
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  require Ash.Query

  alias Portal.Catalog
  alias Portal.Catalog.{HostNativeBuild, Package}
  alias Portal.HostNative.{OriginCheck, OriginFetch}
  alias Portal.Workers.HostNativeOriginCheck

  @sum String.duplicate("a", 64)
  @archive "libfx-v1.0.0-nif-2.17-aarch64-unknown-linux-gnu.so.tar.gz"
  @url "https://github.com/x/fx/releases/download/v1.0.0/" <> @archive

  setup do
    {:ok, _} = Portal.Settings.save(%{host_native_enabled: true})
    previous = Application.get_env(:portal, HostNativeOriginCheck, [])
    on_exit(fn -> Application.put_env(:portal, HostNativeOriginCheck, previous) end)
    :ok
  end

  defp selection(url \\ @url, sum \\ @sum),
    do: %{
      "downloader" => "rustler_precompiled",
      "archive" => @archive,
      "archive_sha256" => sum,
      "nif" => "2.17",
      "target" => "aarch64-unknown-linux-gnu",
      "variant" => nil,
      "url" => url
    }

  defp row!(toolchain, opts \\ []) do
    name = Keyword.get(opts, :package, "fx_oc")

    package =
      case Package |> Ash.Query.filter(name == ^name) |> Ash.read_one!(domain: Catalog) do
        nil ->
          Package
          |> Ash.Changeset.for_create(:create, %{name: name})
          |> Ash.create!(domain: Catalog)

        package ->
          package
      end

    HostNativeBuild
    |> Ash.Changeset.for_create(:upsert, %{
      package_id: package.id,
      version: "1.0.0",
      toolchain: toolchain,
      triple: "aarch64-linux-gnu",
      builder_version: 2,
      status: Keyword.get(opts, :status, :pass),
      selection: Keyword.get(opts, :selection, selection()),
      system_architecture: "aarch64-unknown-linux-gnu"
    })
    |> Ash.create!(domain: Catalog)
  end

  defp reload(row), do: Ash.get!(HostNativeBuild, row.id, domain: Catalog)

  defp fetcher(answers) do
    test = self()

    fn url ->
      send(test, {:fetched, url})
      Map.fetch!(answers, url)
    end
  end

  @empty :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)

  defp ago!(row, column, interval) do
    Portal.Repo.query!(
      "UPDATE catalog_host_native_builds SET #{column} = now() - interval '#{interval}' WHERE id = $1",
      [Ecto.UUID.dump!(row.id)]
    )
  end

  test "an unchanged archive marks every build of it checked, fetched once" do
    a = row!("1.20/29")
    b = row!("1.19/28")

    assert %{checked: 2, revoked: 0, failed: 0} =
             OriginCheck.run(fetch: fetcher(%{@url => {:ok, @sum}}))

    assert_received {:fetched, @url}
    refute_received {:fetched, _}

    for row <- [a, b] do
      assert %{origin_checked_at: %DateTime{}, origin_attempted_at: %DateTime{}} = r = reload(row)
      assert r.origin_outcome == "ok" and r.revoked_at == nil and r.origin_failed_at == nil
    end

    # Checked within the week: not fetched again.
    assert %{checked: 0, failed: 0, revoked: 0} = OriginCheck.run(fetch: fetcher(%{}))
    refute_received {:fetched, _}
  end

  # F3: one bad answer is no proof (a short outage, a private repo for a
  # day, a regression in the request): only a second failed check at least
  # an hour after the first revokes, and a success in between clears it.
  test "another sum, a missing asset or an empty body revokes on the second check an hour later" do
    for answer <- [{:ok, String.duplicate("b", 64)}, :missing, {:ok, @empty}] do
      name = "fx_oc_#{System.unique_integer([:positive])}"
      a = row!("1.20/29", package: name)
      b = row!("1.19/28", package: name)
      fetch = fetcher(%{@url => answer})

      assert %{revoked: 0, failed: 1} = OriginCheck.run(fetch: fetch)
      assert %{revoked_at: nil, origin_failed_at: %DateTime{}} = reload(a)

      # Not due again within the hour.
      assert %{revoked: 0, failed: 0} = OriginCheck.run(fetch: fetch)
      for row <- [a, b], do: ago!(row, "origin_attempted_at", "50 minutes")
      assert %{revoked: 0, failed: 0} = OriginCheck.run(fetch: fetch)

      # Due, but the first failure is not an hour old: no revocation yet.
      for row <- [a, b] do
        ago!(row, "origin_attempted_at", "2 hours")
        ago!(row, "origin_failed_at", "30 minutes")
      end

      assert %{revoked: 0, failed: 1} = OriginCheck.run(fetch: fetch)
      assert %{revoked_at: nil} = reload(a)

      for row <- [a, b],
          column <- ["origin_failed_at", "origin_attempted_at"],
          do: ago!(row, column, "2 hours")

      assert %{revoked: 2} = OriginCheck.run(fetch: fetch)
      assert %{revoked_at: %DateTime{}} = reload(a)
      assert %{revoked_at: %DateTime{}} = reload(b)

      Portal.Repo.query!(
        "UPDATE catalog_host_native_builds SET revoked_at = now() WHERE revoked_at IS NULL",
        []
      )
    end
  end

  test "a success between two failures clears the first" do
    a = row!("1.20/29")
    assert %{failed: 1} = OriginCheck.run(fetch: fetcher(%{@url => :missing}))
    ago!(a, "origin_attempted_at", "2 hours")
    assert %{checked: 1} = OriginCheck.run(fetch: fetcher(%{@url => {:ok, @sum}}))
    assert %{origin_failed_at: nil, revoked_at: nil, origin_outcome: "ok"} = reload(a)
  end

  test "a fetch that fails otherwise is recorded, revokes nothing, and moves to the back" do
    a = row!("1.20/29")
    other = "https://github.com/x/fx/releases/download/v1.0.1/" <> @archive
    b = row!("1.20/29", package: "fx_oc_b", selection: selection(other))
    ago!(b, "origin_attempted_at", "8 days")

    assert %{failed: 1, revoked: 0, checked: 0} =
             OriginCheck.run(max: 1, fetch: fetcher(%{@url => {:error, {:status, 503}}}))

    assert_received {:fetched, @url}
    assert %{origin_checked_at: nil, revoked_at: nil, origin_failed_at: nil} = r = reload(a)
    assert %DateTime{} = r.origin_attempted_at
    assert r.origin_outcome == "error: {:status, 503}"

    # Retried only after an hour, and then after every archive due before it.
    assert %{checked: 1} = OriginCheck.run(max: 1, fetch: fetcher(%{other => {:ok, @sum}}))
    assert_received {:fetched, ^other}
    refute_received {:fetched, @url}
  end

  # F2: an elixir_make package's user compiles from source when the asset
  # changed, so its archives are checked daily; the others weekly; a
  # failing one hourly; one never checked first.
  test "the cadence: never checked first, elixir_make daily, the rest weekly" do
    em = "lazy_html-nif-2.16-x86_64-linux-gnu-0.1.16.tar.gz"
    em_url = "https://github.com/x/lazy_html/releases/download/v0.1.16/" <> em

    em_selection = %{
      selection(em_url)
      | "downloader" => "elixir_make",
        "archive" => em,
        "nif" => "2.16",
        "target" => "x86_64-linux-gnu"
    }

    make = row!("1.20/29", package: "fx_em", selection: em_selection)
    rust = row!("1.20/29", package: "fx_rp")
    fresh_url = "https://github.com/x/fx/releases/download/v9.0.0/" <> @archive
    _fresh = row!("1.20/29", package: "fx_new", selection: selection(fresh_url))

    for row <- [make, rust] do
      Portal.Repo.query!(
        "UPDATE catalog_host_native_builds SET origin_outcome = 'ok', origin_checked_at = now() - interval '2 days', origin_attempted_at = now() - interval '2 days' WHERE id = $1",
        [Ecto.UUID.dump!(row.id)]
      )
    end

    # One a run: the never-checked one first, then the elixir_make one.
    answers = %{fresh_url => {:ok, @sum}, em_url => {:ok, @sum}, @url => {:ok, @sum}}
    assert %{checked: 1} = OriginCheck.run(max: 1, fetch: fetcher(answers))
    assert_received {:fetched, ^fresh_url}
    assert %{checked: 1} = OriginCheck.run(max: 1, fetch: fetcher(answers))
    assert_received {:fetched, ^em_url}
    # The rustler_precompiled one is not due within the week.
    assert %{checked: 0} = OriginCheck.run(max: 1, fetch: fetcher(answers))
    ago!(rust, "origin_attempted_at", "8 days")
    assert %{checked: 1} = OriginCheck.run(max: 1, fetch: fetcher(answers))
    assert_received {:fetched, @url}
  end

  test "only served exact builds are checked, at most max archives a run" do
    other = "https://github.com/x/fx/releases/download/v1.0.1/" <> @archive
    _failed = row!("1.20/29", status: :skipped)
    _old = row!("1.19/28", selection: nil)
    first = row!("1.20/29", package: "fx_oc_a", selection: selection(other))
    second = row!("1.20/29", package: "fx_oc_b")
    ago!(second, "origin_attempted_at", "30 days")
    ago!(first, "origin_attempted_at", "60 days")

    assert %{checked: 1} = OriginCheck.run(max: 1, fetch: fetcher(%{other => {:ok, @sum}}))
    assert_received {:fetched, ^other}
    refute_received {:fetched, _}
  end

  # F3: a run stops revoking after `max_revocations` builds and says so; every
  # revocation of a run shares one timestamp, so one undo puts them back.
  test "revocations stop at the cap; one timestamp, one undo" do
    rows =
      for i <- 1..3 do
        url = "https://github.com/x/fx/releases/download/v1.0.#{i}/" <> @archive
        row = row!("1.20/29", package: "fx_cap_#{i}", selection: selection(url))

        Portal.Repo.query!(
          "UPDATE catalog_host_native_builds SET origin_failed_at = now() - interval '2 hours', origin_attempted_at = now() - interval '2 hours', origin_outcome = 'missing' WHERE id = $1",
          [Ecto.UUID.dump!(row.id)]
        )

        {url, row}
      end

    fetch = fetcher(Map.new(rows, fn {url, _row} -> {url, :missing} end))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{revoked: 2, stopped: true} = OriginCheck.run(max_revocations: 2, fetch: fetch)
      end)

    revoked = for {_url, row} <- rows, at = reload(row).revoked_at, at != nil, do: at
    assert [at, at] = revoked
    # At the cap, the run fetches nothing more.
    {third, _row} = List.last(rows)
    refute_received {:fetched, ^third}
    assert log =~ "HostNativeRevocation.undo(~U[#{DateTime.to_iso8601(at)}"
    assert log =~ "stopped after 2 revocations"

    assert {:ok, 2} = Portal.Precompiled.HostNativeRevocation.undo(at)
  end

  test "an archive whose builds would pass the cap is not revoked" do
    pending = fn url, toolchain, package ->
      row = row!(toolchain, package: package, selection: selection(url))

      Portal.Repo.query!(
        "UPDATE catalog_host_native_builds SET origin_failed_at = now() - interval '2 hours', origin_attempted_at = now() - interval '2 hours', origin_outcome = 'missing' WHERE id = $1",
        [Ecto.UUID.dump!(row.id)]
      )

      row
    end

    one = "https://github.com/x/fx/releases/download/v2.0.1/" <> @archive
    two = "https://github.com/x/fx/releases/download/v2.0.2/" <> @archive
    first = pending.(one, "1.20/29", "fx_one")
    a = pending.(two, "1.20/29", "fx_two")
    b = pending.(two, "1.19/28", "fx_two")

    Portal.Repo.query!(
      "UPDATE catalog_host_native_builds SET origin_attempted_at = now() - interval '3 hours' WHERE id = $1",
      [Ecto.UUID.dump!(first.id)]
    )

    ExUnit.CaptureLog.capture_log(fn ->
      assert %{revoked: 1, stopped: true} =
               OriginCheck.run(
                 max_revocations: 2,
                 fetch: fetcher(%{one => :missing, two => :missing})
               )
    end)

    assert %DateTime{} = reload(first).revoked_at
    assert reload(a).revoked_at == nil and reload(b).revoked_at == nil
  end

  # F1: a fetch that never ends is cut at the deadline, and a run starts no
  # fetch once its budget is spent.
  test "each fetch has a deadline and the run a budget" do
    a = row!("1.20/29")
    other = "https://github.com/x/fx/releases/download/v1.0.1/" <> @archive
    _b = row!("1.20/29", package: "fx_oc_b", selection: selection(other))
    slow = fn _url -> Process.sleep(:infinity) end

    assert %{failed: 1} = OriginCheck.run(max: 1, fetch: slow, fetch_timeout_ms: 50)
    assert reload(a).origin_outcome == "error: deadline"

    assert %{checked: 0, failed: 0} =
             OriginCheck.run(fetch: fetcher(%{}), budget_ms: 0)
  end

  test "the job runs only while host-native builds and the check are on" do
    a = row!("1.20/29")
    Application.put_env(:portal, HostNativeOriginCheck, fetch: fetcher(%{@url => :missing}))

    {:ok, _} = Portal.Settings.save(%{host_native_enabled: false})
    assert :ok = perform_job(HostNativeOriginCheck, %{})
    assert reload(a).origin_attempted_at == nil

    {:ok, _} = Portal.Settings.save(%{host_native_enabled: true})

    Application.put_env(:portal, HostNativeOriginCheck,
      enabled: false,
      fetch: fetcher(%{@url => :missing})
    )

    assert :ok = perform_job(HostNativeOriginCheck, %{})
    assert reload(a).origin_attempted_at == nil

    Application.put_env(:portal, HostNativeOriginCheck, fetch: fetcher(%{@url => :missing}))
    assert :ok = perform_job(HostNativeOriginCheck, %{})
    assert %{origin_failed_at: %DateTime{}, revoked_at: nil} = reload(a)
  end

  describe "OriginFetch" do
    defp public(_host), do: {:ok, [{140, 82, 112, 3}]}

    # The request is handed the URL and the one address it connects to,
    # the one the fetch resolved and checked.
    defp responder(map) do
      test = self()

      fn url, address ->
        send(test, {:requested, url})
        send(test, {:connected, url, address})
        Map.fetch!(map, url)
      end
    end

    test "follows redirects to public hosts and hashes the body" do
      cdn = "https://objects.example-cdn.com/a?sig=x"

      request =
        responder(%{
          @url => {:redirect, 302, cdn},
          cdn => {:body, "archive bytes"}
        })

      assert OriginFetch.fetch(@url, resolve: &public/1, request: request) ==
               {:ok, :crypto.hash(:sha256, "archive bytes") |> Base.encode16(case: :lower)}
    end

    test "404 and 410 are missing; any other status is an error" do
      for {status, want} <- [{404, :missing}, {410, :missing}, {500, {:error, {:status, 500}}}] do
        assert OriginFetch.fetch(@url,
                 resolve: &public/1,
                 request: responder(%{@url => {:status, status}})
               ) ==
                 want
      end
    end

    test "never connects to a private, loopback or link-local address" do
      for address <- [
            {127, 0, 0, 1},
            {10, 1, 2, 3},
            {172, 16, 0, 1},
            {192, 168, 1, 1},
            {100, 64, 0, 1},
            {169, 254, 169, 254},
            {0, 0, 0, 0},
            {224, 0, 0, 1},
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {0xFC00, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}
          ] do
        resolve = fn _host -> {:ok, [{140, 82, 112, 3}, address]} end

        assert OriginFetch.fetch(@url,
                 resolve: resolve,
                 request: fn _, _ -> flunk("connected") end
               ) ==
                 {:error, :private_address},
               inspect(address)
      end
    end

    # F12: every special-purpose block of RFC 6890 and its updates, and the
    # deprecated site-local and 6to4-relay ones, one address each.
    test "never connects to any special-purpose address" do
      for address <- [
            {0, 1, 2, 3},
            {10, 0, 0, 1},
            {100, 64, 0, 1},
            {100, 127, 255, 254},
            {127, 1, 2, 3},
            {169, 254, 0, 1},
            {172, 31, 0, 1},
            {192, 0, 0, 9},
            {192, 0, 2, 1},
            {192, 88, 99, 1},
            {192, 168, 0, 1},
            {198, 18, 0, 1},
            {198, 19, 255, 1},
            {198, 51, 100, 1},
            {203, 0, 113, 1},
            {224, 0, 0, 251},
            {240, 0, 0, 1},
            {255, 255, 255, 255},
            {0, 0, 0, 0, 0, 0, 0, 0},
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 1},
            {0x64, 0xFF9B, 0, 0, 0, 0, 0x0A00, 1},
            {0x64, 0xFF9B, 1, 0, 0, 0, 0, 1},
            {0x100, 0, 0, 0, 0, 0, 0, 1},
            {0x2001, 0, 0, 0, 0, 0, 0, 1},
            {0x2001, 0x2, 0, 0, 0, 0, 0, 1},
            {0x2001, 0x10, 0, 0, 0, 0, 0, 1},
            {0x2001, 0x20, 0, 0, 0, 0, 0, 1},
            {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
            {0x2002, 0x0A00, 1, 0, 0, 0, 0, 1},
            {0x3FFF, 0, 0, 0, 0, 0, 0, 1},
            {0x5F00, 0, 0, 0, 0, 0, 0, 1},
            {0xFC00, 0, 0, 0, 0, 0, 0, 1},
            {0xFDFF, 0, 0, 0, 0, 0, 0, 1},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {0xFEC0, 0, 0, 0, 0, 0, 0, 1},
            {0xFF02, 0, 0, 0, 0, 0, 0, 1}
          ] do
        refute OriginFetch.public?(address), inspect(address)
      end

      for address <- [
            {140, 82, 112, 3},
            {185, 199, 108, 133},
            {1, 1, 1, 1},
            {100, 128, 0, 1},
            {172, 32, 0, 1},
            {0x2606, 0x50C0, 0x8000, 0, 0, 0, 0, 0x153},
            {0x2001, 0x200, 0, 0, 0, 0, 0, 1},
            {0x2A00, 0x1450, 0x4001, 0x82B, 0, 0, 0, 0x200E}
          ] do
        assert OriginFetch.public?(address), inspect(address)
      end
    end

    test "never connects to a cloud metadata address" do
      for address <- [
            {169, 254, 169, 254},
            {100, 100, 100, 200},
            {0xFD00, 0xEC2, 0, 0, 0, 0, 0, 0x254}
          ] do
        resolve = fn _host -> {:ok, [address]} end

        assert OriginFetch.fetch(@url,
                 resolve: resolve,
                 request: fn _, _ -> flunk("connected") end
               ) ==
                 {:error, :private_address},
               inspect(address)
      end
    end

    # DNS rebinding: the name is resolved once per hop, every answer checked,
    # and the connection made to a checked address (the host name kept for
    # SNI, the certificate and the Host header), so a second answer the name
    # gives later is never the one connected to.
    test "connects to the address it checked, resolving each host once" do
      test = self()
      {:ok, answers} = Agent.start_link(fn -> [[{140, 82, 112, 3}], [{127, 0, 0, 1}]] end)

      resolve = fn host ->
        send(test, {:resolved, host})
        Agent.get_and_update(answers, fn [first | rest] -> {{:ok, first}, rest ++ [first]} end)
      end

      assert {:ok, _} =
               OriginFetch.fetch(@url,
                 resolve: resolve,
                 request: responder(%{@url => {:body, "x"}})
               )

      assert_received {:connected, @url, {140, 82, 112, 3}}
      assert_received {:resolved, "github.com"}
      refute_received {:resolved, _}
    end

    test "a redirect is connected to its own checked address" do
      cdn = "https://objects.example-cdn.com/a?sig=x"

      resolve = fn
        "objects.example-cdn.com" -> {:ok, [{185, 199, 108, 133}]}
        _ -> {:ok, [{140, 82, 112, 3}]}
      end

      request = responder(%{@url => {:redirect, 302, cdn}, cdn => {:body, "x"}})
      assert {:ok, _} = OriginFetch.fetch(@url, resolve: resolve, request: request)
      assert_received {:connected, @url, {140, 82, 112, 3}}
      assert_received {:connected, ^cdn, {185, 199, 108, 133}}
    end

    test "a redirect to a host that resolves to a private address is never connected to" do
      internal = "https://metadata.example.org/latest"

      resolve = fn
        "metadata.example.org" -> {:ok, [{169, 254, 169, 254}]}
        _ -> {:ok, [{140, 82, 112, 3}]}
      end

      request = responder(%{@url => {:redirect, 301, internal}})

      assert OriginFetch.fetch(@url, resolve: resolve, request: request) ==
               {:error, :private_address}

      refute_received {:connected, ^internal, _}
    end

    test "a redirect to a private host, to plain http or too many times is an error" do
      internal = "https://internal.example.org/x"

      resolve = fn
        "internal.example.org" -> {:ok, [{10, 0, 0, 5}]}
        _ -> {:ok, [{140, 82, 112, 3}]}
      end

      assert OriginFetch.fetch(@url,
               resolve: resolve,
               request: responder(%{@url => {:redirect, 302, internal}})
             ) == {:error, :private_address}

      assert OriginFetch.fetch(@url,
               resolve: &public/1,
               request: responder(%{@url => {:redirect, 302, "http://github.com/x"}})
             ) == {:error, :not_https}

      loop = responder(%{@url => {:redirect, 302, @url}})

      flush = fn flush, n ->
        receive do: ({:requested, _} -> flush.(flush, n + 1)), after: (0 -> n)
      end

      flush.(flush, 0)

      assert OriginFetch.fetch(@url, resolve: &public/1, request: loop) ==
               {:error, :too_many_redirects}

      # The first request and five redirects.
      assert flush.(flush, 0) == 6
    end

    test "a URL that is not a recorded selection URL is never fetched" do
      for url <- ["http://github.com/a.tar.gz", "https://user@github.com/a", "https://10.0.0.1/a"] do
        assert {:error, _} =
                 OriginFetch.fetch(url,
                   resolve: &public/1,
                   request: fn _, _ -> flunk("fetched") end
                 )
      end
    end
  end

  # F3: the real request path (IP connect, SNI, certificate check, Host
  # header, a redirect), against a local TLS server whose certificate this
  # test makes for `origin.test` and `cdn.origin.test`, so a regression that
  # sends the IP as the host name or skips the name check fails here, not
  # by revoking builds.
  describe "OriginFetch's real request" do
    setup do
      san =
        {:Extension, {2, 5, 29, 17}, false,
         [dNSName: ~c"origin.test", dNSName: ~c"cdn.origin.test"]}

      ec = [key: {:namedCurve, :secp256r1}, digest: :sha256]

      %{server_config: server, client_config: client} =
        :public_key.pkix_test_data(%{
          server_chain: %{root: ec, intermediates: [], peer: ec ++ [extensions: [san]]},
          client_chain: %{root: ec, intermediates: [], peer: ec}
        })

      {:ok, listen} =
        :ssl.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}] ++ server)

      {:ok, {_, port}} = :ssl.sockname(listen)
      on_exit(fn -> :ssl.close(listen) end)
      %{listen: listen, port: port, cacerts: client[:cacerts]}
    end

    # Serves `responses` (one per connection, in order) and reports each
    # connection's SNI name and request head.
    defp serve(listen, responses) do
      test = self()

      spawn_link(fn ->
        for response <- responses do
          {:ok, socket} = :ssl.transport_accept(listen)
          {:ok, socket} = :ssl.handshake(socket)
          {:ok, [sni_hostname: sni]} = :ssl.connection_information(socket, [:sni_hostname])
          {:ok, head} = :ssl.recv(socket, 0)
          send(test, {:served, to_string(sni), head})
          :ok = :ssl.send(socket, response)
          :ssl.close(socket)
        end
      end)
    end

    defp fetch_local(c, url) do
      OriginFetch.fetch(url,
        resolve: fn _host -> {:ok, [{127, 0, 0, 1}]} end,
        public?: fn _address -> true end,
        port: c.port,
        cacerts: c.cacerts
      )
    end

    test "connects to the checked address with the host's name for SNI, certificate and Host",
         c do
      body = "archive bytes"

      serve(c.listen, [
        "HTTP/1.1 302 Found\r\nlocation: https://cdn.origin.test/a.tar.gz?sig=1\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
          body
      ])

      assert fetch_local(c, "https://origin.test/releases/a.tar.gz") ==
               {:ok, :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)}

      assert_receive {:served, "origin.test", head}
      assert head =~ ~r/\AGET \/releases\/a\.tar\.gz HTTP\/1\.1\r\n/
      assert head =~ ~r/\r\nhost: origin\.test\r\n/i
      assert_receive {:served, "cdn.origin.test", head}
      assert head =~ ~r/\AGET \/a\.tar\.gz\?sig=1 HTTP\/1\.1\r\n/
      assert head =~ ~r/\r\nhost: cdn\.origin\.test\r\n/i
    end

    test "a certificate for another name fails, a 404 is missing, an empty body hashes empty",
         c do
      serve(c.listen, [
        "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
      ])

      assert fetch_local(c, "https://origin.test/a.tar.gz") == :missing

      assert fetch_local(c, "https://origin.test/a.tar.gz") ==
               {:ok, :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)}

      # The server's certificate names no other.test: the check fails. The
      # server would answer 200 with a body (fix round 2, N2), so a client that
      # skipped the name check would get an archive, not an error.
      spawn(fn ->
        {:ok, socket} = :ssl.transport_accept(c.listen)

        with {:ok, socket} <- :ssl.handshake(socket),
             {:ok, _head} <- :ssl.recv(socket, 0) do
          :ssl.send(
            socket,
            "HTTP/1.1 200 OK\r\ncontent-length: 5\r\nconnection: close\r\n\r\nbytes"
          )
        end
      end)

      assert {:error, reason} = fetch_local(c, "https://other.test/a.tar.gz")
      assert inspect(reason) =~ ~r/hostname_check_failed|bad_cert/, inspect(reason)
    end
  end
end
