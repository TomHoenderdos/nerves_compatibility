defmodule Portal.HostNative.OriginCheck do
  @moduledoc """
  B1's origin re-check: the archive an exact-origin build's selection names
  is fetched again from its recorded URL (`Portal.HostNative.OriginFetch`),
  one fetch for every build of an archive (its URL and pinned SHA-256).
  Every attempt is recorded on those builds (`origin_attempted_at`,
  `origin_outcome`), and

    * the pinned bytes mark them checked (`origin_checked_at`, outcome `ok`)
      and clear an earlier failed check;
    * another sum, a 404 or 410, or an empty body is a failed check. The
      first marks `origin_failed_at`; a second at least an hour later
      revokes every build of the archive (`revoked_at`, as
      `Portal.Precompiled.HostNativeRevocation` does: not served, its
      package's fingerprint changes, a rebuild of the identity stays
      revoked). A user's own compile would then fail its checksum check
      (rustler_precompiled) or build from source (elixir_make), so the
      pinned bytes are no longer what their compile installs. One bad
      answer (a short outage, a repo private for an hour) revokes nothing;
    * any other failure (a timeout, a 5xx, a rate limit) is recorded and
      checked again after an hour, behind every archive due before it.

  An archive is due when never attempted; after an hour when its last
  attempt did not find the pinned bytes; otherwise after a day for an
  elixir_make selection (its users build from source silently when the asset
  changed) and a week for the others. A run takes the due archives, least
  recently attempted first, at most `max` of them, starts no fetch once
  `budget_ms` is spent, cuts each fetch at `fetch_timeout_ms`, and stops
  after `max_revocations` revoked builds (logged as a security event). Every
  revocation of a run shares one timestamp, printed with the call that puts
  them back.

  A failed download on the user's side is not a compile input (a project
  offline is not supported), so serving the pinned bytes while the archive
  is unchanged is correct.
  """

  require Logger

  alias Portal.HostNative.OriginFetch

  @empty :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)

  @due """
  SELECT h.selection->>'url', h.selection->>'archive_sha256'
  FROM catalog_host_native_builds h
  WHERE h.status = 'pass' AND h.revoked_at IS NULL AND h.selection IS NOT NULL
  GROUP BY 1, 2
  HAVING bool_or(
    h.origin_attempted_at IS NULL
    OR (coalesce(h.origin_outcome, '') <> 'ok'
        AND h.origin_attempted_at < now() - interval '1 hour')
    OR (h.selection->>'downloader' = 'elixir_make'
        AND h.origin_attempted_at < now() - interval '1 day')
    OR h.origin_attempted_at < now() - interval '7 days')
  ORDER BY min(h.origin_attempted_at) NULLS FIRST, 1, 2
  LIMIT $1
  """

  @ok """
  UPDATE catalog_host_native_builds
  SET origin_checked_at = $3, origin_attempted_at = $3, origin_outcome = 'ok',
      origin_failed_at = NULL
  WHERE status = 'pass' AND revoked_at IS NULL
    AND selection->>'url' = $1 AND selection->>'archive_sha256' = $2
  """

  @attempt """
  UPDATE catalog_host_native_builds
  SET origin_attempted_at = $3, origin_outcome = $4
  WHERE status = 'pass' AND revoked_at IS NULL
    AND selection->>'url' = $1 AND selection->>'archive_sha256' = $2
  """

  @failed """
  UPDATE catalog_host_native_builds
  SET origin_attempted_at = $3, origin_outcome = $4,
      origin_failed_at = coalesce(origin_failed_at, $3)
  WHERE status = 'pass' AND revoked_at IS NULL
    AND selection->>'url' = $1 AND selection->>'archive_sha256' = $2
  """

  # Revoked only when every build of the archive failed a check an hour or
  # more before this one.
  @second """
  SELECT count(*), bool_and(origin_failed_at IS NOT NULL
                            AND origin_failed_at <= $3::timestamp - interval '1 hour')
  FROM catalog_host_native_builds
  WHERE status = 'pass' AND revoked_at IS NULL
    AND selection->>'url' = $1 AND selection->>'archive_sha256' = $2
  """

  @revoke """
  UPDATE catalog_host_native_builds
  SET revoked_at = $3, updated_at = $3, origin_attempted_at = $3, origin_outcome = $4
  WHERE status = 'pass' AND revoked_at IS NULL
    AND selection->>'url' = $1 AND selection->>'archive_sha256' = $2
  """

  @type summary :: %{
          checked: non_neg_integer(),
          revoked: non_neg_integer(),
          failed: non_neg_integer(),
          stopped: boolean()
        }

  @doc """
  One run. Options: `max:` (archives, default 50), `budget_ms:` (default 10
  minutes), `fetch_timeout_ms:` (default 3 minutes), `max_revocations:`
  (builds, default 20), `fetch:` (default `OriginFetch.fetch/1`). Returns how
  many builds it marked checked and revoked, how many archives failed a
  check or could not be fetched, and whether it stopped at the cap.
  """
  @spec run(keyword()) :: summary()
  def run(opts \\ []) do
    state = %{
      opts: opts,
      at: DateTime.utc_now(),
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, 600_000),
      acc: %{checked: 0, revoked: 0, failed: 0, stopped: false}
    }

    %{rows: due} = Portal.Repo.query!(@due, [Keyword.get(opts, :max, 50)])

    due
    |> Enum.reduce_while(state, &check/2)
    |> report()
  end

  defp check([url, sum], %{acc: acc} = state) do
    cond do
      acc.stopped ->
        {:halt, state}

      System.monotonic_time(:millisecond) >= state.deadline ->
        {:halt, state}

      acc.revoked >= Keyword.get(state.opts, :max_revocations, 20) ->
        {:halt, %{state | acc: %{acc | stopped: true}}}

      true ->
        {:cont, %{state | acc: outcome(answer(url, state.opts), url, sum, state)}}
    end
  end

  defp outcome({:ok, sum}, url, sum, state) when sum != @empty,
    do: %{
      state.acc
      | checked: state.acc.checked + rows(Portal.Repo.query!(@ok, [url, sum, now()]))
    }

  defp outcome({:ok, @empty}, url, sum, state), do: failed(url, sum, "empty", state)
  defp outcome({:ok, other}, url, sum, state), do: failed(url, sum, "sha256 " <> other, state)
  defp outcome(:missing, url, sum, state), do: failed(url, sum, "missing", state)

  defp outcome(other, url, sum, state) do
    why = "error: " <> error_text(other)
    Logger.warning("host-native origin check: #{url} not fetched (#{why})")
    _ = Portal.Repo.query!(@attempt, [url, sum, now(), why])
    %{state.acc | failed: state.acc.failed + 1}
  end

  defp error_text({:error, reason}) when is_binary(reason), do: String.slice(reason, 0, 200)
  defp error_text({:error, reason}), do: inspect(reason, limit: 10) |> String.slice(0, 200)
  defp error_text(other), do: inspect(other, limit: 10) |> String.slice(0, 200)

  # A failed check: the second of a row an hour after the first revokes,
  # under the run's shared timestamp, while the cap allows it.
  defp failed(url, sum, why, %{acc: acc} = state) do
    %{rows: [[count, second?]]} = Portal.Repo.query!(@second, [url, sum, now()])
    cap = Keyword.get(state.opts, :max_revocations, 20)

    cond do
      second? == true and acc.revoked + count > cap ->
        %{acc | failed: acc.failed + 1, stopped: true}

      second? == true ->
        n = rows(Portal.Repo.query!(@revoke, [url, sum, state.at, why]))

        Logger.warning(
          "security: revoked #{n} host-native builds of #{url} (pinned sha256 #{sum}): " <>
            "#{why} on two checks an hour or more apart"
        )

        %{acc | revoked: acc.revoked + n}

      true ->
        _ = Portal.Repo.query!(@failed, [url, sum, now(), why])
        %{acc | failed: acc.failed + 1}
    end
  end

  defp report(%{acc: acc, at: at}) do
    if acc.revoked > 0 do
      Logger.warning(
        "security: host-native origin check revoked #{acc.revoked} builds at " <>
          "#{DateTime.to_iso8601(at)}; undo: " <>
          "Portal.Precompiled.HostNativeRevocation.undo(~U[#{DateTime.to_iso8601(at)}])"
      )
    end

    if acc.stopped do
      Logger.error(
        "security: host-native origin check stopped after #{acc.revoked} revocations " <>
          "(the cap): look at the origins before the next run"
      )
    end

    acc
  end

  # The fetch, cut at its deadline: a server that drips bytes holds no run.
  defp answer(url, opts) do
    fetch = Keyword.get(opts, :fetch, &OriginFetch.fetch/1)
    task = Task.async(fn -> safe(fetch, url) end)

    case Task.yield(task, Keyword.get(opts, :fetch_timeout_ms, 180_000)) ||
           Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, "deadline"}
    end
  end

  defp safe(fetch, url) do
    fetch.(url)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp rows(%{num_rows: n}), do: n

  defp now, do: DateTime.utc_now()
end
