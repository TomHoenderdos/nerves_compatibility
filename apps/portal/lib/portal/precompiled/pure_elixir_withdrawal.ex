defmodule Portal.Precompiled.PureElixirWithdrawal do
  @moduledoc """
  Counts, then withdraws, the `pure_elixir` publications of full runs that
  the compile-time trace has since refused ("count first, act second").
  Nothing runs it on its own: the operator counts, reads the list, and acts.

  ## What is withdrawn

  A package version is a candidate when its toolchain build on the full
  run's toolchain (`"1.20/29"`), `:with` variant, default config variant, is
  unrevoked, traced, judged at `Compatibility.Portability.withdrawal_judge_revision/0`
  or later, and `skipped` for a reason in
  `Compatibility.Portability.withdrawing_prefixes/0`: the package's own
  compile observed the host. Closure taint, native calls, rebar3 rules and
  "could not be judged" never withdraw; `held/1` lists those for a hand check.

  Withdrawing sets `unpublished_at` on every `pure_elixir` result of the
  version that still has files: every run's (or an older one would move up
  into the manifest) and every carried copy. Firmware results are never
  touched. One `UPDATE` per version re-checks the refusal, so a version is
  withdrawn whole or not at all.

  Only results built without the trace are withdrawn: a traced full run
  published only because its own traced compile passed. So acting needs a
  `before:` cutoff, applied to the building run's `inserted_at`. Choose it
  only after every untraced build is ingested: wait until no
  `Portal.Builders.Lease` with the old `image_digest` is queued or running
  and no `Portal.Workers.Build` job from before the deploy is left.

  Every `builder_version` is reached by default (`:all`): a bump freezes
  older toolchain builds, but the full runs they speak for stay served.
  `builder_version:` narrows it. Pinned builds are never candidates: the
  trace judged each at its own compile.

  ## Safety

    * `withdraw/1` counts unless given `dry_run: false`; acting without
      `before:` returns `{:error, :before_required}`;
    * one call withdraws at most `limit:` versions (default 50);
    * it is idempotent, and rows withdrawn another way keep theirs;
    * one call writes one `unpublished_at` with a nil `unpublished_reason`;
      `undo/1` puts back rows by that timestamp, never one
      `Portal.Precompiled.ToolchainRevocation` revoked.

  ## Operator commands (web host)

      bin/portal rpc 'Portal.Precompiled.PureElixirWithdrawal.withdraw() |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.PureElixirWithdrawal.held() |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.PureElixirWithdrawal.withdraw(before: ~U[2026-11-08 09:00:00Z]) |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.PureElixirWithdrawal.withdraw(dry_run: false, before: ~U[2026-11-08 09:00:00Z], limit: 50) |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.PureElixirWithdrawal.withdrawals() |> IO.inspect(limit: :infinity)'
      bin/portal rpc 'Portal.Precompiled.PureElixirWithdrawal.undo(~U[2026-11-07 12:00:00.000000Z]) |> IO.inspect()'

  The timestamps stand for the chosen cutoff. Repeat the fourth until it
  returns `{:withdrawn, 0, []}`.
  """

  require Logger

  alias Compatibility.Portability
  alias Portal.Repo

  @toolchain "1.20/29"
  @default_limit 50

  # `$1` toolchain, `$2` builder versions, `$3` prefixes, `$4`/`$5` package and
  # version, `$6` cutoff; NULL means every one. Only the default config
  # variant: a named variant's verdict says nothing about the default's result.
  @rows """
  FROM catalog_toolchain_builds t
  JOIN catalog_packages p ON p.id = t.package_id
  JOIN catalog_runs r ON r.package_id = t.package_id AND r.version_tested = t.version
  JOIN catalog_system_results s ON s.run_id = r.id
  LEFT JOIN catalog_runs b ON b.id = s.carried_from_run_id
  WHERE t.toolchain = $1
    AND ($2::int[] IS NULL OR t.builder_version = ANY($2::int[]))
    AND t.variant = 'with'
    AND t.config_variant = 'default'
    AND t.status = 'skipped'
    AND t.revoked_at IS NULL
    AND t.compile_observations IS NOT NULL
    AND t.judge_revision >= #{Portability.withdrawal_judge_revision()}
    AND EXISTS (SELECT 1 FROM unnest($3::text[]) AS pre(prefix)
                WHERE starts_with(t.reason, pre.prefix))
    AND ($4::text IS NULL OR (p.name = $4 AND t.version = $5))
    AND ($6::timestamp IS NULL OR coalesce(b.inserted_at, r.inserted_at) < $6::timestamp)
    AND s.system_pkg = 'pure_elixir'
    AND s.unpublished_at IS NULL
    AND EXISTS (SELECT 1 FROM catalog_artifact_memberships m WHERE m.system_result_id = s.id)
  """

  @candidates_sql """
  SELECT p.name, t.version, t.reason, t.id,
         array_agg(s.id ORDER BY coalesce(b.inserted_at, r.inserted_at), s.id),
         array_agg(coalesce(b.inserted_at, r.inserted_at)
                   ORDER BY coalesce(b.inserted_at, r.inserted_at), s.id)
  #{@rows}
  GROUP BY p.name, t.version, t.reason, t.id, t.builder_version
  ORDER BY p.name, t.version, t.builder_version DESC, t.id
  """

  @withdraw_sql """
  UPDATE catalog_system_results
  SET unpublished_at = $7, updated_at = $7
  WHERE id IN (SELECT s.id #{@rows})
  """

  @withdrawals_sql """
  SELECT s.unpublished_at, count(*), array_agg(DISTINCT p.name || ' ' || r.version_tested)
  FROM catalog_system_results s
  JOIN catalog_runs r ON r.id = s.run_id
  JOIN catalog_packages p ON p.id = r.package_id
  WHERE s.system_pkg = 'pure_elixir' AND s.unpublished_at IS NOT NULL
    AND s.unpublished_reason IS NULL
  GROUP BY s.unpublished_at
  ORDER BY s.unpublished_at
  """

  @undo_sql """
  UPDATE catalog_system_results
  SET unpublished_at = NULL, updated_at = now() AT TIME ZONE 'utc'
  WHERE system_pkg = 'pure_elixir' AND unpublished_at = $1 AND unpublished_reason IS NULL
  """

  @type result :: %{id: String.t(), built_at: DateTime.t()}
  @type candidate :: %{
          package: String.t(),
          version: String.t(),
          reason: String.t(),
          toolchain_build_id: String.t(),
          results: [result()]
        }

  @doc """
  The versions `withdraw/1` would act on for `toolchain`, by package and
  version, each with every result it would withdraw and `built_at`, when
  the run that built that result was inserted (no cutoff applied).
  Takes `builder_version:` as `withdraw/1` does. Read-only.
  """
  @spec candidates(String.t(), keyword()) :: [candidate()]
  def candidates(toolchain \\ @toolchain, opts \\ []),
    do: select(toolchain, versions(opts), Portability.withdrawing_prefixes(), nil)

  @doc """
  The published versions whose toolchain build the trace refused for a
  reason that does not withdraw (R3 taint, a native call, the rebar3
  rules), for a hand check. Takes `builder_version:` as `withdraw/1`
  does. Read-only; nothing ever acts on it.
  """
  @spec held(String.t(), keyword()) :: [candidate()]
  def held(toolchain \\ @toolchain, opts \\ []),
    do:
      select(
        toolchain,
        versions(opts),
        Portability.refusal_prefixes() -- Portability.withdrawing_prefixes(),
        nil
      )

  @doc """
  Counts (the default) or withdraws the candidates.

  Options: `dry_run:` (`true`), `before:` (a `DateTime`, required to act:
  only results built by runs inserted before it are withdrawn),
  `builder_version:` (`:all`, a positive integer or a list of them, see the
  moduledoc), `limit:`
  (#{@default_limit}, the most versions one call withdraws), `toolchain:`
  (`"#{@toolchain}"`).

  Returns `{:dry_run, candidates}` (every one, or with `before:` only what
  that cutoff would withdraw), `{:error, :before_required}` for an act
  without `before:` (nothing written), or `{:withdrawn, rows, withdrawn}`
  where `rows` counts the system results changed and each withdrawn
  candidate carries `withdrawn_at`, the value `undo/1` takes.
  """
  @spec withdraw(keyword()) ::
          {:dry_run, [candidate()]}
          | {:withdrawn, non_neg_integer(), [candidate()]}
          | {:error, :before_required}
  def withdraw(opts \\ []) do
    toolchain = Keyword.get(opts, :toolchain, @toolchain)
    versions = versions(opts)
    limit = Keyword.get(opts, :limit, @default_limit)
    before = opts |> Keyword.get(:before) |> cutoff()

    unless is_integer(limit) and limit > 0,
      do: raise(ArgumentError, "limit must be a positive integer, got: #{inspect(limit)}")

    cond do
      Keyword.get(opts, :dry_run, true) ->
        {:dry_run, select(toolchain, versions, Portability.withdrawing_prefixes(), before)}

      is_nil(before) ->
        {:error, :before_required}

      true ->
        toolchain
        |> select(versions, Portability.withdrawing_prefixes(), before)
        |> Enum.take(limit)
        |> act(toolchain, versions, before)
    end
  end

  @doc """
  Every `pure_elixir` withdrawal on record, grouped by its `unpublished_at`:
  `%{withdrawn_at, results, versions}`, oldest first. The grouping is by
  timestamp alone: a result withdrawn through `SystemResult`'s
  `:withdraw_publication` action in the very same microsecond would be
  listed with this module's call. A result with an `unpublished_reason`
  (`Portal.Precompiled.ToolchainRevocation`'s) is never listed.
  """
  @spec withdrawals() :: [
          %{withdrawn_at: DateTime.t(), results: pos_integer(), versions: [String.t()]}
        ]
  def withdrawals do
    %{rows: rows} = Repo.query!(@withdrawals_sql, [])

    Enum.map(rows, fn [at, count, versions] ->
      %{withdrawn_at: to_utc(at), results: count, versions: Enum.sort(versions)}
    end)
  end

  @doc """
  Puts back the `pure_elixir` results whose `unpublished_at` equals
  `withdrawn_at`, which is the rows one `withdraw/1` call took out. The
  match is by timestamp alone: a `pure_elixir` result withdrawn through
  `:withdraw_publication` in the very same microsecond would be put back
  too. A result with an `unpublished_reason` is never put back. Returns how
  many.
  """
  @spec undo(DateTime.t() | NaiveDateTime.t()) :: {:restored, non_neg_integer()}
  def undo(%DateTime{} = withdrawn_at), do: withdrawn_at |> naive_utc() |> undo()

  def undo(%NaiveDateTime{} = withdrawn_at) do
    %{num_rows: count} = Repo.query!(@undo_sql, [withdrawn_at])
    Logger.warning("restored #{count} pure_elixir publications withdrawn at #{withdrawn_at}")
    {:restored, count}
  end

  defp cutoff(nil), do: nil
  defp cutoff(%DateTime{} = before), do: naive_utc(before)

  defp cutoff(other),
    do: raise(ArgumentError, "before: must be a DateTime, got: #{inspect(other)}")

  defp select(toolchain, versions, prefixes, before) do
    %{rows: rows} =
      Repo.query!(@candidates_sql, [toolchain, versions, prefixes, nil, nil, before])

    rows
    |> Enum.uniq_by(fn [name, version | _] -> {name, version} end)
    |> Enum.map(fn [name, version, reason, tb_id, ids, built] ->
      %{
        package: name,
        version: version,
        reason: reason,
        toolchain_build_id: Ecto.UUID.load!(tb_id),
        results: Enum.zip_with(ids, built, &%{id: Ecto.UUID.load!(&1), built_at: to_utc(&2)})
      }
    end)
  end

  defp act(found, toolchain, versions, before) do
    at = NaiveDateTime.utc_now()
    params = [toolchain, versions, Portability.withdrawing_prefixes()]

    {rows, done} =
      Enum.reduce(found, {0, []}, fn candidate, {rows, done} ->
        %{num_rows: n} =
          Repo.query!(
            @withdraw_sql,
            params ++ [candidate.package, candidate.version, before, at]
          )

        if n > 0 do
          Logger.warning(
            "withdrew #{n} pure_elixir publications of #{candidate.package} " <>
              "#{candidate.version} at #{at}: #{candidate.reason}"
          )

          {rows + n, [Map.put(candidate, :withdrawn_at, to_utc(at)) | done]}
        else
          {rows, done}
        end
      end)

    {:withdrawn, rows, Enum.reverse(done)}
  end

  defp versions(opts),
    do: opts |> Keyword.get(:builder_version, :all) |> Portal.Toolchains.builder_versions!()

  defp naive_utc(%DateTime{} = at),
    do: at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()

  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
end
