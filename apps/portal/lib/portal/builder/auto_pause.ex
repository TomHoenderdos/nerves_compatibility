defmodule Portal.Builder.AutoPause do
  @moduledoc """
  Takes this node off a build queue while a node-local precondition fails
  (disk floor, egress filter, memory limit, noexec scratch, docker down), and
  puts it back once the check passes again.

  Snoozing each refused job alone let one failing node take and snooze hundreds
  of jobs while others sat idle. So the build workers hand a refusal to
  `defer/3`: the job snoozes briefly, so another node takes it, and the queue
  pauses on this node alone (`local_only`). Every minute this process re-tests
  the checks of the queues it holds (`probe/1`, in a separate process) and
  resumes those that pass. Without this process a refused job snoozes 15
  minutes. A missing image pauses its queue only while docker does not answer
  (`defer_image/2`): one missing image is one toolchain's, not the node's.

  ## Only its own pause

  An operator's pause, Oban Web's, and the builder deploy's drain must never be
  undone here.

    * It pauses only a running queue; one already paused stays its pauser's.
    * It listens on Oban's `:signal` channel through the same notifier as the
      producers, so it sees signals in the order they apply them. Its own carry
      its tag and an id and stay pending until they come back. Any other pause
      of a held queue (or of all queues), or another resume after its own
      pause, ends the hold for good.
    * Someone else's signal that comes back while one of its own is pending was
      applied first; if its own undoes theirs, it sends theirs again.
    * The builder deploy calls `let_go/2` before it pauses and waits for the
      answer, so every earlier resume has been sent. The queues are then not
      taken again until someone else resumes them or the node restarts.
      `held_queues/0` tells the deploy which pauses are not an operator's.
    * A crash gives back the queues it holds (`terminate/2`).

  ## A resume counts once the queue runs

  Oban answers `:ok` to a pause or resume even when the repo pool had no
  connection to send the `pg_notify`. A lost resume would leave a queue paused
  with no holder, and the next deploy would refuse it as an operator's pause.
  So a resumed queue stays held until `Oban.check_queue/1` shows it running;
  it is resent up to three times, then logged as an error and held again.

  ## Admin page

  Each node gossips what it holds on `:ncc_auto_pause` and keeps peers' state
  for `:peer_ttl_ms`; `cluster/1` answers for the fleet on the Builders tab.
  """

  use GenServer

  require Logger

  alias Portal.Builder

  @typedoc "A node-local precondition of a build, which `probe/1` re-tests."
  @type check ::
          {:disk, mode :: String.t() | nil}
          | :scratch_exec
          | :egress
          | :memory_limit
          | :docker

  @type entry :: %{
          node: String.t(),
          queue: String.t(),
          reason: String.t(),
          since: DateTime.t() | nil
        }

  # Long enough not to spin on the last node left; short enough that another
  # node takes the job soon.
  @short_snooze 60
  @long_snooze 900
  @interval_ms :timer.minutes(1)
  @call_timeout_ms 5_000
  # A hung probe (a `df` on a stuck mount) is killed after this.
  @probe_timeout_ms :timer.minutes(3)
  @pending_ttl_ms 30_000
  @resume_sends 3
  @let_go_timeout_ms :timer.minutes(1)
  @channel :ncc_auto_pause

  @doc """
  Starts the server, or returns `:ignore` while Oban runs in testing mode.

  Options: `:name`, `:enabled`, `:oban` (the instance, `Oban`), `:node`
  (default the instance's), `:interval_ms`, `:peer_ttl_ms`, and for tests
  `:tag` (its signals' tag), `:probe` (`probe/1`) and `:ops`, a map of
  `check_queue`, `signal`, `listen` and `gossip` functions that replace the
  Oban calls.
  """
  def start_link(opts \\ []) do
    if Keyword.get_lazy(opts, :enabled, &oban_running?/0) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  defp oban_running? do
    :portal |> Application.get_env(Oban, []) |> Keyword.get(:testing, :disabled) == :disabled
  end

  @doc """
  The check a builder refusal names, `mode` being the build's
  (`Portal.Builder.build/2`), or nil when the refusal is not a node-local one.
  """
  @spec check_for(term(), String.t() | nil) :: check() | nil
  def check_for({:insufficient_disk, _free, _needed}, mode), do: {:disk, mode}
  def check_for(:scratch_noexec, _mode), do: :scratch_exec
  def check_for(:egress_filter_missing, _mode), do: :egress
  def check_for(:build_memory_limit_missing, _mode), do: :memory_limit
  def check_for(_reason, _mode), do: nil

  @doc """
  The outcome of a job refused on this node for `check`: pauses `queue` on
  this node and snoozes the job #{@short_snooze} s, or snoozes it
  #{@long_snooze} s when the queue could not be paused here.
  """
  @spec defer(String.t() | nil, check(), GenServer.server()) :: {:snooze, pos_integer()}
  def defer(queue, check, server \\ __MODULE__)

  def defer(queue, check, server) when is_binary(queue) do
    case call(server, {:hold, queue, check}, :unavailable) do
      :paused -> {:snooze, @short_snooze}
      :unavailable -> {:snooze, @long_snooze}
    end
  end

  def defer(_queue, _check, _server), do: {:snooze, @long_snooze}

  @doc """
  The outcome of a job whose image has no digest on this node
  (`Portal.Builder.image_digest/1`): `defer/3` for `:docker` when the docker
  daemon does not answer, which no job here can build without. When it
  answers, only this one image is missing (a toolchain this node does not
  configure, say), and pausing the queue would stop every other toolchain's
  builds here as well, for as long as the image stays missing: the job
  snoozes #{@long_snooze} s and the queue keeps running.
  """
  @spec defer_image(String.t() | nil, GenServer.server()) :: {:snooze, pos_integer()}
  def defer_image(queue, server \\ __MODULE__) do
    case probe(:docker) do
      :ok -> {:snooze, @long_snooze}
      {:error, _} -> defer(queue, :docker, server)
    end
  end

  @doc """
  The queues this process holds paused on this node, and those it resumed
  that do not run yet, for the builder deploy.
  """
  @spec held_queues(GenServer.server()) :: [String.t()]
  def held_queues(server \\ __MODULE__), do: call(server, :held_queues, [])

  @doc """
  Ends this process's hold on `queues`, which the builder deploy is about to
  pause: it never resumes them after this, nor takes them again until
  someone else resumes them.

  Answers `:ok` once this process has handled it, so every resume it
  decided on earlier has been sent, or when no such process runs here.
  Exits when it does not answer within a minute: the deploy must then not
  pause and drain, because a resume of its own could still land after.
  """
  @spec let_go([atom() | String.t()], GenServer.server()) :: :ok
  def let_go(queues, server \\ __MODULE__) do
    timeout = Application.get_env(:portal, __MODULE__, [])[:let_go_timeout_ms]

    GenServer.call(
      server,
      {:let_go, Enum.map(queues, &to_string/1)},
      timeout || @let_go_timeout_ms
    )
  catch
    :exit, {:noproc, _call} -> :ok
  end

  @doc "Every queue paused by this module on any node heard from lately, by node and queue."
  @spec cluster(GenServer.server()) :: [entry()]
  def cluster(server \\ __MODULE__), do: call(server, :cluster, [])

  defp call(server, message, fallback) do
    GenServer.call(server, message, @call_timeout_ms)
  catch
    :exit, _ -> fallback
  end

  @doc """
  `:ok` when `check` holds on this node now, as `Portal.Builder.build/2`'s
  own preflight would find it.
  """
  @spec probe(check()) :: :ok | {:error, term()}
  def probe({:disk, mode}), do: Builder.check_disk(mode)
  def probe(:scratch_exec), do: Builder.check_scratch_exec()
  def probe(:egress), do: Builder.check_egress()
  def probe(:memory_limit), do: Builder.check_memory_limit()

  def probe(:docker) do
    check =
      Application.get_env(:portal, __MODULE__, [])[:docker_check] || (&Builder.check_docker/0)

    case check.() do
      {:ok, _version} -> :ok
      error -> error
    end
  end

  @doc "What `check` failing means, for the log and the admin page."
  @spec describe(check()) :: String.t()
  def describe({:disk, mode}),
    do: "less than #{gb(Builder.min_free_bytes(mode))} GB free on the scratch disk"

  def describe(:scratch_exec), do: "the scratch root cannot execute files (mounted noexec?)"
  def describe(:egress), do: "the build egress filter is missing"
  def describe(:memory_limit), do: "no build memory limit is set"
  def describe(:docker), do: "the docker daemon does not answer"

  defp gb(bytes), do: Float.round(bytes / 1024 / 1024 / 1024, 1)

  @impl GenServer
  def init(opts) do
    oban = Keyword.get(opts, :oban, Oban)
    interval_ms = Keyword.get(opts, :interval_ms, @interval_ms)
    tag = Keyword.get_lazy(opts, :tag, fn -> Base.encode16(:crypto.strong_rand_bytes(8)) end)
    ops = Map.merge(oban_ops(oban, tag), Keyword.get(opts, :ops, %{}))

    :ok = ops.listen.()
    schedule(interval_ms)

    {:ok,
     %{
       node: Keyword.get_lazy(opts, :node, fn -> oban |> Oban.config() |> Map.fetch!(:node) end),
       tag: tag,
       ops: ops,
       probe: Keyword.get(opts, :probe, &probe/1),
       interval_ms: interval_ms,
       peer_ttl_ms: Keyword.get(opts, :peer_ttl_ms, 3 * interval_ms),
       held: %{},
       # queue => own signals not yet back, oldest first
       pending: %{},
       # queues handed to the deploy by `let_go/2`
       kept: %{},
       # resumed, not yet seen running
       resuming: %{},
       next_id: 1,
       probing: nil,
       peers: %{}
     }}
  end

  # `Oban.pause_queue/2` cannot carry a tag, so send its signal with two extra
  # keys the producers ignore.
  defp oban_ops(oban, tag) do
    %{
      check_queue: fn queue ->
        try do
          Oban.check_queue(oban, queue: queue)
        catch
          :exit, _ -> nil
        end
      end,
      signal: fn action, queue, id ->
        conf = Oban.config(oban)

        Oban.Notifier.notify(conf, :signal, %{
          action: action,
          queue: queue,
          ident: Oban.Config.to_ident(conf),
          auto_pause: tag,
          auto_pause_id: id
        })
      end,
      listen: fn -> Oban.Notifier.listen(oban, [:signal, @channel]) end,
      gossip: fn payload -> Oban.Notifier.notify(oban, @channel, payload) end
    }
  end

  @impl GenServer
  def handle_call({:hold, queue, _check}, _from, state) when is_map_key(state.held, queue),
    do: {:reply, :paused, state}

  def handle_call({:hold, queue, _check}, _from, state)
      when is_map_key(state.kept, queue),
      do: {:reply, :unavailable, state}

  def handle_call({:hold, queue, check}, _from, state) do
    case state.ops.check_queue.(queue) do
      %{paused: true} ->
        {:reply, :paused, state}

      %{paused: false} ->
        pause(queue, check, state)

      _no_producer_here ->
        {:reply, :unavailable, state}
    end
  end

  def handle_call(:held_queues, _from, state),
    do:
      {:reply, (Map.keys(state.held) ++ Map.keys(state.resuming)) |> Enum.uniq() |> Enum.sort(),
       state}

  def handle_call({:let_go, queues}, _from, state) do
    state =
      Enum.reduce(queues, state, fn queue, state ->
        state
        |> stop_resuming(queue)
        |> release(queue, "the builder deploy takes the pause over")
      end)

    {:reply, :ok, %{state | kept: Map.merge(state.kept, Map.new(queues, &{&1, true}))}}
  end

  def handle_call(:cluster, _from, state) do
    own = Enum.map(state.held, fn {queue, held} -> entry(state.node, queue, held) end)

    peers =
      Enum.flat_map(state.peers, fn {node, %{held: held}} ->
        Enum.map(held, &Map.put(&1, :node, node))
      end)

    {:reply, Enum.sort_by(own ++ peers, &{&1.node, &1.queue}), state}
  end

  @impl GenServer
  def handle_info(:tick, state) do
    state = state |> expire_pending() |> expire_peers() |> confirm_resumes() |> start_probe()
    if state.held != %{}, do: announce(state)
    schedule(state.interval_ms)
    {:noreply, state}
  end

  def handle_info({:probed, ref, passing}, %{probing: %{ref: ref, monitor: monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    state = %{state | probing: nil}

    state =
      state.held
      |> Enum.filter(fn {_queue, held} -> held.check in passing end)
      |> Enum.reduce(state, fn {queue, held}, state -> resume(state, queue, held) end)

    {:noreply, state}
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{probing: %{monitor: monitor}} = state
      ) do
    Logger.warning("Auto-pause re-check stopped: #{inspect(reason)}")
    {:noreply, %{state | probing: nil}}
  end

  def handle_info(
        {:notification, :signal, %{"action" => action, "queue" => queue} = payload},
        state
      )
      when action in ["pause", "resume"] and is_binary(queue) do
    if payload["auto_pause"] == state.tag do
      state = come_back(state, queue, payload["auto_pause_id"])
      {:noreply, if(action == "resume", do: resume_came_back(state, queue), else: state)}
    else
      action = if action == "pause", do: :pause, else: :resume
      {:noreply, state |> stop_resuming(queue) |> free(queue, action) |> foreign(queue, action)}
    end
  end

  def handle_info({:notification, @channel, %{"node" => node, "held" => held}}, state)
      when is_binary(node) and is_list(held) and node != state.node do
    {:noreply, hear(state, node, held)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A crash would leave its queues paused with nobody to resume them. Only its
  # own holds, never someone else's pause.
  @impl GenServer
  def terminate(reason, _state) when reason in [:normal, :shutdown], do: :ok
  def terminate({:shutdown, _}, _state), do: :ok

  def terminate(reason, state) do
    Enum.each(Map.merge(state.resuming, state.held), fn {queue, held} ->
      Logger.warning(
        "Auto-pause stopping (#{inspect(reason)}); resuming queue #{queue} on this node " <>
          "(was: #{held.reason})"
      )

      state.ops.signal.(:resume, queue, 0)
    end)
  end

  defp pause(queue, check, state) do
    reason = describe(check)

    case send_signal(state, :pause, queue) do
      {:ok, state} ->
        Logger.warning(
          "Pausing queue #{queue} on this node until the check passes: #{reason}. " <>
            "Re-checked every #{div(state.interval_ms, 1000)} s."
        )

        held = %{check: check, reason: reason, since: DateTime.utc_now()}
        state = put_in(state.held[queue], held) |> stop_resuming(queue)
        announce(state)
        {:reply, :paused, state}

      {:error, error} ->
        Logger.error("Could not pause queue #{queue} on this node: #{inspect(error)}")
        {:reply, :unavailable, state}
    end
  end

  defp resume(state, queue, held) do
    case send_signal(state, :resume, queue) do
      {:ok, state} ->
        Logger.warning(
          "Resuming queue #{queue} on this node: the check passes again (was: #{held.reason})"
        )

        state = %{
          state
          | held: Map.delete(state.held, queue),
            resuming: Map.put(state.resuming, queue, Map.put(held, :sent, 1))
        }

        announce(state)
        state

      {:error, error} ->
        Logger.error("Could not resume queue #{queue} on this node: #{inspect(error)}")
        state
    end
  end

  defp resume_came_back(state, queue) when is_map_key(state.resuming, queue) do
    case state.ops.check_queue.(queue) do
      %{paused: false} -> stop_resuming(state, queue)
      _paused_or_no_answer -> state
    end
  end

  defp resume_came_back(state, _queue), do: state

  defp confirm_resumes(state) do
    Enum.reduce(state.resuming, state, fn {queue, resuming}, state ->
      case state.ops.check_queue.(queue) do
        %{paused: true} -> resume_again(state, queue, resuming)
        _running_or_gone -> stop_resuming(state, queue)
      end
    end)
  end

  defp resume_again(state, queue, %{sent: sent}) when sent < @resume_sends do
    Logger.warning(
      "Queue #{queue} on this node is still paused after its resume (the signal goes " <>
        "through the database pool, and is lost while the pool has no connection to " <>
        "spare); sending it again (#{sent + 1} of #{@resume_sends})"
    )

    case send_signal(state, :resume, queue) do
      {:ok, state} -> put_in(state.resuming[queue].sent, sent + 1)
      {:error, _error} -> state
    end
  end

  defp resume_again(state, queue, resuming) do
    Logger.error(
      "Could not confirm the resume of queue #{queue} on this node after " <>
        "#{@resume_sends} resumes: it is still paused (the database pool may have no " <>
        "connection to spare). Holding it again; the re-check resumes it again while " <>
        "its check passes (was: #{resuming.reason})"
    )

    held = Map.take(resuming, [:check, :reason, :since])
    state = %{state | resuming: Map.delete(state.resuming, queue)}
    state = put_in(state.held[queue], held)
    announce(state)
    state
  end

  defp stop_resuming(state, "*"), do: %{state | resuming: %{}}
  defp stop_resuming(state, queue), do: %{state | resuming: Map.delete(state.resuming, queue)}

  defp send_signal(state, action, queue) do
    id = state.next_id

    case state.ops.signal.(action, queue, id) do
      :ok ->
        sent = %{id: id, action: action, at: now_ms()}
        pending = Map.update(state.pending, queue, [sent], &(&1 ++ [sent]))
        {:ok, %{state | pending: pending, next_id: id + 1}}

      error ->
        {:error, error}
    end
  end

  # One of its own came back: it and everything before it is applied.
  defp come_back(state, queue, id) do
    pending =
      case Map.get(state.pending, queue, []) |> Enum.drop_while(&(&1.id != id)) do
        [_sent | later] when later != [] -> Map.put(state.pending, queue, later)
        _ -> Map.delete(state.pending, queue)
      end

    %{state | pending: pending}
  end

  # A failed deploy resumes its queues, which gives back what `let_go/2` kept.
  defp free(state, "*", :resume), do: %{state | kept: %{}}
  defp free(state, queue, :resume), do: %{state | kept: Map.delete(state.kept, queue)}
  defp free(state, _queue, :pause), do: state

  defp foreign(state, "*", action) do
    (Map.keys(state.held) ++ Map.keys(state.pending))
    |> Enum.uniq()
    |> Enum.reduce(state, &foreign(&2, &1, action))
  end

  defp foreign(state, queue, action) do
    pending = Map.get(state.pending, queue, [])

    if Map.has_key?(state.held, queue),
      do: foreign_on_held(state, queue, action, pending),
      else: foreign_on_free(state, queue, action, List.last(pending))
  end

  # Never resume what someone else paused.
  defp foreign_on_held(state, queue, :pause, _pending),
    do: release(state, queue, "someone else paused it as well")

  defp foreign_on_held(state, queue, :resume, []),
    do: release(state, queue, "someone else resumed it")

  # Their resume came before its own pending pause, which wins.
  defp foreign_on_held(state, _queue, :resume, _pending), do: state

  # Theirs came before an opposite signal of its own: repeat theirs so it stands.
  defp foreign_on_free(state, queue, action, %{action: own}) when own != action do
    Logger.warning(
      "Queue #{queue} on this node: someone else's #{action} came just before " <>
        "this node's own #{own}; repeating theirs"
    )

    case send_signal(state, action, queue) do
      {:ok, state} -> state
      {:error, _error} -> state
    end
  end

  defp foreign_on_free(state, _queue, _action, _last_own), do: state

  defp release(state, queue, why) do
    case Map.pop(state.held, queue) do
      {nil, _held} ->
        state

      {held, rest} ->
        Logger.warning(
          "Queue #{queue} on this node is no longer auto-paused: #{why}, so it is theirs " <>
            "to resume (was: #{held.reason})"
        )

        state = %{state | held: rest}
        announce(state)
        state
    end
  end

  defp expire_pending(state) do
    cutoff = now_ms() - @pending_ttl_ms

    pending =
      state.pending
      |> Enum.map(fn {queue, sent} -> {queue, Enum.reject(sent, &(&1.at <= cutoff))} end)
      |> Enum.reject(fn {_queue, sent} -> sent == [] end)
      |> Map.new()

    %{state | pending: pending}
  end

  defp start_probe(%{probing: %{pid: pid, monitor: monitor, at: at}} = state) do
    if now_ms() - at > @probe_timeout_ms do
      Logger.warning("Auto-pause re-check took over #{div(@probe_timeout_ms, 1000)} s; killed")
      Process.demonitor(monitor, [:flush])
      Process.exit(pid, :kill)
      %{state | probing: nil}
    else
      state
    end
  end

  defp start_probe(%{held: held} = state) when held == %{}, do: state

  defp start_probe(state) do
    server = self()
    probe = state.probe
    checks = state.held |> Map.values() |> Enum.map(& &1.check) |> Enum.uniq()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(server, {:probed, ref, Enum.filter(checks, &(safe_probe(probe, &1) == :ok))})
      end)

    %{state | probing: %{pid: pid, monitor: monitor, ref: ref, at: now_ms()}}
  end

  defp safe_probe(probe, check) do
    probe.(check)
  rescue
    e -> {:error, e}
  catch
    kind, value -> {:error, {kind, value}}
  end

  defp announce(state) do
    held =
      Enum.map(state.held, fn {queue, held} ->
        %{queue: queue, reason: held.reason, since: DateTime.to_iso8601(held.since)}
      end)

    changed()
    state.ops.gossip.(%{node: state.node, held: held})
  rescue
    _ -> :ok
  end

  defp hear(state, node, []) do
    if Map.has_key?(state.peers, node), do: changed()
    %{state | peers: Map.delete(state.peers, node)}
  end

  defp hear(state, node, held) do
    entries =
      for %{"queue" => queue, "reason" => reason} = entry <- held,
          is_binary(queue) and is_binary(reason) do
        %{queue: queue, reason: reason, since: parse_since(entry["since"])}
      end

    if get_in(state.peers, [node, :held]) != entries, do: changed()
    put_in(state.peers[node], %{held: entries, at: now_ms()})
  end

  defp expire_peers(state) do
    cutoff = now_ms() - state.peer_ttl_ms
    {stale, fresh} = Map.split_with(state.peers, fn {_node, peer} -> peer.at <= cutoff end)
    if stale != %{}, do: changed()
    %{state | peers: fresh}
  end

  defp parse_since(since) when is_binary(since) do
    case DateTime.from_iso8601(since) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp parse_since(_since), do: nil

  defp entry(node, queue, held),
    do: %{node: node, queue: queue, reason: held.reason, since: held.since}

  defp changed, do: Portal.AdminEvents.broadcast(:builders)

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp schedule(interval_ms), do: Process.send_after(self(), :tick, interval_ms)
end
