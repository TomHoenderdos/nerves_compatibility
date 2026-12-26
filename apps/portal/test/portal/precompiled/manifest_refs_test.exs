defmodule Portal.Precompiled.ManifestRefsTest do
  use Portal.DataCase, async: false
  @moduletag :tmp_dir
  import Portal.PrecompiledFixtures
  alias Portal.Precompiled.{Batch, Batches, BetaBatch, ManifestRefs, Manifests}

  @artifact_sha "ce51ace18fbd3f0295b9df8305b6655ac8a5c609a2a5995cc852610f55637651"

  setup %{tmp_dir: dir} do
    Portal.PrecompiledTrust.signing_key!(dir)
    :ok
  end

  test "a signed batch records each manifest sha it names, under the document's format" do
    name = ingest_with_artifact()["package"]["name"]
    tc = "tc_refs_#{System.unique_integer([:positive])}"
    ingest_toolchain_build(tc, "0.1.0")
    {:ok, batch} = Portal.BatchHooks.build_and_sign()

    shas = batch |> Batches.manifests() |> Map.take([name, tc]) |> Map.values()
    assert length(shas) == 2

    for sha <- shas do
      assert ManifestRefs.named?(sha)

      assert %{rows: [[format]]} =
               Portal.Repo.query!(
                 "SELECT format FROM precompiled_manifest_refs WHERE sha256 = $1",
                 [sha]
               )

      assert format == Manifests.format()
    end
  end

  # Batches signed before the single format recorded the retired document
  # shape's shas under another format; such a row names nothing a client reads.
  test "a sha recorded under another format is not named" do
    assert Manifests.format() == 3

    for {format, sha} <- [{1, String.duplicate("d", 64)}, {2, String.duplicate("e", 64)}] do
      Portal.Repo.query!(
        "INSERT INTO precompiled_manifest_refs (sha256, format, first_sequence) " <>
          "VALUES ($1, $2, 1)",
        [sha, format]
      )

      refute ManifestRefs.named?(sha), inspect(format)
      :ok = ManifestRefs.record(2, %{"x" => sha})
      assert ManifestRefs.named?(sha), inspect(format)
    end
  end

  test "current/1 picks the shas named under the current format, in one query" do
    current = String.duplicate("1", 64)
    retired = String.duplicate("2", 64)
    :ok = ManifestRefs.record(3, %{"a" => current})

    Portal.Repo.query!(
      "INSERT INTO precompiled_manifest_refs (sha256, format, first_sequence) VALUES ($1, 1, 1)",
      [retired]
    )

    unknown = String.duplicate("3", 64)
    assert ManifestRefs.current([current, retired, unknown]) == MapSet.new([current])
    assert ManifestRefs.current([]) == MapSet.new()
  end

  test "named?/2 and current/2 are per format" do
    sha = String.duplicate("4", 64)
    :ok = ManifestRefs.record(7, %{"a" => sha}, 3)
    assert ManifestRefs.named?(sha, 3)
    refute ManifestRefs.named?(sha, 2)
    assert ManifestRefs.current([sha], 3) == MapSet.new([sha])
    assert ManifestRefs.current([sha], 2) == MapSet.new()
  end

  test "a file blob is never a named manifest" do
    ingest_with_artifact()
    {:ok, _} = Portal.BatchHooks.build_and_sign()
    refute ManifestRefs.named?(@artifact_sha)
  end

  test "a sha stays named after a later batch stops naming it" do
    first = ingest_with_artifact()
    name = first["package"]["name"]
    {:ok, b1} = Portal.BatchHooks.build_and_sign()
    old = Batches.manifests(b1)[name]

    ingest_with_artifact(
      first
      |> Map.put("run_id", "run-2")
      |> Map.put("finished_at", "2026-10-21T12:00:00Z")
    )

    {:ok, b2} = Portal.BatchHooks.build_and_sign()
    refute Batches.manifests(b2)[name] == old
    assert ManifestRefs.named?(old)
    assert ManifestRefs.named?(Batches.manifests(b2)[name])
  end

  test "a batch whose insert fails leaves no refs behind" do
    ingest_with_artifact()

    # A trigger that rejects the batch row makes the insert fail after the
    # refs statement ran; both must roll back together.
    Portal.Repo.query!("""
    CREATE FUNCTION ncc_test_reject_batch() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RAISE EXCEPTION 'rejected'; END $$
    """)

    Portal.Repo.query!("""
    CREATE TRIGGER ncc_test_reject_batch BEFORE INSERT ON precompiled_batches
    FOR EACH ROW EXECUTE FUNCTION ncc_test_reject_batch()
    """)

    assert {:error, _} = Portal.BatchHooks.build_and_sign()
    assert %{rows: [[0]]} = Portal.Repo.query!("SELECT count(*) FROM precompiled_manifest_refs")
  end

  test "recording is idempotent and keeps the first sequence" do
    sha = String.duplicate("b", 64)
    :ok = ManifestRefs.record(5, %{"x" => sha, "y" => sha})
    :ok = ManifestRefs.record(6, %{"x" => sha})

    assert %{rows: [[5]]} =
             Portal.Repo.query!(
               "SELECT first_sequence FROM precompiled_manifest_refs WHERE sha256 = $1",
               [sha]
             )
  end

  test "recording sets last_named_at on a new row" do
    sha = String.duplicate("5", 64)
    :ok = ManifestRefs.record(1, %{"a" => sha}, 3)
    assert_named_now(sha)
  end

  test "a later batch bumps last_named_at older than six hours, and keeps first_sequence" do
    sha = String.duplicate("6", 64)
    :ok = ManifestRefs.record(1, %{"a" => sha}, 3)
    age_last_named_at(sha, 7)
    :ok = ManifestRefs.record(2, %{"a" => sha}, 3)
    assert_named_now(sha)
    assert [1, _] = ref_row(sha)
  end

  test "a later batch within six hours leaves last_named_at alone" do
    sha = String.duplicate("7", 64)
    :ok = ManifestRefs.record(1, %{"a" => sha}, 3)
    age_last_named_at(sha, 5)
    [_, aged] = ref_row(sha)
    :ok = ManifestRefs.record(2, %{"a" => sha}, 3)
    assert [1, ^aged] = ref_row(sha)
  end

  test "an empty batch records nothing and does not fail" do
    assert :ok = ManifestRefs.record(1, %{})
  end

  test "a DB error returns {:error, _} rather than raising" do
    sha = String.duplicate("c", 64)

    Portal.Repo.query!("""
    ALTER TABLE precompiled_manifest_refs ADD CONSTRAINT ncc_test_always_fail CHECK (false)
    """)

    assert {:error, _reason} = ManifestRefs.record(1, %{"x" => sha})
  end

  test "malformed input is never named" do
    refute ManifestRefs.named?("not-a-sha")
    refute ManifestRefs.named?(String.duplicate("A", 64))
  end

  test "backfill sets last_named_at to the newest retained batch naming the sha" do
    [a, b, c] = for ch <- ~w(a b c), do: String.duplicate(ch, 64)
    :ok = ManifestRefs.record(1, %{"a" => a, "b" => b, "c" => c}, 3)
    older = insert_batch(Batch, 1, %{"a" => a, "b" => b}, 3)
    newer = insert_batch(Batch, 2, %{"a" => a}, 1)
    own = age_inserted_at(c, 20)

    assert %{batches: 2, named: 2, updated: 3} =
             ManifestRefs.backfill_last_named(dry_run: false)

    assert last_named_at(a) == newer
    assert last_named_at(b) == older
    assert last_named_at(c) == own
  end

  test "backfill reads both streams" do
    d = String.duplicate("d", 64)
    :ok = ManifestRefs.record(1, %{"d" => d}, 3)
    at = insert_batch(BetaBatch, 1, %{"d" => d}, 2)

    assert %{batches: 1, named: 1, updated: 1} =
             ManifestRefs.backfill_last_named(dry_run: false)

    assert last_named_at(d) == at
  end

  test "backfill reads every page of a stream" do
    shas = for n <- 1..12, do: String.pad_leading("#{n}", 64, "0")

    ats =
      for {sha, n} <- Enum.with_index(shas, 1) do
        :ok = ManifestRefs.record(n, %{"x" => sha}, 3)
        insert_batch(Batch, n, %{"x" => sha}, 13 - n)
      end

    assert %{batches: 12, named: 12} = ManifestRefs.backfill_last_named(dry_run: false)
    assert Enum.map(shas, &last_named_at/1) == ats
  end

  test "a row a batch bumped after the backfill started keeps its value" do
    a = String.duplicate("a", 64)
    :ok = ManifestRefs.record(1, %{"a" => a}, 3)
    insert_batch(Batch, 1, %{"a" => a}, 3)
    age_last_named_at(a, 7)

    bump = fn -> :ok = ManifestRefs.record(2, %{"a" => a}, 3) end

    assert %{updated: 0} = ManifestRefs.backfill_last_named(dry_run: false, before_update: bump)
    assert_named_now(a)
  end

  test "a dry run writes nothing and reports counts" do
    [a, c] = for ch <- ~w(a c), do: String.duplicate(ch, 64)
    :ok = ManifestRefs.record(1, %{"a" => a, "c" => c}, 3)
    insert_batch(Batch, 1, %{"a" => a}, 3)
    before = {last_named_at(a), last_named_at(c)}

    assert ManifestRefs.backfill_last_named() == %{batches: 1, named: 1, updated: 2}
    assert {last_named_at(a), last_named_at(c)} == before
  end

  test "only rows whose value changes are written and counted" do
    [a, c] = for ch <- ~w(a c), do: String.duplicate(ch, 64)
    :ok = ManifestRefs.record(1, %{"a" => a, "c" => c}, 3)
    insert_batch(Batch, 1, %{"a" => a}, 3)

    assert %{updated: 2} = ManifestRefs.backfill_last_named(dry_run: false)
    assert %{updated: 0} = ManifestRefs.backfill_last_named()
    assert %{updated: 0} = ManifestRefs.backfill_last_named(dry_run: false)
  end

  test "the backfill gives up when it cannot lock the table" do
    config = Portal.Repo.config() |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 1)
    {:ok, other} = Postgrex.start_link(config)
    Postgrex.query!(other, "BEGIN", [])
    Postgrex.query!(other, "LOCK TABLE precompiled_manifest_refs IN ROW EXCLUSIVE MODE", [])

    assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
             ManifestRefs.backfill_last_named(dry_run: false, lock_timeout_ms: 100)

    Postgrex.query!(other, "ROLLBACK", [])
    GenServer.stop(other)
  end

  defp insert_batch(resource, sequence, manifests, days_ago) do
    at = DateTime.add(DateTime.utc_now(), -days_ago, :day)

    {1, _} =
      Portal.Repo.insert_all(resource, [
        %{
          id: Ecto.UUID.generate(),
          sequence: sequence,
          issued_at: at,
          expires_at: at,
          payload: JSON.encode!(%{"manifests" => manifests}),
          signatures: [],
          manifest_count: map_size(manifests),
          inserted_at: at
        }
      ])

    DateTime.to_naive(at)
  end

  defp age_inserted_at(sha, days) do
    %{rows: [[at]]} =
      Portal.Repo.query!(
        "UPDATE precompiled_manifest_refs " <>
          "SET inserted_at = (now() AT TIME ZONE 'utc') - make_interval(days => $2) " <>
          "WHERE sha256 = $1 RETURNING inserted_at",
        [sha, days]
      )

    at
  end

  defp last_named_at(sha), do: sha |> ref_row() |> List.last()

  defp ref_row(sha) do
    %{rows: [row]} =
      Portal.Repo.query!(
        "SELECT first_sequence, last_named_at FROM precompiled_manifest_refs WHERE sha256 = $1",
        [sha]
      )

    row
  end

  defp age_last_named_at(sha, hours) do
    Portal.Repo.query!(
      "UPDATE precompiled_manifest_refs " <>
        "SET last_named_at = (now() AT TIME ZONE 'utc') - make_interval(hours => $2) " <>
        "WHERE sha256 = $1",
      [sha, hours]
    )
  end

  defp assert_named_now(sha) do
    [_, at] = ref_row(sha)
    assert abs(NaiveDateTime.diff(NaiveDateTime.utc_now(), at)) <= 5
  end
end
