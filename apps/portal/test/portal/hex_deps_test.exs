defmodule Portal.HexDepsTest do
  @moduledoc """
  Tests for `Portal.HexDeps`.

  Fixtures are real registry package resources built and signed by a local
  key hierarchy (`Compatibility.Test.HexRepo`), so the gzip, the root-key
  verification and the protobuf decode are exercised exactly as against
  `repo.hex.pm`. See `Portal.HexRegistryTest` for the same approach.
  """

  use ExUnit.Case, async: false

  alias Compatibility.Test.HexRepo
  alias Portal.HexDeps

  # Several tests exercise failure paths that log a warning by design.
  @moduletag :capture_log

  setup do
    HexDeps.flush()
    repo = HexRepo.new()
    Enum.each(HexRepo.key_lists(repo), fn {path, body} -> Process.put({:body, path}, body) end)
    %{repo: repo}
  end

  defmodule Client do
    def get(url, opts) do
      send(self(), {:fetched, URI.parse(url).path})
      send(self(), {:opts, opts})

      case Process.get({:body, URI.parse(url).path}) do
        {:error, _reason} = error -> error
        {:status, status} -> {:ok, %{status: status, body: ""}}
        {body, headers} -> {:ok, %{status: 200, body: body, headers: headers}}
        body when is_binary(body) -> {:ok, %{status: 200, body: body}}
        nil -> {:ok, %{status: 404, body: ""}}
      end
    end
  end

  defp resource(name, releases, repo, opts \\ []) do
    releases =
      Enum.map(releases, fn {version, deps, extra} ->
        Map.merge(
          %{version: version, inner_checksum: <<0::256>>, dependencies: deps},
          extra
        )
      end)

    HexRepo.file(repo, :package, %{name: name, repository: "hexpm", releases: releases}, opts)
  end

  defp serve(name, body), do: Process.put({:body, "/packages/#{name}"}, body)

  defp releases(name, context, opts \\ []) do
    HexDeps.releases(name, opts ++ [client: Client] ++ HexRepo.options(context.repo))
  end

  test "decodes releases, dependencies and retirement", context do
    serve(
      "tortoise",
      resource(
        "tortoise",
        [
          {"0.9.0", [], %{retired: %{reason: :RETIRED_SECURITY}}},
          {"0.10.0",
           [
             %{package: "gen_state_machine", requirement: "~> 2.0"},
             %{package: "telemetry", requirement: "~> 1.0", optional: true, repository: "hexpm"}
           ], %{}}
        ],
        context.repo
      )
    )

    assert {:ok, [old, new]} = releases("tortoise", context)

    assert old == %{
             version: "0.9.0",
             retired?: true,
             retired_reason: "security",
             deps: [],
             outer_checksum: nil
           }

    assert new.version == "0.10.0"
    refute new.retired?

    assert new.deps == [
             %{
               package: "gen_state_machine",
               requirement: "~> 2.0",
               optional: false,
               repository: "hexpm"
             },
             %{package: "telemetry", requirement: "~> 1.0", optional: true, repository: "hexpm"}
           ]
  end

  test "a signature from another key is undecodable", context do
    other = HexRepo.key()
    serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo, signed_by: [other]))
    assert releases("jason", context) == {:error, :hex_registry_undecodable}
  end

  test "a resource signed only with the old RSA key is undecodable", context do
    rsa = :public_key.generate_key({:rsa, 2048, 65_537})
    serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo, rsa: rsa))
    assert releases("jason", context) == {:error, :hex_registry_undecodable}
  end

  test "key lists that cannot be fetched are an outage, not cached", context do
    serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo))
    keys = Process.delete({:body, "/keys/signing"})
    assert releases("jason", context) == {:error, :hex_registry_unavailable}

    Process.put({:body, "/keys/signing"}, keys)
    assert {:ok, [_]} = releases("jason", context)
  end

  test "the freshness header reaches the check" do
    repo = HexRepo.new(freshness: true)
    Enum.each(HexRepo.key_lists(repo), fn {path, body} -> Process.put({:body, path}, body) end)
    package = %{name: "jason", repository: "hexpm", releases: []}
    body = HexRepo.file(repo, :package, package)
    opts = [client: Client, cache: false] ++ HexRepo.options(repo)

    Process.put({:body, "/packages/jason"}, {body, HexRepo.headers(repo, :package, package)})
    assert HexDeps.releases("jason", opts) == {:ok, []}

    serve("jason", body)
    assert HexDeps.releases("jason", opts) == {:error, :hex_registry_undecodable}
  end

  test "garbage bytes are undecodable, not a crash", context do
    serve("jason", "not gzip")
    assert releases("jason", context) == {:error, :hex_registry_undecodable}
  end

  test "a 404 is not_found", context do
    assert releases("nope", context) == {:error, :not_found}
  end

  test "HTTP 5xx and transport errors are unavailable", context do
    serve("jason", {:status, 503})
    assert releases("jason", context) == {:error, :hex_registry_unavailable}

    serve("jason", {:error, :timeout})
    assert releases("jason", context) == {:error, :hex_registry_unavailable}
  end

  test "a second call is served from the cache", context do
    serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo))
    assert {:ok, _} = releases("jason", context)
    assert_received {:fetched, "/packages/jason"}

    assert {:ok, _} = releases("jason", context)
    refute_received {:fetched, "/packages/jason"}
  end

  # The key lists are one store per node, so the reader that updates them
  # is often another one (`Portal.HexRegistry` on the hourly update check).
  # A revocation it finds must still drop what this cache verified under
  # the revoked key, or a checksum from such a file would keep admitting
  # tarballs to the Hex cache for the rest of the hour.
  test "a key another reader's update revokes drops the cached answers", context do
    %{repo: repo} = context
    now = HexRepo.now()
    serve("jason", resource("jason", [{"1.4.4", [], %{}}], repo))
    assert {:ok, [_]} = releases("jason", context, negative_cache: true)
    assert {:error, :not_found} = releases("gone", context, negative_cache: true)
    _ = flush_fetched()

    replacement = HexRepo.key()

    revoking =
      HexRepo.key_lists(repo,
        signing: [version: 2, signing_keys: [replacement], revoked: [repo.signing]]
      )

    Enum.each(revoking, fn {path, body} -> Process.put({:body, path}, body) end)
    names = %{repository: "hexpm", packages: [%{name: "jason"}]}
    versions = %{repository: "hexpm", packages: [%{name: "jason", versions: ["1.4.4"]}]}
    Process.put({:body, "/names"}, HexRepo.file(repo, :names, names, signed_by: [replacement]))

    Process.put(
      {:body, "/versions"},
      HexRepo.file(repo, :versions, versions, signed_by: [replacement])
    )

    later = [now: now + 25 * 60 * 60]

    assert {:ok, [_]} =
             Portal.HexRegistry.snapshot([client: Client] ++ later ++ HexRepo.options(repo))

    _ = flush_fetched()

    # The CDN still has the file only the revoked key signed.
    assert releases("jason", context, later ++ [negative_cache: true]) ==
             {:error, :hex_registry_undecodable}

    assert "/packages/jason" in flush_fetched()

    assert releases("gone", context, later ++ [negative_cache: true]) == {:error, :not_found}
    assert "/packages/gone" in flush_fetched()
  end

  defp flush_fetched do
    receive do
      {:fetched, path} -> [path | flush_fetched()]
      {:opts, _} -> flush_fetched()
    after
      0 -> []
    end
  end

  test "errors are not cached", context do
    serve("jason", {:status, 503})
    assert {:error, :hex_registry_unavailable} = releases("jason", context)

    serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo))
    assert {:ok, [_]} = releases("jason", context)
  end

  test "negative_cache: true keeps an error or a not_found for the hour", context do
    serve("jason", {:status, 503})
    assert {:error, :hex_registry_unavailable} = releases("jason", context, negative_cache: true)
    assert_received {:fetched, "/packages/jason"}

    serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo))
    assert {:error, :hex_registry_unavailable} = releases("jason", context, negative_cache: true)
    refute_received {:fetched, "/packages/jason"}

    # Only the caller that asked for it reads the kept error.
    assert {:ok, [_]} = releases("jason", context)

    assert {:error, :not_found} = releases("gone", context, negative_cache: true)
    assert {:error, :not_found} = releases("gone", context, negative_cache: true)
    assert_received {:fetched, "/packages/gone"}
    refute_received {:fetched, "/packages/gone"}
  end

  test "cache: false always fetches", context do
    serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo))
    assert {:ok, _} = releases("jason", context, cache: false)
    assert {:ok, _} = releases("jason", context, cache: false)
    assert_received {:fetched, "/packages/jason"}
    assert_received {:fetched, "/packages/jason"}
  end

  describe "outer_checksum/3" do
    defp checksum(name, version, context, opts \\ []) do
      HexDeps.outer_checksum(
        name,
        version,
        opts ++ [client: Client] ++ HexRepo.options(context.repo)
      )
    end

    @outer :crypto.hash(:sha256, "jason 1.4.4 tarball")

    test "the signed registry's outer checksum, in lowercase hex", context do
      serve(
        "jason",
        resource("jason", [{"1.4.4", [], %{outer_checksum: @outer}}], context.repo)
      )

      assert checksum("jason", "1.4.4", context) == {:ok, Base.encode16(@outer, case: :lower)}

      # Served from the cache: a cold Hex cache asks once per package.
      assert checksum("jason", "1.4.4", context) == {:ok, Base.encode16(@outer, case: :lower)}
      assert_received {:fetched, "/packages/jason"}
      refute_received {:fetched, "/packages/jason"}
    end

    test "a version the cached resource lacks is asked about once more", context do
      serve(
        "jason",
        resource("jason", [{"1.4.3", [], %{outer_checksum: @outer}}], context.repo)
      )

      assert {:ok, _} = checksum("jason", "1.4.3", context)

      serve(
        "jason",
        resource(
          "jason",
          [{"1.4.3", [], %{outer_checksum: @outer}}, {"1.4.4", [], %{outer_checksum: @outer}}],
          context.repo
        )
      )

      assert {:ok, _} = checksum("jason", "1.4.4", context)
      assert checksum("jason", "9.9.9", context) == {:error, :unknown_release}
    end

    test "an unknown package or a release without a checksum is unknown", context do
      assert checksum("nope", "1.0.0", context) == {:error, :unknown_release}

      serve("jason", resource("jason", [{"1.4.4", [], %{}}], context.repo))
      assert checksum("jason", "1.4.4", context) == {:error, :unknown_release}
    end

    # A rate limit, an outage or a bad signature means try a later build,
    # never "this tarball is wrong", and nothing of it is remembered.
    test "a 429, a 5xx or a bad signature is unavailable and not cached", context do
      serve("jason", {:status, 429})
      assert checksum("jason", "1.4.4", context) == {:error, :hex_registry_unavailable}

      other = [signed_by: [HexRepo.key()]]

      serve(
        "jason",
        resource("jason", [{"1.4.4", [], %{outer_checksum: @outer}}], context.repo, other)
      )

      assert checksum("jason", "1.4.4", context) == {:error, :hex_registry_unavailable}

      serve(
        "jason",
        resource("jason", [{"1.4.4", [], %{outer_checksum: @outer}}], context.repo)
      )

      assert {:ok, _} = checksum("jason", "1.4.4", context)
    end

    # Correctly signed, but for another package: the CDN or a mirror must not
    # be able to answer for jason with plug's checksums.
    test "a signed resource for another package name is unavailable", context do
      serve(
        "jason",
        resource("plug", [{"1.4.4", [], %{outer_checksum: @outer}}], context.repo)
      )

      assert checksum("jason", "1.4.4", context) == {:error, :hex_registry_unavailable}
    end

    test "follows no redirect and refuses a body over the cap", context do
      serve(
        "jason",
        resource("jason", [{"1.4.4", [], %{outer_checksum: @outer}}], context.repo)
      )

      assert checksum("jason", "1.4.4", context, max_bytes: 16) ==
               {:error, :hex_registry_unavailable}

      assert_received {:opts, opts}
      assert opts[:redirect] == false
      assert is_function(opts[:into], 2)
    end
  end

  # Reads skip an expired row but never remove it; the periodic sweep does.
  # Rows are inserted directly because an expired one cannot be produced
  # through `releases/2` without waiting out the TTL.
  test "the sweep removes expired entries and keeps fresh ones" do
    now = System.system_time(:second)
    :ets.insert(HexDeps, {"stale", [], now - 1, 0})
    :ets.insert(HexDeps, {"fresh", [], now + 3600, 0})

    pid = Process.whereis(HexDeps)
    send(pid, :sweep)
    # A synchronous call behind the message guarantees it has been handled.
    :sys.get_state(pid)

    assert :ets.lookup(HexDeps, "stale") == []
    assert [{"fresh", [], _, 0}] = :ets.lookup(HexDeps, "fresh")
  end
end
