defmodule Portal.Catalog.ModuleIndex do
  @moduledoc """
  Which Hex packages define a module, and the ingest refusal it backs.

  The worker's judge passes a compile-time probe of a module that only a declared,
  optional and absent dependency defines (`NccWorker.Portability.Declared`). It cannot
  see an undeclared package that defines the same module (bitcrowd_ecto's `Money`,
  from ex_money, is also defined by money), so a user with that package compiles
  differently. The judge records each such probe (`compile_observations.declared_absent`)
  and ingest refuses the build when another package with at least `min_recent/0`
  recent downloads defines the module, unless the lock or the record names that
  package or its application (`refusal/3`).

  The index lives in the portal: it needs Hex-wide modules and download counts, and
  ingest is the one place every build, local or remote, passes through.

    * **Complete or nothing.** A full run (`refresh/1`) is a generation. It reads every
      catalog package's last release as the Hex registry lists it, plus the latest
      stable one when the last is a prerelease (Mix resolves that by default), each
      tarball checked against the registry's outer checksum. Modules are the union of
      `Compatibility.HexModules` and our passing builds' manifests (modules a macro
      defines). Until `complete?/0`, every declared-absent record refuses.
    * **Recheck.** After a complete run, `recheck/1` withholds every served row that
      now collides, with a tag and an undo (`undo_recheck/1`).
    * **Records only.** A record whose module a `probe` compile input carries is that
      input's; `Portal.Catalog.ReleaseIndex` and the client decide those. This index
      refuses only records without such an input (firmware targets, older rows).
    * **Following Hex.** `Portal.Workers.UpdateCheck` queues an hourly incremental run
      (`queue_incremental/1`) that moves candidate and index rows together, so it never
      makes the index incomplete. The daily full run is the backstop and reads changed
      packages first.
  """

  alias Portal.Catalog.ToolchainBuild
  alias Portal.Repo

  require Logger

  @min_recent 1_000
  @max_concurrency 4
  @package_timeout_ms 120_000
  # Above a build's 8 MiB cap: some popular packages ship more (rocksdb, astro),
  # and a package the index cannot read keeps it incomplete.
  @max_tarball_bytes 16 * 1024 * 1024
  # Compressed tarballs over this parse one at a time (`read_release/3`).
  @big_parse_bytes 1024 * 1024

  @doc "The recent-download count from which another package defining a probed module refuses."
  @spec min_recent() :: pos_integer()
  def min_recent, do: @min_recent

  @doc "The most packages `refresh/1` fetches and parses at once."
  @spec max_concurrency() :: pos_integer()
  def max_concurrency, do: @max_concurrency

  @doc """
  Whether the index holds, now, a successful entry for every candidate the
  last run started with (S10 round 3: every catalog package then) at the
  releases the Hex registry listed at that run's start: its last version
  and, when that is a prerelease, its latest stable one too (round 6, R5-4;
  final round, R6-1): the only state in which `refusal/3` and
  `settle_inputs/1` decide by the index. A release it did not index (a
  failed fetch, a run still going or stopped before it) or no run at all
  makes it incomplete. A candidate the registry did not list has no release
  to index and does not count. A package or release published since that
  run's start is not seen until the next run, which then re-checks the
  served rows (`recheck/1`): with every Hex package a candidate, new ones
  arrive every day, and counting them would leave the index incomplete
  most of the time.
  """
  @spec complete?() :: boolean()
  def complete? do
    %{rows: [[complete]]} =
      Repo.query!(
        """
        SELECT EXISTS (SELECT 1 FROM catalog_module_index_runs)
           AND NOT EXISTS (
             SELECT 1 FROM catalog_module_index_candidates c
             LEFT JOIN catalog_module_index_packages i ON i.package = c.package
             WHERE c.version IS NOT NULL
               AND (i.version IS DISTINCT FROM c.version
                    OR i.stable IS DISTINCT FROM c.stable))
        """,
        []
      )

    complete
  end

  @doc "The latest run's row, and how many runs there have been."
  @spec status() :: map()
  def status do
    %{rows: [[runs]]} = Repo.query!("SELECT count(*) FROM catalog_module_index_runs", [])
    Map.merge(latest_run() || %{}, %{runs: runs})
  end

  @run_fields [
    :generation,
    :started_at,
    :finished_at,
    :candidates,
    :indexed,
    :unchanged,
    :failed,
    :complete,
    :withheld
  ]

  defp latest_run do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT generation, started_at, finished_at, candidates, indexed, unchanged, failed,
               complete, withheld
        FROM catalog_module_index_runs ORDER BY generation DESC LIMIT 1
        """,
        []
      )

    case rows do
      [row] -> @run_fields |> Enum.zip(row) |> Map.new()
      [] -> nil
    end
  end

  @doc "The indexed packages that define `module`, sorted."
  @spec definers(String.t()) :: [String.t()]
  def definers(module) when is_binary(module) do
    %{rows: rows} =
      Repo.query!(
        "SELECT package FROM catalog_module_definers WHERE module = $1 ORDER BY package",
        [module]
      )

    List.flatten(rows)
  end

  @doc """
  The refusal of a build whose judge recorded `items` (its
  `compile_observations.declared_absent`) and whose lock names `locked`
  (its keys: application names), or `nil`. A module item refuses when an
  indexed package with at least `min_recent/0` recent downloads defines the
  module and neither the item's `declared` packages, its `declared_apps`,
  `locked` nor the `definers` of a module `probe` compile input of the same
  module (`inputs`, S10) name the package or its application; any item
  while the index is not complete; a `truncated` item always. Each module
  `probe` input is checked the same way against its own `definers` and
  every indexed definer, whatever its downloads (S10 round 3: client 0.10
  trusts the input's definers), so a served one recorded before the index
  showed a definer collides (`recheck/1`).
  """
  @spec refusal([map()] | nil, [String.t()], [map()] | nil) :: String.t() | nil
  def refusal(items, locked, inputs \\ nil) do
    # A record whose module a `probe` input carries is the client's to decide
    # against each user's lock; only records without one are refused here.
    covered = MapSet.new(module_probes(inputs), & &1["name"])

    records =
      for item <- if(is_list(items), do: items, else: []),
          not (is_map(item) and MapSet.member?(covered, item["module"])),
          do: {item, :popular}

    if records == [] do
      nil
    else
      complete = complete?()
      Enum.find_value(records, &item_refusal(&1, MapSet.new(locked), complete, %{}))
    end
  end

  @doc """
  S10: `inputs` (a build's `compile_inputs`) as ingest stores them. Round 5:
  a module `probe` item's `declared` packages (the declared-optional-
  dependency rule, which the worker's review gate set:
  `NccWorker.Portability.Declared.gate?/3`) stay only where the module
  index per release (`Portal.Catalog.ReleaseIndex.gate?/2`) confirms the
  gate's two index-visible parts: a read release of each one defines the
  module, and the module is in its namespace. Otherwise the key is dropped
  and the item is decided as any module probe, by every other dependency's
  module list. A kept module is recorded as probed, so each batch renders
  its definer set. Nothing is refused here any more: the client decides
  each user's lock against the batch's release index, whatever the number
  of definers, and an unread release is a miss there. Anything that is not
  a list, or holds no module probe, comes back as it is.
  """
  @spec settle_inputs(term()) :: {:ok, term()}
  def settle_inputs(inputs) do
    case module_probes(inputs) do
      [] ->
        {:ok, inputs}

      _probes ->
        settled = Enum.map(inputs, &settle_input/1)

        :ok =
          Portal.Catalog.ReleaseIndex.record_probed(
            for %{"kind" => "probe", "of" => "module", "declared" => [_ | _], "name" => m} <-
                  settled,
                do: m
          )

        {:ok, settled}
    end
  end

  defp settle_input(
         %{"kind" => "probe", "of" => "module", "name" => module, "declared" => declared} = item
       )
       when is_binary(module) and is_list(declared) do
    if declared != [] and Enum.all?(declared, &Portal.Catalog.ReleaseIndex.gate?(module, &1)),
      do: item,
      else: Map.delete(item, "declared")
  end

  defp settle_input(item), do: item

  defp module_probes(inputs) when is_list(inputs) do
    for %{"kind" => "probe", "of" => "module", "name" => name} = item <- inputs,
        is_binary(name),
        do: Map.put(item, "definers", List.wrap(item["definers"]))
  end

  defp module_probes(_inputs), do: []

  defp item_refusal({%{"kind" => "truncated"}, _scope}, _locked, _complete, _covered),
    do: Compatibility.Portability.dependency_probe() <> "too many declared-absent probes recorded"

  defp item_refusal(
         {%{"kind" => "module_absent", "module" => module} = item, :popular},
         locked,
         complete,
         covered
       )
       when is_binary(module) do
    via = if is_binary(item["via"]), do: item["via"], else: "a probe"

    named =
      [item["declared"], item["declared_apps"], Map.get(covered, module)]
      |> Enum.flat_map(&List.wrap/1)
      |> MapSet.new()
      |> MapSet.union(locked)

    others =
      if complete,
        do:
          for(
            {package, app} <- popular_definers(module),
            not MapSet.member?(named, package),
            not (is_binary(app) and MapSet.member?(named, app)),
            do: package
          ),
        else: :not_complete

    case others do
      :not_complete -> reason(module, via, "module index not complete")
      [] -> nil
      others -> reason(module, via, "also defined by " <> Enum.join(others, ", "))
    end
  end

  defp item_refusal(_item, _locked, _complete, _covered),
    do: Compatibility.Portability.dependency_probe() <> "unreadable declared-absent probe record"

  defp reason(module, via, why),
    do: Compatibility.Portability.dependency_probe() <> "#{module} via #{via} (#{why})"

  defp popular_definers(module) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT d.package, i.app FROM catalog_module_definers d
        JOIN catalog_packages p ON p.name = d.package
        LEFT JOIN catalog_module_index_packages i ON i.package = d.package
        WHERE d.module = $1 AND coalesce(p.hex_downloads_recent, 0) >= $2
        ORDER BY d.package
        """,
        [module, @min_recent]
      )

    Enum.map(rows, &List.to_tuple/1)
  end

  @doc """
  A run: reads the latest release of every candidate the index does not
  hold at it, confirms the rest, and marks its generation complete when
  every candidate is confirmed in it. A complete run then re-checks the
  served rows (`recheck/1`, unless `recheck: false`).

  Safe to start by hand on a host short on memory (round 4):

    * `dry_run: true` reads only the registry and writes nothing: it
      returns `%{to_fetch, releases_to_fetch, unchanged, not_in_registry}`;
    * at most `max_concurrency/0` (4) packages are fetched and parsed at
      once (`:concurrency` may lower it, never raise it), each with its
      tarball in memory only while it is read (at most 16 MiB), and killed
      after 2 minutes; a tarball over 1 MiB compressed is parsed while no
      other one over it is, so a run stays well under 1 GB (aws parses at
      about 230 MB);
    * each package is stored in a transaction of its own as soon as it is
      read, most downloaded first, so a run that is stopped keeps what it
      stored and the next run fetches only the rest (and confirms the rest
      without a fetch).

  Each candidate's latest release is the Hex registry's
  (`Portal.HexRegistry.snapshot/1`, read once at the run's start), never
  `catalog_packages.hex_latest_version`; a registry that cannot be read is a
  failed run that changes nothing. The dry run reads the registry too.

  Options: `:registry` (`fn -> {:ok, %{name => {last, stable}}} | {:error,
  why} end`), `:tarball` and `:outer_checksum` (`fn name, version -> {:ok,
  value} | {:error, why} end`, default `Portal.HexDeps`), `:read` (default
  `Compatibility.HexModules.read/2`), `:big_parse_bytes`, `:limit`,
  `:concurrency`, `:dry_run`, `:recheck`, and `:incremental` (S10 round 4:
  only the changed candidates, under the latest generation, never making
  the index incomplete; see `queue_incremental/1`).
  """
  @spec refresh(keyword()) :: %{atom() => term()}
  def refresh(opts \\ []) do
    registry = Keyword.get(opts, :registry, &registry/0)

    case registry.() do
      {:ok, latest} ->
        if Keyword.get(opts, :incremental, false),
          do: incremental(latest, opts),
          else: full(latest, opts)

      {:error, why} ->
        Logger.warning(
          "module index: the Hex registry could not be read: #{inspect(why, limit: 5)}"
        )

        %{complete: false, error: why}
    end
  end

  defp full(latest, opts) do
    rows = candidates(Keyword.get(opts, :limit, 100_000), latest)
    {listed, unlisted} = Enum.split_with(rows, &listed?/1)
    {todo, unchanged} = Enum.split_with(listed, &(not indexed?(&1)))

    if Keyword.get(opts, :dry_run, false) do
      %{
        to_fetch: length(todo),
        releases_to_fetch: todo |> Enum.map(&length(releases(&1))) |> Enum.sum(),
        unchanged: length(unchanged),
        not_in_registry: length(unlisted)
      }
    else
      {:ok, generation} = start_run(length(listed))
      :ok = store_candidates(rows, generation)
      # Changed packages first: the index is incomplete only until they are read.
      result = run(generation, todo ++ unchanged, opts)
      finish(generation, listed, result, opts)
    end
  end

  @incremental_limit 2_000

  @doc false
  # Reads only changed candidates, under the latest generation and with no run row.
  # Each candidate row moves with its index row (`store/5`), so it never makes the
  # index incomplete; a failed fetch leaves the package at its old release.
  defp incremental(latest, opts) do
    case latest_run() do
      nil ->
        %{incremental: true, skipped: :no_run}

      %{generation: generation} ->
        todo =
          100_000
          |> candidates(latest)
          |> Enum.filter(&listed?/1)
          |> Enum.reject(&indexed?/1)
          |> Enum.take(Keyword.get(opts, :limit, @incremental_limit))

        if Keyword.get(opts, :dry_run, false),
          do: %{incremental: true, to_fetch: length(todo)},
          else: incremental_run(generation, todo, opts)
    end
  end

  defp incremental_run(generation, todo, opts) do
    result = run(generation, todo, opts)
    complete = complete?()

    withheld =
      if complete and result.indexed > 0 and Keyword.get(opts, :recheck, true),
        do: recheck(generation: generation).withheld

    requeued = if complete, do: requeue_not_complete(), else: 0

    Map.merge(result, %{
      incremental: true,
      generation: generation,
      complete: complete,
      withheld: withheld,
      requeued: requeued
    })
  end

  @doc """
  S10 round 4: queues the incremental run (`refresh(incremental: true)`)
  when the registry `entries` (`Portal.HexRegistry.snapshot/1`'s, as
  `Portal.Workers.UpdateCheck` reads them hourly) list a release of a
  candidate that the index does not hold, or a candidate it never read.
  Only once a run has built the index; at most one such job waits. Returns
  how many candidates changed. Never raises.
  """
  @spec queue_incremental([map()]) :: non_neg_integer()
  def queue_incremental(entries) when is_list(entries) do
    if latest_run() == nil do
      0
    else
      latest =
        Map.new(entries, fn entry ->
          {entry.name, {entry.latest_version, latest_stable(Map.get(entry, :versions) || [])}}
        end)

      changed =
        100_000
        |> candidates(latest)
        |> Enum.count(&(listed?(&1) and not indexed?(&1)))

      if changed > 0,
        do: Oban.insert(Portal.Workers.ModuleIndexRefresh.new(%{"incremental" => true}))

      changed
    end
  rescue
    e ->
      Logger.warning("module index: no incremental run queued: #{Exception.message(e)}")
      0
  end

  def queue_incremental(_entries), do: 0

  # Both last and latest stable: Mix resolves the stable one when the last is a
  # prerelease.
  defp registry do
    case Portal.HexRegistry.snapshot(all_versions: true) do
      {:ok, entries} ->
        {:ok, Map.new(entries, &{&1.name, {&1.latest_version, latest_stable(&1.versions)}})}

      {:error, _} = error ->
        error
    end
  end

  @doc false
  @spec latest_stable([String.t()]) :: String.t() | nil
  def latest_stable(versions) when is_list(versions) do
    versions
    |> Enum.filter(&match?({:ok, %Version{pre: []}}, Version.parse(&1)))
    |> Enum.max_by(&Version.parse!/1, Version, fn -> nil end)
  end

  def latest_stable(_versions), do: nil

  # A candidate row: `[name, last, stable, indexed last, indexed stable]`.
  defp listed?([_name, last, _stable, _il, _is]), do: last != nil
  defp indexed?([_name, last, stable, il, is]), do: last == il and stable == is

  defp releases([_name, last, stable, _il, _is]),
    do: Enum.uniq(Enum.reject([last, stable], &is_nil/1))

  # A NULL version means the registry does not list the package.
  defp store_candidates(rows, generation) do
    rows
    |> Enum.chunk_every(1_000)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        "catalog_module_index_candidates",
        Enum.map(chunk, fn [name, last, stable, _, _] ->
          %{package: name, version: last, stable: stable, generation: generation}
        end),
        on_conflict: {:replace, [:version, :stable, :generation]},
        conflict_target: [:package]
      )
    end)
  end

  @doc "Starts a run of `candidates` packages: its generation, which makes the index incomplete until it finishes complete."
  @spec start_run(non_neg_integer()) :: {:ok, pos_integer()}
  def start_run(candidates) do
    %{rows: [[generation]]} =
      Repo.query!(
        "INSERT INTO catalog_module_index_runs (started_at, candidates) VALUES (now(), $1) RETURNING generation",
        [candidates]
      )

    {:ok, generation}
  end

  defp run(generation, rows, opts) do
    # Not cached: each entry is read once, and the decoded entries would hold
    # about 90 MB in `Portal.HexDeps`'s table for an hour.
    tarball =
      Keyword.get(
        opts,
        :tarball,
        &Portal.HexDeps.tarball(&1, &2, max_bytes: @max_tarball_bytes, cache: false)
      )

    checksum =
      Keyword.get(opts, :outer_checksum, &Portal.HexDeps.outer_checksum(&1, &2, cache: false))

    concurrency =
      opts |> Keyword.get(:concurrency, @max_concurrency) |> min(@max_concurrency) |> max(1)

    reader = %{
      tarball: tarball,
      checksum: checksum,
      read: Keyword.get(opts, :read, &Compatibility.HexModules.read/2),
      big: Keyword.get(opts, :big_parse_bytes, @big_parse_bytes)
    }

    rows
    |> Task.async_stream(
      fn [name, last, stable, _il, _is] = row ->
        cond do
          superseded?(generation) -> :superseded
          indexed?(row) -> confirm(name, last, stable, generation)
          true -> index_release(name, {last, stable}, releases(row), generation, reader)
        end
      end,
      max_concurrency: concurrency,
      timeout: @package_timeout_ms,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Enum.reduce(%{indexed: 0, unchanged: 0, failed: 0, superseded: 0}, fn
      {:ok, :indexed}, acc -> Map.update!(acc, :indexed, &(&1 + 1))
      {:ok, :unchanged}, acc -> Map.update!(acc, :unchanged, &(&1 + 1))
      {:ok, :superseded}, acc -> Map.update!(acc, :superseded, &(&1 + 1))
      _other, acc -> Map.update!(acc, :failed, &(&1 + 1))
    end)
  end

  defp finish(generation, rows, result, opts) do
    names = Enum.map(rows, &hd/1)

    %{rows: [[confirmed]]} =
      Repo.query!(
        """
        SELECT count(*) FROM catalog_module_index_packages i
        JOIN catalog_module_index_candidates c ON c.package = i.package
        WHERE i.package = ANY($1) AND i.generation = $2 AND i.version = c.version
          AND i.stable IS NOT DISTINCT FROM c.stable
        """,
        [names, generation]
      )

    complete =
      result.failed == 0 and result.superseded == 0 and confirmed == length(rows) and
        not superseded?(generation)

    Repo.query!(
      """
      UPDATE catalog_module_index_runs
      SET finished_at = now(), indexed = $2, unchanged = $3, failed = $4, complete = $5
      WHERE generation = $1
      """,
      [generation, result.indexed, result.unchanged, result.failed + result.superseded, complete]
    )

    withheld =
      if complete and Keyword.get(opts, :recheck, true),
        do: recheck(generation: generation).withheld,
        else: nil

    requeued = if complete, do: requeue_not_complete(), else: 0

    Map.merge(result, %{
      generation: generation,
      complete: complete,
      withheld: withheld,
      requeued: requeued
    })
  end

  defp superseded?(generation) do
    %{rows: [[latest]]} =
      Repo.query!("SELECT max(generation) FROM catalog_module_index_runs", [])

    latest != generation
  end

  # Versions come from the registry, never `hex_latest_version` (a nomination column).
  defp candidates(limit, latest) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT p.name, i.version, i.stable
        FROM catalog_packages p
        LEFT JOIN catalog_module_index_packages i ON i.package = p.name
        ORDER BY coalesce(p.hex_downloads_recent, 0) DESC, p.name
        LIMIT $1
        """,
        [limit]
      )

    for [name, il, is] <- rows do
      {last, stable} = Map.get(latest, name, {nil, nil})
      [name, last, stable, il, is]
    end
  end

  defp confirm(name, version, stable, generation) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        insert_definers(name, manifest_modules(name))

        Repo.query!(
          """
          UPDATE catalog_module_index_packages SET generation = $3
          WHERE package = $1 AND version = $2 AND stable IS NOT DISTINCT FROM $4
          """,
          [name, version, generation, stable]
        )

        :ok
      end)

    :unchanged
  end

  # Any release that cannot be read leaves the package as it was.
  defp index_release(name, {last, stable}, releases, generation, reader) do
    read =
      Enum.reduce_while(releases, {:ok, [], nil}, fn version, {:ok, acc, app} ->
        case read_release(name, version, reader) do
          {:ok, %{modules: modules, app: found}} -> {:cont, {:ok, modules ++ acc, app || found}}
          why -> {:halt, {version, why}}
        end
      end)

    case read do
      {:ok, modules, app} ->
        store(name, {last, stable}, generation, app, Enum.uniq(modules ++ manifest_modules(name)))

      {version, why} ->
        Logger.warning("module index: #{name} #{version} not indexed: #{inspect(why, limit: 5)}")
        :failed
    end
  rescue
    e ->
      Logger.warning("module index: #{name} not indexed: #{Exception.message(e)}")
      :failed
  end

  # Large tarballs parse one at a time: aws parses at about 230 MB, so four at
  # once could near 1 GB on the web host.
  defp read_release(name, version, reader) do
    with {:ok, bytes} <- reader.tarball.(name, version),
         {:ok, sum} <- reader.checksum.(name, version),
         true <- :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower) == sum do
      parse = fn -> reader.read.(bytes, max_tarball: @max_tarball_bytes) end

      if byte_size(bytes) > reader.big,
        do: :global.trans({{__MODULE__, :big_parse}, self()}, parse, [node()]),
        else: parse.()
    end
  end

  # Our passing builds' modules, any version and config_variant: these catch
  # modules a macro defines, which a source scan misses.
  defp manifest_modules(name) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT m FROM (
          SELECT regexp_replace(e->>'path', '^.*/|\\.beam$', '', 'g') AS m
          FROM catalog_toolchain_builds t
          JOIN catalog_packages p ON p.id = t.package_id
          CROSS JOIN LATERAL jsonb_array_elements(
            CASE WHEN jsonb_typeof(t.file_manifest->'ebin') = 'array' THEN t.file_manifest->'ebin'
                 ELSE '[]'::jsonb END) e
          WHERE p.name = $1 AND t.status = 'pass' AND e->>'path' LIKE '%.beam'
          UNION
          SELECT regexp_replace(e->>'path', '^.*/|\\.beam$', '', 'g')
          FROM catalog_pinned_builds b
          JOIN catalog_packages p ON p.id = b.package_id
          CROSS JOIN LATERAL jsonb_array_elements(
            CASE WHEN jsonb_typeof(b.file_manifest->'ebin') = 'array' THEN b.file_manifest->'ebin'
                 ELSE '[]'::jsonb END) e
          WHERE p.name = $1 AND b.status = 'pass' AND e->>'path' LIKE '%.beam'
          UNION
          SELECT unnest(t.defined_modules) FROM catalog_toolchain_builds t
          JOIN catalog_packages p ON p.id = t.package_id
          WHERE p.name = $1 AND t.status = 'pass'
          UNION
          SELECT unnest(b.defined_modules) FROM catalog_pinned_builds b
          JOIN catalog_packages p ON p.id = b.package_id
          WHERE p.name = $1 AND b.status = 'pass'
        ) found
        """,
        [name]
      )

    for [m] <- rows, is_binary(m), m != "", do: m
  end

  defp store(name, {version, stable}, generation, app, modules) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.query!("DELETE FROM catalog_module_definers WHERE package = $1", [name])
        insert_definers(name, modules)

        Repo.query!(
          """
          INSERT INTO catalog_module_index_packages
            (package, version, stable, modules, refreshed_at, generation, app)
          VALUES ($1, $2, $6, $3, now(), $4, $5)
          ON CONFLICT (package) DO UPDATE
          SET version = EXCLUDED.version, stable = EXCLUDED.stable, modules = EXCLUDED.modules,
              refreshed_at = now(), generation = EXCLUDED.generation, app = EXCLUDED.app
          """,
          [name, version, length(modules), generation, app, stable]
        )

        # The candidate moves with its index row, so an incremental run never
        # makes the index incomplete.
        Repo.query!(
          """
          INSERT INTO catalog_module_index_candidates (package, version, stable, generation)
          VALUES ($1, $2, $3, $4)
          ON CONFLICT (package) DO UPDATE
          SET version = EXCLUDED.version, stable = EXCLUDED.stable, generation = EXCLUDED.generation
          """,
          [name, version, stable, generation]
        )

        :ok
      end)

    :indexed
  end

  defp insert_definers(name, modules) do
    modules
    |> Enum.chunk_every(5_000)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        "catalog_module_definers",
        Enum.map(chunk, &%{module: &1, package: name}),
        on_conflict: :nothing
      )
    end)
  end

  # --- builds refused while the index was not complete ---------------------------

  @not_complete "(module index not complete)"

  @doc """
  Queues again, once, every row that ingest refused only because the index
  was not complete (its reason ends in `#{@not_complete}`; round 6, R5-5),
  so such a refusal is no final verdict: `refresh/1` calls it after each
  complete run, the incremental one too. Each kind a module probe input or
  a declared-absent record reaches at ingest (S10 round 4):

    * a toolchain build at the current builder version: its job again;
    * a pinned build (host or firmware target) at the current builder
      version, neither revoked nor withdrawn: its job again, from the row's
      own pins;
    * a host-native build (a `fail` row with that reason): its job again;
    * a held `pure_elixir` result (stored with its files, withdrawn with
      that reason): judged again here, from the record and inputs the row
      keeps, and published when it passes, with its inputs settled; one
      that now collides keeps the hold with the real reason.

  A job is unique while it waits, so a later run does not queue it twice;
  its rebuild is judged by the complete index. Returns how many it queued
  or published.
  """
  @spec requeue_not_complete() :: non_neg_integer()
  def requeue_not_complete do
    requeue_toolchain() + requeue_pinned() + requeue_host_native() + rejudge_pure_elixir()
  end

  defp requeue_toolchain do
    bv = Portal.Toolchains.builder_version()
    images = Map.new(Portal.Toolchains.images(), &{&1.toolchain, &1.image})

    %{rows: rows} =
      Repo.query!(
        """
        SELECT p.name, t.version, t.toolchain, t.variant::text, t.config_variant
        FROM catalog_toolchain_builds t JOIN catalog_packages p ON p.id = t.package_id
        WHERE t.builder_version = $1 AND t.status = 'skipped' AND t.revoked_at IS NULL
          AND t.reason LIKE $2
        """,
        [bv, "%" <> @not_complete]
      )

    queue_for = Portal.Toolchains.MemoryRouting.router(rows |> Enum.map(&hd/1) |> Enum.uniq())

    Enum.count(rows, fn [name, version, toolchain, variant, config_variant] ->
      with image when is_binary(image) <- Map.get(images, toolchain),
           {:ok, %Oban.Job{conflict?: false}} <-
             %{
               package: name,
               version: version,
               toolchain: toolchain,
               image: image,
               builder_version: bv,
               variant: variant,
               config_variant: config_variant,
               reason: "module_index_complete"
             }
             |> Portal.Workers.ToolchainBuild.new(priority: 3, queue: queue_for.(name))
             |> Oban.insert() do
        true
      else
        _ -> false
      end
    end)
  end

  defp requeue_pinned do
    bv = Portal.Toolchains.builder_version()
    images = Map.new(Portal.Toolchains.images(), &{&1.toolchain, &1.image})

    %{rows: rows} =
      Repo.query!(
        """
        SELECT p.name, b.version, b.toolchain, b.target, b.system_version, b.pin_hash, b.pins
        FROM catalog_pinned_builds b JOIN catalog_packages p ON p.id = b.package_id
        WHERE b.builder_version = $1 AND b.status = 'skipped' AND b.revoked_at IS NULL
          AND b.unpublished_at IS NULL AND b.reason LIKE $2
        """,
        [bv, "%" <> @not_complete]
      )

    queue_for = Portal.Toolchains.MemoryRouting.router(rows |> Enum.map(&hd/1) |> Enum.uniq())

    Enum.count(rows, fn [name, version, toolchain, target, system_version, hash, pins] ->
      args =
        %{
          "package" => name,
          "version" => version,
          "toolchain" => toolchain,
          "builder_version" => bv,
          "target" => target,
          "pin_hash" => hash,
          "pins" => pins,
          "reason" => "module_index_complete"
        }
        |> pinned_path(target, system_version, Map.get(images, toolchain))

      with %{} <- args,
           {:ok, %Oban.Job{conflict?: false}} <-
             args
             |> Portal.Workers.PinnedBuild.new(priority: 3, queue: queue_for.(name))
             |> Oban.insert() do
        true
      else
        _ -> false
      end
    end)
  end

  # A host-native build refused for an incomplete index is a `fail` row with that reason.
  defp requeue_host_native do
    bv = Portal.HostNative.builder_version()

    %{rows: rows} =
      Repo.query!(
        """
        SELECT p.name, h.version, h.toolchain, h.triple
        FROM catalog_host_native_builds h JOIN catalog_packages p ON p.id = h.package_id
        WHERE h.builder_version = $1 AND h.status = 'fail' AND h.revoked_at IS NULL
          AND h.reason LIKE $2
        """,
        [bv, "%" <> @not_complete]
      )

    Enum.count(rows, fn [name, version, toolchain, triple] ->
      with {:ok, queue} <- Portal.HostNative.queue(triple),
           {:ok, %Oban.Job{conflict?: false}} <-
             %{
               "package" => name,
               "version" => version,
               "toolchain" => toolchain,
               "triple" => triple,
               "builder_version" => bv
             }
             |> Portal.Workers.HostNativeBuild.new(queue: queue)
             |> Oban.insert() do
        true
      else
        _ -> false
      end
    end)
  end

  # A toolchain with no image here queues nothing.
  defp pinned_path(args, "pure_elixir", _system_version, image) when is_binary(image),
    do: Map.put(args, "image", image)

  defp pinned_path(args, "nerves_system_" <> _, system_version, _image)
       when is_binary(system_version) and system_version != "",
       do: Map.put(args, "system_version", system_version)

  defp pinned_path(_args, _target, _system_version, _image), do: nil

  defp rejudge_pure_elixir do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT s.id, s.declared_absent, coalesce(s.deps_lock, r.deps_lock), s.compile_inputs
        FROM catalog_system_results s JOIN catalog_runs r ON r.id = s.run_id
        WHERE s.system_pkg = 'pure_elixir' AND s.status = 'pass'
          AND s.unpublished_at IS NOT NULL AND s.unpublished_reason LIKE $1
        """,
        ["%" <> @not_complete]
      )

    Enum.count(rows, fn [id, records, lock, inputs] ->
      {:ok, settled} = settle_inputs(inputs)
      verdict = {refusal(records, lock_keys(lock), settled), settled}

      case verdict do
        {nil, settled} ->
          Repo.query!(
            """
            UPDATE catalog_system_results
            SET unpublished_at = NULL, unpublished_reason = NULL, compile_inputs = $2, updated_at = now()
            WHERE id = $1 AND unpublished_reason LIKE $3
            """,
            [id, settled, "%" <> @not_complete]
          )

          true

        {why, _inputs} ->
          Repo.query!(
            """
            UPDATE catalog_system_results SET unpublished_reason = $2, updated_at = now()
            WHERE id = $1 AND unpublished_reason LIKE $3
            """,
            [id, why, "%" <> @not_complete]
          )

          false
      end
    end)
  end

  # --- recheck -------------------------------------------------------------------

  # `{kind, table, select of served rows with a record, revoked-at column, reason column}`.
  @record_where "jsonb_typeof(RECORDS) = 'array' AND jsonb_array_length(RECORDS) > 0"
  @recheck_kinds [
    {"toolchain_build", "catalog_toolchain_builds",
     "SELECT t.id, t.compile_observations->'declared_absent', t.deps_lock, t.compile_inputs " <>
       "FROM catalog_toolchain_builds t " <>
       "WHERE t.revoked_at IS NULL AND t.status = 'pass' AND (" <>
       (@record_where
        |> String.replace("RECORDS", "t.compile_observations->'declared_absent'")
        |> String.replace("INPUTS", "t.compile_inputs")) <> ")", "revoked_at", "revoked_reason"},
    {"pinned_build", "catalog_pinned_builds",
     "SELECT t.id, t.compile_observations->'declared_absent', t.deps_lock, t.compile_inputs " <>
       "FROM catalog_pinned_builds t " <>
       "WHERE t.revoked_at IS NULL AND t.status = 'pass' AND (" <>
       (@record_where
        |> String.replace("RECORDS", "t.compile_observations->'declared_absent'")
        |> String.replace("INPUTS", "t.compile_inputs")) <> ")", "revoked_at", "revoked_reason"},
    {"host_native_build", "catalog_host_native_builds",
     "SELECT t.id, t.compile_observations->'declared_absent', t.deps_lock, t.compile_inputs " <>
       "FROM catalog_host_native_builds t " <>
       "WHERE t.revoked_at IS NULL AND t.status = 'pass' AND (" <>
       (@record_where
        |> String.replace("RECORDS", "t.compile_observations->'declared_absent'")
        |> String.replace("INPUTS", "t.compile_inputs")) <> ")", "revoked_at", nil},
    {"system_result", "catalog_system_results",
     "SELECT t.id, t.declared_absent, coalesce(t.deps_lock, r.deps_lock), t.compile_inputs " <>
       "FROM catalog_system_results t " <>
       "JOIN catalog_runs r ON r.id = t.run_id " <>
       "WHERE t.unpublished_at IS NULL AND t.status = 'pass' AND t.system_pkg = 'pure_elixir' AND (" <>
       (@record_where
        |> String.replace("RECORDS", "t.declared_absent")
        |> String.replace("INPUTS", "t.compile_inputs")) <> ")", "unpublished_at",
     "unpublished_reason"}
  ]

  # Probe-revoked toolchain builds with records. $1 the reason, $2 the cutover.
  @probe_revoked_with_records "SELECT t.id, t.compile_observations->'declared_absent', t.deps_lock, t.compile_inputs " <>
                                "FROM catalog_toolchain_builds t " <>
                                "WHERE t.revoked_reason = $1 AND t.revoked_at <= $2 AND t.status = 'pass' AND (" <>
                                String.replace(
                                  @record_where,
                                  "RECORDS",
                                  "t.compile_observations->'declared_absent'"
                                ) <> ")"

  @doc """
  Re-checks every served toolchain, pinned and host-native build, and
  every served `pure_elixir` result, whose judge recorded declared-absent
  probes against the index as it is now,
  and withholds (revokes) each one that now collides, tagged with the
  generation (`withheld_reason/1`) and listed in
  `catalog_module_index_withheld` for `undo_recheck/1`. Only on a complete
  index. `dry_run: true` counts without writing. Returns `%{withheld,
  restamped, checked, by_kind}`.

  A toolchain build revoked with `ToolchainBuild.probe_revocation/0` at or
  before its cutover is one a passing rebuild that records probe inputs
  un-revokes (`Portal.Catalog.Ingestion`), which proves the probe cause
  gone, not a collision. So such a build that now collides is restamped:
  its reason becomes the generation's and its `revoked_at` stays the probe
  revocation's. It is counted under `restamped`, apart from `withheld`, and
  not listed for `undo_recheck/1`, which never puts a restamp back.
  """
  @spec recheck(keyword()) :: %{atom() => term()}
  def recheck(opts \\ []) do
    generation = Keyword.get_lazy(opts, :generation, fn -> latest_run()[:generation] end)
    dry_run = Keyword.get(opts, :dry_run, false)

    if complete?() do
      found =
        for {kind, _table, select, _at, _reason} <- @recheck_kinds,
            [id, items, lock, inputs] <- served_with_records(select),
            refusal = refusal(items, lock_keys(lock), inputs),
            refusal != nil,
            do: {kind, Ecto.UUID.load!(id), refusal}

      restamps =
        for [id, items, lock, inputs] <- probe_revoked_with_records(),
            refusal(items, lock_keys(lock), inputs) != nil,
            do: id

      checked = count_with_records()

      # A dry run writes nothing, not even the run's count.
      unless dry_run do
        withhold(found, generation)
        restamp(restamps, generation)

        Repo.query!("UPDATE catalog_module_index_runs SET withheld = $2 WHERE generation = $1", [
          generation,
          length(found)
        ])
      end

      %{
        withheld: length(found),
        restamped: length(restamps),
        checked: checked,
        by_kind: Enum.frequencies_by(found, &elem(&1, 0))
      }
    else
      %{withheld: 0, restamped: 0, checked: 0, by_kind: %{}, skipped: :not_complete}
    end
  end

  @doc "The revocation reason a recheck of `generation` writes."
  @spec withheld_reason(pos_integer()) :: String.t()
  def withheld_reason(generation),
    do: "declared-absent probe collides (module index generation #{generation})"

  # The table and column names come from @recheck_kinds, never from input.
  # sobelow_skip ["SQL.Query"]
  defp served_with_records(select) do
    %{rows: rows} = Repo.query!(select, [], timeout: 600_000)
    rows
  end

  defp probe_revoked_with_records do
    %{rows: rows} =
      Repo.query!(
        @probe_revoked_with_records,
        [ToolchainBuild.probe_revocation(), probe_cutover()],
        timeout: 600_000
      )

    rows
  end

  defp probe_cutover, do: DateTime.to_naive(ToolchainBuild.probe_revocation_cutover())

  # Keeps `revoked_at`, so no undo matches it. A row a rebuild un-revoked since the
  # read is not taken: ingest already judged the rebuild's own records.
  defp restamp([], _generation), do: :ok

  defp restamp(ids, generation) do
    %{num_rows: n} =
      Repo.query!(
        """
        UPDATE catalog_toolchain_builds
        SET revoked_reason = $2, updated_at = now() AT TIME ZONE 'utc'
        WHERE id = ANY($1) AND revoked_reason = $3 AND revoked_at <= $4
        """,
        [ids, withheld_reason(generation), ToolchainBuild.probe_revocation(), probe_cutover()]
      )

    Logger.warning(
      "module index: recheck of generation #{generation} restamped #{n} probe-revoked rows"
    )
  end

  defp count_with_records do
    Enum.sum(
      for {_kind, _table, select, _at, _reason} <- @recheck_kinds,
          do: length(served_with_records(select))
    )
  end

  defp lock_keys(%{} = lock), do: Map.keys(lock)
  defp lock_keys(_lock), do: []

  defp withhold(found, generation) do
    reason = withheld_reason(generation)

    {:ok, :ok} =
      Repo.transaction(fn ->
        Enum.each(found, &withhold_row(&1, generation, reason))
        :ok
      end)

    if found != [],
      do:
        Logger.warning(
          "module index: recheck of generation #{generation} withheld #{length(found)} rows"
        )
  end

  # Revoked-at and withheld_at share one instant, and the entry is written only
  # when the UPDATE took the row, so the undo matches its own withholding exactly.
  # The table and column names come from @recheck_kinds, never from input.
  # sobelow_skip ["SQL.Query"]
  defp withhold_row({kind, id, refusal}, generation, reason) do
    {^kind, table, _select, at, reason_col} = List.keyfind(@recheck_kinds, kind, 0)
    set = if reason_col, do: "#{at} = $3, #{reason_col} = $2", else: "#{at} = $3, id = id"
    now = DateTime.utc_now()

    %{num_rows: taken} =
      Repo.query!(
        "UPDATE #{table} SET #{set}, updated_at = $3 WHERE id = $1 AND #{at} IS NULL AND $2::text IS NOT NULL",
        [Ecto.UUID.dump!(id), reason, now]
      )

    if taken == 1 do
      Repo.query!(
        """
        INSERT INTO catalog_module_index_withheld (generation, kind, row_id, withheld_at, reason)
        VALUES ($1, $2, $3, $4, $5) ON CONFLICT DO NOTHING
        """,
        [generation, kind, Ecto.UUID.dump!(id), now, refusal]
      )
    end
  end

  @doc """
  Undoes a recheck's withholding: the rows `catalog_module_index_withheld`
  lists for `generation` that are still revoked by it are served again.
  Returns how many per kind.
  """
  @spec undo_recheck(pos_integer()) :: %{String.t() => non_neg_integer()}
  def undo_recheck(generation) do
    reason = withheld_reason(generation)

    {:ok, counts} =
      Repo.transaction(fn ->
        Map.new(@recheck_kinds, &undo_kind(&1, generation, reason))
      end)

    counts
  end

  # Matches the exact revocation instant too: host-native rows have no reason column.
  # The table and column names come from @recheck_kinds, never from input.
  # sobelow_skip ["SQL.Query"]
  defp undo_kind({kind, table, _select, at, reason_col}, generation, reason) do
    match = if reason_col, do: "AND t.#{reason_col} = $2", else: "AND $2::text IS NOT NULL"
    clear = if reason_col, do: "#{at} = NULL, #{reason_col} = NULL", else: "#{at} = NULL"

    %{num_rows: n} =
      Repo.query!(
        """
        UPDATE #{table} t SET #{clear}, updated_at = now()
        FROM catalog_module_index_withheld w
        WHERE w.generation = $1 AND w.kind = $3 AND w.row_id = t.id
          AND t.#{at} = w.withheld_at #{match}
        """,
        [generation, reason, kind]
      )

    {kind, n}
  end
end
