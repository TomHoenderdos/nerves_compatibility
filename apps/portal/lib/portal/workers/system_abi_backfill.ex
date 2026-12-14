defmodule Portal.Workers.SystemAbiBackfill do
  @moduledoc """
  Oban worker (queue `:maintenance`, the admin "Backfill system ABI" button, no
  cron) that backfills what older published target builds need to match on
  another release of their system. Each perform:

    1. reads the ELF facts (`Portal.Precompiled.ElfFacts.store_for/1`) of up to
       500 published target results with a file manifest and a null `native`,
       marking `elf_checked_at` so an unreadable blob is not read again;
    2. fills toolchain and OTP of passing target results from their release's
       `catalog_system_abi` row (`fill_release_facts/1`);
    3. queues `Portal.Workers.SystemAbiRun`s (eight pairs each, at most ten per
       perform) for releases with no library table yet.

  It snoozes 60 s while work remains and returns `:ok` when none does. It runs
  on `:maintenance` because the ELF blobs live in the web host's
  `Portal.ArtifactStore`; the runs it queues go to build nodes.
  """

  use Oban.Worker,
    queue: :maintenance,
    unique: [period: :infinity, states: :incomplete]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Portal.Precompiled.ElfFacts
  alias Portal.Repo
  alias Portal.Workers.SystemAbiRun

  @batch 500
  @max_runs 10
  @snooze_s 60
  @host_systems ["host", "pure_elixir"]

  @doc "Queue a backfill now; one already pending is returned instead."
  @spec enqueue() :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue, do: %{} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if read_elf_facts() == :more do
      {:snooze, @snooze_s}
    else
      fill_release_facts()

      case SystemAbiRun.schedule(missing_releases(), @max_runs) do
        {_queued, true} -> {:snooze, @snooze_s}
        {_queued, false} -> :ok
      end
    end
  end

  defp read_elf_facts do
    candidates = elf_candidates()
    {batch, rest} = Enum.split(candidates, @batch)

    Enum.each(batch, fn %{id: id, system_pkg: system_pkg} ->
      store_elf_facts(id, system_pkg)
      mark_checked(id)
    end)

    if rest == [], do: :done, else: :more
  end

  defp store_elf_facts(id, system_pkg) do
    case ElfFacts.store_for(id) do
      {:ok, _row} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "System ABI backfill could not read the ELF facts of #{system_pkg} result #{id}: " <>
            inspect(reason)
        )
    end
  rescue
    error ->
      Logger.warning(
        "System ABI backfill could not read the ELF facts of #{system_pkg} result #{id}: " <>
          Exception.message(error)
      )
  end

  defp mark_checked(id) do
    from(s in "catalog_system_results", where: s.id == type(^id, Ecto.UUID))
    |> Repo.update_all(set: [elf_checked_at: DateTime.utc_now()])
  end

  # Carried copies too: they publish the same files and were copied before facts.
  defp elf_candidates do
    from(s in "catalog_system_results",
      join: r in "catalog_runs",
      on: r.id == s.run_id,
      where: is_nil(s.unpublished_at) and is_nil(r.revoked_at),
      where: s.system_pkg not in ^@host_systems,
      where: is_nil(s.native) and is_nil(s.elf_checked_at),
      where:
        fragment(
          "jsonb_typeof(? #> '{footprint,file_manifest,ebin}') = 'array'",
          s.beam_scan
        ),
      order_by: s.id,
      limit: ^(@batch + 1),
      select: %{id: type(s.id, Ecto.UUID), system_pkg: s.system_pkg}
    )
    |> Repo.all()
  end

  # Toolchain only from a lock-resolved row (a requirement row's is a range).
  # A value a build already recorded is never replaced.
  @fill_toolchain """
  UPDATE catalog_system_results s
  SET toolchain_pkg = a.toolchain_pkg, toolchain_version = a.toolchain_version
  FROM catalog_system_abi a, catalog_runs r
  WHERE a.system_pkg = s.system_pkg AND a.version = s.system_version
    AND r.id = s.run_id AND s.unpublished_at IS NULL AND r.revoked_at IS NULL
    AND s.status = 'pass' AND NOT (s.system_pkg = ANY($1))
    AND s.toolchain_pkg IS NULL AND s.toolchain_version IS NULL
    AND a.source = 'lock' AND a.toolchain_pkg IS NOT NULL AND a.toolchain_version IS NOT NULL
    AND ($2::text[] IS NULL OR s.system_pkg || '@' || s.system_version = ANY($2))
  """

  @fill_otp """
  UPDATE catalog_system_results s
  SET otp_full = a.otp
  FROM catalog_system_abi a, catalog_runs r
  WHERE a.system_pkg = s.system_pkg AND a.version = s.system_version
    AND r.id = s.run_id AND s.unpublished_at IS NULL AND r.revoked_at IS NULL
    AND s.status = 'pass' AND NOT (s.system_pkg = ANY($1))
    AND s.otp_full IS NULL AND a.otp IS NOT NULL
    AND ($2::text[] IS NULL OR s.system_pkg || '@' || s.system_version = ANY($2))
  """

  @doc """
  Fills the null `toolchain_pkg`/`toolchain_version` (from a `"lock"` row
  only) and `otp_full` of published passing target results from the
  `catalog_system_abi` row of their release; for every release, or only for
  `pairs` (`%{"system", "version"}`).
  """
  @spec fill_release_facts(:all | [SystemAbiRun.pair()]) :: :ok
  # Statements are module constants; values are bound parameters.
  # sobelow_skip ["SQL.Query"]
  def fill_release_facts(pairs \\ :all) do
    keys =
      case pairs do
        :all -> nil
        pairs -> Enum.map(pairs, &(&1["system"] <> "@" <> &1["version"]))
      end

    for sql <- [@fill_toolchain, @fill_otp], do: Repo.query!(sql, [@host_systems, keys])
    :ok
  end

  defp missing_releases do
    from(s in "catalog_system_results",
      join: r in "catalog_runs",
      on: r.id == s.run_id,
      left_join: a in "catalog_system_abi",
      on: a.system_pkg == s.system_pkg and a.version == s.system_version,
      where: is_nil(s.unpublished_at) and is_nil(r.revoked_at),
      where: s.native == true and s.portable == true,
      where: s.system_pkg not in ^@host_systems and not is_nil(s.system_version),
      where: is_nil(a.libs),
      distinct: true,
      order_by: [s.system_pkg, s.system_version],
      select: %{"system" => s.system_pkg, "version" => s.system_version}
    )
    |> Repo.all()
  end
end
