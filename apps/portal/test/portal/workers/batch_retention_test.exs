defmodule Portal.Workers.BatchRetentionTest do
  use Portal.DataCase, async: false
  use Oban.Testing, repo: Portal.Repo

  import ExUnit.CaptureLog, only: [with_log: 2]

  alias Portal.Precompiled.{Batch, Batches}
  alias Portal.Workers.BatchRetention

  @moduletag :tmp_dir

  @day 86_400

  # A row as the signer writes one, with `inserted_at`, the column the rule
  # reads, set `age_seconds` back from now. Sequences grow with age in every
  # test, as they do in production.
  defp batch!(sequence, age_seconds) do
    now = DateTime.utc_now()

    Ash.create!(
      Batch,
      %{
        sequence: sequence,
        issued_at: now,
        expires_at: DateTime.add(now, 24, :hour),
        payload: ~s({"sequence":#{sequence}}),
        signatures: [],
        manifest_count: 0
      },
      action: :create,
      domain: Portal.Precompiled
    )

    Repo.query!("UPDATE precompiled_batches SET inserted_at = $1 WHERE sequence = $2", [
      NaiveDateTime.add(NaiveDateTime.utc_now(), -age_seconds, :second),
      sequence
    ])

    :ok
  end

  defp sequences do
    Repo.query!("SELECT sequence FROM precompiled_batches ORDER BY sequence").rows
    |> List.flatten()
  end

  # No pause unless a test asks for one.
  defp run(opts \\ []), do: BatchRetention.run(Keyword.put_new(opts, :pause_ms, 0))

  # The DELETE statements this process sends while `fun` runs, with how many
  # rows each removed.
  defp deletes(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        id,
        [:portal, :repo, :query],
        fn _event, _measurements, meta, _ ->
          if self() == me and meta.query =~ "DELETE FROM precompiled_batches" do
            {:ok, %{num_rows: rows}} = meta.result
            send(me, {:delete, rows})
          end
        end,
        nil
      )

    try do
      result = fun.()
      {result, collect_deletes([])}
    after
      :telemetry.detach(id)
    end
  end

  defp collect_deletes(acc) do
    receive do
      {:delete, rows} -> collect_deletes([rows | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Five minutes either side of the cutoff: a cutoff read from local time
  # instead of UTC would be off by the zone's offset and get one of them wrong.
  test "deletes the batches older than seven days and keeps the last seven days" do
    batch!(1, 30 * @day)
    batch!(2, 8 * @day)
    batch!(3, 7 * @day + 300)
    batch!(4, 7 * @day - 300)
    batch!(5, @day)
    batch!(6, 60)

    assert %{deleted: 3, more?: false} = run()
    assert sequences() == [4, 5, 6]
  end

  test "never deletes the newest batch, however old it is" do
    batch!(1, 40 * @day)
    batch!(2, 30 * @day)
    batch!(3, 20 * @day)

    assert %{deleted: 2} = run()
    assert sequences() == [3]

    # One row left, and it stays: an empty table would restart the sequence at 1.
    assert %{deleted: 0, statements: 1} = run()
    assert sequences() == [3]
  end

  test "an empty table is nothing to do" do
    assert %{deleted: 0, more?: false} = run()
    assert sequences() == []
  end

  test "the next batch continues from the newest row, after old ones went", %{tmp_dir: dir} do
    Portal.BatchHooks.signing_key!(dir)
    for sequence <- 1..3, do: batch!(sequence, (10 - sequence) * @day)

    run()
    assert sequences() == [3]

    assert {:ok, %Batch{sequence: 4}} = Portal.BatchHooks.build_and_sign()
    assert sequences() == [3, 4]
  end

  test "deletes oldest first, in statements of at most chunk_rows rows" do
    for sequence <- 1..7, do: batch!(sequence, (20 - sequence) * @day)
    batch!(8, 60)

    assert {%{deleted: 7, statements: 4, more?: false}, [2, 2, 2, 1]} =
             deletes(fn -> run(chunk_rows: 2) end)

    assert sequences() == [8]
  end

  # Rows written newest sequence first, so their order on disk is the reverse
  # of their sequences: a run cut short by its bound must still have taken
  # the lowest sequences, which is what keeps the deleted ones a prefix.
  test "a bounded run deletes the lowest sequences, whatever the rows' order on disk" do
    batch!(6, 60)
    for sequence <- 5..1//-1, do: batch!(sequence, (20 - sequence) * @day)

    assert %{deleted: 2, more?: true} = run(chunk_rows: 2, max_chunks: 1)
    assert sequences() == [3, 4, 5, 6]
  end

  test "by default a run stops after ten statements" do
    for sequence <- 1..12, do: batch!(sequence, (20 - sequence) * @day)
    batch!(13, 60)

    assert %{deleted: 10, statements: 10, more?: true} = run(chunk_rows: 1)
    assert sequences() == [11, 12, 13]
  end

  test "a full last chunk takes one more statement to see that nothing is left" do
    for sequence <- 1..4, do: batch!(sequence, (20 - sequence) * @day)
    batch!(5, 60)

    assert {%{deleted: 4, statements: 3}, [2, 2, 0]} = deletes(fn -> run(chunk_rows: 2) end)
  end

  test "stops after max_chunks statements and leaves the rest for the next run" do
    for sequence <- 1..7, do: batch!(sequence, (20 - sequence) * @day)
    batch!(8, 60)

    assert %{deleted: 4, statements: 2, more?: true} = run(chunk_rows: 2, max_chunks: 2)
    assert sequences() == [5, 6, 7, 8]

    assert %{deleted: 3, more?: false} = run(chunk_rows: 2, max_chunks: 2)
    assert sequences() == [8]
  end

  test "stops once its time budget is spent, after at least one statement" do
    for sequence <- 1..3, do: batch!(sequence, (20 - sequence) * @day)
    batch!(4, 60)

    assert %{deleted: 1, statements: 1, more?: true} = run(chunk_rows: 1, budget_ms: 0)
    assert sequences() == [2, 3, 4]
  end

  test "pauses between chunks" do
    for sequence <- 1..3, do: batch!(sequence, (20 - sequence) * @day)
    batch!(4, 60)

    started = System.monotonic_time(:millisecond)
    assert %{deleted: 3, statements: 2} = run(chunk_rows: 2, pause_ms: 150)
    assert System.monotonic_time(:millisecond) - started >= 150
  end

  # A batch signed while the run is between two statements: each statement
  # reads the newest sequence itself, so the new row is kept, and the row that
  # was the newest when the run began is old and no longer the newest, so it
  # goes like any other.
  test "a batch signed during the run is kept, and the table always has a newest row" do
    batch!(1, 30 * @day)
    batch!(2, 20 * @day)
    batch!(3, 10 * @day)

    me = self()
    id = {__MODULE__, make_ref()}
    signed = :atomics.new(1, [])

    :ok =
      :telemetry.attach(
        id,
        [:portal, :repo, :query],
        fn _event, _measurements, meta, _ ->
          if self() == me and meta.query =~ "DELETE FROM precompiled_batches" and
               :atomics.compare_exchange(signed, 1, 0, 1) == :ok do
            batch!(4, 0)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)

    assert %{deleted: 3} = run(chunk_rows: 1)
    assert sequences() == [4]
    assert Batches.latest().sequence == 4
  end

  test "logs what it deleted" do
    batch!(1, 30 * @day)
    batch!(2, 60)

    # The test config logs warnings only; this line is info.
    level = Logger.level()
    Logger.configure(level: :info)

    {_report, log} =
      try do
        with_log([level: :info], fn -> run() end)
      after
        Logger.configure(level: level)
      end

    assert log =~ "BatchRetention: deleted 1 precompiled batch inserted before "
  end

  describe "the job" do
    test "runs on the maintenance queue, once at a time, without retries" do
      opts = BatchRetention.__opts__()
      assert opts[:queue] == :maintenance
      assert opts[:max_attempts] == 1

      assert {:ok, %Oban.Job{conflict?: false}} = Oban.insert(BatchRetention.new(%{}))
      assert {:ok, %Oban.Job{conflict?: true}} = Oban.insert(BatchRetention.new(%{}))
    end

    test "perform deletes the old batches" do
      batch!(1, 30 * @day)
      batch!(2, 60)

      assert :ok = perform_job(BatchRetention, %{})
      assert sequences() == [2]
    end
  end

  describe "beta stream" do
    alias Portal.Precompiled.BetaBatch

    defp beta_batch!(sequence, age_seconds) do
      now = DateTime.utc_now()

      Ash.create!(
        BetaBatch,
        %{
          sequence: sequence,
          issued_at: now,
          expires_at: DateTime.add(now, 24, :hour),
          payload: ~s({"sequence":#{sequence}}),
          signatures: [],
          manifest_count: 0
        },
        action: :create,
        domain: Portal.Precompiled
      )

      Repo.query!("UPDATE precompiled_beta_batches SET inserted_at = $1 WHERE sequence = $2", [
        NaiveDateTime.add(NaiveDateTime.utc_now(), -age_seconds, :second),
        sequence
      ])
    end

    defp beta_sequences do
      Repo.query!("SELECT sequence FROM precompiled_beta_batches ORDER BY sequence").rows
      |> List.flatten()
    end

    test "deletes old beta rows but never the newest" do
      beta_batch!(1, 9 * @day)
      beta_batch!(2, 9 * @day)
      beta_batch!(3, 8 * @day)
      batch!(1, 9 * @day)
      batch!(2, 8 * @day)

      run()

      assert beta_sequences() == [3]
      assert sequences() == [2]
    end

    test "keeps recent beta rows" do
      beta_batch!(1, 8 * @day)
      beta_batch!(2, 1 * @day)

      run()

      assert beta_sequences() == [2]
    end
  end
end
