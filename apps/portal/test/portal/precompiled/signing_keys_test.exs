defmodule Portal.Precompiled.SigningKeysTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledTrust
  alias Portal.Precompiled.{SigningKeyList, SigningKeys}

  setup %{tmp_dir: dir} do
    [ra, rb] = [key(), key()]
    i1 = p256_key()
    s1 = p256_key()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    v3 =
      tiered_root_envelope(
        %{
          version: 1,
          expires: DateTime.add(now, 300, :day),
          root: [ra, rb],
          root_threshold: 2,
          intermediate: [i1],
          min: 1
        },
        [ra, rb]
      )

    write_roots!(Path.join(dir, "roots"), [v3])
    root = JSON.decode!(Base.url_decode64!(JSON.decode!(v3)["payload"], padding: false))
    %{i1: i1, s1: s1, now: now, root: root, ra: ra, rb: rb, dir: dir}
  end

  defp spec(c, over \\ %{}),
    do:
      Map.merge(
        %{
          version: 3,
          issued: DateTime.add(c.now, -60),
          expires: DateTime.add(c.now, 30, :day),
          keys: [{c.s1, "active"}]
        },
        over
      )

  defp legacy_root(c) do
    v2 =
      root_envelope(
        %{version: 1, expires: DateTime.add(c.now, 300, :day), root: [c.ra], batch: [key()]},
        [c.ra]
      )

    {:ok, legacy, _} = Portal.Precompiled.Root.verify_self(v2)
    legacy
  end

  test "a list the intermediate key signed is stored once and its active key is usable", c do
    body = list_envelope(spec(c), [c.i1])
    assert {:ok, :stored} = SigningKeys.store(body, c.root, c.now)
    assert {:ok, :unchanged} = SigningKeys.store(body, c.root, c.now)
    assert {:ok, list} = SigningKeys.newest_verified(c.root)
    assert Map.keys(SigningKeys.usable_keys(list, c.root)) == [c.s1.keyid]
  end

  test "refused: unsigned, older, conflicting, expired, too far ahead, 17 signatures, too large",
       c do
    {:ok, :stored} = SigningKeys.store(list_envelope(spec(c), [c.i1]), c.root, c.now)
    junk = for n <- 1..16, do: %{"keyid" => "j#{n}", "sig" => "AA"}

    env17 =
      list_envelope(spec(c, %{version: 4}), [c.i1])
      |> JSON.decode!()
      |> Map.update!("signatures", &(&1 ++ junk))
      |> JSON.encode!()

    for {body, why} <- [
          {list_envelope(spec(c, %{version: 4}), [c.s1]), "signature"},
          {list_envelope(spec(c, %{version: 2}), [c.i1]), "older"},
          {list_envelope(spec(c, %{keys: [{c.s1, "revoked"}]}), [c.i1]), "conflict"},
          {list_envelope(
             spec(c, %{
               version: 4,
               issued: DateTime.add(c.now, -40, :day),
               expires: DateTime.add(c.now, -1, :day)
             }),
             [c.i1]
           ), "expired"},
          {list_envelope(spec(c, %{version: 4, expires: DateTime.add(c.now, 36, :day)}), [c.i1]),
           "ahead"},
          {env17, "signature"},
          {list_envelope(
             spec(c, %{version: 4, extra: %{"pad" => String.duplicate("a", 70_000)}}),
             [c.i1]
           ), "large"}
        ] do
      assert {:error, msg} = SigningKeys.store(body, c.root, c.now)
      assert msg =~ why
    end
  end

  test "under a legacy served root (migration mode) the version check alone stores", c do
    legacy = legacy_root(c)
    unsigned_by_v2 = list_envelope(spec(c), [c.i1])
    assert {:ok, :stored} = SigningKeys.store(unsigned_by_v2, legacy, c.now)

    assert {:error, msg} =
             SigningKeys.store(list_envelope(spec(c, %{version: 2}), [c.i1]), legacy, c.now)

    assert msg =~ "older"
  end

  test "fetch_and_store reads the configured URL", c do
    body = list_envelope(spec(c), [c.i1])
    fake = Portal.Test.FakeHex.start(%{"/signing/latest.json" => {200, body}})

    merge_env!(Portal.Precompiled.SigningKeys,
      url: String.replace_suffix(fake.base_url, "/api", "") <> "/signing/latest.json"
    )

    assert {:ok, :stored} = SigningKeys.fetch_and_store()
  end

  test "no URL configured: the worker cancels" do
    merge_env!(Portal.Precompiled.SigningKeys, url: nil)
    assert {:cancel, :no_signing_keys_url} = Portal.Workers.SigningKeysFetch.perform(%Oban.Job{})
  end

  describe "the date rules are exact, as the client's" do
    test "expires more than 35 days after issued, by half a second, is refused", c do
      issued = DateTime.add(c.now, -60)
      over = DateTime.add(issued, 35 * 86_400 * 1_000 + 500, :millisecond)
      body = list_envelope(spec(c, %{issued: issued, expires: over}), [c.i1])
      assert {:error, msg} = SigningKeys.store(body, c.root, c.now)
      assert msg =~ "ahead"

      exact = DateTime.add(issued, 35, :day)

      assert {:ok, :stored} =
               SigningKeys.store(
                 list_envelope(spec(c, %{issued: issued, expires: exact}), [c.i1]),
                 c.root,
                 c.now
               )
    end

    test "issued more than 300 s ahead, by half a second, is refused; 300 s is stored", c do
      ahead = DateTime.add(c.now, 300_500, :millisecond)
      body = list_envelope(spec(c, %{issued: ahead}), [c.i1])
      assert {:error, msg} = SigningKeys.store(body, c.root, c.now)
      assert msg =~ "future"

      ok = list_envelope(spec(c, %{issued: DateTime.add(c.now, 300)}), [c.i1])
      assert {:ok, :stored} = SigningKeys.store(ok, c.root, c.now)
    end

    test "a list expiring exactly now is expired", c do
      body =
        list_envelope(spec(c, %{issued: DateTime.add(c.now, -1, :day), expires: c.now}), [c.i1])

      assert {:error, msg} = SigningKeys.store(body, c.root, c.now)
      assert msg =~ "expired"
    end
  end

  describe "what a client following the list rules would refuse is never stored" do
    test "a version below the served root's min_signing_keys_version", c do
      body = list_envelope(spec(c, %{version: 0}), [c.i1])
      assert {:error, msg} = SigningKeys.store(body, c.root, c.now)
      assert msg =~ "older than 1"
    end

    test "a known key type with bytes that are not its keyid's", c do
      bad =
        list_envelope(
          spec(c, %{
            extra: %{
              "keys" => %{
                c.s1.keyid => entry(c.s1) |> Map.put("status", "active"),
                String.duplicate("0", 64) => entry(p256_key()) |> Map.put("status", "active")
              }
            }
          }),
          [c.i1]
        )

      assert {:error, msg} = SigningKeys.store(bad, c.root, c.now)
      assert msg =~ "malformed"
    end

    test "a signature by a key the root names in the intermediate and another role", c do
      both = p256_key()

      dual =
        tiered_root_envelope(
          %{
            version: 1,
            expires: DateTime.add(c.now, 300, :day),
            root: [c.ra, both],
            intermediate: [both]
          },
          [c.ra]
        )

      root = JSON.decode!(Base.url_decode64!(JSON.decode!(dual)["payload"], padding: false))
      assert {:error, msg} = SigningKeys.store(list_envelope(spec(c), [both]), root, c.now)
      assert msg =~ "signature"
    end

    test "a root of neither shape stores nothing", c do
      shapeless = Map.update!(c.root, "roles", &Map.put(&1, "batch", &1["intermediate"]))
      assert {:error, msg} = SigningKeys.store(list_envelope(spec(c), [c.i1]), shapeless, c.now)
      assert msg =~ "intermediate"
    end
  end

  test "a key the root names is listed but never usable; nor is an unknown status", c do
    other = p256_key()
    gone = p256_key()

    body =
      list_envelope(
        spec(c, %{keys: [{c.s1, "active"}, {c.i1, "active"}, {other, "paused"}, {gone, nil}]}),
        [c.i1]
      )

    assert {:ok, :stored} = SigningKeys.store(body, c.root, c.now)
    {:ok, list} = SigningKeys.newest_verified(c.root)
    assert Map.keys(SigningKeys.usable_keys(list, c.root)) == [c.s1.keyid]
  end

  test "the stored body is the fetched bytes, whitespace and all", c do
    body = "  " <> list_envelope(spec(c), [c.i1]) <> "\n"
    assert {:ok, :stored} = SigningKeys.store(body, c.root, c.now)
    assert SigningKeys.newest_row().body == body
    assert {:ok, :unchanged} = SigningKeys.store(body, c.root, c.now)

    padded_payload = list_payload(spec(c, %{version: 4})) <> "\n"
    env = padded_payload |> sign_kind([c.i1], :signing_keys) |> JSON.encode!()
    assert {:ok, :stored} = SigningKeys.store(env, c.root, c.now)
    assert SigningKeys.newest_row().payload == padded_payload
    assert {:ok, :unchanged} = SigningKeys.store(env, c.root, c.now)
  end

  describe "served/2: the list keys/signing.json answers with" do
    test "nothing before any list", c do
      assert {:error, _} = SigningKeys.served(c.root, c.now)
    end

    test "the newest list when it verifies under the tiered served root", c do
      body = list_envelope(spec(c), [c.i1])
      {:ok, :stored} = SigningKeys.store(body, c.root, c.now)
      assert {:ok, %SigningKeyList{body: ^body}} = SigningKeys.served(c.root, c.now)
    end

    test "nothing when the tiered served root's intermediate keys do not sign the newest", c do
      store_list!(list_envelope(spec(c), [p256_key()]))
      assert {:error, msg} = SigningKeys.served(c.root, c.now)
      assert msg =~ "no stored signing key list verifies"
    end

    test "nothing once the newest has expired", c do
      body = list_envelope(spec(c), [c.i1])
      {:ok, :stored} = SigningKeys.store(body, c.root, c.now)
      assert {:error, msg} = SigningKeys.served(c.root, DateTime.add(c.now, 31, :day))
      assert msg =~ "expired"
    end

    test "nothing when the served root's floor is above the newest", c do
      store_list!(list_envelope(spec(c, %{version: 0}), [c.i1]))
      assert {:error, msg} = SigningKeys.served(c.root, c.now)
      assert msg =~ "older than 1"
    end

    test "the newest list, unchecked against a legacy served root (migration mode)", c do
      body = list_envelope(spec(c), [p256_key()])
      store_list!(body)
      assert {:ok, %SigningKeyList{body: ^body}} = SigningKeys.served(legacy_root(c), c.now)
    end
  end

  describe "fetch_and_store/0" do
    setup c do
      {:ok, :stored} = SigningKeys.store(list_envelope(spec(c), [c.i1]), c.root, c.now)
      :ok
    end

    defp serve(answers, path \\ "/signing/latest.json") do
      fake = Portal.Test.FakeHex.start(answers)
      url = String.replace_suffix(fake.base_url, "/api", "") <> path
      merge_env!(Portal.Precompiled.SigningKeys, url: url)
    end

    test "checks under the served root: an older list is refused", c do
      serve(%{"/signing/latest.json" => {200, list_envelope(spec(c, %{version: 2}), [c.i1])}})
      assert {:error, msg} = SigningKeys.fetch_and_store()
      assert msg =~ "older"
    end

    test "a fetch that stores or finds the list unchanged is recorded; a refused one is not", c do
      SigningKeys.reset_node_state()
      on_exit(&SigningKeys.reset_node_state/0)
      serve(%{"/signing/latest.json" => {200, list_envelope(spec(c, %{version: 2}), [c.i1])}})
      assert {:error, _} = SigningKeys.fetch_and_store()
      assert SigningKeys.last_fetch_ok() == nil

      serve(%{"/signing/latest.json" => {200, list_envelope(spec(c), [c.i1])}})
      assert {:ok, :unchanged} = SigningKeys.fetch_and_store()
      assert %DateTime{} = at = SigningKeys.last_fetch_ok()
      assert DateTime.diff(DateTime.utc_now(), at) in 0..5
    end

    test "an HTTP error stores nothing" do
      serve(%{})
      assert {:error, "signing key list fetch: HTTP 404"} = SigningKeys.fetch_and_store()
    end

    test "a body over 65,536 bytes is refused without reading it all", c do
      big = String.duplicate(" ", 5_000_000) <> list_envelope(spec(c, %{version: 4}), [c.i1])
      serve(%{"/signing/latest.json" => {200, big}})
      assert {:error, msg} = SigningKeys.fetch_and_store()
      assert msg =~ "large"
      assert SigningKeys.newest_row().version == 3
    end

    test "the worker stores a new version and errors on a refused one", c do
      serve(%{"/signing/latest.json" => {200, list_envelope(spec(c, %{version: 4}), [c.i1])}})
      assert :ok = Portal.Workers.SigningKeysFetch.perform(%Oban.Job{})
      assert SigningKeys.newest_row().version == 4

      serve(%{"/signing/latest.json" => {200, list_envelope(spec(c, %{version: 2}), [c.i1])}})
      assert {:error, _} = Portal.Workers.SigningKeysFetch.perform(%Oban.Job{})
    end
  end

  describe "under a tiered root, a stored list counts only when its intermediate keys sign it" do
    @max_version 9_223_372_036_854_775_807

    defp refused_versions do
      for row <- Ash.read!(SigningKeyList, domain: Portal.Precompiled),
          row.refused_at != nil,
          do: row.version
    end

    defp tiered_root(c, version, intermediate) do
      env =
        tiered_root_envelope(
          %{
            version: version,
            expires: DateTime.add(c.now, 300, :day),
            root: [c.ra, c.rb],
            root_threshold: 2,
            intermediate: [intermediate],
            min: 1
          },
          [c.ra, c.rb]
        )

      {:ok, root, _} = Portal.Precompiled.Root.verify_self(env)
      root
    end

    test "a list stored for a root not yet served survives the routine fetch and counts once that root is",
         c do
      i_off = key()
      next = tiered_root(c, 2, i_off)
      honest = list_envelope(spec(c), [c.i1])
      bg = list_envelope(spec(c, %{version: 4, keys: [{p256_key(), "active"}]}), [i_off])
      {:ok, :stored} = SigningKeys.store(honest, c.root, c.now)
      assert {:ok, :stored} = SigningKeys.store(bg, next, c.now)

      # The 15-minute fetch: the unchanged list, then a newer one.
      assert {:ok, :unchanged} = SigningKeys.store(honest, c.root, c.now)
      warnings = for {:warning, w} <- SigningKeys.health(c.root, 1), do: w
      assert ["stored signing key list version 4 waits for root version 2"] = warnings

      newer = list_envelope(spec(c, %{version: 5}), [c.i1])
      assert {:ok, :stored} = SigningKeys.store(newer, c.root, c.now)
      assert refused_versions() == []
      assert {:ok, %SigningKeyList{body: ^newer}} = SigningKeys.served(c.root, c.now)

      # Root version 2 is deployed: no second store.
      assert {:ok, %SigningKeyList{body: ^bg}} = SigningKeys.served(next, c.now)
    end

    test "a row stored under a root of the served version, or a legacy one, is refused as before",
         c do
      legacy = put_in(legacy_root(c)["version"], 2)

      {:ok, :stored} =
        SigningKeys.store(list_envelope(spec(c, %{version: 8}), [p256_key()]), legacy, c.now)

      other = p256_key()
      same = tiered_root(c, 1, other)

      {:ok, :stored} =
        SigningKeys.store(list_envelope(spec(c, %{version: 9}), [other]), same, c.now)

      assert {:ok, :stored} = SigningKeys.store(list_envelope(spec(c), [c.i1]), c.root, c.now)
      assert Enum.sort(refused_versions()) == [8, 9]
    end

    test "a list pinned at 2^63 - 1 in migration mode gives way to the first honest list", c do
      bogus = list_envelope(spec(c, %{version: @max_version}), [p256_key()])
      assert {:ok, :stored} = SigningKeys.store(bogus, legacy_root(c), c.now)

      honest = list_envelope(spec(c), [c.i1])
      assert {:ok, :stored} = SigningKeys.store(honest, c.root, c.now)
      assert {:ok, %SigningKeyList{body: ^honest}} = SigningKeys.served(c.root, c.now)
      assert {:ok, %{version: 3}} = SigningKeys.newest_verified(c.root)
      assert refused_versions() == [@max_version]
    end

    test "an unsigned row at the same version gives way; a lower one stays, counting for nothing",
         c do
      legacy = legacy_root(c)
      low = list_envelope(spec(c, %{version: 2}), [p256_key()])
      same = list_envelope(spec(c, %{keys: [{p256_key(), "active"}]}), [p256_key()])
      {:ok, :stored} = SigningKeys.store(low, legacy, c.now)
      {:ok, :stored} = SigningKeys.store(same, legacy, c.now)

      honest = list_envelope(spec(c), [c.i1])
      assert {:ok, :stored} = SigningKeys.store(honest, c.root, c.now)
      assert refused_versions() == [3]
      assert {:ok, %SigningKeyList{body: ^honest}} = SigningKeys.served(c.root, c.now)
    end

    test "a list that does not verify refuses nothing", c do
      store_list!(list_envelope(spec(c, %{version: 9}), [p256_key()]))
      bad = list_envelope(spec(c, %{version: 10}), [c.s1])
      assert {:error, msg} = SigningKeys.store(bad, c.root, c.now)
      assert msg =~ "signature"
      assert refused_versions() == []
    end

    test "rollback is checked against the newest list that verifies, never a refused row", c do
      {:ok, :stored} = SigningKeys.store(list_envelope(spec(c), [c.i1]), c.root, c.now)
      store_list!(list_envelope(spec(c, %{version: 9}), [p256_key()]))

      assert {:error, msg} =
               SigningKeys.store(list_envelope(spec(c, %{version: 2}), [c.i1]), c.root, c.now)

      assert msg =~ "older than 3"
      assert refused_versions() == [9]

      assert {:ok, :stored} =
               SigningKeys.store(list_envelope(spec(c, %{version: 4}), [c.i1]), c.root, c.now)

      assert refused_versions() == [9]
      assert {:ok, %{version: 4}} = SigningKeys.newest_verified(c.root)
    end

    test "rows that verify are never refused", c do
      {:ok, :stored} = SigningKeys.store(list_envelope(spec(c), [c.i1]), c.root, c.now)

      {:ok, :stored} =
        SigningKeys.store(list_envelope(spec(c, %{version: 4}), [c.i1]), c.root, c.now)

      assert refused_versions() == []
    end

    test "the same version and payload signed again by the served intermediate key replaces an unsigned body",
         c do
      store_list!(list_envelope(spec(c), [p256_key()]))
      resigned = list_envelope(spec(c), [c.i1])
      assert {:ok, :stored} = SigningKeys.store(resigned, c.root, c.now)
      assert {:ok, %SigningKeyList{body: ^resigned}} = SigningKeys.served(c.root, c.now)
      assert {:ok, :unchanged} = SigningKeys.store(resigned, c.root, c.now)
    end

    test "served/2 skips an unsigned newer row and serves the newest that verifies", c do
      honest = list_envelope(spec(c), [c.i1])
      {:ok, :stored} = SigningKeys.store(honest, c.root, c.now)
      store_list!(list_envelope(spec(c, %{version: 9}), [p256_key()]))
      assert {:ok, %SigningKeyList{body: ^honest}} = SigningKeys.served(c.root, c.now)
      assert {:ok, %{version: 3}} = SigningKeys.newest_verified(c.root)
    end

    test "under a legacy root nothing changes: the newest row counts", c do
      legacy = legacy_root(c)

      {:ok, :stored} =
        SigningKeys.store(list_envelope(spec(c, %{version: 9}), [p256_key()]), legacy, c.now)

      assert {:error, msg} =
               SigningKeys.store(list_envelope(spec(c), [c.i1]), legacy, c.now)

      assert msg =~ "older than 9"
      assert refused_versions() == []
    end

    test "Health warns while a refused or an unverifiable row exists", c do
      # Refusals and KMS errors are node-wide; another module's must not show here.
      Portal.Precompiled.Signer.reset_node_state()
      Portal.Precompiled.Signer.Kms.reset()
      merge_env!(SigningKeys, url: "https://lists.example/signing/latest.json")
      SigningKeys.record_fetch_ok(c.now)
      on_exit(&SigningKeys.reset_node_state/0)

      warnings = fn ->
        for {:warning, w} <- Portal.Precompiled.Health.status(c.now).problems, do: w
      end

      assert Enum.filter(warnings.(), &(&1 =~ "signing key list")) == []

      store_list!(list_envelope(spec(c, %{version: 9}), [p256_key()]))
      assert Enum.any?(warnings.(), &(&1 =~ "version 9 does not verify"))

      {:ok, :stored} =
        SigningKeys.store(list_envelope(spec(c, %{version: 9}), [c.i1]), c.root, c.now)

      assert Enum.any?(warnings.(), &(&1 =~ "refused signing key list version 9"))
      refute Enum.any?(warnings.(), &(&1 =~ "does not verify"))
    end
  end

  describe "bounds" do
    test "parse refuses a version of 2^63 or more; 2^63 - 1 parses", c do
      too_big = list_envelope(spec(c, %{version: 9_223_372_036_854_775_808}), [c.i1])
      assert {:error, "signing key list version too large"} = SigningKeys.parse(too_big)

      max = list_envelope(spec(c, %{version: 9_223_372_036_854_775_807}), [c.i1])
      assert {:ok, %{version: 9_223_372_036_854_775_807}} = SigningKeys.parse(max)
    end

    test "an insert error is one line, with no stack trace" do
      {:error, error} =
        SigningKeyList
        |> Ash.Changeset.for_create(:create, %{version: nil})
        |> Ash.create(domain: Portal.Precompiled)

      line = SigningKeys.one_line(error)
      refute line =~ "\n"
      refute line =~ "Bread Crumbs"
      assert line =~ "version"
    end

    test "the worker gives up after 60 seconds" do
      assert Portal.Workers.SigningKeysFetch.timeout(%Oban.Job{}) == 60_000
    end
  end

  describe "fetch limits" do
    defmodule Server do
      @moduledoc false
      @behaviour Plug
      import Plug.Conn

      @impl Plug
      def init(opts), do: opts

      @impl Plug
      def call(conn, %{mode: :chunks, test: test, chunk: chunk, count: count}) do
        conn = send_chunked(conn, 200)

        result =
          Enum.reduce_while(1..count, 0, fn _, sent ->
            case chunk(conn, chunk) do
              {:ok, _} -> {:cont, sent + 1}
              {:error, _} -> {:halt, {:closed, sent}}
            end
          end)

        send(test, {:server, result})
        conn
      end

      def call(conn, %{mode: :trickle}) do
        conn = send_chunked(conn, 200)

        Enum.reduce_while(1..1_000, conn, fn _, conn ->
          Process.sleep(100)

          case chunk(conn, " ") do
            {:ok, conn} -> {:cont, conn}
            {:error, _} -> {:halt, conn}
          end
        end)
      end

      def call(conn, %{mode: :redirect, test: test}) do
        send(test, {:server, conn.request_path})

        conn
        |> put_resp_header("location", "/signing/elsewhere.json")
        |> send_resp(302, "")
      end

      def call(conn, %{mode: :gzip, body: body}) do
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("content-encoding", "gzip")
        |> send_resp(200, :zlib.gzip(body))
      end
    end

    defp server!(opts) do
      {:ok, pid} =
        start_supervised(
          {Bandit,
           plug: {Server, Map.put(opts, :test, self())},
           scheme: :http,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)

      merge_env!(Portal.Precompiled.SigningKeys,
        url: "http://127.0.0.1:#{port}/signing/latest.json"
      )
    end

    test "a plain http URL is refused unless the test config allows it", c do
      body = list_envelope(spec(c), [c.i1])
      fake = Portal.Test.FakeHex.start(%{"/signing/latest.json" => {200, body}})
      url = String.replace_suffix(fake.base_url, "/api", "") <> "/signing/latest.json"
      merge_env!(Portal.Precompiled.SigningKeys, url: url, allow_http: false)
      assert {:error, "signing key list URL must be https"} = SigningKeys.fetch_and_store()
      assert Portal.Test.FakeHex.requests(fake) == []
      assert {:error, _} = Portal.Workers.SigningKeysFetch.perform(%Oban.Job{})
    end

    test "a body past the size cap stops the transfer early" do
      server!(%{mode: :chunks, chunk: String.duplicate(" ", 16_384), count: 4_096})
      assert {:error, "signing key list too large"} = SigningKeys.fetch_and_store()
      assert_receive {:server, {:closed, sent}}, 5_000
      assert sent < 4_096
    end

    test "a 302 is refused, never followed" do
      server!(%{mode: :redirect})
      assert {:error, "signing key list fetch: HTTP 302"} = SigningKeys.fetch_and_store()
      assert_receive {:server, "/signing/latest.json"}
      refute_receive {:server, _}, 200
      assert SigningKeys.newest_row() == nil
    end

    test "a gzip body is never inflated: it is malformed", c do
      server!(%{mode: :gzip, body: list_envelope(spec(c), [c.i1])})
      assert {:error, "signing key list malformed"} = SigningKeys.fetch_and_store()
      assert SigningKeys.newest_row() == nil
    end

    test "a body that trickles in past the deadline is refused" do
      server!(%{mode: :trickle})
      merge_env!(Portal.Precompiled.SigningKeys, deadline_ms: 500)
      started = System.monotonic_time(:millisecond)
      assert {:error, msg} = SigningKeys.fetch_and_store()
      assert msg =~ "deadline"
      assert System.monotonic_time(:millisecond) - started < 3_000
    end
  end
end
