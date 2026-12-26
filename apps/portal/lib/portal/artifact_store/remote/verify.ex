defmodule Portal.ArtifactStore.Remote.Verify do
  @moduledoc """
  A report on the artifact store's object store tier: member shas, verified
  ledger rows and listed objects, plus a download check of a random sample of
  the verified ones.

  A sampled object that is missing, hashes to another sha or has another size
  than its row records loses its ledger entry (`Remote.clear_verified/1`), so
  the uploader sends it again. Any other error (the store is unreachable or
  refuses) leaves the row alone: such a blob counts in `sampled` but in neither
  `sample_ok` nor `sample_bad`. Nothing is PUT or DELETEd, so no writer lock is
  taken. Requests are sequential and paced to the configured `max_rps`.
  """

  alias Portal.ArtifactStore
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config
  alias Portal.BuildCache.L2.Client
  alias Portal.Repo

  require Logger

  @default_budget_ms :timer.hours(2)
  @max_budget_ms :timer.minutes(150)
  @default_max_sample 50_000
  @query_timeout :timer.minutes(5)
  @empty_sha "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

  @type report :: %{
          member_shas: non_neg_integer(),
          verified: non_neg_integer(),
          listed_objects: non_neg_integer(),
          listed_bytes: non_neg_integer(),
          list_truncated: boolean(),
          sampled: non_neg_integer(),
          sample_ok: non_neg_integer(),
          sample_bad: [String.t()],
          stopped_by_budget: boolean()
        }

  @doc """
  Runs the report. `opts`: `:sample_pct` of the rows to sample (default 1.0),
  `:max_sample` downloads at most (default #{@default_max_sample}), `:budget_ms`
  after which no further download starts (default 2 h, at most 150 min).

  `list_truncated` is true whenever the listing totals are incomplete, a failed
  listing included. A node with no endpoint lists and samples nothing.
  """
  @spec run(keyword()) :: report()
  def run(opts \\ []) do
    budget = opts |> Keyword.get(:budget_ms, @default_budget_ms) |> max(0) |> min(@max_budget_ms)
    deadline = now() + budget

    report =
      case Config.config() do
        {:ok, cfg} ->
          counts() |> Map.merge(listing(cfg)) |> Map.merge(sample(cfg, opts, deadline))

        _ ->
          counts() |> Map.merge(unlisted()) |> Map.merge(empty_sample())
      end

    Logger.info("artifact remote verify: " <> inspect(report, limit: 100))
    report
  end

  defp counts do
    %{rows: [[members, verified]]} =
      Repo.query!(
        """
        SELECT
          (SELECT count(DISTINCT sha256) FROM catalog_artifact_memberships),
          (SELECT count(*) FROM catalog_artifacts WHERE remote_verified_at IS NOT NULL)
        """,
        [],
        timeout: @query_timeout
      )

    %{member_shas: members, verified: verified}
  end

  defp listing(cfg) do
    case Client.count(cfg, "files/", []) do
      {:ok, %{objects: objects, bytes: bytes}, truncated?} ->
        %{listed_objects: objects, listed_bytes: bytes, list_truncated: truncated?}

      {:error, _reason} ->
        Logger.warning("artifact remote verify: listing failed")
        unlisted()
    end
  end

  defp unlisted, do: %{listed_objects: 0, listed_bytes: 0, list_truncated: true}

  defp empty_sample, do: %{sampled: 0, sample_ok: 0, sample_bad: [], stopped_by_budget: false}

  defp sample(cfg, opts, deadline) do
    pct = opts |> Keyword.get(:sample_pct, 1.0) |> max(0) |> min(100)
    limit = Keyword.get(opts, :max_sample, @default_max_sample)

    %{rows: rows} =
      Repo.query!(
        "SELECT sha256, byte_size FROM catalog_artifacts TABLESAMPLE BERNOULLI($1) " <>
          "WHERE remote_verified_at IS NOT NULL LIMIT $2",
        [pct / 1, limit],
        timeout: @query_timeout
      )

    mkdir()

    result = Enum.reduce_while(rows, empty_sample(), &step(&1, &2, cfg, deadline))
    %{result | sample_bad: Enum.reverse(result.sample_bad)}
  end

  defp step([sha, size], acc, cfg, deadline) do
    if now() >= deadline do
      {:halt, %{acc | stopped_by_budget: true}}
    else
      started = now()
      outcome = check(sha, size)
      Remote.pace(started, 1, cfg.max_rps)
      {:cont, tally(%{acc | sampled: acc.sampled + 1}, sha, outcome)}
    end
  end

  defp tally(acc, _sha, :ok), do: %{acc | sample_ok: acc.sample_ok + 1}
  defp tally(acc, _sha, :error), do: acc

  defp tally(acc, sha, :bad) do
    # Empty when someone else cleared the row first (a delete in flight).
    case Remote.clear_verified([sha]) do
      [] -> acc
      [^sha] -> %{acc | sample_bad: [sha | acc.sample_bad]}
    end
  end

  # The staging name is the GC's, so it also removes a crashed run's file.
  # sobelow_skip ["Traversal.FileModule"]
  defp check(sha, size) do
    suffix = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    staged = Path.join(ArtifactStore.path(), ".#{sha}-#{suffix}")

    try do
      sha |> Remote.fetch(staged, fetch_opts(size)) |> judge(sha, size)
    after
      File.rm(staged)
    end
  end

  defp fetch_opts(nil), do: []

  defp fetch_opts(size),
    do: [max_bytes: size, timeout_ms: 120_000 + div(size, 1_048_576) * 1_000]

  defp judge({:ok, bytes}, _sha, size) when size in [nil, bytes], do: :ok
  defp judge({:ok, _bytes}, _sha, _size), do: :bad
  # The client reports an empty body as an error, also for the empty blob.
  defp judge({:error, :empty}, @empty_sha, size) when size in [nil, 0], do: :ok

  defp judge({:error, reason}, _sha, _size)
       when reason in [:not_found, :sha_mismatch, :too_large, :empty],
       do: :bad

  defp judge({:error, _reason}, _sha, _size), do: :error

  # sobelow_skip ["Traversal.FileModule"]
  defp mkdir, do: File.mkdir_p!(ArtifactStore.path())

  defp now, do: System.monotonic_time(:millisecond)
end
