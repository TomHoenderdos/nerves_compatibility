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
  `native` (the package's `native_components` map, or `nil`) and `checked_at`
  (the package's `last_run_at`), which the `/packages` board grid, kind tag
  and "Checked" column render. A placeholder has none of a real run, so all
  three are empty (`%{}`, `nil`, `nil`).
  """

  import Ecto.Query

  alias Portal.Catalog.Cache
  alias Portal.Catalog.LatestRun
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
  each value of `filters.verdict`, with an empty search and no kind filter --
  so a chip's displayed count always equals what clicking it shows (Ruling
  R11; this replaced reading `compatible`/`issues` off
  `Portal.Catalog.package_status_counts/0`, whose rollup has no notion of
  "assumed" and so counted an assumed package with a passing host row under
  `pass` -- a count the `:compatible` filter itself excludes).

  Cached the same way `package_status_counts/0` is, under its own
  `Portal.Catalog.Cache` key, so a page mount never runs this query cold.
  """
  @spec verdict_counts() :: %{
          all: non_neg_integer(),
          compatible: non_neg_integer(),
          issues: non_neg_integer(),
          assumed: non_neg_integer()
        }
  def verdict_counts do
    Cache.fetch(:browse_verdict_counts, &compute_verdict_counts/0)
  end

  # Two queries rather than one: `all` is the unfiltered `listing/2` count,
  # which is a `UNION ALL` with placeholders (a different table, `
  # portal_scan_requests`); `compatible`/`issues`/`assumed` are one
  # `FILTER`-aggregate pass over `catalog_packages` alone, the same
  # `not_assumed_clause/0`, `vb.bucket` (`verdict_buckets/0`) and
  # `assumed_clause/0` conditions `apply_verdict_filter/2` applies as a
  # `where`, here as `count(*) FILTER (WHERE ...)` instead.
  defp compute_verdict_counts do
    all =
      from(l in subquery(listing("%%", %{verdict: nil, kind: nil})), select: count())
      |> Repo.one!()

    from(p in "catalog_packages",
      left_join: vb in subquery(verdict_buckets()),
      on: vb.package_id == p.id,
      select: %{
        compatible:
          fragment(
            """
            count(*) FILTER (
              WHERE coalesce(?->>'compatibility_basis', '') NOT IN ('pure_elixir', 'registry_deps')
                AND ? = 'pass'
            )
            """,
            p.native_components,
            vb.bucket
          ),
        issues:
          fragment(
            """
            count(*) FILTER (
              WHERE coalesce(?->>'compatibility_basis', '') NOT IN ('pure_elixir', 'registry_deps')
                AND ? = 'fail'
            )
            """,
            p.native_components,
            vb.bucket
          ),
        assumed:
          fragment(
            "count(*) FILTER (WHERE coalesce(?->>'compatibility_basis', '') IN ('pure_elixir', 'registry_deps'))",
            p.native_components
          )
      }
    )
    |> Repo.one!()
    |> Map.put(:all, all)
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
  # A verdict or kind filter drops placeholders (Ruling: a placeholder is
  # none of compatible, issues, assumed, or any kind) and narrows the
  # catalog side by `filters`.
  defp listing(pattern, %{verdict: nil, kind: nil}) do
    union_all(packages(pattern), ^placeholders(pattern))
  end

  defp listing(pattern, filters) do
    packages(pattern)
    |> join(:left, [p], vb in subquery(verdict_buckets()), on: vb.package_id == p.id)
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

  # The same rollup CASE as `Portal.Catalog.package_status_counts/0`
  # (`compute_package_status_counts`'s `buckets`), one row per package
  # instead of grouped into a total, so the verdict filter can narrow to
  # just the matching packages rather than only counting them.
  defp verdict_buckets do
    from([s, r] in latest_run_results(),
      group_by: r.package_id,
      select: %{
        package_id: r.package_id,
        bucket:
          fragment(
            """
            CASE
              WHEN bool_or(? IN ('fail', 'error')) THEN 'fail'
              WHEN bool_and(? = 'pass') THEN 'pass'
              WHEN bool_and(? = 'skipped') THEN 'skipped'
              WHEN bool_or(? = 'pass') THEN 'partial'
              ELSE 'unknown'
            END
            """,
            s.status,
            s.status,
            s.status,
            s.status
          )
      }
    )
  end

  defp latest_run_results do
    latest =
      from(r in LatestRun.query(),
        select: %{id: r.id, package_id: r.package_id}
      )

    from(s in "catalog_system_results", join: r in subquery(latest), on: r.id == s.run_id)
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
  defp apply_verdict_filter(query, :assumed), do: where(query, [p], ^assumed_clause())

  # Ecto only allows a pinned dynamic to stand alone at the top of a
  # `where`, not mixed inline with `and`/`or`: the combination has to be
  # built as its own `dynamic/2` first, which is then pinned alone.
  defp apply_verdict_filter(query, :compatible) do
    where(query, [p, vb], ^dynamic([p, vb], ^not_assumed_clause() and vb.bucket == "pass"))
  end

  defp apply_verdict_filter(query, :issues) do
    where(query, [p, vb], ^dynamic([p, vb], ^not_assumed_clause() and vb.bucket == "fail"))
  end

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

  # The negation, as its own fragment rather than `not(^assumed_clause())`:
  # Ecto only allows a pinned dynamic at the top level of a `where`, not
  # nested inside `not(...)`.
  defp not_assumed_clause do
    dynamic(
      [p],
      fragment(
        "coalesce(?->>'compatibility_basis', '') NOT IN ('pure_elixir', 'registry_deps')",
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
    {summary, summary_status} = summarize(statuses)

    %{
      name: row.name,
      description: row.description,
      version: row.latest_version && "v#{row.latest_version}",
      summary: summary,
      summary_status: summary_status,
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

  defp summarize(statuses) do
    cond do
      statuses == [] -> {"not run", "skipped"}
      "error" in statuses -> {tally(statuses), "error"}
      "fail" in statuses -> {tally(statuses), "fail"}
      Enum.all?(statuses, &(&1 == "pass")) -> {tally(statuses), "pass"}
      true -> {tally(statuses), "skipped"}
    end
  end

  defp tally(statuses) do
    pass = Enum.count(statuses, &(&1 == "pass"))
    "#{pass}/#{length(statuses)} pass"
  end
end
