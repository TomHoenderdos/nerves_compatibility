defmodule Portal.Precompiled.ManifestRefs do
  @moduledoc """
  Which stored blobs are manifests a signed batch named; see
  `Portal.Precompiled.ManifestRef`. A batch records every sha it names in one
  statement (`unnest`), so the batch's query count does not grow with the
  catalog. On conflict a row keeps the sequence of the first batch that named
  it and only moves `last_named_at`, when that is over six hours old. A named
  blob is kept while a batch named it in the last 8 days.

  Shas named only by batches signed before this table existed are not here;
  a client asking for one by sha gets a 404 and falls back to the per-name
  route, as it would without a content origin.
  """
  require Ash.Query
  require Logger
  import Ecto.Query, only: [from: 2]
  alias Portal.ArtifactStore
  alias Portal.Precompiled.{ManifestRef, Manifests, Stream}

  @page 5

  @insert """
  INSERT INTO precompiled_manifest_refs
    (sha256, format, first_sequence, inserted_at, last_named_at)
  SELECT s, $2::bigint, $3, (now() AT TIME ZONE 'utc'), (clock_timestamp() AT TIME ZONE 'utc')
  FROM unnest($1::text[]) AS t(s)
  ON CONFLICT (sha256, format) DO UPDATE SET last_named_at = EXCLUDED.last_named_at
  WHERE precompiled_manifest_refs.last_named_at < EXCLUDED.last_named_at - interval '6 hours'
  """

  # clock_timestamp, as in @insert: a row bumped after this instant compares newer.
  @started "SELECT clock_timestamp() AT TIME ZONE 'utc'"

  # A row no retained batch names falls back to its own inserted_at.
  # Only rows whose value changes are written: fewer dead tuples and less WAL.
  @backfill """
  UPDATE precompiled_manifest_refs AS r
  SET last_named_at = COALESCE(n.at, r.inserted_at)
  FROM precompiled_manifest_refs AS x
  LEFT JOIN unnest($1::text[], $2::timestamp[]) AS n(sha256, at) ON n.sha256 = x.sha256
  WHERE r.sha256 = x.sha256 AND r.format = x.format AND r.last_named_at <= $3
    AND r.last_named_at IS DISTINCT FROM COALESCE(n.at, r.inserted_at)
  """

  @backfill_count """
  SELECT count(*) FROM precompiled_manifest_refs AS r
  LEFT JOIN unnest($1::text[], $2::timestamp[]) AS n(sha256, at) ON n.sha256 = r.sha256
  WHERE r.last_named_at <= $3
    AND r.last_named_at IS DISTINCT FROM COALESCE(n.at, r.inserted_at)
  """

  # Batch upserts lock rows in sha order, the backfill in join order: the table
  # lock makes a batch wait instead of deadlocking.
  @lock "LOCK TABLE precompiled_manifest_refs IN SHARE ROW EXCLUSIVE MODE"

  @current """
  SELECT sha256 FROM precompiled_manifest_refs WHERE format = $1 AND sha256 = ANY($2::text[])
  """

  @doc """
  Records the shas a batch names (its `manifests`, package name to sha).
  `Portal.Precompiled.Batches` calls it in the transaction that inserts the
  batch, so no batch exists without its refs: an `{:error, _}` here must roll
  that transaction back, never raise out of it.
  """
  @spec record(pos_integer(), %{String.t() => String.t()}, 2 | 3) :: :ok | {:error, term()}
  def record(sequence, manifests, format \\ Manifests.format()) when is_integer(sequence) do
    # Sorted so two streams' batches lock shared rows in one order.
    case manifests |> Map.values() |> Enum.uniq() |> Enum.sort() do
      [] ->
        :ok

      shas ->
        # sobelow_skip ["SQL.Query"]
        # The statement is a module constant; shas, format and sequence are bound parameters.
        case Portal.Repo.query(@insert, [shas, format, sequence]) do
          {:ok, _result} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  One-off, run by an operator over rpc: sets each row's `last_named_at` to the
  `inserted_at` of the newest retained batch naming its sha, else to its own
  `inserted_at`. Rows bumped since the start keep their value. Run it over six
  hours after the column's migration, so that any batch naming a row bumps it.
  `:dry_run` (default true) only counts. Batches wait while it writes. It gives
  up with `{:error, _}` after `:lock_timeout_ms` (default 10 s) without the lock.
  """
  @spec backfill_last_named(keyword()) ::
          %{batches: non_neg_integer(), named: non_neg_integer(), updated: non_neg_integer()}
          | {:error, term()}
  def backfill_last_named(opts \\ []) do
    %{rows: [[started_at]]} = Portal.Repo.query!(@started)

    {batches, named} =
      Enum.reduce([:official, :beta], {0, %{}}, &read_batches(Stream.resource(&1), 0, &2))

    Keyword.get(opts, :before_update, fn -> :ok end).()
    dry_run? = Keyword.get(opts, :dry_run, true)
    {shas, ats} = named |> Enum.sort() |> Enum.unzip()
    params = [shas, ats, started_at]

    case apply_backfill(dry_run?, params, Keyword.get(opts, :lock_timeout_ms, 10_000)) do
      {:ok, updated} ->
        result = %{batches: batches, named: map_size(named), updated: updated}
        Logger.info("manifest refs backfill dry_run=#{dry_run?} #{inspect(result)}")
        result

      {:error, reason} ->
        Logger.warning("manifest refs backfill failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # A few rows per query: a payload is over 1 MB.
  defp read_batches(resource, after_sequence, acc) do
    query =
      from(b in resource,
        where: b.sequence > ^after_sequence,
        order_by: b.sequence,
        limit: @page,
        select: {b.sequence, b.payload, b.inserted_at}
      )

    case Portal.Repo.all(query) do
      [] ->
        acc

      rows ->
        {last, _, _} = List.last(rows)
        read_batches(resource, last, Enum.reduce(rows, acc, &add_batch/2))
    end
  end

  defp add_batch({_sequence, payload, inserted_at}, {count, named}) do
    at = DateTime.to_naive(inserted_at)

    named =
      Enum.reduce(JSON.decode!(payload)["manifests"], named, fn {_name, sha}, acc ->
        # A decoded string can point into the payload; the copy lets that go.
        Map.update(acc, :binary.copy(sha), at, &Enum.max([&1, at], NaiveDateTime))
      end)

    {count + 1, named}
  end

  defp apply_backfill(true, params, _lock_timeout_ms) do
    # sobelow_skip ["SQL.Query"]
    # The statement is a module constant; shas and timestamps are bound parameters.
    %{rows: [[count]]} = Portal.Repo.query!(@backfill_count, params, timeout: :infinity)
    {:ok, count}
  end

  defp apply_backfill(false, params, lock_timeout_ms) do
    Portal.Repo.transaction(
      fn ->
        with {:ok, _} <- set_lock_timeout(lock_timeout_ms),
             {:ok, _} <- Portal.Repo.query(@lock),
             # sobelow_skip ["SQL.Query"]
             # The statement is a module constant; shas and timestamps are bound parameters.
             {:ok, %{num_rows: count}} <-
               Portal.Repo.query(@backfill, params, timeout: :infinity) do
          count
        else
          {:error, reason} -> Portal.Repo.rollback(reason)
        end
      end,
      timeout: :infinity
    )
  end

  # SET takes no bound parameter; set_config with is_local does.
  defp set_lock_timeout(ms),
    do: Portal.Repo.query("SELECT set_config('lock_timeout', $1, true)", ["#{ms}ms"])

  @doc """
  Which of `shas` a signed batch of either stream named as manifests of the
  current `format` (`Portal.Precompiled.Manifests.format/0`), in one query.
  """
  @spec current([String.t()], 2 | 3) :: MapSet.t(String.t())
  def current(shas, format \\ Manifests.format())

  def current([], _format), do: MapSet.new()

  def current(shas, format) when is_list(shas) do
    # sobelow_skip ["SQL.Query"]
    # The statement is a module constant; format and shas are bound parameters.
    %{rows: rows} = Portal.Repo.query!(@current, [format, shas])
    MapSet.new(rows, fn [sha] -> sha end)
  end

  @doc """
  Whether a signed batch of either stream named `sha` as a manifest of the current `format`
  (`Portal.Precompiled.Manifests.format/0`). A row of any other format names a
  document of a shape the portal does not write now, so it is not served.
  """
  @spec named?(String.t(), 2 | 3) :: boolean()
  def named?(sha, format \\ Manifests.format()) do
    ArtifactStore.valid_sha256?(sha) and
      ManifestRef
      |> Ash.Query.filter(sha256 == ^sha and format == ^format)
      |> Ash.exists?(domain: Portal.Precompiled)
  end
end
