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
      Portal.Precompiled.OtpCompilerBackfill.run([...], apply: true)

  or `mix portal.otp_compiler_backfill FILE [--apply]` in development.
  """

  alias Portal.Repo

  @digest ~r/\Asha256:[0-9a-f]{64}\z/
  @zero "sha256:" <> String.duplicate("0", 64)
  @release ~r/\A\d{1,4}(\.\d{1,6}){1,5}\z/
  @batch 500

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
  The digests whose release a run or a toolchain build recorded itself,
  each with that release; a digest recorded with two releases is left out.
  """
  @spec from_runs() :: mapping()
  def from_runs do
    %{rows: rows} =
      Repo.query!("""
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
      """)

    rows
    |> Enum.filter(fn [d, v] -> digest?(d) and release?(v) end)
    |> Enum.group_by(&hd/1, &List.last/1)
    |> Enum.flat_map(fn
      {d, [v]} -> [{d, v}]
      _ -> []
    end)
    |> Map.new()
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

  @doc "Fills every row `plan/1` counts; returns what it wrote, by kind."
  @spec apply(mapping()) :: {:ok, counts()} | {:error, String.t()}
  def apply(mapping) do
    with {:ok, mapping} <- mapping(mapping) do
      {:ok,
       Enum.reduce(mapping, zero(), fn {digest, release}, acc ->
         add(acc, apply_digest(digest, release))
       end)}
    end
  end

  @doc """
  The operator's entry point: the mappings in the JSON files `paths` (one
  path or a list; digest to release, `mapping/1`) and `from_runs/0`, merged
  (`merge/1`: a digest two sources disagree on is left out), planned or,
  with `apply: true`, written. Prints the plan, the conflicts, the writes
  and the digests still unresolved.
  """
  @spec run(Path.t() | [Path.t()], keyword()) :: {:ok, counts()} | {:error, String.t()}
  def run(paths, opts \\ []) do
    with {:ok, files} <- read_all(List.wrap(paths)) do
      {:ok, mapping, conflicts} = merge([from_runs() | Enum.map(files, &elem(&1, 1))])

      for {path, m} <- files, do: IO.puts("#{path}: #{map_size(m)} digests")

      IO.puts(
        "mapping: #{map_size(mapping)} digests; #{length(conflicts)} left out, two releases"
      )

      for d <- conflicts, do: IO.puts("  conflict #{d}")

      result =
        if Keyword.get(opts, :apply, false) do
          {:ok, written} = __MODULE__.apply(mapping)
          IO.puts("written: #{inspect(written)}")
          {:ok, written}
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
  WHERE otp_compiler_run_id IS DISTINCT FROM run_id
    AND ($1::text[] IS NULL OR image_digest = ANY($1))
  GROUP BY 1, 2
  """
  @count_pinned """
  SELECT image_digest, otp, count(*) FROM catalog_pinned_builds
  WHERE otp_compiler_run_id IS DISTINCT FROM run_id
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
    AND ($1::text[] IS NULL OR e->>'image_digest' = ANY($1))
  GROUP BY 1, 2
  """

  # `%{digest => %{kind => %{major => n}}}` for `digests`, or, with nil,
  # every digest's totals as `%{kind => n}`.
  defp counts_by_digest(digests) do
    rows =
      tagged(:toolchain_builds, Repo.query!(@count_toolchain, [digests]).rows) ++
        tagged(:pinned_builds, Repo.query!(@count_pinned, [digests]).rows) ++
        tagged(:runs, Repo.query!(@count_runs, [digests]).rows) ++
        tagged(:earlier_builds, Repo.query!(@count_earlier, [digests]).rows)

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

  defp apply_digest(digest, release) do
    major = major(release)

    {:ok, counts} =
      Repo.transaction(
        fn ->
          %{
            toolchain_builds: fill(:toolchain, digest, release, major),
            pinned_builds: fill(:pinned, digest, release, major),
            runs: fill_runs(digest, release, major),
            earlier_builds: fill_earlier(digest, release, major)
          }
        end,
        timeout: :timer.minutes(10)
      )

    counts
  end

  @fill_toolchain """
  UPDATE catalog_toolchain_builds SET otp_compiler = $2, otp_compiler_run_id = run_id
  WHERE image_digest = $1 AND otp = $3 AND run_id IS NOT NULL
    AND otp_compiler_run_id IS DISTINCT FROM run_id
  """
  @fill_pinned """
  UPDATE catalog_pinned_builds SET otp_compiler = $2, otp_compiler_run_id = run_id
  WHERE image_digest = $1 AND otp = $3 AND run_id IS NOT NULL
    AND otp_compiler_run_id IS DISTINCT FROM run_id
  """

  defp fill(:toolchain, digest, release, major),
    do: Repo.query!(@fill_toolchain, [digest, release, major]).num_rows

  defp fill(:pinned, digest, release, major),
    do: Repo.query!(@fill_pinned, [digest, release, major]).num_rows

  defp fill_runs(digest, release, major) do
    %{num_rows: n} =
      Repo.query!(
        "UPDATE catalog_runs SET toolchain = jsonb_set(toolchain, '{otp_full}', to_jsonb($2::text)) " <>
          "WHERE image_digest = $1 AND toolchain->>'erlang' = $3 AND NOT (toolchain ? 'otp_full')",
        [digest, release, major]
      )

    n
  end

  @earlier_rows """
  SELECT id, earlier_builds FROM catalog_toolchain_builds t
  WHERE cardinality(t.earlier_builds) > 0 AND ($2::uuid IS NULL OR t.id > $2)
    AND EXISTS (SELECT 1 FROM unnest(t.earlier_builds) AS e WHERE e->>'image_digest' = $1)
  ORDER BY t.id LIMIT $3
  """

  # Rows whose earlier builds include one of the digest without a release
  # of its own run, in batches; each such entry takes the release.
  defp fill_earlier(digest, release, major, after_id \\ nil, total \\ 0) do
    %{rows: rows} =
      Repo.query!(
        @earlier_rows,
        [digest, after_id, @batch]
      )

    written =
      Enum.reduce(rows, 0, fn [id, entries], acc ->
        {entries, n} = fill_entries(entries, digest, release, major)

        if n > 0,
          do:
            Repo.query!("UPDATE catalog_toolchain_builds SET earlier_builds = $2 WHERE id = $1", [
              id,
              entries
            ])

        acc + n
      end)

    case rows do
      [] -> total + written
      _ -> fill_earlier(digest, release, major, rows |> List.last() |> hd(), total + written)
    end
  end

  defp fill_entries(entries, digest, release, major) do
    Enum.map_reduce(entries, 0, fn entry, n ->
      if entry["image_digest"] == digest and entry["otp"] == major and
           is_binary(entry["run_id"]) and entry["otp_compiler_run_id"] != entry["run_id"],
         do:
           {entry
            |> Map.put("otp_compiler", release)
            |> Map.put("otp_compiler_run_id", entry["run_id"]), n + 1},
         else: {entry, n}
    end)
  end

  defp major(release), do: release |> String.split(".") |> hd()

  defp zero, do: %{toolchain_builds: 0, earlier_builds: 0, pinned_builds: 0, runs: 0}

  defp zero_nested,
    do: %{toolchain_builds: %{}, earlier_builds: %{}, pinned_builds: %{}, runs: %{}}

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)
end
