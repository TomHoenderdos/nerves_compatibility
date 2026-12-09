defmodule Compatibility.HexRootKeysTest do
  @moduledoc """
  Tests for `Compatibility.HexRootKeys` against a local key hierarchy
  (`Compatibility.Test.HexRepo`): the key list files and registry files are
  built by hex_core's own builders and signed with P-256 keys made here.
  """

  use ExUnit.Case, async: true

  alias Compatibility.HexRootKeys
  alias Compatibility.Test.HexRepo

  @moduletag :capture_log

  @hour 60 * 60
  @package %{
    name: "jason",
    repository: "hexpm",
    releases: [%{version: "1.4.4", inner_checksum: <<0::256>>, dependencies: []}]
  }

  setup do
    repo = HexRepo.new()
    serve(HexRepo.key_lists(repo))
    %{repo: repo}
  end

  # The key list files the `get` below answers, by path; anything else is a
  # failed fetch. Every fetch is reported to the test process.
  defp serve(files), do: Process.put(:served, files)

  defp get do
    fn path ->
      send(self(), {:get, path})

      case Process.get(:served, %{}) do
        %{^path => body} -> {:ok, body}
        _ -> {:error, :unavailable}
      end
    end
  end

  defp unpack(repo, body, opts \\ []) do
    {headers, opts} = Keyword.pop(opts, :headers, %{})
    HexRootKeys.unpack({:package, "jason"}, body, headers, get(), opts ++ HexRepo.options(repo))
  end

  defp package(repo, opts \\ []), do: HexRepo.file(repo, :package, @package, opts)

  defp fetched do
    receive do
      {:get, path} -> [path | fetched()]
    after
      0 -> []
    end
  end

  test "verifies and decodes a file the signing key signed", %{repo: repo} do
    assert {:ok, %{name: "jason", releases: [%{version: "1.4.4"}]}} = unpack(repo, package(repo))
    assert fetched() == ["/keys/intermediate", "/keys/signing"]
  end

  test "keeps the key lists for 24 hours, then fetches them again", %{repo: repo} do
    now = HexRepo.now()
    assert {:ok, _} = unpack(repo, package(repo), now: now)
    assert length(fetched()) == 2

    assert {:ok, _} = unpack(repo, package(repo), now: now + 23 * @hour)
    assert fetched() == []

    assert {:ok, _} = unpack(repo, package(repo), now: now + 25 * @hour)
    assert fetched() == ["/keys/intermediate", "/keys/signing"]
  end

  # The RSA `signature` field is what clients with hex.pm's single key read.
  # A root-key client never reads it, or a file signed with that key alone
  # would pass.
  test "refuses a file signed only with the old RSA key", %{repo: repo} do
    rsa = :public_key.generate_key({:rsa, 2048, 65_537})
    body = package(repo, rsa: rsa)

    assert unpack(repo, body) == {:error, :untrusted_signature}
  end

  test "refuses a file signed by a key the signing key list does not have", %{repo: repo} do
    assert unpack(repo, package(repo, signed_by: [HexRepo.key()])) ==
             {:error, :untrusted_signature}
  end

  # A signing key signs each resource with its own prefix: a versions file
  # must not verify where names was asked for.
  test "refuses a file signed with another resource's prefix", %{repo: repo} do
    versions = %{repository: "hexpm", packages: [%{name: "jason", versions: ["1.4.4"]}]}
    body = HexRepo.file(repo, :versions, versions)

    assert {:ok, _} = HexRootKeys.unpack(:versions, body, %{}, get(), HexRepo.options(repo))

    assert HexRootKeys.unpack(:names, body, %{}, get(), HexRepo.options(repo)) ==
             {:error, :untrusted_signature}
  end

  test "refuses a correctly signed file for another package", %{repo: repo} do
    body = package(repo)

    assert HexRootKeys.unpack({:package, "plug"}, body, %{}, get(), HexRepo.options(repo)) ==
             {:error, :bad_repo_name}
  end

  test "refuses a body that is not gzip, without raising", %{repo: repo} do
    assert unpack(repo, "not gzip") == {:error, :untrusted_signature}
  end

  test "refuses key lists no configured root key signed", %{repo: repo} do
    serve(HexRepo.key_lists(repo, intermediate: [signed_by: [HexRepo.key()]]))
    assert unpack(repo, package(repo)) == {:error, :untrusted_key_list}
  end

  test "without kept key lists, a failed key list fetch refuses the file", %{repo: repo} do
    serve(%{})
    assert unpack(repo, package(repo)) == {:error, :key_list_unavailable}
  end

  test "an intermediate key list below the lowest version is a rollback", %{repo: repo} do
    assert unpack(repo, package(repo), min_key_list_version: 2) == {:error, :key_list_rollback}
  end

  # The kept versions are what stop an older list, one in which a key that
  # has since been replaced is still active, from coming back.
  test "refuses an older key list and keeps the newer one", %{repo: repo} do
    now = HexRepo.now()
    old_signing = HexRepo.key()

    serve(HexRepo.key_lists(repo, intermediate: [version: 2], signing: [version: 2]))
    assert {:ok, _} = unpack(repo, package(repo), now: now)

    # A day later the repository (or whoever answers for it) serves version
    # 1 lists that name another signing key.
    serve(
      HexRepo.key_lists(repo,
        intermediate: [version: 1],
        signing: [version: 1, signing_keys: [old_signing]]
      )
    )

    later = now + 25 * @hour

    assert unpack(repo, package(repo, signed_by: [old_signing]), now: later) ==
             {:error, :untrusted_signature}

    # The kept version 2 lists still verify, and were not replaced.
    assert {:ok, _} = unpack(repo, package(repo), now: later)
  end

  test "refuses a different signing key list under the kept version", %{repo: repo} do
    now = HexRepo.now()
    other = HexRepo.key()
    assert {:ok, _} = unpack(repo, package(repo), now: now)

    serve(HexRepo.key_lists(repo, signing: [signing_keys: [other]]))

    assert unpack(repo, package(repo, signed_by: [other]), now: now + 25 * @hour) ==
             {:error, :untrusted_signature}
  end

  test "keeps using usable kept lists when the key lists cannot be fetched", %{repo: repo} do
    now = HexRepo.now()
    assert {:ok, _} = unpack(repo, package(repo), now: now)

    serve(%{})
    assert {:ok, _} = unpack(repo, package(repo), now: now + 25 * @hour)
  end

  test "kept lists that have expired are not used", %{repo: repo} do
    now = HexRepo.now()
    assert {:ok, _} = unpack(repo, package(repo), now: now)

    serve(%{})

    assert unpack(repo, package(repo), now: now + 31 * 24 * @hour) ==
             {:error, :key_list_unavailable}
  end

  # A signing key the repository added after the last update is learnt by
  # one update, without waiting for the 24 hours.
  test "a file that does not verify updates the key lists once", %{repo: repo} do
    now = HexRepo.now()
    assert {:ok, _} = unpack(repo, package(repo), now: now)
    _ = fetched()

    added = HexRepo.key()
    serve(HexRepo.key_lists(repo, signing: [version: 2, signing_keys: [repo.signing, added]]))

    assert {:ok, _} = unpack(repo, package(repo, signed_by: [added]), now: now + @hour)
    assert fetched() == ["/keys/intermediate", "/keys/signing"]

    assert unpack(repo, package(repo, signed_by: [HexRepo.key()]), now: now + @hour) ==
             {:error, :untrusted_signature}

    assert fetched() == ["/keys/intermediate", "/keys/signing"]
  end

  # Every reader on the node caches decoded answers; the generation is how
  # each of them learns that an update by any other reader revoked a key.
  test "an update that revokes a usable key bumps the node's generation", %{repo: repo} do
    now = HexRepo.now()
    options = HexRepo.options(repo)
    assert HexRootKeys.generation(options) == 0

    assert {:ok, _} = unpack(repo, package(repo), now: now)
    assert HexRootKeys.generation(options) == 0

    # A newer list that revokes nothing leaves it as it is.
    serve(HexRepo.key_lists(repo, signing: [version: 2]))
    assert {:ok, _} = unpack(repo, package(repo), now: now + 25 * @hour)
    assert HexRootKeys.generation(options) == 0

    replacement = HexRepo.key()

    serve(
      HexRepo.key_lists(repo,
        signing: [version: 3, signing_keys: [replacement], revoked: [repo.signing]]
      )
    )

    assert {:ok, _} = unpack(repo, package(repo, signed_by: [replacement]), now: now + 50 * @hour)
    assert HexRootKeys.generation(options) == 1

    assert unpack(repo, package(repo), now: now + 50 * @hour) == {:error, :untrusted_signature}
    assert HexRootKeys.generation(options) == 1

    # Another hierarchy's kept lists, and so its generation, are its own.
    assert HexRootKeys.generation(HexRepo.options(HexRepo.new())) == 0
  end

  describe "with a freshness key" do
    setup do
      repo = HexRepo.new(freshness: true)
      serve(HexRepo.key_lists(repo))
      %{repo: repo}
    end

    test "accepts a file with a valid freshness header", %{repo: repo} do
      headers = HexRepo.headers(repo, :package, @package)
      assert {:ok, _} = unpack(repo, package(repo), headers: headers)
    end

    test "refuses a file without the header", %{repo: repo} do
      assert unpack(repo, package(repo)) == {:error, :untrusted_freshness}
    end

    test "refuses a header for another payload", %{repo: repo} do
      other = put_in(@package.releases, [])
      headers = HexRepo.headers(repo, :package, other)
      assert unpack(repo, package(repo), headers: headers) == {:error, :untrusted_freshness}
    end

    test "refuses an expired header", %{repo: repo} do
      expires_at = HexRepo.now() - 60
      headers = HexRepo.headers(repo, :package, @package, expires_at)

      assert unpack(repo, package(repo), headers: headers) ==
               {:error, {:freshness_expired, expires_at}}
    end

    test "reads the header from a list of header pairs too", %{repo: repo} do
      %{"x-hex-freshness" => [value]} = HexRepo.headers(repo, :package, @package)

      assert {:ok, _} =
               unpack(repo, package(repo), headers: [{"X-Hex-Freshness", value}])
    end
  end
end
