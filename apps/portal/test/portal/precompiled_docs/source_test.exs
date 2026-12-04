defmodule Portal.PrecompiledDocs.SourceTest do
  @moduledoc """
  Tests for `Portal.PrecompiledDocs.Source`.

  The registry resource is built with `:hex_registry.build_package/2` and
  signed with a key generated here, and every tarball with
  `:hex_tarball.create/2`, so the signature check, the outer checksum and the
  unpack run through `Portal.HexDeps` exactly as against `repo.hex.pm` (the
  approach of `Portal.HexDepsTest`). Nothing reaches the network.
  """

  use ExUnit.Case, async: true

  alias Portal.PrecompiledDocs.Source

  # The failure paths log a warning by design.
  @moduletag :capture_log
  @moduletag :tmp_dir

  @guides ~w(setup nerves device configuration matching trust troubleshooting limitations)

  setup_all do
    private = :public_key.generate_key({:rsa, 2048, 65_537})
    public = {:RSAPublicKey, elem(private, 2), elem(private, 3)}
    %{private: private, public: public}
  end

  # `:cache false` keeps `Portal.HexDeps`'s node-wide table out of it, and an
  # empty `:hex_cache` makes every tarball come from the fake CDN.
  setup context do
    %{
      opts: [
        client: __MODULE__.Client,
        public_key: context.public,
        cache: false,
        hex_cache: context.tmp_dir
      ]
    }
  end

  defmodule Client do
    def get(url, _opts) do
      case Process.get({:body, URI.parse(url).path}) do
        {:status, status} -> {:ok, %{status: status, body: ""}}
        body when is_binary(body) -> {:ok, %{status: 200, body: body}}
        nil -> {:ok, %{status: 404, body: ""}}
      end
    end
  end

  # Lists `releases` (`{version, tarball | nil}`, a tarball's outer checksum
  # signed into the registry) and serves each tarball from the CDN path.
  defp publish(context, releases) do
    entries =
      Enum.map(releases, fn {version, tarball} ->
        extra = if tarball, do: %{outer_checksum: :crypto.hash(:sha256, tarball)}, else: %{}
        Map.merge(%{version: version, inner_checksum: <<0::256>>, dependencies: []}, extra)
      end)

    resource =
      :hex_registry.build_package(
        %{name: "precompiled", repository: "hexpm", releases: entries},
        context.private
      )

    Process.put({:body, "/packages/precompiled"}, resource)

    for {version, tarball} <- releases, tarball do
      serve_tarball(version, tarball)
    end

    :ok
  end

  defp serve_tarball(version, tarball),
    do: Process.put({:body, "/tarballs/precompiled-#{version}.tar"}, tarball)

  defp tarball(version, files) do
    metadata = %{"name" => "precompiled", "version" => version}
    files = Enum.map(files, fn {path, text} -> {String.to_charlist(path), text} end)
    {:ok, %{tarball: tarball}} = :hex_tarball.create(metadata, files)
    tarball
  end

  # Path => text: every file the portal reads from a release.
  defp docs do
    Map.new(@guides, &{"guides/#{&1}.md", "# #{&1}"})
    |> Map.merge(%{"README.md" => "# Precompiled", "CHANGELOG.md" => "# Changelog"})
  end

  test "slugs/0 is the readme, the guides and the changelog, in navigation order" do
    assert Source.slugs() == ["readme" | @guides] ++ ["changelog"]
  end

  describe "latest_version/1" do
    test "the newest stable release, past prereleases and versions that do not parse",
         context do
      publish(context, [
        {"0.9.0", nil},
        {"0.10.6-rc.1", nil},
        {"0.10.6", nil},
        {"0.11.0-rc.0", nil},
        {"1.0", nil}
      ])

      assert Source.latest_version(context.opts) == {:ok, "0.10.6"}
    end

    test "no stable release is an error", context do
      publish(context, [{"0.1.0-rc.0", nil}])
      assert Source.latest_version(context.opts) == {:error, :no_release}
    end

    test "the registry down is an error", context do
      Process.put({:body, "/packages/precompiled"}, {:status, 503})
      assert Source.latest_version(context.opts) == {:error, :hex_registry_unavailable}
    end
  end

  describe "fetch/2" do
    test "exactly the allow-listed files, by slug", context do
      extra = %{
        "lib/precompiled.ex" => "defmodule Precompiled do\nend\n",
        "CONTRIBUTING.md" => "# Contributing",
        "guides/extra.md" => "# Not a guide the portal lists",
        "mix.exs" => "defmodule Precompiled.MixProject do\nend\n"
      }

      publish(context, [{"0.10.6", tarball("0.10.6", Map.merge(docs(), extra))}])

      expected =
        Map.new(@guides, &{&1, "# #{&1}"})
        |> Map.merge(%{"readme" => "# Precompiled", "changelog" => "# Changelog"})

      assert Source.fetch("0.10.6", context.opts) == {:ok, expected}
    end

    test "a guide the release lacks is absent", context do
      publish(context, [{"0.10.6", tarball("0.10.6", Map.delete(docs(), "guides/trust.md"))}])

      assert {:ok, docs} = Source.fetch("0.10.6", context.opts)
      refute Map.has_key?(docs, "trust")
      assert Enum.sort(Map.keys(docs)) == Enum.sort(Source.slugs() -- ["trust"])
    end

    test "a file over 512 KiB or not UTF-8 is skipped", context do
      files =
        Map.merge(docs(), %{
          "guides/setup.md" => String.duplicate("a", 600 * 1024),
          "guides/trust.md" => "# Trust \xFF\xFE",
          "guides/device.md" => String.duplicate("a", 512 * 1024)
        })

      publish(context, [{"0.10.6", tarball("0.10.6", files)}])

      assert {:ok, docs} = Source.fetch("0.10.6", context.opts)
      refute Map.has_key?(docs, "setup")
      refute Map.has_key?(docs, "trust")
      assert byte_size(docs["device"]) == 512 * 1024
      assert docs["readme"] == "# Precompiled"
    end

    test "a tarball that is not the one the registry signed is a checksum mismatch", context do
      publish(context, [{"0.10.6", tarball("0.10.6", docs())}])

      served = tarball("0.10.6", %{"README.md" => "<script>alert(1)</script>"})
      serve_tarball("0.10.6", served)

      assert Source.fetch("0.10.6", context.opts) == {:error, :checksum_mismatch}
    end

    test "bytes the registry signed that do not unpack are an error", context do
      publish(context, [{"0.10.6", "not a tarball"}])
      assert {:error, {:unpack, _reason}} = Source.fetch("0.10.6", context.opts)
    end

    test "the registry or the CDN down is an error", context do
      publish(context, [{"0.10.6", tarball("0.10.6", docs())}])
      serve_tarball("0.10.6", {:status, 503})
      assert Source.fetch("0.10.6", context.opts) == {:error, :hex_registry_unavailable}

      Process.put({:body, "/packages/precompiled"}, {:status, 503})
      assert Source.fetch("0.10.6", context.opts) == {:error, :hex_registry_unavailable}
    end

    test "a version the registry does not list is an error", context do
      publish(context, [{"0.10.6", tarball("0.10.6", docs())}])
      assert Source.fetch("0.10.7", context.opts) == {:error, :unknown_release}
    end
  end
end
