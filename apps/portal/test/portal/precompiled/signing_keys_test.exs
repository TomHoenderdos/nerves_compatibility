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

    put_env!(Portal.Precompiled.SigningKeys,
      url: String.replace_suffix(fake.base_url, "/api", "") <> "/signing/latest.json"
    )

    assert {:ok, :stored} = SigningKeys.fetch_and_store()
  end

  test "no URL configured: the worker cancels" do
    put_env!(Portal.Precompiled.SigningKeys, url: nil)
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
      assert msg =~ "signature"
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
      put_env!(Portal.Precompiled.SigningKeys, url: url)
    end

    test "checks under the served root: an older list is refused", c do
      serve(%{"/signing/latest.json" => {200, list_envelope(spec(c, %{version: 2}), [c.i1])}})
      assert {:error, msg} = SigningKeys.fetch_and_store()
      assert msg =~ "older"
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
end
