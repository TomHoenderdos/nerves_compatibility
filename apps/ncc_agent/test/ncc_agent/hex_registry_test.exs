defmodule NccAgent.HexRegistryTest do
  @moduledoc """
  Fixtures are registry package resources built and signed by a local key
  hierarchy (`Compatibility.Test.HexRepo`), as in `Portal.HexDepsTest`, so
  the gzip, the root-key verification and the decode run exactly as against
  the real repository.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Compatibility.Test.HexRepo
  alias NccAgent.HexRegistry

  @outer :crypto.hash(:sha256, "jason tarball")

  setup do
    HexRegistry.flush()
    repo = HexRepo.new()
    Enum.each(HexRepo.key_lists(repo), fn {path, body} -> Process.put({:body, path}, body) end)
    %{repo: repo}
  end

  defmodule Client do
    def get(url, opts) do
      path = URI.parse(url).path
      send(self(), {:fetched, path})
      send(self(), {:opts, opts})

      case Process.get({:body, path}) do
        {:error, _reason} = error -> error
        {:status, status} -> {:ok, %{status: status, body: ""}}
        {body, headers} -> {:ok, %{status: 200, body: body, headers: headers}}
        body when is_binary(body) -> {:ok, %{status: 200, body: body}}
        nil -> {:ok, %{status: 404, body: ""}}
      end
    end
  end

  defp serve(name, releases, repo, opts \\ []) do
    releases = Enum.map(releases, &Map.merge(%{inner_checksum: <<0::256>>, dependencies: []}, &1))
    package = %{name: name, repository: "hexpm", releases: releases}
    body = HexRepo.file(repo, :package, package, opts)

    Process.put({:body, "/packages/#{name}"}, body)
  end

  defp checksum(name, version, ctx, opts \\ []),
    do:
      HexRegistry.outer_checksum(
        name,
        version,
        opts ++ [client: Client] ++ HexRepo.options(ctx.repo)
      )

  test "the signed registry's checksum, once per package", ctx do
    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo)
    hex = Base.encode16(@outer, case: :lower)

    assert checksum("jason", "1.4.4", ctx) == {:ok, hex}
    assert checksum("jason", "1.4.4", ctx) == {:ok, hex}
    assert_received {:fetched, "/packages/jason"}
    refute_received {:fetched, "/packages/jason"}
  end

  test "a version the cached resource lacks is asked about once more", ctx do
    serve("jason", [%{version: "1.4.3", outer_checksum: @outer}], ctx.repo)
    assert {:ok, _} = checksum("jason", "1.4.3", ctx)

    serve(
      "jason",
      [%{version: "1.4.3", outer_checksum: @outer}, %{version: "1.4.4", outer_checksum: @outer}],
      ctx.repo
    )

    assert {:ok, _} = checksum("jason", "1.4.4", ctx)
    assert checksum("jason", "9.9.9", ctx) == {:error, :unknown_release}
  end

  # The key lists are one store per node: an update by any reader there
  # that revokes a key drops the answers this cache verified under it.
  test "a key another reader's update revokes drops the cached answers", ctx do
    %{repo: repo} = ctx
    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], repo)
    assert {:ok, _} = checksum("jason", "1.4.4", ctx)
    assert_received {:fetched, "/packages/jason"}

    replacement = HexRepo.key()

    revoking =
      HexRepo.key_lists(repo,
        signing: [version: 2, signing_keys: [replacement], revoked: [repo.signing]]
      )

    later = [now: HexRepo.now() + 25 * 60 * 60]
    other = %{name: "plug", repository: "hexpm", releases: []}
    body = HexRepo.file(repo, :package, other, signed_by: [replacement])
    get = fn path -> Map.fetch(revoking, path) end

    assert {:ok, _} =
             Compatibility.HexRootKeys.unpack(
               {:package, "plug"},
               body,
               %{},
               get,
               later ++ HexRepo.options(repo)
             )

    assert checksum("jason", "1.4.4", ctx, later) == {:error, :hex_registry_unavailable}
    assert_received {:fetched, "/packages/jason"}
  end

  test "an unknown package or a release without a checksum is unknown", ctx do
    assert checksum("nope", "1.0.0", ctx) == {:error, :unknown_release}

    serve("jason", [%{version: "1.4.4"}], ctx.repo)
    assert checksum("jason", "1.4.4", ctx) == {:error, :unknown_release}
  end

  test "a 429, a 5xx, a transport error or a bad signature is unavailable, not cached", ctx do
    for answer <- [{:status, 429}, {:status, 503}, {:error, :timeout}] do
      Process.put({:body, "/packages/jason"}, answer)
      assert checksum("jason", "1.4.4", ctx) == {:error, :hex_registry_unavailable}
    end

    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo,
      signed_by: [HexRepo.key()]
    )

    assert checksum("jason", "1.4.4", ctx) == {:error, :hex_registry_unavailable}

    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo)
    assert {:ok, _} = checksum("jason", "1.4.4", ctx)
  end

  test "a resource signed by another key is unavailable", ctx do
    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo,
      signed_by: [HexRepo.key()]
    )

    assert checksum("jason", "1.4.4", ctx) == {:error, :hex_registry_unavailable}
  end

  # hex.pm still fills the old RSA `signature` field; a root-key reader
  # never reads it.
  test "a resource signed only with the old RSA key is unavailable", ctx do
    rsa = :public_key.generate_key({:rsa, 2048, 65_537})
    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo, rsa: rsa)
    assert checksum("jason", "1.4.4", ctx) == {:error, :hex_registry_unavailable}
  end

  test "key lists that cannot be fetched are unavailable", ctx do
    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo)
    Process.put({:body, "/keys/intermediate"}, {:status, 503})
    assert checksum("jason", "1.4.4", ctx) == {:error, :hex_registry_unavailable}
  end

  test "the freshness header reaches the check" do
    repo = HexRepo.new(freshness: true)
    Enum.each(HexRepo.key_lists(repo), fn {path, body} -> Process.put({:body, path}, body) end)
    releases = [%{version: "1.4.4", outer_checksum: @outer, inner_checksum: <<0::256>>}]
    package = %{name: "jason", repository: "hexpm", releases: releases}
    body = HexRepo.file(repo, :package, package)
    opts = [client: Client] ++ HexRepo.options(repo)

    Process.put({:body, "/packages/jason"}, body)

    assert HexRegistry.outer_checksum("jason", "1.4.4", opts) ==
             {:error, :hex_registry_unavailable}

    Process.put({:body, "/packages/jason"}, {body, HexRepo.headers(repo, :package, package)})
    assert {:ok, _} = HexRegistry.outer_checksum("jason", "1.4.4", opts)
  end

  test "a correctly signed resource for another package name is unavailable", ctx do
    releases = [
      %{version: "1.4.4", outer_checksum: @outer, inner_checksum: <<0::256>>, dependencies: []}
    ]

    body =
      HexRepo.file(ctx.repo, :package, %{name: "plug", repository: "hexpm", releases: releases})

    Process.put({:body, "/packages/jason"}, body)

    assert checksum("jason", "1.4.4", ctx) == {:error, :hex_registry_unavailable}
  end

  test "follows no redirect and refuses a body over the cap", ctx do
    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo)

    assert checksum("jason", "1.4.4", ctx, max_bytes: 16) == {:error, :hex_registry_unavailable}
    assert_received {:opts, opts}
    assert opts[:redirect] == false
    assert is_function(opts[:into], 2)
  end

  # Without a sweep every package a builder ever promoted stays resident.
  test "storing an answer sweeps expired rows", ctx do
    :ets.insert(HexRegistry, {"stale", %{}, System.system_time(:second) - 1, 0})
    serve("jason", [%{version: "1.4.4", outer_checksum: @outer}], ctx.repo)

    assert {:ok, _} = checksum("jason", "1.4.4", ctx)
    assert :ets.lookup(HexRegistry, "stale") == []
    assert [_] = :ets.lookup(HexRegistry, "jason")
  end
end
