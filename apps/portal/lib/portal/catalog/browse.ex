defmodule Portal.Catalog.Browse do
  @moduledoc """
  One page of the `/packages` listing, read from Postgres.

  The listing used to be built from `Portal.Catalog.latest_by_pkg_json/0`: every
  package, its latest run and that run's system results, loaded through Ash and
  folded in Elixir, then mapped, filtered and sorted per mount, per keystroke
  and per "load more". On 2026-10-06 that was 22,141 packages, 23,344 runs and
  47,455 system results, and `GET /packages` took 1.9-8.7s in the server log,
  while the same reads in `psql` took 16ms (packages), 55ms (latest run per
  package) and 70ms (all system results). The time was in the application, so
  the fix is to stop moving the catalog into it: Postgres filters, sorts, counts
  and pages, and only the cards on the page are built here.

  The listing is the union of catalog packages and placeholders -- names with
  an open or failed scan request and no catalog row yet, so someone who asked
  for a package can find it before (or after a failed) first build.

  Entries are the card fields minus `href`: links are the web layer's to build.

  A card also carries `systems` (`%{system_pkg => status}`, the latest run's
  system results keyed without `@version`, for `Portal.Catalog.BoardOrder`),
  `native` (the package's `native_components` map, or `nil`), `checked_at`
  (the package's `last_run_at`) and `verdict` (`Portal.Catalog.Verdict.of/2`
  over the run's statuses and the package's basis), which the `/packages`
  board grid, kind tag, "Checked" column and verdict pill render. A
  placeholder has none of a real run, so all four are empty (`%{}`, `nil`,
  `nil`, `nil`).

  The verdict filter and its chip counts read one cached value,
  `verdict_buckets/0`, which sorts every package by the same rule in SQL.
  """

  import Ecto.Query

  alias Portal.Catalog.Cache
  alias Portal.Catalog.LatestRun
  alias Portal.Catalog.Verdict
  alias Portal.Repo

  @placeholder_statuses ["accepted", "queued", "error"]

  @typedoc """
  The `/packages` verdict and kind filters, both `nil` when inactive. A
  placeholder (queued or failed-to-build, with no catalog row) is never
  compatible, has issues, assumed, or any kind, so an active filter of
  either kind drops every placeholder from the listing.
  """
  @type filters :: %{
          verdict: :compatible | :issues | :assumed | nil,
          kind: :c | :rust | :zig | :native_deps | :pure | nil
        }

  @doc """
  The entries at `offset..offset + limit - 1` of the listing filtered by `q`
  and `filters`, and the number of entries the filter matches.

  `q` is matched case-insensitively against a lowercase name, as a literal
  substring: `%`, `_` and `\\` in it match themselves. `filters` narrows by
  verdict and kind; see `t:filters/0`.
  """
  @spec page(String.t(), non_neg_integer(), pos_integer(), filters()) ::
          {[map()], non_neg_integer()}
  def page(q, offset, limit, filters) do
    listing = listing(pattern(q), filters)

    rows =
      from(l in subquery(listing),
        # Byte order, which is what `Enum.sort_by(& &1.name)` gave the list
        # before it moved here. The database collation would interleave case
        # and punctuation differently and reorder existing pages.
        order_by: fragment("? COLLATE \"C\"", l.name),
        offset: ^offset,
        limit: ^limit
      )
      |> Repo.all()

    count = from(l in subquery(listing), select: count()) |> Repo.one!()

    {cards(rows), count}
  end

  @doc """
  The `/packages` verdict chip counts: how many entries `page/4` returns for
  each value of `filters.verdict`, with an empty search and no kind filter,
  so a chip's displayed count always equals what clicking it shows.

  Derived from `verdict_buckets/0` on every call, the same cached value the
  filter itself reads, so a count and its filter never come from two
  different moments. `Portal.Catalog.package_status_counts/0`, which the
  chips read before, has no notion of "assumed" and counted an assumed
  package with a passing host row under `pass`, a package the `:compatible`
  filter excludes.
  """
  @spec verdict_counts() :: %{
          all: non_neg_integer(),
          compatible: non_neg_integer(),
          issues: non_neg_integer(),
          assumed: non_neg_integer()
        }
  def verdict_counts do
    buckets = verdict_buckets()

    %{
      all: buckets.all,
      compatible: length(buckets.compatible),
      issues: length(buckets.issues),
      assumed: buckets.assumed
    }
  end

  @doc """
  Every catalog package sorted by `Portal.Catalog.Verdict`, cached under one
  `Portal.Catalog.Cache` key:

    * `compatible`, `issues`: the ids of the packages with that verdict
    * `assumed`: how many packages are assumed compatible
    * `assumed_excluded`: the ids of packages with an assumed basis whose
      verdict is not `:assumed` (no results, or every result skipped)
    * `all`: the unfiltered listing's length (packages and placeholders)

  The verdict filter narrows by these ids rather than aggregating the whole
  catalog per request: a LiveView runs `handle_params/3` on the dead render
  and again on connect, every "load more" pages again, and the chips are
  plain links a crawler can walk. Assumed packages, most of the catalog, are
  matched by their basis instead of by a list of ids.
  """
  @spec verdict_buckets() :: %{
          compatible: [Ecto.UUID.t()],
          issues: [Ecto.UUID.t()],
          assumed: non_neg_integer(),
          assumed_excluded: [Ecto.UUID.t()],
          all: non_neg_integer()
        }
  def verdict_buckets do
    Cache.fetch(:browse_verdict_buckets, &compute_verdict_buckets/0)
  end

  # Two queries: the packages, one aggregate over `bucket_query/0`; and the
  # placeholders (a different table, `portal_scan_requests`), counted the
  # way the unfiltered listing unions them in.
  defp compute_verdict_buckets do
    placeholders =
      from(l in subquery(placeholders("%%")), select: count())
      |> Repo.one!()

    buckets =
      from(b in subquery(bucket_query()),
        select: %{
          packages: count(),
          compatible:
            type(
              fragment(
                "coalesce(array_agg(?) FILTER (WHERE ? = 'compatible'), '{}')",
                b.package_id,
                b.bucket
              ),
              {:array, Ecto.UUID}
            ),
          issues:
            type(
              fragment(
                "coalesce(array_agg(?) FILTER (WHERE ? = 'issues'), '{}')",
                b.package_id,
                b.bucket
              ),
              {:array, Ecto.UUID}
            ),
          assumed: fragment("count(*) FILTER (WHERE ? = 'assumed')", b.bucket),
          assumed_excluded:
            type(
              fragment(
                "coalesce(array_agg(?) FILTER (WHERE ? AND ? <> 'assumed'), '{}')",
                b.package_id,
                b.assumed_basis,
                b.bucket
              ),
              {:array, Ecto.UUID}
            )
        }
      )
      |> Repo.one!()

    buckets
    |> Map.take([:compatible, :issues, :assumed, :assumed_excluded])
    |> Map.put(:all, buckets.packages + placeholders)
  end

  # `LIKE '%term%'` rather than `strpos`: a trigram index can serve the former,
  # and on production `strpos` scanned the whole name index to answer a search
  # (10,888 heap fetches for "circ").
  defp pattern(q) do
    term = q |> to_string() |> String.downcase()
    escaped = String.replace(term, ["\\", "%", "_"], &("\\" <> &1))
    "%" <> escaped <> "%"
  end

  # No filter: the union of catalog packages and placeholders, as before.
  # A verdict or kind filter drops placeholders and narrows the catalog side
  # by `filters`: a placeholder has no run yet, so it has no verdict and no
  # kind to match.
  defp listing(pattern, %{verdict: nil, kind: nil}) do
    union_all(packages(pattern), ^placeholders(pattern))
  end

  defp listing(pattern, filters) do
    packages(pattern)
    |> apply_kind_filter(filters.kind)
    |> apply_verdict_filter(filters.verdict)
  end

  defp packages(pattern) do
    from(p in "catalog_packages",
      where: like(p.name, ^pattern),
      select: %{
        name: p.name,
        package_id: type(p.id, Ecto.UUID),
        description: p.description,
        latest_version: p.latest_version,
        native_components: p.native_components,
        checked_at: type(p.last_run_at, :utc_datetime),
        request_status: type(fragment("NULL"), :string)
      }
    )
  end

  # `Portal.Catalog.Verdict.of/2` in SQL, one row per catalog package: the
  # WHENs are its `cond` clauses, in the same order, over the statuses of the
  # package's latest run and its `native_components` basis. A package with no
  # run, or a run with no results, is `none`. `assumed_basis` is the basis
  # half alone, for `assumed_excluded`.
  #
  # Grouped by `p.id`, the primary key, so the package's own columns can be
  # read in the select without being grouped by.
  defp bucket_query do
    latest =
      from(r in LatestRun.query(),
        select: %{id: r.id, package_id: r.package_id}
      )

    from(p in "catalog_packages",
      left_join: r in subquery(latest),
      on: r.package_id == p.id,
      left_join: s in "catalog_system_results",
      on: s.run_id == r.id,
      group_by: p.id,
      select: %{
        package_id: p.id,
        assumed_basis:
          fragment(
            "coalesce(?->>'compatibility_basis', '') IN ('pure_elixir', 'registry_deps')",
            p.native_components
          ),
        bucket:
          fragment(
            """
            CASE
              WHEN count(?) = 0 THEN 'none'
              WHEN bool_and(? = 'skipped') THEN 'not_checked'
              WHEN coalesce(?->>'compatibility_basis', '') IN ('pure_elixir', 'registry_deps')
                THEN 'assumed'
              WHEN bool_and(? = 'pass') THEN 'compatible'
              ELSE 'issues'
            END
            """,
            s.status,
            s.status,
            p.native_components,
            s.status
          )
      }
    )
  end

  defp apply_kind_filter(query, nil), do: query

  defp apply_kind_filter(query, :c), do: where(query, [p], ^nif_language_clause("c"))
  defp apply_kind_filter(query, :rust), do: where(query, [p], ^nif_language_clause("rust"))
  defp apply_kind_filter(query, :zig), do: where(query, [p], ^nif_language_clause("zig"))

  defp apply_kind_filter(query, :native_deps) do
    where(
      query,
      [p],
      fragment("?->>'nif_language' IS NULL", p.native_components) and
        fragment("?->>'compatibility_basis' = 'firmware'", p.native_components)
    )
  end

  defp apply_kind_filter(query, :pure), do: where(query, [p], ^assumed_clause())

  defp apply_verdict_filter(query, nil), do: query

  defp apply_verdict_filter(query, :compatible),
    do: where_id_in(query, verdict_buckets().compatible)

  defp apply_verdict_filter(query, :issues), do: where_id_in(query, verdict_buckets().issues)

  # By basis rather than by id: assumed packages are most of the catalog,
  # far too many ids to bind. The few with an assumed basis but another
  # verdict are taken back out.
  defp apply_verdict_filter(query, :assumed) do
    excluded = verdict_buckets().assumed_excluded

    query
    |> where(^assumed_clause())
    |> where([p], p.id not in type(^excluded, {:array, Ecto.UUID}))
  end

  defp where_id_in(query, ids), do: where(query, [p], p.id in type(^ids, {:array, Ecto.UUID}))

  defp nif_language_clause(lang) do
    dynamic([p], fragment("lower(?->>'nif_language') = ?", p.native_components, ^lang))
  end

  # Pure Elixir and registry-assessed packages are assumed compatible
  # without a firmware build -- the same condition `kind_tag/1` and
  # `PortalWeb.IndexLive.pure_elixir?/1` read as "pure Elixir" / "assumed".
  defp assumed_clause do
    dynamic(
      [p],
      fragment(
        "coalesce(?->>'compatibility_basis', '') IN ('pure_elixir', 'registry_deps')",
        p.native_components
      )
    )
  end

  # One row per name. An open request wins over a failed one for the same
  # package, because a rebuild is under way.
  #
  # `NOT EXISTS` rather than `name NOT IN (catalog names)`: the list form sent
  # all 22k catalog names as a parameter and cost 330ms per call on production.
  defp placeholders(pattern) do
    requests =
      from(r in "portal_scan_requests",
        as: :request,
        where: r.status in ^@placeholder_statuses,
        where: like(r.package_name, ^pattern),
        where:
          not exists(
            from(p in "catalog_packages",
              where: p.name == parent_as(:request).package_name,
              select: 1
            )
          ),
        distinct: r.package_name,
        order_by: [r.package_name, fragment("CASE WHEN ? = 'error' THEN 1 ELSE 0 END", r.status)],
        select: %{name: r.package_name, status: r.status}
      )

    from(r in subquery(requests),
      select: %{
        name: r.name,
        package_id: type(fragment("NULL"), Ecto.UUID),
        description: type(fragment("NULL"), :string),
        latest_version: type(fragment("NULL"), :string),
        native_components: type(fragment("NULL"), :map),
        checked_at: type(fragment("NULL"), :utc_datetime),
        request_status: r.status
      }
    )
  end

  defp cards(rows) do
    systems = systems_by_package(for %{package_id: id} <- rows, id, do: id)
    Enum.map(rows, &card(&1, systems))
  end

  defp card(%{request_status: "error", name: name}, _systems) do
    placeholder(name, "First scan failed.", "build failed", "error")
  end

  defp card(%{request_status: status, name: name}, _systems) when is_binary(status) do
    placeholder(name, "Awaiting first scan.", "in queue", "queued")
  end

  defp card(row, systems_by_package) do
    systems = Map.get(systems_by_package, row.package_id, %{})
    statuses = Map.values(systems)

    %{
      name: row.name,
      description: row.description,
      version: row.latest_version && "v#{row.latest_version}",
      verdict: Verdict.of(statuses, Verdict.basis(row.native_components)),
      statuses: statuses,
      systems: systems,
      native: row.native_components,
      checked_at: row.checked_at,
      placeholder?: false
    }
  end

  defp placeholder(name, description, summary, summary_status) do
    %{
      name: name,
      description: description,
      version: nil,
      summary: summary,
      summary_status: summary_status,
      verdict: nil,
      statuses: [],
      systems: %{},
      native: nil,
      checked_at: nil,
      placeholder?: true
    }
  end

  # The system statuses of each package's latest run, for the packages on the
  # page only, keyed by `system_pkg` without `@version`. Same latest-run rule
  # as `Portal.Catalog` (`LatestRun`).
  defp systems_by_package([]), do: %{}

  defp systems_by_package(package_ids) do
    latest =
      from([r] in LatestRun.query(),
        where: r.package_id in type(^package_ids, {:array, Ecto.UUID}),
        select: %{id: r.id, package_id: r.package_id}
      )

    from(s in "catalog_system_results",
      join: r in subquery(latest),
      on: r.id == s.run_id,
      select: {type(r.package_id, Ecto.UUID), s.system_pkg, s.status}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_, pkg, status} -> {pkg, status} end)
    |> Map.new(fn {id, pairs} -> {id, Map.new(pairs)} end)
  end
end
