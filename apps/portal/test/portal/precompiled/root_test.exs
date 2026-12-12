defmodule Portal.Precompiled.RootTest do
  use ExUnit.Case, async: true
  alias Portal.Precompiled.{Envelope, Keys, Root}

  test "payload names the key in both roles at threshold 1" do
    key = Keys.generate()
    payload = Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2027-10-21 00:00:00Z])
    doc = JSON.decode!(payload)
    assert doc["version"] == 1
    assert doc["expires"] == "2027-10-21T00:00:00Z"

    assert doc["keys"][key.keyid] == %{
             "type" => "ed25519",
             "public" => Base.url_encode64(key.public, padding: false)
           }

    assert doc["roles"]["root"] == %{"keyids" => [key.keyid], "threshold" => 1}
    assert doc["roles"]["batch"] == %{"keyids" => [key.keyid], "threshold" => 1}
    env = Envelope.sign_legacy(payload, [{key.keyid, key.private}])
    assert {:ok, ^payload} = Envelope.verify_legacy(env, %{key.keyid => key.public}, 1)
  end

  test "the test builder's one-key shape is the many-key shape with one key" do
    k = Keys.generate()
    exp = ~U[2027-01-01 00:00:00Z]

    assert Portal.PrecompiledTrust.payload(k.keyid, k.public, exp) ==
             Portal.PrecompiledTrust.payload(%{
               version: 1,
               expires: exp,
               keys: [{k.keyid, k.public}],
               roles: %{"root" => {[k.keyid], 1}, "batch" => {[k.keyid], 1}}
             })
  end

  test "payload/1 writes an offline role with its own key" do
    online = Keys.generate()
    offline = Keys.generate()

    doc =
      Portal.PrecompiledTrust.payload(%{
        version: 2,
        expires: ~U[2027-11-09 00:00:00Z],
        keys: [{online.keyid, online.public}, {offline.keyid, offline.public}],
        roles: %{
          "root" => {[online.keyid], 1},
          "batch" => {[online.keyid], 1},
          "offline" => {[offline.keyid], 1}
        }
      })
      |> JSON.decode!()

    assert doc["version"] == 2
    assert doc["roles"]["offline"] == %{"keyids" => [offline.keyid], "threshold" => 1}
    assert Map.keys(doc["keys"]) |> Enum.sort() == Enum.sort([online.keyid, offline.keyid])
  end

  test "a root with an offline role conforms to RootPayload, and a bad role does not" do
    online = Keys.generate()
    offline = Keys.generate()

    doc =
      Portal.PrecompiledTrust.payload(%{
        version: 2,
        expires: ~U[2027-11-09 00:00:00Z],
        keys: [{online.keyid, online.public}, {offline.keyid, offline.public}],
        roles: %{
          "root" => {[online.keyid], 1},
          "batch" => {[online.keyid], 1},
          "offline" => {[offline.keyid], 1}
        }
      })
      |> JSON.decode!()

    PortalWeb.ApiSpecAssertions.assert_api_schema(doc, "RootPayload")

    assert_raise ExUnit.AssertionError, fn ->
      doc
      |> put_in(["roles", "offline", "threshold"], 0)
      |> PortalWeb.ApiSpecAssertions.assert_api_schema("RootPayload")
    end
  end

  describe "verify_self/1 and follows/2" do
    test "a root that verifies under its own root role, and one that does not" do
      key = Keys.generate()
      other = Keys.generate()
      payload = Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2030-01-01 00:00:00Z])

      assert {:ok, %{"version" => 1}, ^payload} =
               Root.verify_self(
                 JSON.encode!(Envelope.sign_legacy(payload, [{key.keyid, key.private}]))
               )

      assert :error =
               Root.verify_self(Envelope.sign_legacy(payload, [{other.keyid, other.private}]))

      assert :error = Root.verify_self("not json")
    end

    test "a newer root follows only when the current root role signed it too" do
      key = Keys.generate()
      next = Keys.generate()

      current =
        JSON.decode!(
          Portal.PrecompiledTrust.payload(key.keyid, key.public, ~U[2030-01-01 00:00:00Z])
        )

      v2 =
        Portal.PrecompiledTrust.payload(%{
          version: 2,
          expires: ~U[2020-01-01 00:00:00Z],
          keys: [{next.keyid, next.public}],
          roles: %{"root" => {[next.keyid], 1}, "batch" => {[next.keyid], 1}}
        })

      both = Envelope.sign_legacy(v2, [{key.keyid, key.private}, {next.keyid, next.private}])
      only_new = Envelope.sign_legacy(v2, [{next.keyid, next.private}])

      # Expiry is not part of the chain: v2 expired in 2020 and still follows.
      assert {:ok, %{"version" => 2}, ^v2} = Root.follows(both, current)
      assert :error = Root.follows(only_new, current)
      assert :error = Root.follows(both, %{current | "version" => 2})
    end
  end

  describe "role_keys/2 counts a key only as strictly as the client does" do
    defp root_with_entry(id, entry) do
      %{"keys" => %{id => entry}, "roles" => %{"batch" => %{"keyids" => [id], "threshold" => 1}}}
    end

    test "a role whose keyids are not all strings is no role, as the client has it" do
      k = Keys.generate()
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}

      root = %{
        "keys" => %{k.keyid => entry},
        "roles" => %{"batch" => %{"keyids" => [k.keyid, 7], "threshold" => 1}}
      }

      assert :error = Root.role_keys(root, "batch")
    end

    test "an ed25519 entry under its own keyid counts" do
      k = Keys.generate()
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}
      assert {:ok, {%{} = keys, 1}} = Root.role_keys(root_with_entry(k.keyid, entry), "batch")
      assert keys == %{k.keyid => k.public}
    end

    test "a keyid that is not the sha256 of its public key does not count" do
      [k, other] = [Keys.generate(), Keys.generate()]
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}
      assert {:ok, {keys, 1}} = Root.role_keys(root_with_entry(other.keyid, entry), "batch")
      assert keys == %{}
    end

    test "a type other than ed25519, or none, does not count" do
      k = Keys.generate()
      pub = Base.url_encode64(k.public, padding: false)

      for entry <- [%{"type" => "rsa", "public" => pub}, %{"public" => pub}] do
        assert {:ok, {keys, 1}} = Root.role_keys(root_with_entry(k.keyid, entry), "batch")
        assert keys == %{}, inspect(entry)
      end
    end

    test "a public key that is not 32 bytes does not count, even under its own hash" do
      raw = :crypto.strong_rand_bytes(31)
      id = Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
      entry = %{"type" => "ed25519", "public" => Base.url_encode64(raw, padding: false)}
      assert {:ok, {keys, 1}} = Root.role_keys(root_with_entry(id, entry), "batch")
      assert keys == %{}
    end
  end
end
