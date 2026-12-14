defmodule Portal.Oban.NodeSweep do
  @moduledoc """
  Oban plugin that queues this node's own `Portal.Workers.Sweep` once an
  hour, on the node's own queue (`Portal.NodeQueue`).

  Every disk needs its own sweep, and `Oban.Plugins.Cron` inserts on the
  leader only with one queue for all nodes. A leader fanning out per builder
  would have to learn the builders from the database and would miss one
  silently, so each node schedules its own. The plugin starts only where the
  node queue runs; the web host has none and starts nothing.

  Each tick is at `:minute` past the hour (default 23), recomputed from the
  wall clock so it never drifts. The sweep is unique per queue over its
  incomplete states, so a tick that finds the last one outstanding queues
  nothing and logs a warning naming it. A failed insert is logged and the
  next tick tries again.

  The tick at `:gc_hour` (default 02 UTC) also queues the node's nightly
  `Portal.Workers.ArtifactGc` on the same queue, unique the same way, before
  the web host's run (a Cron entry on `:remote`), whose mirror the builders feed.
  """

  @behaviour Oban.Plugin

  use GenServer

  require Logger

  alias Oban.Job
  alias Portal.NodeQueue
  alias Portal.Workers.{ArtifactGc, Sweep}

  @default_minute 23
  @default_gc_hour 2

  @impl Oban.Plugin
  def start_link(opts) do
    conf = Keyword.fetch!(opts, :conf)
    queue = Keyword.get_lazy(opts, :queue, &NodeQueue.name/0)

    if runs_queue?(conf, queue) do
      state = %{
        oban: conf.name,
        queue: queue,
        minute: Keyword.get(opts, :minute, @default_minute),
        gc_hour: Keyword.get(opts, :gc_hour, @default_gc_hour)
      }

      GenServer.start_link(__MODULE__, state, name: opts[:name])
    else
      :ignore
    end
  end

  @impl Oban.Plugin
  def validate(opts) do
    Enum.reduce_while(opts, :ok, fn
      {:conf, _conf}, :ok -> {:cont, :ok}
      {:name, _name}, :ok -> {:cont, :ok}
      {:queue, queue}, :ok when is_binary(queue) -> {:cont, :ok}
      {:minute, minute}, :ok when minute in 0..59 -> {:cont, :ok}
      {:gc_hour, hour}, :ok when hour in 0..23 -> {:cont, :ok}
      {key, value}, :ok -> {:halt, {:error, "invalid #{key}: #{inspect(value)}"}}
    end)
  end

  @impl GenServer
  def init(state), do: {:ok, schedule(state, nil)}

  @impl GenServer
  def handle_info(:tick, state) do
    tick(state.oban, state.queue, at: state.at, gc_hour: state.gc_hour)
    {:noreply, schedule(state, state.at)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc """
  Queues this hour's sweep on `queue` through the Oban instance `oban`, and
  the nightly artifact GC when the tick is aimed at (`:at`, default now) the
  hour `:gc_hour`. Always `:ok`: what went wrong is logged, and the next tick
  tries again.
  """
  @spec tick(Oban.name(), String.t(), keyword()) :: :ok
  def tick(oban, queue, opts \\ []) do
    at = Keyword.get_lazy(opts, :at, &DateTime.utc_now/0)
    queue_sweep(oban, queue)
    if at.hour == Keyword.get(opts, :gc_hour, @default_gc_hour), do: queue_gc(oban, queue)
    :ok
  end

  @doc """
  Milliseconds from `now` to the next `minute` past the hour after both `now`
  and `last`, the time the tick that just ran was aimed at (nil before the
  first). The timer runs on monotonic time and the target is on the wall
  clock, so a wall clock stepped back fires a tick early: counted from `now`
  alone, the next one would come seconds later, for the same hour.
  """
  @spec next_tick_ms(DateTime.t(), 0..59, DateTime.t() | nil) :: non_neg_integer()
  def next_tick_ms(%DateTime{} = now, minute, last \\ nil),
    do: DateTime.diff(next_tick(now, minute, last), now, :millisecond)

  defp next_tick(now, minute, last) do
    from = if last != nil and DateTime.compare(last, now) == :gt, do: last, else: now
    at = %{from | minute: minute, second: 0, microsecond: {0, 0}}
    if DateTime.compare(at, from) == :gt, do: at, else: DateTime.add(at, 3600, :second)
  end

  defp schedule(state, last) do
    now = DateTime.utc_now()
    at = next_tick(now, state.minute, last)
    Process.send_after(self(), :tick, DateTime.diff(at, now, :millisecond))
    Map.put(state, :at, at)
  end

  defp runs_queue?(conf, queue),
    do: Enum.any?(conf.queues, fn {name, _opts} -> to_string(name) == queue end)

  defp queue_sweep(oban, queue) do
    case Oban.insert(oban, Sweep.new(%{}, queue: queue)) do
      {:ok, %Job{conflict?: true} = last} ->
        Logger.warning(
          "#{queue}: no sweep queued this hour, the last one (job #{last.id}) " <>
            "is still #{last.state}"
        )

      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.error("#{queue}: could not queue this hour's sweep: #{inspect(reason)}")
    end
  rescue
    exception ->
      Logger.error("#{queue}: could not queue this hour's sweep: #{Exception.message(exception)}")
  end

  defp queue_gc(oban, queue) do
    case Oban.insert(oban, ArtifactGc.new(%{}, queue: queue)) do
      {:ok, %Job{conflict?: true} = last} ->
        Logger.warning(
          "#{queue}: no artifact gc queued tonight, the last one (job #{last.id}) " <>
            "is still #{last.state}"
        )

      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.error("#{queue}: could not queue tonight's artifact gc: #{inspect(reason)}")
    end
  rescue
    exception ->
      Logger.error(
        "#{queue}: could not queue tonight's artifact gc: #{Exception.message(exception)}"
      )
  end
end
