defmodule Portal.PrecompiledDocs.Source do
  @moduledoc """
  The `precompiled` package's README, CHANGELOG and guides, read from a
  release's Hex tarball.

  Everything comes through `Portal.HexDeps`: the release list and the outer
  checksum from the signed registry, the tarball from the CDN under its size
  cap. The tarball is unpacked, in memory, only once its SHA-256 is the
  checksum the registry signed, so the files are exactly what was published.

  What was published is still untrusted: anyone who can publish
  `precompiled` controls it. Only the README, the CHANGELOG and the guides
  the portal lists are kept, each at most 512 KiB of valid UTF-8; every other
  file in the tarball is ignored. Rendering the Markdown safely is the
  caller's job.
  """

  require Logger

  alias Portal.HexDeps

  @package "precompiled"
  @guides ~w(setup nerves device configuration matching trust troubleshooting limitations)
  @max_file_bytes 512 * 1024

  # Tarball path => slug. `:hex_tarball` names the files as charlists.
  @paths Map.new(
           [{"README.md", "readme"}, {"CHANGELOG.md", "changelog"}] ++
             Enum.map(@guides, &{"guides/#{&1}.md", &1}),
           fn {path, slug} -> {String.to_charlist(path), slug} end
         )

  @typedoc "Slug (`readme`, `changelog` or a guide's) => its Markdown."
  @type files :: %{String.t() => String.t()}

  @doc "Every slug a release can provide, in navigation order."
  @spec slugs() :: [String.t()]
  def slugs, do: ["readme" | @guides] ++ ["changelog"]

  @doc """
  The newest stable release the signed registry lists. Prereleases and
  versions that do not parse are skipped; `{:error, :no_release}` when that
  leaves none. Options pass through to `Portal.HexDeps.releases/2`.
  """
  @spec latest_version(keyword()) :: {:ok, String.t()} | {:error, term()}
  def latest_version(opts \\ []) do
    with {:ok, releases} <- HexDeps.releases(@package, opts) do
      releases
      |> Enum.flat_map(&stable/1)
      |> Enum.max_by(&elem(&1, 0), Version, fn -> nil end)
      |> case do
        {_parsed, version} -> {:ok, version}
        nil -> {:error, :no_release}
      end
    end
  end

  defp stable(%{version: version}) do
    case Version.parse(version) do
      {:ok, %Version{pre: []} = parsed} -> [{parsed, version}]
      _ -> []
    end
  end

  @doc """
  The allow-listed files of `version`, by slug. A file the release lacks, or
  one over 512 KiB or not valid UTF-8, is absent from the map.

  `{:error, :checksum_mismatch}` when the tarball's SHA-256 is not the
  registry's outer checksum; any error of `Portal.HexDeps.outer_checksum/3`
  or `Portal.HexDeps.tarball/3` as it is; `{:error, {:unpack, reason}}` for a
  tarball `:hex_tarball` refuses. Options pass through to both.
  """
  @spec fetch(String.t(), keyword()) :: {:ok, files()} | {:error, term()}
  def fetch(version, opts \\ []) when is_binary(version) do
    with {:ok, checksum} <- HexDeps.outer_checksum(@package, version, opts),
         {:ok, bytes} <- HexDeps.tarball(@package, version, opts),
         :ok <- verify(bytes, checksum),
         {:ok, contents} <- unpack(bytes) do
      {:ok, keep(contents, version)}
    end
  end

  defp verify(bytes, checksum) do
    if :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower) == checksum,
      do: :ok,
      else: {:error, :checksum_mismatch}
  end

  defp unpack(bytes) do
    case :hex_tarball.unpack(bytes, :memory) do
      {:ok, %{contents: contents}} -> {:ok, contents}
      {:error, reason} -> {:error, {:unpack, reason}}
    end
  end

  defp keep(contents, version) do
    for {path, text} <- contents,
        Map.has_key?(@paths, path),
        usable?(path, text, version),
        into: %{},
        do: {Map.fetch!(@paths, path), text}
  end

  defp usable?(path, text, version) do
    cond do
      byte_size(text) > @max_file_bytes ->
        Logger.warning(
          "#{@package} #{version}: #{path} is over #{@max_file_bytes} bytes, skipped"
        )

        false

      not String.valid?(text) ->
        Logger.warning("#{@package} #{version}: #{path} is not valid UTF-8, skipped")
        false

      true ->
        true
    end
  end
end
