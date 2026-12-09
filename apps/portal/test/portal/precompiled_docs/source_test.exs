defmodule Portal.PrecompiledDocs.SourceTest do
  @moduledoc """
  Tests for `Portal.PrecompiledDocs.Source`.

  The registry resource is built and signed by a local key hierarchy
  (`Compatibility.Test.HexRepo`), and every tarball with
  `:hex_tarball.create/2`, so the signature check, the outer checksum and the
  unpack run through `Portal.HexDeps` exactly as against `repo.hex.pm` (the
  approach of `Portal.HexDepsTest`). Nothing reaches the network.
  """

  use ExUnit.Case, async: true

  alias Compatibility.Test.HexRepo
  alias Portal.PrecompiledDocs.Source

  # The failure paths log a warning by design.
  @moduletag :capture_log
  @moduletag :tmp_dir

  @guides ~w(setup nerves device configuration matching trust troubleshooting limitations)

  setup do
    repo = HexRepo.new()
    Enum.each(HexRepo.key_lists(repo), fn {path, body} -> Process.put({:body, path}, body) end)
    %{repo: repo, root_keys: HexRepo.options(repo)[:root_keys]}
  end

  # `:cache false` keeps `Portal.HexDeps`'s node-wide table out of it, and an
  # empty `:hex_cache` makes every tarball come from the fake CDN.
  setup context do
    %{
      opts: [
        client: __MODULE__.Client,
        root_keys: context.root_keys,
        root_threshold: 1,
        min_key_list_version: 0,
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

  @retired %{retired: %{reason: :RETIRED_INVALID}}

  # Lists `releases` (`{version, tarball | nil}` or `{version, tarball | nil,
  # extra}`, a tarball's outer checksum signed into the registry and `extra`
  # merged into the release) and serves each tarball from the CDN path.
  defp publish(context, releases) do
    releases = Enum.map(releases, &with_extra/1)

    entries =
      Enum.map(releases, fn {version, tarball, extra} ->
        checksum = if tarball, do: %{outer_checksum: :crypto.hash(:sha256, tarball)}, else: %{}

        %{version: version, inner_checksum: <<0::256>>, dependencies: []}
        |> Map.merge(checksum)
        |> Map.merge(extra)
      end)

    resource =
      HexRepo.build_package(
        %{name: "precompiled", repository: "hexpm", releases: entries},
        context.repo
      )

    Process.put({:body, "/packages/precompiled"}, resource)

    for {version, tarball, _extra} <- releases, tarball do
      serve_tarball(version, tarball)
    end

    :ok
  end

  defp with_extra({version, tarball}), do: {version, tarball, %{}}
  defp with_extra({_version, _tarball, _extra} = release), do: release

  defp serve_tarball(version, tarball),
    do: Process.put({:body, "/tarballs/precompiled-#{version}.tar"}, tarball)

  defp tarball(version, files) do
    metadata = %{"name" => "precompiled", "version" => version}
    files = Enum.map(files, fn {path, text} -> {String.to_charlist(path), text} end)
    {:ok, %{tarball: tarball}} = :hex_tarball.create(metadata, files)
    tarball
  end

  # A tarball built member by member, for names `:hex_tarball.create/2`
  # rewrites or refuses; `checksum`, when given, replaces the inner checksum.
  defp raw_tarball(files, checksum \\ nil) do
    metadata = ~s({<<"name">>,<<"precompiled">>}.\n{<<"version">>,<<"0.10.6">>}.\n)
    contents = :zlib.gzip(tar(files))
    checksum = checksum || Base.encode16(:crypto.hash(:sha256, "3" <> metadata <> contents))

    tar([
      {"VERSION", "3"},
      {"CHECKSUM", checksum},
      {"metadata.config", metadata},
      {"contents.tar.gz", contents}
    ])
  end

  # An uncompressed tar of `files`, in order, written to a RAM file the way
  # `:hex_tarball` writes its own.
  defp tar(files) do
    {:ok, fd} = :file.open(<<>>, [:ram, :read, :write, :binary])
    {:ok, tar} = :hex_erl_tar.init(fd, :write, &ram_file_op/2)

    for {name, bytes} <- files,
        do: :ok = :hex_erl_tar.add(tar, bytes, String.to_charlist(name), [])

    :ok = :hex_erl_tar.close(tar)
    {:ok, size} = :file.position(fd, :eof)
    {:ok, bytes} = :file.pread(fd, 0, size)
    :ok = :file.close(fd)
    bytes
  end

  defp ram_file_op(:write, {fd, data}), do: :file.write(fd, data)
  defp ram_file_op(:position, {fd, position}), do: :file.position(fd, position)
  defp ram_file_op(:read2, {fd, size}), do: :file.read(fd, size)
  defp ram_file_op(:close, _fd), do: :ok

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

    test "a retired release is skipped", context do
      publish(context, [{"0.10.5", nil}, {"0.10.6", nil, @retired}])
      assert Source.latest_version(context.opts) == {:ok, "0.10.5"}
    end

    test "only retired releases is an error", context do
      publish(context, [{"0.10.5", nil, @retired}, {"0.10.6", nil, @retired}])
      assert Source.latest_version(context.opts) == {:error, :no_release}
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

    test "only the exact paths count: ./, .. and / variants are ignored", context do
      hostile = [
        {"./README.md", "<script>alert(1)</script>"},
        {"guides/../CHANGELOG.md", "<script>alert(2)</script>"},
        {"/README.md", "<script>alert(3)</script>"}
      ]

      # After the real files, where a normalised name would replace them.
      publish(context, [{"0.10.6", raw_tarball(Enum.to_list(docs()) ++ hostile)}])

      assert {:ok, docs} = Source.fetch("0.10.6", context.opts)
      assert docs["readme"] == "# Precompiled"
      assert docs["changelog"] == "# Changelog"
      assert map_size(docs) == length(Source.slugs())
    end

    test "a release that unpacks to over 16 MiB is refused", context do
      zeros = :binary.copy(<<0>>, 17 * 1024 * 1024)
      publish(context, [{"0.10.6", tarball("0.10.6", Map.put(docs(), "guides/setup.md", zeros))}])

      assert {:error, {:unpack, {:inner_tarball, {:too_big_uncompressed, _cap}}}} =
               Source.fetch("0.10.6", context.opts)
    end

    test "a tarball hex_core refuses is an error, not a raise", context do
      publish(context, [{"0.10.6", raw_tarball(Enum.to_list(docs()), "zz")}])

      assert {:error, {:unpack, {:tarball, :invalid_inner_checksum}}} =
               Source.fetch("0.10.6", context.opts)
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
