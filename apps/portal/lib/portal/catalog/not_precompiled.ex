defmodule Portal.Catalog.NotPrecompiled do
  @moduledoc """
  Why packages are not precompiled, for the admin Not precompiled tab: current
  `skipped` toolchain builds and `fail`s whose host compile failed
  (`"compile failed: ..."`), each reason classified by `Portal.Catalog.SkipReasons`.
  A `"worker: ..."` fail says nothing about the package and is left out.

  Which builds count:

    * Not revoked, config variant `"default"` only (as `Portal.Catalog.toolchain_counts/0`),
      and only the `ToolchainBuild.optional_deps_variants/0` variants: other
      variants speak only for apps of their own shape.
    * Per package and toolchain, only the newest version with a verdict
      (stable before pre-release). `:error` is a build still retrying, not a
      verdict, so it leaves the older skip standing; a newer pass hides it.
    * One row per package and reason, toolchains collapsed.

  A package with two reasons counts once in each class, so class counts can
  exceed the package count. Memoised in `Portal.Catalog.Cache`: a LiveView
  mounts twice and the numbers change only with ingests.
  """

  import Ecto.Query, only: [from: 2]

  alias Portal.Catalog.{Cache, SkipReasons, ToolchainBuild}
  alias Portal.Repo

  @default_config "default"
  @compile_failed "compile failed: %"
  @variants Enum.map(ToolchainBuild.optional_deps_variants(), &Atom.to_string/1)

  @type row :: %{
          package: String.t(),
          downloads: non_neg_integer(),
          version: String.t(),
          toolchains: [String.t()],
          reason: String.t() | nil,
          class: SkipReasons.class(),
          detail: String.t() | nil,
          blocker: String.t() | nil
        }

  @doc "Every current skip, one per package and reason, by downloads descending."
  @spec rows() :: [row()]
  def rows, do: Cache.fetch(:not_precompiled_rows, &compute_rows/0)

  defp compute_rows do
    latest = latest_versions()

    skipped =
      Repo.all(
        from(b in "catalog_toolchain_builds",
          join: p in "catalog_packages",
          on: p.id == b.package_id,
          where:
            is_nil(b.revoked_at) and
              (b.status == "skipped" or
                 (b.status == "fail" and like(b.reason, ^@compile_failed))) and
              b.config_variant == ^@default_config and b.variant in ^@variants,
          distinct: true,
          select: %{
            package_id: b.package_id,
            package: p.name,
            downloads: p.hex_downloads_recent,
            toolchain: b.toolchain,
            version: b.version,
            reason: b.reason
          }
        )
      )

    current =
      Enum.filter(skipped, &(Map.get(latest, {&1.package_id, &1.toolchain}) == &1.version))

    classes =
      current |> Enum.map(& &1.reason) |> Enum.uniq() |> Map.new(&{&1, SkipReasons.classify(&1)})

    current
    |> Enum.group_by(&{&1.package, &1.reason})
    |> Enum.map(fn {{package, reason}, builds} ->
      [first | _] = builds

      Map.merge(classes[reason], %{
        package: package,
        downloads: first.downloads || 0,
        version: builds |> Enum.map(& &1.version) |> highest(),
        toolchains: builds |> Enum.map(& &1.toolchain) |> Enum.uniq() |> Enum.sort(),
        reason: reason
      })
    end)
    |> Enum.sort_by(&{-&1.downloads, &1.package, &1.reason || ""})
  end

  defp latest_versions do
    from(b in "catalog_toolchain_builds",
      where:
        is_nil(b.revoked_at) and b.status != "error" and b.config_variant == ^@default_config and
          b.variant in ^@variants,
      distinct: true,
      select: {b.package_id, b.toolchain, b.version}
    )
    |> Repo.all()
    |> Enum.group_by(fn {id, toolchain, _} -> {id, toolchain} end, &elem(&1, 2))
    |> Map.new(fn {key, versions} -> {key, highest(versions)} end)
  end

  # Stable before pre-release; an unparsable version only when nothing parses.
  defp highest(versions) do
    parsed =
      for version <- Enum.uniq(versions), {:ok, v} <- [Version.parse(version)], do: {v, version}

    case {Enum.reject(parsed, fn {v, _} -> v.pre != [] end), parsed} do
      {[], []} -> versions |> Enum.uniq() |> Enum.max()
      {[], all} -> max_version(all)
      {stable, _} -> max_version(stable)
    end
  end

  defp max_version(pairs), do: pairs |> Enum.max_by(&elem(&1, 0), Version) |> elem(1)

  @doc """
  Per class: distinct packages and their summed recent downloads, in
  `SkipReasons.classes/0` order, classes without packages left out.
  """
  @spec by_class([row()]) :: [
          %{class: SkipReasons.class(), packages: non_neg_integer(), downloads: non_neg_integer()}
        ]
  def by_class(rows) do
    grouped = Enum.group_by(rows, & &1.class)

    for class <- SkipReasons.classes(),
        class_rows = Map.get(grouped, class, []),
        class_rows != [] do
      packages = unique_packages(class_rows)

      %{
        class: class,
        packages: length(packages),
        downloads: packages |> Enum.map(& &1.downloads) |> Enum.sum()
      }
    end
  end

  @doc "Within `class`, per `detail` (nil included): distinct packages, most first."
  @spec by_detail([row()], SkipReasons.class()) :: [
          %{detail: String.t() | nil, packages: non_neg_integer()}
        ]
  def by_detail(rows, class) do
    rows
    |> Enum.filter(&(&1.class == class))
    |> Enum.group_by(& &1.detail)
    |> Enum.map(fn {detail, group} ->
      %{detail: detail, packages: length(unique_packages(group))}
    end)
    |> Enum.sort_by(&{-&1.packages, &1.detail || ""})
  end

  @doc """
  Per blocking closure dependency: the distinct packages it blocks, their
  summed downloads and the `sample` most downloaded of them, most packages
  first.
  """
  @spec by_blocker([row()], pos_integer()) :: [
          %{
            blocker: String.t(),
            packages: non_neg_integer(),
            downloads: non_neg_integer(),
            sample: [String.t()]
          }
        ]
  def by_blocker(rows, sample \\ 3) do
    rows
    |> Enum.filter(& &1.blocker)
    |> Enum.group_by(& &1.blocker)
    |> Enum.map(fn {blocker, group} ->
      packages = unique_packages(group)

      %{
        blocker: blocker,
        packages: length(packages),
        downloads: packages |> Enum.map(& &1.downloads) |> Enum.sum(),
        sample: packages |> Enum.take(sample) |> Enum.map(& &1.package)
      }
    end)
    |> Enum.sort_by(&{-&1.packages, -&1.downloads, &1.blocker})
  end

  @doc """
  The rows matching `filters` (`:class`, `:detail`, `:blocker`; a nil or
  missing filter matches everything), by downloads descending.
  """
  @spec filter([row()], keyword()) :: [row()]
  def filter(rows, filters) do
    Enum.filter(rows, fn row ->
      Enum.all?(filters, fn
        {_key, nil} -> true
        {key, value} when key in [:class, :detail, :blocker] -> Map.get(row, key) == value
        _other -> true
      end)
    end)
  end

  defp unique_packages(rows) do
    rows
    |> Enum.uniq_by(& &1.package)
    |> Enum.sort_by(&{-&1.downloads, &1.package})
  end
end
