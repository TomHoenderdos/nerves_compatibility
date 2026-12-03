defmodule Portal.HostNative.OriginCheck do
  @moduledoc """
  B1's origin re-check: the archive an exact-origin build's selection names
  is fetched again from its recorded URL (`Portal.HostNative.OriginFetch`),
  and every build of that archive (its URL and pinned SHA-256) is

    * marked `origin_checked_at` when the bytes still hash to the pinned sum;
    * revoked (`revoked_at`, as `Portal.Precompiled.HostNativeRevocation`
      does: not served, its package's fingerprint changes, and a rebuild of
      the identity stays revoked) when they hash to another sum, or the URL
      answers 404 or 410. A user's own compile would then fail its checksum
      check (rustler_precompiled) or build from source (elixir_make), so the
      pinned bytes are no longer what their compile installs;
    * left as it is when the fetch fails otherwise (a timeout, a 5xx, a rate
      limit): checked again on the next run.

  A failed download on the user's side is not a compile input (a project
  offline is not supported), so serving the pinned bytes while the archive
  is unchanged is correct.

  A run takes at most `max` passing, unrevoked builds with a selection that
  were never checked or not in the last week, the least recently checked
  first, and fetches each archive once.
  """

  require Logger

  alias Portal.HostNative.OriginFetch

  @recheck_after_days 7

  @candidates """
  SELECT h.selection->>'url', h.selection->>'archive_sha256'
  FROM catalog_host_native_builds h
  WHERE h.status = 'pass' AND h.revoked_at IS NULL AND h.selection IS NOT NULL
    AND (h.origin_checked_at IS NULL
         OR h.origin_checked_at < now() - make_interval(days => $2::integer))
  ORDER BY h.origin_checked_at NULLS FIRST, h.finished_at NULLS FIRST, h.id
  LIMIT $1
  """

  @mark """
  UPDATE catalog_host_native_builds SET origin_checked_at = $3
  WHERE status = 'pass' AND revoked_at IS NULL
    AND selection->>'url' = $1 AND selection->>'archive_sha256' = $2
  """

  @revoke """
  UPDATE catalog_host_native_builds SET revoked_at = $3, updated_at = $3
  WHERE revoked_at IS NULL
    AND selection->>'url' = $1 AND selection->>'archive_sha256' = $2
  """

  @type summary :: %{
          checked: non_neg_integer(),
          revoked: non_neg_integer(),
          failed: non_neg_integer()
        }

  @doc """
  One run. Options: `max:` (default 50), `fetch:` (default
  `OriginFetch.fetch/1`). Returns how many builds it marked checked and
  revoked, and how many archives it could not fetch.
  """
  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    max = Keyword.get(opts, :max, 50)
    fetch = Keyword.get(opts, :fetch, &OriginFetch.fetch/1)
    %{rows: rows} = Portal.Repo.query!(@candidates, [max, @recheck_after_days])

    rows
    |> Enum.uniq()
    |> Enum.reduce(%{checked: 0, revoked: 0, failed: 0}, fn [url, sum], acc ->
      case answer(fetch, url) do
        {:ok, ^sum} ->
          %{acc | checked: acc.checked + mark(url, sum)}

        {:ok, other} when is_binary(other) ->
          %{acc | revoked: acc.revoked + revoke(url, sum, "sha256 is now #{other}")}

        :missing ->
          %{acc | revoked: acc.revoked + revoke(url, sum, "the asset is gone")}

        other ->
          Logger.warning("host-native origin check: #{url} not fetched: #{inspect(other)}")
          %{acc | failed: acc.failed + 1}
      end
    end)
  end

  defp answer(fetch, url) do
    fetch.(url)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp revoke(url, sum, why) do
    %{num_rows: n} = Portal.Repo.query!(@revoke, [url, sum, DateTime.utc_now()])

    Logger.warning(
      "security: revoked #{n} host-native builds of #{url} (pinned sha256 #{sum}): #{why}"
    )

    n
  end

  defp mark(url, sum) do
    %{num_rows: n} = Portal.Repo.query!(@mark, [url, sum, DateTime.utc_now()])
    n
  end
end
