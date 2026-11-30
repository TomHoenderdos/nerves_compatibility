defmodule Portal.BuilderDrainTest do
  # A builder deploy waits for this node's builder queues to drain. A job
  # whose process hung there (a `docker kill` that never returned) stayed in
  # its producer's running list long after Lifeline had rescued its row and
  # another node had retried it, and the drain waited for it until the
  # deploy timed out. Only a row still executing under this very producer
  # is waited for; the rest are reported, never killed.
  use Portal.DataCase, async: false

  import ExUnit.CaptureIO

  alias Portal.BuilderDrain
  alias Portal.Repo

  @node "portal@builder-a"
  @uuid "11111111-1111-1111-1111-111111111111"

  defp job(state, attempted_by, args \\ %{"package" => "jason", "version" => "1.4.1"}) do
    Repo.insert!(%Oban.Job{
      worker: "Portal.Workers.Build",
      queue: "builds",
      state: state,
      args: args,
      attempt: 1,
      max_attempts: 3,
      attempted_at: DateTime.utc_now(),
      attempted_by: attempted_by
    })
  end

  defp check(running, extra \\ %{}) do
    fn _queue ->
      Map.merge(%{paused: true, running: running, node: @node, uuid: @uuid}, extra)
    end
  end

  test "nothing running is drained" do
    assert %{drained: true, waiting: [], orphans: []} =
             BuilderDrain.status([:builds], check: check([]))
  end

  test "a queue that is not paused is not drained" do
    assert %{drained: false} = BuilderDrain.status([:builds], check: check([], %{paused: false}))
  end

  test "a queue without a producer is not drained" do
    assert %{drained: false} = BuilderDrain.status([:builds], check: fn _ -> nil end)
  end

  test "a job still executing under this producer is waited for" do
    live = job("executing", [@node, @uuid])

    assert %{drained: false, waiting: [id], orphans: []} =
             BuilderDrain.status([:builds], check: check([live.id]))

    assert id == live.id
  end

  test "a job rescued and retried by another node is an orphan, not a wait" do
    elsewhere = job("executing", ["portal@builder-b", "22222222-2222-2222-2222-222222222222"])
    rescued = job("available", [@node, @uuid])
    gone = %{id: 999_999_999}

    assert %{drained: true, waiting: [], orphans: orphans} =
             BuilderDrain.status([:builds], check: check([elsewhere.id, rescued.id, gone.id]))

    assert orphans |> Enum.map(& &1.id) |> Enum.sort() ==
             Enum.sort([elsewhere.id, rescued.id, gone.id])

    assert Enum.find(orphans, &(&1.id == gone.id)).state == "missing"
    assert Enum.find(orphans, &(&1.id == rescued.id)).state == "available"
  end

  # The same node restarted: its producer has a new uuid.
  test "a job executing under an earlier producer of this node is an orphan" do
    old = job("executing", [@node, "33333333-3333-3333-3333-333333333333"])

    assert %{drained: true, orphans: [%{id: id}]} =
             BuilderDrain.status([:builds], check: check([old.id]))

    assert id == old.id
  end

  test "one live job keeps the drain waiting whatever the orphans" do
    live = job("executing", [@node, @uuid])
    orphan = job("retryable", [@node, @uuid])

    assert %{drained: false, waiting: [_], orphans: [_]} =
             BuilderDrain.status([:builds], check: check([live.id, orphan.id]))
  end

  test "report prints the verdict first and one line per orphan naming its container" do
    orphan = job("available", ["portal@builder-b", "x"])

    out =
      capture_io(fn ->
        assert BuilderDrain.report([:builds], check: check([orphan.id])) == :ok
      end)

    assert ["true", line] = String.split(out, "\n", trim: true)
    assert line =~ "orphan queue=builds job=#{orphan.id}"
    assert line =~ "worker=Portal.Workers.Build"
    assert line =~ "state=available"
    assert line =~ "container=ncc-jason-1.4.1-*"
  end

  test "report prints false while a job runs" do
    live = job("executing", [@node, @uuid])

    out =
      capture_io(fn -> BuilderDrain.report([:builds], check: check([live.id])) end)

    assert out == "false\n"
  end

  # Oban's pause is a pg_notify through the repo's pool, which answers :ok
  # even when the pool had no connection to send it on. A queue the deploy
  # paused that still runs is named, so the deploy can send the pause again.
  test "a queue that still runs is named as unpaused" do
    assert %{drained: false, unpaused: ["builds"]} =
             BuilderDrain.status([:builds], check: check([], %{paused: false}))

    out =
      capture_io(fn ->
        BuilderDrain.report([:builds], check: check([], %{paused: false}))
      end)

    assert out == "false\nunpaused builds\n"
  end

  test "a queue without a producer is not named as unpaused" do
    assert %{drained: false, unpaused: []} =
             BuilderDrain.status([:builds], check: fn _ -> nil end)
  end

  describe "a pool with no connection to spare" do
    # On 2026-11-30 a builder's pool had no connection for the drain's job
    # read for ten seconds: the read raised and the deploy failed. A pool
    # error is retried with a growing backoff, inside one budget for the
    # whole status call; past it, the pool's error is raised as before.
    setup do
      clock = :counters.new(1, [])
      test = self()

      sleep = fn ms ->
        send(test, {:slept, ms})
        :counters.add(clock, 1, ms)
      end

      %{clock: clock, sleep: sleep, now: fn -> :counters.get(clock, 1) end}
    end

    # Every backoff slept so far, in order.
    defp slept(acc \\ []) do
      receive do
        {:slept, ms} -> slept([ms | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    defp dropped do
      DBConnection.ConnectionError.exception(
        message:
          "connection not available and request was dropped from queue after 9877ms. " <>
            "This means requests are coming in and your connection pool cannot serve them fast enough.",
        reason: :queue_timeout
      )
    end

    # A job read whose calls go as `outcomes` says, `:fail` raising the
    # pool's error and `:ok` reading; every call past the list reads.
    defp scripted(outcomes) do
      {:ok, script} = Agent.start_link(fn -> outcomes end)

      fn ids ->
        case Agent.get_and_update(script, &next_outcome/1) do
          :fail -> raise dropped()
          :ok -> BuilderDrain.fetch_rows(ids)
        end
      end
    end

    defp next_outcome([next | rest]), do: {next, rest}
    defp next_outcome([]), do: {:ok, []}

    @tag :capture_log
    test "a dropped job read is retried with a growing backoff", ctx do
      live = job("executing", [@node, @uuid])

      assert %{drained: false, waiting: [id]} =
               BuilderDrain.status([:builds],
                 check: check([live.id]),
                 fetch: scripted([:fail, :fail]),
                 sleep: ctx.sleep,
                 now: ctx.now
               )

      assert id == live.id
      assert_received {:slept, 250}
      assert_received {:slept, 500}
      refute_received {:slept, _}
    end

    @tag :capture_log
    test "a pool that stays exhausted past the budget raises the pool's error", ctx do
      live = job("executing", [@node, @uuid])

      assert_raise DBConnection.ConnectionError, ~r/dropped from queue/, fn ->
        BuilderDrain.status([:builds],
          check: check([live.id]),
          fetch: fn _ids -> raise dropped() end,
          retry_ms: 5_000,
          sleep: ctx.sleep,
          now: ctx.now
        )
      end

      # 250 + 500 + 1000 + 2000; the next backoff, 4000, would end past 5000.
      assert :counters.get(ctx.clock, 1) == 3_750
    end

    @tag :capture_log
    test "the backoff stops growing at 4 s", ctx do
      live = job("executing", [@node, @uuid])

      assert_raise DBConnection.ConnectionError, fn ->
        BuilderDrain.status([:builds],
          check: check([live.id]),
          fetch: fn _ids -> raise dropped() end,
          retry_ms: 20_000,
          sleep: ctx.sleep,
          now: ctx.now
        )
      end

      assert slept() == [250, 500, 1_000, 2_000, 4_000, 4_000, 4_000, 4_000]
    end

    @tag :capture_log
    test "one budget covers every queue of a status call", ctx do
      live = job("executing", [@node, @uuid])

      assert_raise DBConnection.ConnectionError, fn ->
        BuilderDrain.status([:builds, :toolchain],
          check: check([live.id]),
          fetch: scripted([:fail, :fail, :ok, :fail, :fail]),
          retry_ms: 1_000,
          sleep: ctx.sleep,
          now: ctx.now
        )
      end

      # The first queue's read waited 250 + 500 ms; the second's gets the
      # 250 ms left, not a budget of its own (which would see it through).
      assert :counters.get(ctx.clock, 1) == 1_000
    end

    test "any other error is not retried", ctx do
      live = job("executing", [@node, @uuid])

      assert_raise RuntimeError, fn ->
        BuilderDrain.status([:builds],
          check: check([live.id]),
          fetch: fn _ids -> raise "boom" end,
          sleep: ctx.sleep,
          now: ctx.now
        )
      end

      refute_received {:slept, _}
    end
  end
end
