defmodule Portal.Workers.LogRetention do
  @moduledoc """
  Oban worker (queue `:maintenance`) that keeps stored build logs inside a
  fixed budget. The log tables are the one part of the schema whose growth
  is driven by third-party build output: a bad week of failing builds could
  store tens of gigabytes nobody decided to keep. The budget is a policy
  choice, not a database quota.

  Rules, in order:

    * **Unreachable per-system logs.** `Portal.Catalog.system_log/2` resolves
      a log through the package's latest run, so a rebuild makes every log of
      the previous run unreachable. They are deleted.
    * **The byte budget.** When the total exceeds it, the oldest logs go
      first, so recently built packages keep theirs. `PortalWeb.LogLive`
      shows a flash for an evicted log.
    * **`catalog_runs.log` of passing runs.** Nothing reads it, and
      `Portal.Catalog.Ingestion` no longer stores it; this is the backstop.
    * **Miss reports.** `contact` and `reporter_key` go after 90 days
      (`:report_anonymise_days`), the report and its lines after 365
      (`:report_retention_days`).

  It is pure database work, so it runs on the web host's `:maintenance`
  queue, not on a build node. Postgres reuses the freed space; returning it
  to the OS (`VACUUM FULL`, `pg_repack`) is an operator's one-off decision,
  not a cron job's.
  """

  use Oban.Worker,
    # Never concurrent: two budget passes would each delete against a total the
    # other is shrinking.
    queue: :maintenance,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  require Logger

  alias Portal.Catalog.LatestRun
  alias Portal.Repo

  # A product choice: about 2,600 logs of up to 800 KB, far below the
  # tens-of-gigabytes worst case.
  @default_budget_bytes 2 * 1024 * 1024 * 1024

  @default_report_anonymise_days 90
  @default_report_retention_days 365

  @type tally :: %{count: non_neg_integer(), bytes: non_neg_integer()}
  @type report :: %{
          unreachable: tally(),
          over_budget: tally(),
          run_logs: tally(),
          report_contacts: tally(),
          reports: tally()
        }

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    run()
    :ok
  end

  @doc """
  Apply every retention rule and report what went.

  Returns one tally per rule rather than `:ok`. The summary is otherwise only
  visible in a log line, and the suite runs at `:warning` — a rule that
  silently stopped matching anything would look exactly like a rule with
  nothing to do.

  Options exist so tests need neither a cron tick nor a full database:

    * `:budget_bytes` — override the configured byte budget
    * `:dry_run` — measure and log without deleting anything
  """
  @spec run(keyword()) :: report()
  def run(opts \\ []) do
    # In order: the budget must not evict reachable logs for rows rule 1 deletes.
    unreachable = prune_unreachable(opts)
    over_budget = enforce_budget(opts)
    run_logs = clear_passing_run_logs(opts)
    report_contacts = anonymise_reports(opts)
    reports = delete_reports(opts)

    report = %{
      unreachable: unreachable,
      over_budget: over_budget,
      run_logs: run_logs,
      report_contacts: report_contacts,
      reports: reports
    }

    total =
      report.unreachable.count + report.over_budget.count + report.run_logs.count +
        report.report_contacts.count + report.reports.count

    if total > 0 do
      Logger.info(
        "LogRetention#{dry_run_suffix(opts)}: " <>
          "#{describe(report.unreachable, "unreachable system log")}, " <>
          "#{describe(report.over_budget, "over-budget system log")}, " <>
          "#{describe(report.run_logs, "passing run log")}, " <>
          "#{describe(report.report_contacts, "anonymised report")}, " <>
          "#{describe(report.reports, "expired report")}"
      )
    end

    report
  end

  # ── Rule 1: unreachable per-system logs ────────────────────────────────────

  # The same latest-run rule `Portal.Catalog.system_log/2` resolves with.
  defp prune_unreachable(opts) do
    execute(
      opts,
      """
      WITH latest AS (
        #{LatestRun.sql("r.id")}
      )
      DELETE FROM catalog_system_logs l
      USING catalog_system_results sr
      WHERE sr.id = l.system_result_id
        AND NOT EXISTS (SELECT 1 FROM latest WHERE latest.id = sr.run_id)
      RETURNING octet_length(l.body)
      """,
      [],
      """
      SELECT octet_length(l.body)
      FROM catalog_system_logs l
      JOIN catalog_system_results sr ON sr.id = l.system_result_id
      WHERE NOT EXISTS (
        SELECT 1 FROM (
          #{LatestRun.sql("r.id")}
        ) latest WHERE latest.id = sr.run_id
      )
      """
    )
  end

  # ── Rule 2: the byte budget ────────────────────────────────────────────────

  # `running > budget` drops the row that straddles the line, so the budget is
  # a true ceiling. `id` breaks ties: one ingest shares an `inserted_at`.
  defp enforce_budget(opts) do
    budget = Keyword.get_lazy(opts, :budget_bytes, &configured_budget_bytes/0)

    ranked = """
    WITH ranked AS (
      SELECT id,
             octet_length(body) AS bytes,
             sum(octet_length(body)) OVER (ORDER BY inserted_at DESC, id DESC) AS running
      FROM catalog_system_logs
    )
    """

    execute(
      opts,
      ranked <>
        """
        DELETE FROM catalog_system_logs l
        USING ranked r
        WHERE l.id = r.id AND r.running > $1
        RETURNING r.bytes
        """,
      [budget],
      ranked <> "SELECT r.bytes FROM ranked r WHERE r.running > $1"
    )
  end

  # ── Rule 3: runner.log on passing runs ─────────────────────────────────────

  # RETURNING gives the new NULL, so the size comes from the subquery.
  defp clear_passing_run_logs(opts) do
    select = """
    SELECT id, octet_length(log) AS bytes
    FROM catalog_runs
    WHERE overall_status = 'pass' AND log IS NOT NULL
    """

    execute(
      opts,
      """
      UPDATE catalog_runs r
      SET log = NULL
      FROM (#{select}) d
      WHERE r.id = d.id
      RETURNING d.bytes
      """,
      [],
      "SELECT bytes FROM (#{select}) d"
    )
  end

  # ── Rules 4 and 5: miss reports ──────────────────────────────────────────

  defp anonymise_reports(opts) do
    days = setting(opts, :report_anonymise_days, @default_report_anonymise_days)

    where = """
    WHERE received_at < now() - make_interval(days => $1)
      AND (contact IS NOT NULL OR reporter_key IS NOT NULL)
    """

    execute(
      opts,
      "UPDATE precompiled_reports SET contact = NULL, reporter_key = NULL " <>
        where <> "RETURNING 0",
      [days],
      "SELECT 0 FROM precompiled_reports " <> where
    )
  end

  defp delete_reports(opts) do
    days = setting(opts, :report_retention_days, @default_report_retention_days)
    where = "WHERE received_at < now() - make_interval(days => $1)"

    execute(
      opts,
      "DELETE FROM precompiled_reports " <> where <> " RETURNING octet_length(lock::text)",
      [days],
      "SELECT octet_length(lock::text) FROM precompiled_reports " <> where
    )
  end

  defp setting(opts, key, default) do
    Keyword.get_lazy(opts, key, fn ->
      :portal |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
    end)
  end

  # ── Plumbing ───────────────────────────────────────────────────────────────

  # A rule that raises counts as zero, so one broken statement does not cost
  # the other rules. Only this module's literals reach it; values are params.
  # sobelow_skip ["SQL.Query"]
  defp execute(opts, statement, params, dry_statement) do
    sql = if Keyword.get(opts, :dry_run, false), do: dry_statement, else: statement

    %Postgrex.Result{rows: rows} = Repo.query!(sql, params)

    Enum.reduce(rows, empty(), fn [bytes], acc ->
      %{count: acc.count + 1, bytes: acc.bytes + (bytes || 0)}
    end)
  rescue
    exception ->
      Logger.error("LogRetention statement failed: #{Exception.message(exception)}")
      empty()
  end

  defp configured_budget_bytes do
    :portal
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:budget_bytes, @default_budget_bytes)
  end

  defp describe(%{count: count, bytes: bytes}, label),
    do: "#{count} #{label}#{if count == 1, do: "", else: "s"} (#{mb(bytes)} MB)"

  defp dry_run_suffix(opts),
    do: if(Keyword.get(opts, :dry_run, false), do: " (dry run)", else: "")

  defp empty, do: %{count: 0, bytes: 0}

  defp mb(bytes), do: Float.round(bytes / 1024 / 1024, 1)
end
