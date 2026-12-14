defmodule Portal.Precompiled.FirmwareBuildPathWithdrawal do
  @moduledoc """
  Counts, then withdraws, served firmware results whose beams hold the
  builder's build tree (e.g. `Path.expand("../checksum.txt", __DIR__)`), built
  before the worker judged firmware builds by the baked build path rule
  (`NccWorker.FirmwareBuildRoot`). Such a path exists only on the builder.
  Operator-run only: no job or schedule calls it.

  A served firmware result is a candidate when its version has an unrevoked,
  traced default-config toolchain build refused as `bakes the build path: ` at
  `Compatibility.Portability.withdrawal_judge_revision/0` or later, and no
  passing build of the version finished after it (a later judge overturned it).
  The portal cannot rerun the rule (it needs the source tree), so it confirms on
  the result's own `ebin` files: withdrawn only when a beam's string, atom or
  literal table, or a `.app`, holds a builder root (`roots/0`). Metadata and
  attribute chunks are not read. `clean` and `unreadable` candidates are listed for a hand
  check, never withdrawn. Every result, carried copies included, is judged on
  its own files. Pinned builds are never candidates: they were all built after
  the worker rule.

  Safety:

    * it counts unless given `dry_run: false`;
    * one call reads at most `max_bytes:` of blobs (the first result always
      whole) and withdraws at most `limit:`; follow `next:` with `after:`;
    * idempotent: a result withdrawn some other way keeps its `unpublished_at`;
    * one call's withdrawals share one `unpublished_at` and the reason
      `SystemResult.baked_build_path/0`; `undo/1` puts back exactly those,
      never another tool's.

  Operator commands (web host):

      bin/portal rpc 'Portal.Precompiled.FirmwareBuildPathWithdrawal.withdraw() |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.FirmwareBuildPathWithdrawal.withdraw(after: "<next>") |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.FirmwareBuildPathWithdrawal.withdraw(dry_run: false, limit: 100) |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.FirmwareBuildPathWithdrawal.withdrawals() |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.FirmwareBuildPathWithdrawal.undo(~U[2026-11-16 12:00:00.000000Z]) |> IO.inspect()'

  Count first, following `next:` until it is `nil`; then act, repeating the
  third (with `after:` while `next:` is set) until it withdraws nothing.
  """

  require Logger

  alias Compatibility.Portability
  alias Portal.ArtifactStore
  alias Portal.Catalog.{SystemResult, ToolchainBuild}
  alias Portal.Precompiled.{FirmwareRefusal, Holds}
  alias Portal.Repo

  @default_limit 100
  @default_max_bytes 64 * 1024 * 1024
  @max_blob 64 * 1024 * 1024
  @page 200
  @refusal "bakes the build path: "
  @roots ["/work/proj/", "/home/nerves/"]
  @chunks ~w(StrT AtU8 Atom LitT)

  # Driven from the few refusals, so a page never walks `catalog_system_results` in id order.
  # Only default config and `with`/`without` variants: the shape a firmware build is made in.
  @candidates_sql """
  WITH ref AS MATERIALIZED (
    SELECT DISTINCT ON (t.package_id, t.version)
           t.package_id, t.version, t.reason, t.finished_at
    FROM catalog_toolchain_builds t
    WHERE t.variant IN #{ToolchainBuild.optional_deps_variants_sql()}
      AND t.config_variant = 'default'
      AND t.status = 'skipped'
      AND t.revoked_at IS NULL
      AND t.compile_observations IS NOT NULL
      AND t.judge_revision >= #{Portability.withdrawal_judge_revision()}
      AND starts_with(t.reason, '#{@refusal}')
    ORDER BY t.package_id, t.version, t.finished_at DESC NULLS LAST, t.id
  )
  SELECT s.id, s.system_pkg, p.name, r.version_tested,
         s.beam_scan->'footprint'->'file_manifest', s.published_variants, ref.reason
  FROM ref
  JOIN catalog_runs r ON r.package_id = ref.package_id AND r.version_tested = ref.version
  JOIN catalog_packages p ON p.id = r.package_id
  JOIN catalog_system_results s ON s.run_id = r.id
  WHERE s.system_pkg NOT IN ('host', 'pure_elixir')
    AND s.status = 'pass'
    AND s.unpublished_at IS NULL
    AND NOT EXISTS (
      SELECT 1 FROM catalog_toolchain_builds n
      WHERE n.package_id = ref.package_id
        AND n.version = ref.version
        AND n.variant IN #{ToolchainBuild.optional_deps_variants_sql()}
        AND n.config_variant = 'default'
        AND n.status = 'pass'
        AND n.revoked_at IS NULL
        AND n.finished_at > ref.finished_at
    )
    AND ($1::uuid IS NULL OR s.id > $1::uuid)
    AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.system_result_id = s.id)
  ORDER BY s.id
  LIMIT $2
  """

  @withdraw_sql """
  UPDATE catalog_system_results
  SET unpublished_at = $2, unpublished_reason = $3, updated_at = $2
  WHERE id = ANY($1::uuid[]) AND unpublished_at IS NULL
  """

  @withdrawals_sql """
  SELECT s.unpublished_at, count(*),
         array_agg(DISTINCT p.name || ' ' || r.version_tested || ' ' || s.system_pkg)
  FROM catalog_system_results s
  JOIN catalog_runs r ON r.id = s.run_id
  JOIN catalog_packages p ON p.id = r.package_id
  WHERE s.unpublished_reason = $1 AND s.unpublished_at IS NOT NULL
  GROUP BY s.unpublished_at
  ORDER BY s.unpublished_at
  """

  # A result with other holds keeps them: the newest becomes its withdrawal.
  @undo_sql """
  WITH hit AS (
    SELECT s.id,
           (SELECT h FROM unnest(s.other_holds) h
            ORDER BY (h->>'at')::timestamp DESC, h->>'reason' DESC LIMIT 1) AS nxt
    FROM catalog_system_results s
    WHERE s.unpublished_reason = $1 AND s.unpublished_at = $2
  )
  UPDATE catalog_system_results s
  SET unpublished_at = (hit.nxt->>'at')::timestamp,
      unpublished_reason = hit.nxt->>'reason',
      other_holds = CASE WHEN hit.nxt IS NULL THEN NULL
                         ELSE nullif(array_remove(s.other_holds, hit.nxt), '{}') END,
      updated_at = now() AT TIME ZONE 'utc'
  FROM hit, catalog_runs r
  WHERE s.id = hit.id AND r.id = s.run_id
  RETURNING s.id, r.package_id, r.version_tested
  """

  @still_served_sql """
  SELECT count(*) FROM catalog_system_results
  WHERE id = ANY($1::uuid[]) AND unpublished_at IS NULL
  """

  @type row :: %{
          id: String.t(),
          package: String.t(),
          version: String.t(),
          system_pkg: String.t(),
          reason: String.t(),
          holder: String.t() | nil
        }

  @type report :: %{
          confirmed: [row()],
          clean: [row()],
          unreadable: [row()],
          bytes_read: non_neg_integer(),
          next: String.t() | nil
        }

  @doc "The byte strings a builder's build tree starts with, which `withdraw/1` looks for."
  @spec roots() :: [String.t()]
  def roots, do: @roots

  @doc """
  Counts (the default) or withdraws the candidates.

  Options: `dry_run:` (`true`), `limit:` (#{@default_limit}, the most results
  one call withdraws), `max_bytes:` (#{@default_max_bytes}, the blob bytes
  one call reads), `after:` (a result id, the previous call's `next:`).

  Returns `{:dry_run, report}`, where `confirmed` lists what acting would
  withdraw, or `{:withdrawn, count, report}`, where `confirmed` lists what
  this call withdrew and the report adds `withdrawn_at`, the value `undo/1`
  takes (nil when nothing was withdrawn).
  """
  @spec withdraw(keyword()) ::
          {:dry_run, report()} | {:withdrawn, non_neg_integer(), map()}
  def withdraw(opts \\ []) do
    limit = positive!(opts, :limit, @default_limit)
    max_bytes = positive!(opts, :max_bytes, @default_max_bytes)
    cursor = cursor!(Keyword.get(opts, :after))
    report = scan(cursor, limit, max_bytes)

    if Keyword.get(opts, :dry_run, true),
      do: {:dry_run, report},
      else: act(report)
  end

  @doc """
  Every withdrawal this module made, grouped by its `unpublished_at`:
  `%{withdrawn_at, results, versions}`, oldest first, `versions` as
  `"<package> <version> <system>"`.
  """
  @spec withdrawals() :: [
          %{withdrawn_at: DateTime.t(), results: pos_integer(), versions: [String.t()]}
        ]
  def withdrawals do
    %{rows: rows} = Repo.query!(@withdrawals_sql, [SystemResult.baked_build_path()])

    Enum.map(rows, fn [at, count, versions] ->
      %{withdrawn_at: to_utc(at), results: count, versions: Enum.sort(versions)}
    end)
  end

  @doc """
  Puts back the results this module withdrew at `withdrawn_at` (its
  `unpublished_reason` and exactly that `unpublished_at`). Returns how many
  serve again.

  A result that carries other holds keeps them and stays withdrawn, and each
  result put back first gets the holds that apply to it now
  (`Portal.Precompiled.Holds.reapply/1`).

  A result withdrawn here was no candidate for `Portal.Precompiled.FirmwareRefusal`,
  so a newer refusal of its version and target may have left it alone; in the
  same transaction its versions go through that rule again, and a result it
  supersedes stays withdrawn, now under that rule's reason.
  """
  @spec undo(DateTime.t() | NaiveDateTime.t()) :: {:restored, non_neg_integer()}
  def undo(%DateTime{} = withdrawn_at), do: withdrawn_at |> naive_utc() |> undo()

  def undo(%NaiveDateTime{} = withdrawn_at) do
    {:ok, {restored, served}} =
      Repo.transaction(fn ->
        %{rows: rows} = Repo.query!(@undo_sql, [SystemResult.baked_build_path(), withdrawn_at])

        :ok = Holds.reapply(Enum.map(rows, fn [id | _] -> {"catalog_system_results", id} end))

        rows
        |> Enum.map(fn [_id, package_id, version] -> {package_id, version} end)
        |> Enum.uniq()
        |> Enum.each(fn {package_id, version} ->
          FirmwareRefusal.withdraw_superseded(Ecto.UUID.cast!(package_id), version)
        end)

        ids = Enum.map(rows, fn [id | _] -> id end)
        %{rows: [[served]]} = Repo.query!(@still_served_sql, [ids])
        {length(rows), served}
      end)

    Logger.warning(
      "restored #{served} firmware publications withdrawn at #{withdrawn_at}" <>
        if(served < restored,
          do: " (#{restored - served} stay withdrawn for a newer build path refusal)",
          else: ""
        )
    )

    {:restored, served}
  end

  @doc """
  What one file's bytes say: `:hit` when a root is in a beam's string, atom
  or literal table, or anywhere in a non-beam file (a `.app`), `:clean`
  when not, `{:error, why}` when a beam cannot be read. Public for tests.
  """
  @spec holds_root?(binary()) :: :hit | :clean | {:error, String.t()}
  def holds_root?(<<31, 139, _::binary>> = gz) do
    case inflate(gz, 31, @max_blob) do
      {:ok, <<"FOR1", _::binary>> = beam} -> holds_root?(beam)
      {:ok, _other} -> {:error, "gzipped file is not a beam"}
      {:error, _} = error -> error
    end
  end

  def holds_root?(<<"FOR1", _size::32, "BEAM", body::binary>>) do
    with {:ok, chunks} <- chunks(body, []) do
      Enum.reduce_while(chunks, :clean, fn {id, data}, :clean -> chunk_verdict(id, data) end)
    end
  end

  def holds_root?(<<"FOR1", _::binary>>), do: {:error, "not a beam container"}

  def holds_root?(bytes) when is_binary(bytes), do: if(hit?(bytes), do: :hit, else: :clean)

  defp chunk_verdict(id, data) do
    case chunk_data(id, data) do
      {:ok, bytes} -> if hit?(bytes), do: {:halt, :hit}, else: {:cont, :clean}
      {:error, _} = error -> {:halt, error}
    end
  end

  defp scan(cursor, limit, max_bytes) do
    state = %{
      confirmed: [],
      clean: [],
      unreadable: [],
      bytes_read: 0,
      next: nil,
      cache: %{},
      max_bytes: max_bytes,
      limit: limit,
      first?: true
    }

    state = pages(cursor, state)

    %{
      confirmed: Enum.reverse(state.confirmed),
      clean: Enum.reverse(state.clean),
      unreadable: Enum.reverse(state.unreadable),
      bytes_read: state.bytes_read,
      next: state.next
    }
  end

  defp pages(cursor, state) do
    %{rows: rows} = Repo.query!(@candidates_sql, [dump(cursor), @page])

    case judge_rows(Enum.map(rows, &row/1), state) do
      {:stopped, state} -> state
      {:done, state} when length(rows) < @page -> %{state | next: nil}
      {:done, state} -> pages(state.next, state)
    end
  end

  defp judge_rows([], state), do: {:done, state}

  defp judge_rows([row | rest], state) do
    cond do
      length(state.confirmed) >= state.limit ->
        {:stopped, state}

      not state.first? and state.bytes_read + unread_bytes(row, state) > state.max_bytes ->
        {:stopped, state}

      true ->
        judge_rows(rest, judge_row(row, %{state | first?: false}))
    end
  end

  defp judge_row(row, state) do
    {outcome, state} =
      Enum.reduce_while(row.files, {:clean, state}, fn file, {_, state} ->
        case blob(file, state) do
          {:hit, state} -> {:halt, {{:hit, file["path"]}, state}}
          {:clean, state} -> {:cont, {:clean, state}}
          {:error, state} -> {:halt, {:unreadable, state}}
        end
      end)

    public = Map.drop(row, [:files])
    state = %{state | next: row.id}

    case outcome do
      {:hit, path} -> %{state | confirmed: [%{public | holder: path} | state.confirmed]}
      :clean -> %{state | clean: [public | state.clean]}
      :unreadable -> %{state | unreadable: [public | state.unreadable]}
    end
  end

  defp blob(%{"sha256" => sha}, state) when is_binary(sha) do
    case Map.fetch(state.cache, sha) do
      {:ok, verdict} ->
        {verdict, state}

      :error ->
        {verdict, size} = read_blob(sha)

        {verdict,
         %{state | cache: Map.put(state.cache, sha, verdict), bytes_read: state.bytes_read + size}}
    end
  end

  defp blob(_file, state), do: {:error, state}

  # sobelow_skip ["Traversal.FileModule"]
  defp read_blob(sha) do
    with true <- ArtifactStore.present?(sha),
         path = ArtifactStore.blob_path(sha),
         {:ok, %File.Stat{size: size}} when size <= @max_blob <- File.stat(path),
         {:ok, bytes} <- File.read(path) do
      case holds_root?(bytes) do
        :hit -> {:hit, size}
        :clean -> {:clean, size}
        {:error, _} -> {:error, size}
      end
    else
      _ -> {:error, 0}
    end
  end

  defp unread_bytes(row, state) do
    row.files
    |> Enum.reject(&Map.has_key?(state.cache, &1["sha256"]))
    |> Enum.map(&blob_size/1)
    |> Enum.sum()
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp blob_size(%{"sha256" => sha}) when is_binary(sha) do
    with true <- ArtifactStore.valid_sha256?(sha),
         {:ok, %File.Stat{size: size}} <- File.stat(ArtifactStore.blob_path(sha)) do
      size
    else
      _ -> 0
    end
  end

  defp blob_size(_file), do: 0

  defp row([id, system_pkg, name, version, manifest, variants, reason]) do
    variant_manifests = for %{"file_manifest" => m} <- List.wrap(variants), do: m

    files =
      [manifest | variant_manifests]
      |> Enum.flat_map(&ebin_entries/1)
      |> Enum.uniq_by(& &1["sha256"])

    %{
      id: Ecto.UUID.load!(id),
      package: name,
      version: version,
      system_pkg: system_pkg,
      reason: reason,
      holder: nil,
      files: files
    }
  end

  defp ebin_entries(%{"ebin" => entries}) when is_list(entries),
    do: Enum.filter(entries, &is_map/1)

  defp ebin_entries(_manifest), do: []

  defp act(%{confirmed: []} = report),
    do: {:withdrawn, 0, Map.put(report, :withdrawn_at, nil)}

  defp act(report) do
    at = NaiveDateTime.utc_now()
    ids = Enum.map(report.confirmed, &Ecto.UUID.dump!(&1.id))

    %{num_rows: count} =
      Repo.query!(@withdraw_sql, [ids, at, SystemResult.baked_build_path()])

    Logger.warning(
      "withdrew #{count} firmware publications holding the build tree at #{at}: " <>
        Enum.map_join(report.confirmed, ", ", &"#{&1.package} #{&1.version} #{&1.system_pkg}")
    )

    {:withdrawn, count, Map.put(report, :withdrawn_at, to_utc(at))}
  end

  defp chunks(<<>>, acc), do: {:ok, acc}

  defp chunks(<<id::binary-size(4), len::32, data::binary-size(len), rest::binary>>, acc) do
    pad = rem(4 - rem(len, 4), 4)

    rest =
      if byte_size(rest) >= pad, do: binary_part(rest, pad, byte_size(rest) - pad), else: <<>>

    acc = if id in @chunks, do: [{id, data} | acc], else: acc
    chunks(rest, acc)
  end

  defp chunks(_rest, _acc), do: {:error, "truncated beam"}

  # Size 0 means uncompressed (OTP 28 writes it so).
  defp chunk_data("LitT", <<0::32, table::binary>>), do: {:ok, table}

  defp chunk_data("LitT", <<size::32, compressed::binary>>) when size <= @max_blob,
    do: inflate(compressed, 15, size)

  defp chunk_data("LitT", _data), do: {:error, "literal table too large"}
  defp chunk_data(_id, data), do: {:ok, data}

  defp hit?(bytes), do: :binary.match(bytes, @roots) != :nomatch

  # Inflates at most `max` bytes; more is an error, never a partial read.
  defp inflate(data, window_bits, max) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window_bits)
      inflated(z, :zlib.safeInflate(z, data), [], 0, max)
    rescue
      _ -> {:error, "inflate failed"}
    catch
      _, _ -> {:error, "inflate failed"}
    after
      :zlib.close(z)
    end
  end

  defp inflated(z, {status, out}, acc, size, max) when status in [:continue, :finished] do
    size = size + IO.iodata_length(out)

    cond do
      size > max -> {:error, "inflated past #{max} bytes"}
      status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse([out | acc]))}
      true -> inflated(z, :zlib.safeInflate(z, []), [out | acc], size, max)
    end
  end

  defp inflated(_z, _other, _acc, _size, _max), do: {:error, "inflate failed"}

  defp positive!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n > 0 -> n
      other -> raise ArgumentError, "#{key} must be a positive integer, got: #{inspect(other)}"
    end
  end

  defp cursor!(nil), do: nil

  defp cursor!(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> raise ArgumentError, "after: must be a result id, got: #{inspect(id)}"
    end
  end

  defp cursor!(other),
    do: raise(ArgumentError, "after: must be a result id, got: #{inspect(other)}")

  defp dump(nil), do: nil
  defp dump(id), do: Ecto.UUID.dump!(id)

  defp naive_utc(%DateTime{} = at),
    do: at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()

  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
end
