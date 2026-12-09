defmodule Portal.HexRegistryTest do
  @moduledoc """
  Tests for `Portal.HexRegistry`.

  The fixtures are real registry resources: `Compatibility.Test.HexRepo`
  builds them with hex_core's own builders, so they are exactly what
  `repo.hex.pm` serves -- protobuf, signed, gzipped, with the key list files
  beside them -- and the module under test verifies and decodes them through
  the same path it uses in production. Only the keys differ: each test makes
  its own key hierarchy and passes its root key through the documented
  options, because hex.pm's root keys are, of course, hex.pm's.

  That matters for what these tests are worth. A hand-rolled map fixture would
  prove the joining logic and nothing else; building the real wire format means
  the gzip, the signature check, the protobuf schema, and the field names are
  all under test too, and a `:hex_core` upgrade that moved any of them would
  fail here rather than in production.
  """

  use ExUnit.Case, async: true

  alias Compatibility.Test.HexRepo
  alias Portal.HexRegistry

  @moduletag :capture_log

  setup do
    repo = HexRepo.new()
    Enum.each(HexRepo.key_lists(repo), fn {path, body} -> Process.put({:body, path}, body) end)
    %{repo: repo}
  end

  # `updated_at` is a protobuf `Timestamp`, so seconds since the epoch.
  defp names_resource(packages, repo, opts \\ []) do
    packages =
      Enum.map(packages, fn
        {name, seconds} ->
          %{name: name, updated_at: %{seconds: seconds, nanos: 0}}

        name when is_binary(name) ->
          %{name: name}
      end)

    HexRepo.file(repo, :names, %{repository: "hexpm", packages: packages}, opts)
  end

  defp versions_resource(packages, repo) do
    packages =
      Enum.map(packages, fn
        {name, versions} -> %{name: name, versions: versions, retired: []}
        {name, versions, retired} -> %{name: name, versions: versions, retired: retired}
      end)

    HexRepo.file(repo, :versions, %{repository: "hexpm", packages: packages})
  end

  # Answers `/names` and `/versions` from whatever the test built, so the
  # module's own two-request sequence is what drives the decode. The module
  # under test runs in the test process, so the canned bodies live in its
  # process dictionary and the stub needs no state of its own.
  defmodule Client do
    def get(url, opts) do
      send(self(), {:fetched, URI.parse(url).path, opts})

      case Process.get({:body, URI.parse(url).path}) do
        {:error, _reason} = error -> error
        {:status, status} -> {:ok, %{status: status, body: ""}}
        {body, headers} -> {:ok, %{status: 200, body: body, headers: headers}}
        body when is_binary(body) -> {:ok, %{status: 200, body: body}}
        nil -> {:ok, %{status: 404, body: ""}}
      end
    end
  end

  defp snapshot(names, versions, context) do
    Process.put({:body, "/names"}, names)
    Process.put({:body, "/versions"}, versions)

    HexRegistry.snapshot([client: Client] ++ HexRepo.options(context.repo))
  end

  describe "snapshot/1" do
    test "joins a name's timestamp to its newest version", context do
      names = names_resource([{"phoenix", 1_789_378_798}], context.repo)
      versions = versions_resource([{"phoenix", ["1.8.12", "1.8.13", "1.8.14"]}], context.repo)

      assert {:ok, entries} = snapshot(names, versions, context)

      assert entries == [
               %{
                 name: "phoenix",
                 latest_version: "1.8.14",
                 updated_at: ~U[2026-09-14 09:39:58Z]
               }
             ]
    end

    # `Portal.Workers.ClosureDrift` needs every release and which are retired,
    # to know what a fresh resolve could pick; the update check needs only the
    # newest, so it never asks and its entries keep their shape.
    test "with all_versions, lists every release and the retired ones", context do
      names = names_resource([{"certifi", 1_789_378_798}], context.repo)

      versions =
        versions_resource(
          [{"certifi", ["2.17.0", "2.18.0", "2.19.0-rc.1", "2.19.0"], [1]}],
          context.repo
        )

      Process.put({:body, "/names"}, names)
      Process.put({:body, "/versions"}, versions)

      assert {:ok, [entry]} =
               HexRegistry.snapshot(
                 [client: Client, all_versions: true] ++ HexRepo.options(context.repo)
               )

      assert entry == %{
               name: "certifi",
               latest_version: "2.19.0",
               updated_at: ~U[2026-09-14 09:39:58Z],
               versions: ["2.17.0", "2.18.0", "2.19.0-rc.1", "2.19.0"],
               retired: ["2.18.0"]
             }
    end

    # `/versions` lists releases in ascending semver order, so the newest is the
    # last one -- not the largest string, which would pick "1.9.0" over "1.10.0".
    test "takes the last version rather than the largest string", context do
      names = names_resource([{"pkg", 0}], context.repo)
      versions = versions_resource([{"pkg", ["1.9.0", "1.10.0"]}], context.repo)

      assert {:ok, [%{latest_version: "1.10.0"}]} = snapshot(names, versions, context)
    end

    # `updated_at` is optional in the schema. An invented timestamp would order
    # the package wrongly for callers that queue oldest-first, so the absence
    # has to survive as an absence.
    test "reports a missing timestamp as nil rather than inventing one", context do
      names = names_resource(["pkg"], context.repo)
      versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)

      assert {:ok, [%{name: "pkg", updated_at: nil}]} = snapshot(names, versions, context)
    end

    # The two resources are independent documents fetched a moment apart, so
    # they can disagree. A package in one and not the other must not crash the
    # join or produce a half-built entry.
    test "drops a package with no versions and tolerates one with no name entry", context do
      names = names_resource([{"only_in_names", 100}, {"in_both", 200}], context.repo)

      versions =
        versions_resource(
          [{"in_both", ["1.0.0"]}, {"only_in_versions", ["2.0.0"]}],
          context.repo
        )

      assert {:ok, entries} = snapshot(names, versions, context)

      assert Enum.sort_by(entries, & &1.name) == [
               %{name: "in_both", latest_version: "1.0.0", updated_at: ~U[1970-01-01 00:03:20Z]},
               %{name: "only_in_versions", latest_version: "2.0.0", updated_at: nil}
             ]
    end

    test "decodes a registry of many packages", context do
      packages = for n <- 1..500, do: "pkg#{n}"
      names = names_resource(Enum.map(packages, &{&1, 1_789_000_000}), context.repo)
      versions = versions_resource(Enum.map(packages, &{&1, ["1.0.0"]}), context.repo)

      assert {:ok, entries} = snapshot(names, versions, context)
      assert length(entries) == 500
    end
  end

  # hex.pm's signing key list names a freshness key, so every response
  # carries `x-hex-freshness`; the header has to reach the check as Req
  # gives it.
  test "passes the freshness header through to the check" do
    repo = HexRepo.new(freshness: true)
    Enum.each(HexRepo.key_lists(repo), fn {path, body} -> Process.put({:body, path}, body) end)
    names = %{repository: "hexpm", packages: [%{name: "pkg"}]}

    versions = %{
      repository: "hexpm",
      packages: [%{name: "pkg", versions: ["1.0.0"], retired: []}]
    }

    names_body = HexRepo.file(repo, :names, names)
    versions_body = HexRepo.file(repo, :versions, versions)

    Process.put({:body, "/names"}, {names_body, HexRepo.headers(repo, :names, names)})
    Process.put({:body, "/versions"}, {versions_body, HexRepo.headers(repo, :versions, versions)})

    assert {:ok, [%{name: "pkg"}]} =
             HexRegistry.snapshot([client: Client] ++ HexRepo.options(repo))

    Process.put({:body, "/versions"}, versions_body)

    assert {:error, :hex_registry_undecodable} =
             HexRegistry.snapshot([client: Client] ++ HexRepo.options(repo))
  end

  # Every request, the key lists' included: no redirect (only repo.hex.pm
  # serves the registry), no retry (a failure waits for the next tick) and a
  # body capped while it streams in.
  test "fetches every resource without redirect or retry, capped", context do
    names = names_resource([{"pkg", 0}], context.repo)
    versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)
    assert {:ok, _} = snapshot(names, versions, context)

    paths =
      for path <- ~w(/names /versions /keys/intermediate /keys/signing) do
        assert_received {:fetched, ^path, opts}
        assert opts[:redirect] == false, path
        assert opts[:retry] == false, path
        assert is_function(opts[:into], 2), path
        path
      end

    assert length(paths) == 4
  end

  test "a body over the cap is unavailable", context do
    names = names_resource([{"pkg", 0}], context.repo)
    versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)
    Process.put({:body, "/names"}, names)
    Process.put({:body, "/versions"}, versions)

    assert {:error, :hex_registry_unavailable} =
             HexRegistry.snapshot(
               [client: Client, max_bytes: 16] ++ HexRepo.options(context.repo)
             )
  end

  describe "snapshot/1 failures" do
    test "an HTTP error on either resource is reported, not partially decoded", context do
      names = names_resource([{"pkg", 0}], context.repo)
      versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)

      assert {:error, :hex_registry_unavailable} =
               snapshot({:status, 503}, versions, context)

      assert {:error, :hex_registry_unavailable} =
               snapshot(names, {:status, 500}, context)
    end

    test "a transport failure is reported", context do
      assert {:error, :hex_registry_unavailable} =
               snapshot({:error, :timeout}, "", context)
    end

    # A truncated or corrupted CDN response raises out of `:zlib` rather than
    # returning an error tuple, which is why the decode is wrapped. Crashing
    # here would fail the whole check over a blip the next tick would fix.
    test "a body that is not gzip is an error rather than a raise", context do
      versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)

      assert {:error, :hex_registry_undecodable} =
               snapshot("not gzip at all", versions, context)
    end

    # The signature is the only thing separating the real registry from
    # anything that can answer on that hostname, so a payload signed by the
    # wrong key must not decode.
    test "a resource signed by the wrong key is rejected", context do
      names = names_resource([{"pkg", 0}], context.repo, signed_by: [HexRepo.key()])
      versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)

      assert {:error, :hex_registry_undecodable} = snapshot(names, versions, context)
    end

    # hex.pm still fills the old RSA `signature` field for clients without
    # root keys; a file that has only that must not verify here.
    test "a resource signed only with the old RSA key is rejected", context do
      rsa = :public_key.generate_key({:rsa, 2048, 65_537})
      names = names_resource([{"pkg", 0}], context.repo, rsa: rsa)
      versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)

      assert {:error, :hex_registry_undecodable} = snapshot(names, versions, context)
    end

    # `/names` and `/versions` decode as each other, so each is verified with
    # the prefix of the resource asked for.
    test "a versions resource served as names is rejected", context do
      versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)

      assert {:error, :hex_registry_undecodable} = snapshot(versions, versions, context)
    end

    test "key lists that cannot be fetched make the registry unavailable", context do
      Process.put({:body, "/keys/signing"}, {:status, 503})
      names = names_resource([{"pkg", 0}], context.repo)
      versions = versions_resource([{"pkg", ["1.0.0"]}], context.repo)

      assert {:error, :hex_registry_unavailable} = snapshot(names, versions, context)
    end
  end
end
