defmodule Portal.Catalog.UnrecordedOptionalDeps do
  @max_packages 200

  @moduledoc """
  Default-variant `with` toolchain builds written before builds recorded their
  optional dependencies (`optional_deps` is nil) whose package still needs a
  `without` build, for `Portal.Catalog.toolchain_backlog/3`.

  The Hex registry decides: a version that declares an optional Hex dependency the
  worker would add (`addable?/1`) gets a `without` build; any other would build the
  same twice. The check calls `repo.hex.pm`, so it runs on a small set: at most
  #{@max_packages} packages per call, most downloaded first, only rows whose
  `without` build is not settled. A package the registry cannot answer for is
  asked again next call.

  Every answer is recorded on the row (`:record_optional_deps`), which takes it out
  of this set for good: `%{"added" => [], "reason" => "unrecorded_none"}` or
  `%{"added" => declared, "reason" => "unrecorded_declared"}` (sorted). Otherwise
  the top packages would fill every call and the rest would never be asked. The
  row's status, files and dates stay as they are.
  """

  require Ash.Query

  alias Compatibility.OptionalDeps
  alias Portal.Catalog.ToolchainBuild
  alias Portal.Repo

  @doc """
  The `{packages, versions}` (two lists, pairwise) of unrecorded `with` rows on
  `toolchain` at `builder_version` whose version declares an optional
  dependency the worker would add. Every row the registry answers for is
  recorded with what its version declares (see the moduledoc).

  Options: `:hex_releases` (`(String.t() -> {:ok, [release]} | {:error, term()})`,
  default `releases/2` of `config :portal, :hex_deps` with a short timeout).
  """
  @spec wanted(String.t(), pos_integer(), keyword()) :: {[String.t()], [String.t()]}
  def wanted(toolchain, builder_version, opts \\ []) do
    hex_releases = Keyword.get_lazy(opts, :hex_releases, &default_hex_releases/0)

    {wanted, recorded} =
      toolchain
      |> unrecorded(builder_version)
      |> Enum.group_by(fn [package, _version, _id] -> package end, fn [_package, version, id] ->
        {version, id}
      end)
      |> Enum.map(fn {package, versions} -> declaring(package, versions, hex_releases) end)
      |> Enum.unzip()

    recorded |> List.flatten() |> record()
    wanted |> List.flatten() |> Enum.unzip()
  end

  # A version the registry does not list is in neither list, so it is asked again.
  defp declaring(package, versions, hex_releases) do
    case hex_releases.(package) do
      {:ok, releases} ->
        Enum.reduce(versions, {[], []}, &sort_version(package, releases, &1, &2))

      _ ->
        {[], []}
    end
  end

  defp sort_version(package, releases, {version, id}, {wanted, recorded}) do
    case declared(releases, version) do
      [] ->
        {wanted, [{id, %{"added" => [], "reason" => "unrecorded_none"}} | recorded]}

      [_ | _] = declared ->
        {[{package, version} | wanted],
         [{id, %{"added" => declared, "reason" => "unrecorded_declared"}} | recorded]}

      :unknown ->
        {wanted, recorded}
    end
  end

  # One update per distinct report, so a sweep's writes stay few: most rows
  # share the empty one.
  defp record(rows) do
    rows
    |> Enum.group_by(fn {_id, optional_deps} -> optional_deps end, fn {id, _} -> id end)
    |> Enum.each(fn {optional_deps, ids} ->
      ToolchainBuild
      |> Ash.Query.filter(id in ^ids)
      |> Ash.bulk_update!(:record_optional_deps, %{optional_deps: optional_deps},
        domain: Portal.Catalog,
        strategy: :atomic
      )
    end)
  end

  @doc """
  Whether a Hex dependency is one the worker adds in a `with` build: optional,
  from hexpm, and not on `Compatibility.OptionalDeps.never_added/0`.
  """
  @spec addable?(Portal.HexDeps.dep()) :: boolean()
  def addable?(dep) do
    dep.optional and dep.repository == "hexpm" and dep.package not in OptionalDeps.never_added()
  end

  defp declared(releases, version) do
    case Enum.find(releases, &(&1.version == version)) do
      %{deps: deps} -> deps |> Enum.filter(&addable?/1) |> Enum.map(& &1.package) |> Enum.sort()
      nil -> :unknown
    end
  end

  defp unrecorded(toolchain, builder_version) do
    %{rows: rows} =
      Repo.query!(
        """
        WITH legacy AS (
          SELECT w.id, p.name AS package, w.version, p.hex_downloads_recent AS recent
          FROM catalog_toolchain_builds w
          JOIN catalog_packages p ON p.id = w.package_id
          WHERE w.toolchain = $1
            AND w.builder_version = $2
            AND w.variant = 'with'
            AND w.config_variant = 'default'
            AND w.status = 'pass'
            AND w.revoked_at IS NULL
            AND w.optional_deps IS NULL
            AND NOT EXISTS (
              SELECT 1 FROM catalog_toolchain_builds o
              WHERE o.package_id = w.package_id
                AND o.version = w.version
                AND o.toolchain = w.toolchain
                AND o.builder_version = w.builder_version
                AND o.variant = 'without'
                AND o.config_variant = 'default'
                AND (o.status IN ('pass', 'skipped') OR o.revoked_at IS NOT NULL)
            )
        ), top AS (
          SELECT package, recent FROM legacy
          GROUP BY package, recent
          ORDER BY recent DESC NULLS LAST, package
          LIMIT $3
        )
        SELECT l.package, l.version, l.id
        FROM legacy l
        JOIN top t ON t.package = l.package
        ORDER BY l.package, l.version
        """,
        [toolchain, builder_version, @max_packages]
      )

    rows
  end

  defp default_hex_releases do
    hex_deps = Application.get_env(:portal, :hex_deps, Portal.HexDeps)
    opts = [retry: false, receive_timeout: 10_000, connect_options: [timeout: 5_000]]
    &hex_deps.releases(&1, opts)
  end
end
