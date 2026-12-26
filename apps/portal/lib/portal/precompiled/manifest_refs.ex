defmodule Portal.Precompiled.ManifestRefs do
  @moduledoc """
  Which stored blobs are manifests a signed batch named; see
  `Portal.Precompiled.ManifestRef`. A batch records every sha it names in one
  statement (`unnest`), so the batch's query count does not grow with the
  catalog. On conflict a row keeps the sequence of the first batch that named
  it and only moves `last_named_at`, when that is over six hours old.

  Shas named only by batches signed before this table existed are not here;
  a client asking for one by sha gets a 404 and falls back to the per-name
  route, as it would without a content origin.
  """
  require Ash.Query
  alias Portal.ArtifactStore
  alias Portal.Precompiled.{ManifestRef, Manifests}

  @insert """
  INSERT INTO precompiled_manifest_refs
    (sha256, format, first_sequence, inserted_at, last_named_at)
  SELECT s, $2::bigint, $3, (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc')
  FROM unnest($1::text[]) AS t(s)
  ON CONFLICT (sha256, format) DO UPDATE SET last_named_at = EXCLUDED.last_named_at
  WHERE precompiled_manifest_refs.last_named_at < EXCLUDED.last_named_at - interval '6 hours'
  """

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
