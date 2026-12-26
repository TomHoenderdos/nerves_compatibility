defmodule Portal.BuildCache.L2.ClientTest do
  use ExUnit.Case, async: true

  alias Portal.BuildCache.L2.Client
  alias Portal.Test.FakeS3

  setup do
    {:ok, s} = FakeS3.start()
    tmp = Path.join(System.tmp_dir!(), "client-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    %{s: s, cfg: s.config, tmp: tmp}
  end

  test "put, head, get round trip with the sha metadata", %{s: s, cfg: cfg, tmp: tmp} do
    src = Path.join(tmp, "src")
    File.write!(src, "hello")
    sha = :crypto.hash(:sha256, "hello") |> Base.encode16(case: :lower)
    assert :ok = Client.put(cfg, "slug/k.tar.gz", src, sha)
    assert {:ok, %{meta: meta}} = FakeS3.get_object(s, "slug/k.tar.gz")
    assert meta["x-amz-meta-sha256"] == sha
    assert {:ok, %{size: 5, sha256: ^sha}} = Client.head(cfg, "slug/k.tar.gz")
    dst = Path.join(tmp, "dst")

    assert {:ok, %{bytes: 5, sha256_computed: ^sha, sha256_header: ^sha}} =
             Client.get(cfg, "slug/k.tar.gz", dst, [])

    assert File.read!(dst) == "hello"
  end

  test "a missing object is not_found on head and get, and get leaves no file", %{
    cfg: cfg,
    tmp: tmp
  } do
    assert {:error, :not_found} = Client.head(cfg, "slug/none")
    dst = Path.join(tmp, "dst")
    assert {:error, :not_found} = Client.get(cfg, "slug/none", dst, [])
    refute File.exists?(dst)
  end

  test "get stops past max_bytes and removes the partial file", %{s: s, cfg: cfg, tmp: tmp} do
    FakeS3.put_object(s, "slug/big", String.duplicate("x", 10_000), %{
      "x-amz-meta-sha256" => "irrelevant"
    })

    dst = Path.join(tmp, "dst")
    assert {:error, :too_large} = Client.get(cfg, "slug/big", dst, max_bytes: 100)
    refute File.exists?(dst)
  end

  test "get is bounded in time", %{s: s, cfg: cfg, tmp: tmp} do
    FakeS3.put_object(s, "slug/slow", "body", %{})
    FakeS3.on_get(s, fn _ -> Process.sleep(500) end)

    dst = Path.join(tmp, "dst")
    assert {:error, :timeout} = Client.get(cfg, "slug/slow", dst, timeout_ms: 50)
    refute File.exists?(dst)
  end

  @tag :capture_log
  test "put is bounded in total time", %{s: s, cfg: cfg, tmp: tmp} do
    File.write!(Path.join(tmp, "src"), "x")
    FakeS3.set_fault(s, {:put, :hang})

    {micros, result} =
      :timer.tc(fn ->
        Client.put(cfg, "slug/k", Path.join(tmp, "src"), "sha", timeout_ms: 200)
      end)

    # The total bound and Req's receive timeout are both 200 ms, so either
    # can fire first; what matters is that the call returns in time.
    assert result in [{:error, :timeout}, {:error, %Req.TransportError{reason: :timeout}}]
    assert micros < 1_000_000
    assert Process.alive?(self())
  end

  test "a non-2xx is reported by status", %{s: s, cfg: cfg, tmp: tmp} do
    FakeS3.put_object(s, "slug/k", "body", %{})
    FakeS3.set_fault(s, {:get, :status, 500})
    dst = Path.join(tmp, "dst")
    assert {:error, {:status, 500}} = Client.get(cfg, "slug/k", dst, [])
    refute File.exists?(dst)
    FakeS3.set_fault(s, {:put, :status, 503})
    File.write!(Path.join(tmp, "src"), "x")
    assert {:error, {:status, 503}} = Client.put(cfg, "slug/k", Path.join(tmp, "src"), "sha")
  end

  test "an open failure comes back as an error", %{s: s, cfg: cfg, tmp: tmp} do
    FakeS3.put_object(s, "slug/k", "body", %{})
    assert {:error, _} = Client.get(cfg, "slug/k", tmp, [])
    assert File.dir?(tmp)
  end

  test "a write failure comes back as an error, the caller survives, the device stays", %{
    s: s,
    cfg: cfg
  } do
    FakeS3.put_object(s, "slug/k", "body", %{})

    # /dev/full opens fine and fails every write with ENOSPC, inside the task.
    if File.exists?("/dev/full") do
      assert {:error, {:exception, _}} = Client.get(cfg, "slug/k", "/dev/full", [])
      assert Process.alive?(self())
      assert File.exists?("/dev/full")
    end
  end

  test "list pages through the prefix and parses size and time", %{s: s, cfg: cfg} do
    for i <- 1..5, do: FakeS3.put_object(s, "slug/#{i}.tar.gz", String.duplicate("x", i), %{})
    FakeS3.put_object(s, "other/1.tar.gz", "y", %{})
    assert {:ok, objects} = Client.list(cfg, "slug/", max_keys: 2)
    assert Enum.map(objects, & &1.key) == for(i <- 1..5, do: "slug/#{i}.tar.gz")
    assert Enum.map(objects, & &1.size) == [1, 2, 3, 4, 5]
    assert Enum.all?(objects, &match?(%DateTime{}, &1.last_modified))
    assert length(FakeS3.requests(s)) >= 3
  end

  test "a truncated page without a token ends the listing", %{s: s, cfg: cfg} do
    for i <- 1..3, do: FakeS3.put_object(s, "slug/#{i}.tar.gz", "x", %{})
    FakeS3.set_fault(s, {:list, :no_token})
    assert {:ok, [_one]} = Client.list(cfg, "slug/")
  end

  test "an endpoint that is down is an error, quickly", %{cfg: cfg} do
    down = %{cfg | endpoint: "http://127.0.0.1:1"}
    assert {:error, _} = Client.head(down, "slug/k")
    assert {:error, _} = Client.list(down, "slug/")
  end

  test "every request was signed with the configured key", %{s: s, cfg: cfg} do
    assert {:ok, []} = Client.list(cfg, "slug/")
    assert [{"GET", _, query}] = FakeS3.requests(s)
    assert query =~ "list-type=2"
  end

  # The pool hands out a kept-alive connection the server has since closed;
  # the first request on it fails with `:closed` before a byte is sent. A
  # proxy in front of the stub closes its first connection right after
  describe "object store options" do
    defp source(tmp, body) do
      path = Path.join(tmp, "src")
      File.write!(path, body)
      {path, :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)}
    end

    test "put with checksum sends a checksum the store accepts and octet-stream content type", %{
      s: s,
      cfg: cfg,
      tmp: tmp
    } do
      {src, sha} = source(tmp, "hello")

      assert :ok =
               Client.put(cfg, "files/k", src, sha,
                 checksum: true,
                 content_type: "application/octet-stream"
               )

      assert {:ok, %{body: "hello"}} = FakeS3.get_object(s, "files/k")
      assert [headers] = FakeS3.put_headers(s)
      assert headers["content-type"] == "application/octet-stream"
      assert headers["x-amz-checksum-sha256"] == Base.encode64(:crypto.hash(:sha256, "hello"))
    end

    test "a checksum that does not match the body is refused and nothing is stored", %{
      s: s,
      cfg: cfg,
      tmp: tmp
    } do
      {src, _sha} = source(tmp, "hello")
      other = :crypto.hash(:sha256, "other") |> Base.encode16(case: :lower)

      assert {:error, {:status, 400}} = Client.put(cfg, "files/k", src, other, checksum: true)
      assert FakeS3.objects(s) == []
    end

    test "put above stream_over streams the file and the store gets the same bytes", %{
      s: s,
      cfg: cfg,
      tmp: tmp
    } do
      body = :crypto.strong_rand_bytes(20_000)
      {src, sha} = source(tmp, body)

      assert :ok = Client.put(cfg, "files/k", src, sha, stream_over: 1_000, checksum: true)
      assert {:ok, %{body: ^body}} = FakeS3.get_object(s, "files/k")

      assert [%{"x-amz-content-sha256" => "UNSIGNED-PAYLOAD", "content-length" => "20000"}] =
               FakeS3.put_headers(s)
    end

    test "a 503 with slow_down is {:slow_down, ms} from Retry-After, capped at 60 s", %{
      s: s,
      cfg: cfg,
      tmp: tmp
    } do
      {src, sha} = source(tmp, "x")

      for {seconds, ms} <- [{2, 2_000}, {999, 60_000}, {"soon", 1_000}] do
        FakeS3.set_fault(s, {:put, :slow_down, seconds})

        assert {:error, {:slow_down, ^ms}} =
                 Client.put(cfg, "files/k", src, sha, slow_down: true)
      end

      FakeS3.put_object(s, "files/k", "x")
      FakeS3.set_fault(s, {:head, :status, 503})
      assert {:error, {:slow_down, 1_000}} = Client.head(cfg, "files/k", slow_down: true)

      FakeS3.set_fault(s, {:get, :status, 503})
      dst = Path.join(tmp, "dst")
      assert {:error, {:slow_down, 1_000}} = Client.get(cfg, "files/k", dst, slow_down: true)
      refute File.exists?(dst)

      FakeS3.set_fault(s, {:delete, :status, 503})
      assert {:error, {:slow_down, 1_000}} = Client.delete(cfg, "files/k", slow_down: true)
    end

    test "a 503 without slow_down is still {:status, 503}", %{s: s, cfg: cfg, tmp: tmp} do
      {src, sha} = source(tmp, "x")
      FakeS3.set_fault(s, {:put, :slow_down, 2})
      assert {:error, {:status, 503}} = Client.put(cfg, "files/k", src, sha)

      FakeS3.set_fault(s, {:head, :status, 503})
      assert {:error, {:status, 503}} = Client.head(cfg, "files/k")
    end

    test "slow_down_once answers one 503 and then stores; drop_meta stores without meta", %{
      s: s,
      cfg: cfg,
      tmp: tmp
    } do
      {src, sha} = source(tmp, "x")
      FakeS3.set_fault(s, {:put, :slow_down_once, 3})

      assert {:error, {:slow_down, 3_000}} =
               Client.put(cfg, "files/k", src, sha, slow_down: true)

      assert :ok = Client.put(cfg, "files/k", src, sha, slow_down: true)

      FakeS3.set_fault(s, {:put, :drop_meta})
      assert :ok = Client.put(cfg, "files/m", src, sha)
      assert {:ok, %{body: "x", meta: meta}} = FakeS3.get_object(s, "files/m")
      assert meta == %{}
    end

    test "count walks every page and keeps no keys", %{s: s, cfg: cfg} do
      for i <- 1..2_500, do: FakeS3.put_object(s, "files/#{i}", "ab")
      FakeS3.put_object(s, "other/1", "abc")

      assert {:ok, %{objects: 2_500, bytes: 5_000}, false} =
               Client.count(cfg, "files/", max_keys: 1000)

      assert {:ok, %{objects: 2_000, bytes: 4_000}, true} =
               Client.count(cfg, "files/", max_keys: 1000, max_pages: 2)

      FakeS3.set_fault(s, {:list, :status, 500})
      assert {:error, {:status, 500}} = Client.count(cfg, "files/", [])
    end

    test "artifact_env names the stub for the artifact store settings", %{s: s} do
      env = FakeS3.artifact_env(s, :serve)
      assert env[:level] == :serve

      assert {:ok, %{bucket: "ncc-test"} = conn} =
               Portal.ArtifactStore.Remote.Config.config(env)

      assert {:error, :not_found} = Client.head(conn, "files/none")
    end
  end

  # accepting it and forwards every later one.
  test "delete removes the object, signed, and a missing one is ok too", %{s: s, cfg: cfg} do
    FakeS3.put_object(s, "slug/k.tar.gz", "hello")
    assert :ok = Client.delete(cfg, "slug/k.tar.gz")
    assert FakeS3.objects(s) == []
    assert {"DELETE", "/ncc-test/slug/k.tar.gz", ""} in FakeS3.requests(s)
    assert :ok = Client.delete(cfg, "slug/k.tar.gz")
  end

  test "delete answers ok on a 404 and an error on any other status", %{s: s, cfg: cfg} do
    FakeS3.put_object(s, "slug/k.tar.gz", "hello")
    FakeS3.set_fault(s, {:delete, :status, 404})
    assert :ok = Client.delete(cfg, "slug/k.tar.gz")
    FakeS3.set_fault(s, {:delete, :status, 403})
    assert {:error, {:status, 403}} = Client.delete(cfg, "slug/k.tar.gz")
    FakeS3.set_fault(s, {:delete, :status, 500})
    assert {:error, {:status, 500}} = Client.delete(cfg, "slug/k.tar.gz")
    assert FakeS3.objects(s) == ["slug/k.tar.gz"]
  end

  test "a delete signed with the wrong secret is refused", %{s: s, cfg: cfg} do
    FakeS3.put_object(s, "slug/k.tar.gz", "hello")
    assert {:error, {:status, 403}} = Client.delete(%{cfg | secret_key: "wrong"}, "slug/k.tar.gz")
    assert FakeS3.objects(s) == ["slug/k.tar.gz"]
  end

  test "delete is bounded in time", %{s: s, cfg: cfg} do
    FakeS3.put_object(s, "slug/k.tar.gz", "hello")
    FakeS3.on_delete(s, fn _ -> Process.sleep(200) end)
    # Whichever fires first: the receive timeout or the total bound.
    assert {:error, reason} = Client.delete(cfg, "slug/k.tar.gz", timeout_ms: 50)
    assert reason in [:timeout, %Req.TransportError{reason: :timeout}]
    # Let the stub answer before it stops with the test.
    Process.sleep(250)
  end

  test "an unreachable store is an error from delete, not a raise", %{cfg: cfg} do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)

    assert {:error, _} =
             Client.delete(%{cfg | endpoint: "http://127.0.0.1:#{port}"}, "slug/k.tar.gz")
  end

  test "a request on a connection the server closed is sent again once", %{s: s, cfg: cfg} do
    FakeS3.put_object(s, "slug/k.tar.gz", "hello")
    %URI{port: upstream} = URI.parse(cfg.endpoint)
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    proxy = spawn_link(fn -> closing_proxy(listen, upstream, :close_first) end)
    on_exit(fn -> Process.exit(proxy, :kill) end)

    cfg = %{cfg | endpoint: "http://127.0.0.1:#{port}"}
    assert {:ok, [%{key: "slug/k.tar.gz"}]} = Client.list(cfg, "slug/")
  end

  defp closing_proxy(listen, upstream, mode) do
    {:ok, client} = :gen_tcp.accept(listen)

    case mode do
      :close_first ->
        :gen_tcp.close(client)

      :forward ->
        {:ok, server} = :gen_tcp.connect(~c"127.0.0.1", upstream, [:binary, active: false])
        pid = spawn(fn -> pipe(client, server) end)
        :gen_tcp.controlling_process(client, pid)
        spawn(fn -> pipe(server, client) end) |> then(&:gen_tcp.controlling_process(server, &1))
    end

    closing_proxy(listen, upstream, :forward)
  end

  defp pipe(from, to) do
    case :gen_tcp.recv(from, 0) do
      {:ok, data} ->
        :gen_tcp.send(to, data)
        pipe(from, to)

      {:error, _} ->
        :gen_tcp.close(to)
    end
  end
end
