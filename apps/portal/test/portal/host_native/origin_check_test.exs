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

  test "an unchanged archive marks every build of it checked, fetched once" do
    a = row!("1.20/29")
    b = row!("1.19/28")

    assert %{checked: 2, revoked: 0, failed: 0} =
             OriginCheck.run(fetch: fetcher(%{@url => {:ok, @sum}}))

    assert_received {:fetched, @url}
    refute_received {:fetched, _}
    assert %{origin_checked_at: %DateTime{}, revoked_at: nil} = reload(a)
    assert %{origin_checked_at: %DateTime{}, revoked_at: nil} = reload(b)

    # Checked within the week: not fetched again.
    assert %{checked: 0, failed: 0, revoked: 0} = OriginCheck.run(fetch: fetcher(%{}))
    refute_received {:fetched, _}
  end

  test "another sum or a missing asset revokes every build of the archive" do
    for answer <- [{:ok, String.duplicate("b", 64)}, :missing] do
      name = "fx_oc_#{System.unique_integer([:positive])}"
      a = row!("1.20/29", package: name)
      b = row!("1.19/28", package: name)

      assert %{revoked: 2} = OriginCheck.run(fetch: fetcher(%{@url => answer}))
      assert %{revoked_at: %DateTime{}} = reload(a)
      assert %{revoked_at: %DateTime{}} = reload(b)
    end
  end

  test "a fetch that fails otherwise changes nothing" do
    a = row!("1.20/29")

    assert %{failed: 1, revoked: 0, checked: 0} =
             OriginCheck.run(fetch: fetcher(%{@url => {:error, {:status, 503}}}))

    assert %{origin_checked_at: nil, revoked_at: nil} = reload(a)
  end

  test "only served exact builds are checked, at most max a run, oldest check first" do
    other = "https://github.com/x/fx/releases/download/v1.0.1/" <> @archive
    _failed = row!("1.20/29", status: :skipped)
    _old = row!("1.19/28", selection: nil)
    first = row!("1.20/29", package: "fx_oc_a", selection: selection(other))
    second = row!("1.20/29", package: "fx_oc_b")

    Portal.Repo.query!(
      "UPDATE catalog_host_native_builds SET origin_checked_at = now() - interval '30 days' WHERE id = $1",
      [Ecto.UUID.dump!(second.id)]
    )

    Portal.Repo.query!(
      "UPDATE catalog_host_native_builds SET origin_checked_at = now() - interval '60 days' WHERE id = $1",
      [Ecto.UUID.dump!(first.id)]
    )

    assert %{checked: 1} = OriginCheck.run(max: 1, fetch: fetcher(%{other => {:ok, @sum}}))
    assert_received {:fetched, ^other}
    refute_received {:fetched, _}
  end

  test "the job runs only while host-native builds and the check are on" do
    a = row!("1.20/29")
    Application.put_env(:portal, HostNativeOriginCheck, fetch: fetcher(%{@url => :missing}))

    {:ok, _} = Portal.Settings.save(%{host_native_enabled: false})
    assert :ok = perform_job(HostNativeOriginCheck, %{})
    assert reload(a).revoked_at == nil

    {:ok, _} = Portal.Settings.save(%{host_native_enabled: true})

    Application.put_env(:portal, HostNativeOriginCheck,
      enabled: false,
      fetch: fetcher(%{@url => :missing})
    )

    assert :ok = perform_job(HostNativeOriginCheck, %{})
    assert reload(a).revoked_at == nil

    Application.put_env(:portal, HostNativeOriginCheck, fetch: fetcher(%{@url => :missing}))
    assert :ok = perform_job(HostNativeOriginCheck, %{})
    assert %DateTime{} = reload(a).revoked_at
  end

  describe "OriginFetch" do
    defp public(_host), do: {:ok, [{140, 82, 112, 3}]}

    defp responder(map) do
      test = self()

      fn url ->
        send(test, {:requested, url})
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

        assert OriginFetch.fetch(@url, resolve: resolve, request: fn _ -> flunk("connected") end) ==
                 {:error, :private_address},
               inspect(address)
      end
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
                 OriginFetch.fetch(url, resolve: &public/1, request: fn _ -> flunk("fetched") end)
      end
    end
  end
end
