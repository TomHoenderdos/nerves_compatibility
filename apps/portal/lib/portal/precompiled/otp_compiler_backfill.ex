defmodule Portal.Precompiled.OtpCompilerBackfill do
  @moduledoc """
  Fills `otp_compiler` on rows made before it was recorded (review H2), from
  the image that built them: an image is content-addressed, so the OTP
  release under its digest is a fact of it, read once per digest.

  The client misses a build that does not say which release compiled it for
  every user of a major with a compiler floor (`Portal.Precompiled.OtpFloors`),
  so without this every build made before the fix stops serving anyone on
  27, 28 or 29 the moment the client ships its floor.

  The mapping, digest to full OTP release, comes from these sources:

    * `from_runs/0`: the digests whose runs, toolchain, pinned or host-native
      builds already recorded their release (`toolchain.otp_full`,
      `otp_compiler`, a host-native build's `otp_full`, its own VM's);
    * the operator: `ops/otp-compiler-digests.sh` reads the release of each
      digest `unresolved/0` lists that a build host still has, and prints
      the mapping as JSON;
    * an image-history table: per digest an image of the published worker
      or toolchain repositories, the base it is built on (its layers are a
      prefix of the image's), and that base's own `OTP_VERSION`. Each entry
      may carry its evidence beside the release
      (`%{"release" => ..., "evidence" => ...}`); only the release is read.

  No source overrides another: a digest two sources name with two releases
  is left out (`merge/1`), so it stays unknown rather than take the last
  file's word.

  `apply/1` writes a release only into a row of its digest that has none of
  its own run (`otp_compiler_run_id` is not its `run_id`), whose OTP major
  is the release's, and stamps it with the row's own run; so it is
  idempotent, never overwrites what a build recorded, and a row whose digest
  no host can read any more stays unknown. It fills every row of the digest,
  of every `variant` and `config_variant` alike (one image compiled them
  all, and the release is the image's), in toolchain builds, their
  earlier builds (each by its own digest), pinned builds and runs' `toolchain`
  map (a run's results read it from there). Each write changes the row, so
  the next batch renders the package again.

  Run over rpc on the web host, dry run first:

      Portal.Precompiled.OtpCompilerBackfill.run(["/path/digests.json", "/path/history.json"])
      Portal.Precompiled.OtpCompilerBackfill.run([...], apply: true, rollback: "/path/rollback.json")
      Portal.Precompiled.OtpCompilerBackfill.rollback("/path/rollback.json")   # to undo it

  or `mix portal.otp_compiler_backfill FILE [--apply]` in development.
  """

  alias Portal.Repo

  @digest ~r/\Asha256:[0-9a-f]{64}\z/
  @zero "sha256:" <> String.duplicate("0", 64)
  @release ~r/\A\d{1,4}(\.\d{1,6}){1,5}\z/
  @batch 500
  # Every statement's own limit: well above the slowest batch, and above
  # the default 15 s that a full scan of `earlier_builds` can pass.
  @query_timeout :timer.minutes(5)

  @type mapping :: %{String.t() => String.t()}
  @type counts :: %{
          toolchain_builds: non_neg_integer(),
          earlier_builds: non_neg_integer(),
          pinned_builds: non_neg_integer(),
          runs: non_neg_integer()
        }

  @doc """
  Checks a mapping: digests (`sha256:<64 hex>`) to releases of two to six
  parts, each a release or `%{"release" => release, ...}` with its evidence
  beside it. Returns the digests to their releases.
  """
  @spec mapping(term()) :: {:ok, mapping()} | {:error, String.t()}
  def mapping(map) when is_map(map) do
    releases = Map.new(map, fn {d, v} -> {d, release_of(v)} end)

    case Enum.reject(releases, fn {d, v} -> digest?(d) and release?(v) end) do
      [] ->
        {:ok, releases}

      [{d, _} | _] ->
        {:error, "not a digest and an OTP release: #{inspect(d)} => #{inspect(map[d])}"}
    end
  end

  def mapping(other), do: {:error, "not a map: #{inspect(other)}"}

  defp release_of(%{"release" => release}), do: release
  defp release_of(release), do: release

  @doc """
  Merges mappings: every digest one names, and none two name with two
  releases (`{:ok, mapping, conflicts}`, the conflicting digests sorted).
  """
  @spec merge([mapping()]) :: {:ok, mapping(), [String.t()]}
  def merge(mappings) do
    by_digest =
      Enum.reduce(mappings, %{}, fn m, acc ->
        Enum.reduce(m, acc, fn {d, v}, acc ->
          Map.update(acc, d, MapSet.new([v]), &MapSet.put(&1, v))
        end)
      end)

    {single, conflicts} = Enum.split_with(by_digest, fn {_d, vs} -> MapSet.size(vs) == 1 end)

    {:ok, Map.new(single, fn {d, vs} -> {d, vs |> MapSet.to_list() |> hd()} end),
     conflicts |> Enum.map(&elem(&1, 0)) |> Enum.sort()}
  end

  defp digest?(d), do: is_binary(d) and d != @zero and Regex.match?(@digest, d)
  defp release?(v), do: is_binary(v) and Regex.match?(@release, v)

  @doc """
  The digests whose release a run or a build recorded itself, each with that
  release; a digest recorded with two releases is left out (`recorded/0`
  names those).
  """
  @spec from_runs() :: mapping()
  def from_runs do
    {:ok, mapping, _conflicts} = recorded()
    mapping
  end

  @recorded """
  SELECT image_digest, toolchain->>'otp_full' FROM catalog_runs
  WHERE toolchain ? 'otp_full' AND image_digest IS NOT NULL
  UNION
  SELECT image_digest, otp_compiler FROM catalog_toolchain_builds
  WHERE otp_compiler IS NOT NULL AND otp_compiler_run_id = run_id
    AND image_digest IS NOT NULL
  UNION
  SELECT image_digest, otp_compiler FROM catalog_pinned_builds
  WHERE otp_compiler IS NOT NULL AND otp_compiler_run_id = run_id
    AND image_digest IS NOT NULL
  UNION
  SELECT image_digest, otp_full FROM catalog_host_native_builds
  WHERE otp_full IS NOT NULL AND image_digest IS NOT NULL
    AND status IN ('pass', 'skipped')
  """

  @doc """
  The releases builds recorded themselves, by image digest, as
  `{:ok, mapping, conflicts}`: `conflicts` are the digests recorded with
  two releases, left out of `mapping`.

  A host-native row counts only as a pass or a skip: only
  `Portal.HostNative.Ingest` writes those, with every field of one run.
  The worker's own row write (`Portal.Workers.HostNativeBuild`, a `fail` or
  an `error`) names the new run and digest but not `otp_full`, so such a row
  can keep the release of the image it replaced.
  """
  @spec recorded() :: {:ok, mapping(), [String.t()]}
  def recorded do
    %{rows: rows} = Repo.query!(@recorded, [], timeout: @query_timeout)

    rows
    |> Enum.filter(fn [d, v] -> digest?(d) and release?(v) end)
    |> Enum.map(fn [d, v] -> %{d => v} end)
    |> merge()
  end

  @doc """
  The digests of rows that still have no release, with how many rows of
  each kind would take one, most rows first.
  """
  @spec unresolved() :: [{String.t(), counts()}]
  def unresolved do
    for {digest, counts} <- counts_by_digest(nil), digest?(digest) do
      {digest, counts}
    end
    |> Enum.sort_by(fn {d, c} -> {-(c |> Map.values() |> Enum.sum()), d} end)
  end

  @doc "How many rows `apply/1` would fill with `mapping`, by kind."
  @spec plan(mapping()) :: counts()
  def plan(mapping) do
    {:ok, mapping} = mapping(mapping)

    mapping
    |> Map.keys()
    |> counts_by_digest()
    |> Enum.reduce(zero(), fn {digest, counts}, acc ->
      major = major(mapping[digest])
      add(acc, Map.new(counts, fn {kind, by_major} -> {kind, Map.get(by_major, major, 0)} end))
    end)
  end

  @doc """
  Fills every row `plan/1` counts; returns what it wrote, by kind. Each
  digest is written in transactions of at most `batch:` rows (default
  #{@batch}, an integer of at least 1), each row locked as it is read, so a
  concurrent ingest is never lost and a stopped run goes on where it
  stopped when run again. `record:`, a function, is called with each
  committed batch (`%{"digest", "release", "kind", "rows"}`), before the
  next one starts.
  """
  @spec apply(mapping(), keyword()) :: {:ok, counts()} | {:error, String.t()}
  def apply(mapping, opts \\ []) do
    with {:ok, written, _touched} <- apply_recording(mapping, opts), do: {:ok, written}
  end

  defp apply_recording(mapping, opts) do
    record = Keyword.get(opts, :record, fn _batch -> :ok end)

    with {:ok, batch} <- batch(opts),
         {:ok, mapping} <- mapping(mapping) do
      touched =
        Map.new(mapping, fn {digest, release} ->
          {digest, apply_digest(digest, release, batch, record)}
        end)

      written = Enum.reduce(touched, zero(), fn {_d, t}, acc -> add(acc, written_counts(t)) end)
      {:ok, written, touched}
    end
  end

  defp batch(opts) do
    case Keyword.get(opts, :batch, @batch) do
      n when is_integer(n) and n >= 1 -> {:ok, n}
      other -> {:error, "batch must be an integer of at least 1, got: #{inspect(other)}"}
    end
  end

  defp written_counts(touched) do
    %{
      toolchain_builds: length(touched["toolchain_builds"]),
      pinned_builds: length(touched["pinned_builds"]),
      runs: length(touched["runs"]),
      earlier_builds: length(touched["earlier_builds"])
    }
  end

  @doc """
  The operator's entry point: the mappings in the JSON files `paths` (one
  path or a list; digest to release, `mapping/1`) and the releases builds
  recorded (`recorded/0`), merged (`merge/1`: a digest two sources disagree
  on, or that builds recorded with two releases, is left out), planned or,
  with `apply: true`, written. Prints the plan, every conflict, every
  digest the recorded releases add beyond the files, the writes and the
  digests still unresolved.

  An applied run needs `rollback:`, a path that does not exist yet. It is
  created before the first write (so a path that cannot be written stops
  the run before any) and gets one JSON line per committed batch, synced to
  disk before the next batch: the rows it changed, which `rollback/1`
  undoes, also after a run that stopped part-way. `batch:` sets the rows
  per transaction (`apply/2`).
  """
  @spec run(Path.t() | [Path.t()], keyword()) :: {:ok, counts()} | {:error, String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def run(paths, opts \\ []) do
    apply? = Keyword.get(opts, :apply, false)
    rollback = Keyword.get(opts, :rollback)

    with :ok <-
           if(apply? and not is_binary(rollback),
             do: {:error, "an applied run needs rollback: PATH"},
             else: :ok
           ),
         {:ok, _batch} <- batch(opts),
         {:ok, files} <- read_all(List.wrap(paths)) do
      {:ok, recorded, recorded_conflicts} = recorded()
      given = Enum.map(files, &elem(&1, 1))
      {:ok, merged, conflicts} = merge([recorded | given])
      conflicts = Enum.sort(Enum.uniq(conflicts ++ recorded_conflicts))
      mapping = Map.drop(merged, conflicts)
      in_files = given |> Enum.flat_map(&Map.keys/1) |> MapSet.new()

      for {path, m} <- files, do: IO.puts("#{path}: #{map_size(m)} digests")

      IO.puts(
        "mapping: #{map_size(mapping)} digests; #{length(conflicts)} left out, two releases"
      )

      for d <- conflicts, do: IO.puts("  conflict #{d}")

      for {d, v} <- Enum.sort(recorded),
          not MapSet.member?(in_files, d),
          Map.has_key?(mapping, d),
          do: IO.puts("  recorded, not in the files: #{d} #{v}")

      result =
        if apply? do
          with_record(rollback, &apply_and_report(mapping, opts, rollback, &1))
        else
          planned = plan(mapping)
          IO.puts("dry run, would write: #{inspect(planned)}")
          {:ok, planned}
        end

      left = unresolved()
      IO.puts("unresolved digests: #{length(left)}")
      for {d, c} <- Enum.take(left, 20), do: IO.puts("  #{d} #{inspect(c)}")
      result
    end
  end

  defp apply_and_report(mapping, opts, rollback, record) do
    {:ok, written, _touched} = apply_recording(mapping, Keyword.put(opts, :record, record))
    IO.puts("written: #{inspect(written)}; rollback record: #{rollback}")
    {:ok, written}
  end

  # Opens the rollback record, a new file (`:exclusive`), and hands `fun` a
  # writer that appends one batch as a JSON line and syncs it to disk.
  defp with_record(path, fun) do
    case :file.open(path, [:write, :exclusive, :raw, :binary]) do
      {:ok, fd} ->
        try do
          fun.(fn batch ->
            :ok = :file.write(fd, [JSON.encode!(batch), "\n"])
            :ok = :file.sync(fd)
          end)
        after
          :file.close(fd)
        end

      {:error, :eexist} ->
        {:error, "the rollback record #{path} exists; name a new one"}

      {:error, reason} ->
        {:error, "cannot create the rollback record #{path}: #{inspect(reason)}"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_all(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      with {:ok, text} <- File.read(path),
           {:ok, json} <- JSON.decode(text),
           {:ok, m} <- mapping(json) do
        {:cont, {:ok, acc ++ [{path, m}]}}
      else
        {:error, reason} when is_binary(reason) -> {:halt, {:error, "#{path}: #{reason}"}}
        {:error, reason} -> {:halt, {:error, "cannot read #{path}: #{inspect(reason)}"}}
      end
    end)
  end

  # Rows without a release of their own, per digest, kind and OTP major:
  # `[digest, major, n]` rows; `$1`, when not NULL, the digests to count.
  @count_toolchain """
  SELECT image_digest, otp, count(*) FROM catalog_toolchain_builds
  WHERE otp_compiler_run_id IS DISTINCT FROM run_id AND run_id IS NOT NULL
    AND ($1::text[] IS NULL OR image_digest = ANY($1))
  GROUP BY 1, 2
  """
  @count_pinned """
  SELECT image_digest, otp, count(*) FROM catalog_pinned_builds
  WHERE otp_compiler_run_id IS DISTINCT FROM run_id AND run_id IS NOT NULL
    AND ($1::text[] IS NULL OR image_digest = ANY($1))
  GROUP BY 1, 2
  """
  @count_runs """
  SELECT image_digest, toolchain->>'erlang', count(*) FROM catalog_runs
  WHERE NOT (toolchain ? 'otp_full') AND toolchain ? 'erlang'
    AND ($1::text[] IS NULL OR image_digest = ANY($1))
  GROUP BY 1, 2
  """
  @count_earlier """
  SELECT e->>'image_digest', e->>'otp', count(*)
  FROM catalog_toolchain_builds t, unnest(t.earlier_builds) AS e
  WHERE (e->>'otp_compiler_run_id') IS DISTINCT FROM (e->>'run_id')
    AND jsonb_typeof(e->'run_id') = 'string'
    AND ($1::text[] IS NULL OR e->>'image_digest' = ANY($1))
  GROUP BY 1, 2
  """

  # `%{digest => %{kind => %{major => n}}}` for `digests`, or, with nil,
  # every digest's totals as `%{kind => n}`.
  defp counts_by_digest(digests) do
    rows =
      tagged(
        :toolchain_builds,
        Repo.query!(@count_toolchain, [digests], timeout: @query_timeout).rows
      ) ++
        tagged(
          :pinned_builds,
          Repo.query!(@count_pinned, [digests], timeout: @query_timeout).rows
        ) ++
        tagged(:runs, Repo.query!(@count_runs, [digests], timeout: @query_timeout).rows) ++
        tagged(
          :earlier_builds,
          Repo.query!(@count_earlier, [digests], timeout: @query_timeout).rows
        )

    nested =
      Enum.reduce(rows, %{}, fn {d, kind, major, n}, acc ->
        acc
        |> Map.put_new(d, zero_nested())
        |> update_in([d, kind], &Map.update(&1, major, n, fn m -> m + n end))
      end)

    if digests,
      do: nested,
      else:
        Map.new(nested, fn {d, kinds} ->
          {d, Map.new(kinds, fn {k, by} -> {k, by |> Map.values() |> Enum.sum()} end)}
        end)
  end

  defp tagged(kind, rows), do: for([d, major, n] <- rows, do: {d, kind, major, n})

  @fill_toolchain """
  WITH picked AS MATERIALIZED (
    SELECT id FROM catalog_toolchain_builds
    WHERE image_digest = $1 AND otp = $3 AND run_id IS NOT NULL
      AND otp_compiler_run_id IS DISTINCT FROM run_id
    ORDER BY id LIMIT $4 FOR UPDATE)
  UPDATE catalog_toolchain_builds t SET otp_compiler = $2, otp_compiler_run_id = t.run_id
  FROM picked WHERE t.id = picked.id
  RETURNING t.id, t.run_id
  """
  @fill_pinned """
  WITH picked AS MATERIALIZED (
    SELECT id FROM catalog_pinned_builds
    WHERE image_digest = $1 AND otp = $3 AND run_id IS NOT NULL
      AND otp_compiler_run_id IS DISTINCT FROM run_id
    ORDER BY id LIMIT $4 FOR UPDATE)
  UPDATE catalog_pinned_builds t SET otp_compiler = $2, otp_compiler_run_id = t.run_id
  FROM picked WHERE t.id = picked.id
  RETURNING t.id, t.run_id
  """
  @fill_runs """
  WITH picked AS MATERIALIZED (
    SELECT id FROM catalog_runs
    WHERE image_digest = $1 AND toolchain->>'erlang' = $3 AND NOT (toolchain ? 'otp_full')
    ORDER BY id LIMIT $4 FOR UPDATE)
  UPDATE catalog_runs t SET toolchain = jsonb_set(t.toolchain, '{otp_full}', to_jsonb($2::text))
  FROM picked WHERE t.id = picked.id
  RETURNING t.id, t.run_id
  """

  # Every row of `digest` the release fills, by kind, as written (ids, with
  # the run each was stamped with): the rollback record.
  defp apply_digest(digest, release, batch, record) do
    major = major(release)

    committed = fn kind ->
      fn rows ->
        record.(%{"digest" => digest, "release" => release, "kind" => kind, "rows" => rows})
      end
    end

    %{
      "release" => release,
      "toolchain_builds" =>
        batches(
          fn -> fill(:toolchain, digest, release, major, batch) end,
          committed.("toolchain_builds")
        ),
      "pinned_builds" =>
        batches(
          fn -> fill(:pinned, digest, release, major, batch) end,
          committed.("pinned_builds")
        ),
      "runs" => batches(fn -> fill(:runs, digest, release, major, batch) end, committed.("runs")),
      "earlier_builds" =>
        batches(
          fn -> fill_earlier(digest, release, major, batch) end,
          committed.("earlier_builds")
        )
    }
  end

  # Runs `step` (one transaction each) until it writes nothing more, handing
  # each committed batch to `committed` before the next one starts.
  defp batches(step, committed, acc \\ []) do
    case Repo.transaction(step, timeout: @query_timeout) do
      {:ok, []} ->
        acc

      {:ok, written} ->
        :ok = committed.(written)
        batches(step, committed, acc ++ written)
    end
  end

  defp fill(kind, digest, release, major, batch) do
    params = [digest, release, major, batch]

    %{rows: rows} =
      case kind do
        :toolchain -> Repo.query!(@fill_toolchain, params, timeout: @query_timeout)
        :pinned -> Repo.query!(@fill_pinned, params, timeout: @query_timeout)
        :runs -> Repo.query!(@fill_runs, params, timeout: @query_timeout)
      end

    for [id, run] <- rows, do: [Ecto.UUID.load!(id), run]
  end

  # An earlier build the release fills: of the digest and the release's
  # major, with a run id (a JSON string) its stamp is not.
  @earlier_entry """
  e->>'image_digest' = $1 AND e->>'otp' = $3 AND jsonb_typeof(e->'run_id') = 'string'
    AND (e->>'otp_compiler_run_id') IS DISTINCT FROM (e->>'run_id')
  """

  @earlier_rows """
  SELECT id, earlier_builds FROM catalog_toolchain_builds t
  WHERE cardinality(t.earlier_builds) > 0
    AND EXISTS (SELECT 1 FROM unnest(t.earlier_builds) AS e WHERE #{@earlier_entry})
  ORDER BY t.id LIMIT $2 FOR UPDATE OF t
  """

  @doc false
  # The statement that reads the rows whose earlier builds a batch fills
  # (review M2: under the row lock the write needs).
  @spec earlier_rows_sql() :: String.t()
  def earlier_rows_sql, do: @earlier_rows

  # One batch: the rows (locked) whose earlier builds include one the
  # release fills; each such entry takes it.
  defp fill_earlier(digest, release, major, batch) do
    %{rows: rows} =
      Repo.query!(@earlier_rows, [digest, batch, major], timeout: @query_timeout)

    Enum.flat_map(rows, fn [id, entries] ->
      {entries, filled} = fill_entries(entries, digest, release, major)

      Repo.query!(
        "UPDATE catalog_toolchain_builds SET earlier_builds = $2 WHERE id = $1",
        [id, entries],
        timeout: @query_timeout
      )

      for run <- filled, do: [Ecto.UUID.load!(id), run]
    end)
  end

  defp fill_entries(entries, digest, release, major) do
    Enum.map_reduce(entries, [], fn entry, filled ->
      if entry["image_digest"] == digest and entry["otp"] == major and
           is_binary(entry["run_id"]) and entry["otp_compiler_run_id"] != entry["run_id"],
         do:
           {entry
            |> Map.put("otp_compiler", release)
            |> Map.put("otp_compiler_run_id", entry["run_id"]), filled ++ [entry["run_id"]]},
         else: {entry, filled}
    end)
  end

  @doc """
  Undoes the writes of an applied run, read from its rollback record
  (`run/2`'s `rollback:`): each row only while it still holds the release
  the run wrote under the run it stamped, so a value a build recorded since
  is kept. Returns what it undid, by kind.
  """
  @spec rollback(Path.t()) :: {:ok, counts()} | {:error, String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def rollback(path) do
    with {:ok, text} <- File.read(path),
         {:ok, batches} <- decode_lines(text) do
      {:ok,
       Enum.reduce(batches, zero(), fn %{"release" => release, "kind" => kind, "rows" => rows},
                                       acc ->
         add(acc, undo_digest(%{"release" => release, kind => rows}))
       end)}
    else
      {:error, reason} -> {:error, "cannot read #{path}: #{inspect(reason)}"}
    end
  end

  # One committed batch per line. Any line that is not one (a write a crash
  # cut short) refuses the whole rollback, so nothing is undone on a guess.
  defp decode_lines(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case JSON.decode(line) do
        {:ok, %{"release" => r, "kind" => k, "rows" => rows} = b}
        when is_binary(r) and k in ~w(toolchain_builds pinned_builds runs earlier_builds) and
               is_list(rows) ->
          {:cont, {:ok, acc ++ [b]}}

        _ ->
          {:halt, {:error, {:bad_line, line}}}
      end
    end)
  end

  @undo_toolchain """
  UPDATE catalog_toolchain_builds SET otp_compiler = NULL, otp_compiler_run_id = NULL
  WHERE id = $1 AND run_id = $2 AND otp_compiler_run_id = $2 AND otp_compiler = $3
  """
  @undo_pinned """
  UPDATE catalog_pinned_builds SET otp_compiler = NULL, otp_compiler_run_id = NULL
  WHERE id = $1 AND run_id = $2 AND otp_compiler_run_id = $2 AND otp_compiler = $3
  """
  @undo_runs """
  UPDATE catalog_runs SET toolchain = toolchain - 'otp_full'
  WHERE id = $1 AND run_id = $2 AND toolchain->>'otp_full' = $3
  """
  @lock_row "SELECT earlier_builds FROM catalog_toolchain_builds WHERE id = $1 FOR UPDATE"

  defp undo_digest(%{"release" => release} = r) do
    undo = fn kind ->
      r |> Map.get(kind, []) |> Enum.map(&undo_one(kind, &1, release)) |> Enum.sum()
    end

    {:ok, counts} =
      Repo.transaction(
        fn ->
          %{
            toolchain_builds: undo.("toolchain_builds"),
            pinned_builds: undo.("pinned_builds"),
            runs: undo.("runs"),
            earlier_builds: undo.("earlier_builds")
          }
        end,
        timeout: :infinity
      )

    counts
  end

  defp undo_one("earlier_builds", row, release), do: undo_earlier(row, release)

  defp undo_one(kind, [id, run], release) do
    params = [Ecto.UUID.dump!(id), run, release]

    %{num_rows: n} =
      case kind do
        "toolchain_builds" -> Repo.query!(@undo_toolchain, params, timeout: @query_timeout)
        "pinned_builds" -> Repo.query!(@undo_pinned, params, timeout: @query_timeout)
        "runs" -> Repo.query!(@undo_runs, params, timeout: @query_timeout)
      end

    n
  end

  # An earlier build the run stamped, while it still holds that release.
  defp unstamp(
         %{"run_id" => run, "otp_compiler_run_id" => run, "otp_compiler" => release} = e,
         n,
         run,
         release
       ),
       do: {Map.drop(e, ["otp_compiler", "otp_compiler_run_id"]), n + 1}

  defp unstamp(e, n, _run, _release), do: {e, n}

  defp undo_earlier([id, run], release) do
    uuid = Ecto.UUID.dump!(id)

    case Repo.query!(@lock_row, [uuid], timeout: @query_timeout).rows do
      [[entries]] when is_list(entries) ->
        {entries, n} = Enum.map_reduce(entries, 0, &unstamp(&1, &2, run, release))

        if n > 0,
          do:
            Repo.query!(
              "UPDATE catalog_toolchain_builds SET earlier_builds = $2 WHERE id = $1",
              [uuid, entries],
              timeout: @query_timeout
            )

        n

      _ ->
        0
    end
  end

  defp major(release), do: release |> String.split(".") |> hd()

  defp zero, do: %{toolchain_builds: 0, earlier_builds: 0, pinned_builds: 0, runs: 0}

  defp zero_nested,
    do: %{toolchain_builds: %{}, earlier_builds: %{}, pinned_builds: %{}, runs: %{}}

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)
end
