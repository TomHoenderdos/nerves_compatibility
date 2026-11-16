defmodule NccWorker.Portability.CallEdges do
  @moduledoc """
  Compile-time call edges (spec #108, sections 3 and 4.6): which closure
  members the package's compile reached, read from the edge files
  `:ncc_tracer_edges` and `:ncc_tracer` wrote (`NccWorker.Tracer.Report`'s
  `edges`).

  Per window (a closure member's compile, its native-pattern quiet interval
  and, for a rebar3 member, its child VM), `direct` is what it reached: a
  member whose code ran (a call counter, a load, a reload), a member whose
  module it looked up, whose dirs it read, whose application it named;
  every member (`:all`) after a version-bearing listing, a program that is
  not Mix's rebar3 run, or a rebar3 run without a whole child edge file.
  `absent` are the names it looked up that nothing defines. A member is
  `loud` when its window left state a later window can read (a surviving
  process, a named ETS table, the OS environment, a persistent term, a
  registered name, the logger or compiler config), wrote the environment
  or the application env (the judge's `env_writes`, `config_writes`), ran
  a program, or ran code between windows.

  `reach*(X)` is `direct(X)`, every loud member compiled before `X`, and
  `reach*` of each of those, transitively (`reach/2`). The package's
  absent names are those of every window in `{P} ∪ reach*(P)`.

  The edges are `complete` only when every condition holds: an edge file
  with its start and end lines, one window line per closure member in
  order, no problem in any line (a lost pattern, an overflow, a cap, code
  or a lookup of no member, a program or code of no member between
  windows), and every stray child VM explained by a program. Anything else
  is incomplete, and incomplete edges change no verdict.
  """

  alias NccWorker.Tracer.Report

  @type t :: %{
          complete: boolean(),
          reason: String.t() | nil,
          direct: %{String.t() => MapSet.t() | :all},
          absent: %{String.t() => [String.t()]},
          looked: %{String.t() => [{String.t(), String.t()} | :many]},
          loud: MapSet.t(),
          order: [String.t()]
        }

  @max_names 4096

  @doc """
  The edges of `report` for the closure in its `closure` line, with
  `writers`, the apps the judge saw write the environment or the
  application env (each owner of an `env_writes` or `config_writes`
  observation: an app, or `:outside`, `:quiet` or `:wrapper`). Never raises.
  """
  @spec compute(Report.t(), [term()], (String.t() -> {:member, String.t()} | :ignore | :absent)) ::
          t()
  def compute(report, writers, resolve \\ fn _name -> :absent end)

  def compute(%Report{} = report, writers, resolve) do
    order = closure_order(report)

    with {:ok, edges} <- edges(report),
         {:ok, main} <- main_file(edges),
         :ok <- writers_known(writers),
         {:ok, by_app} <- windows(main, order),
         :ok <- strays(edges, by_app, order) do
      children = children(report, edges, resolve, MapSet.new(order))
      {direct, absent, loud} = per_app(by_app, children, order)

      %{
        complete: true,
        reason: nil,
        direct: direct,
        absent: absent,
        looked: looked(by_app, edges.children, resolve, order),
        loud: MapSet.union(loud, MapSet.new(writers ++ gap_owners(main), &to_string/1)),
        order: order
      }
    else
      {:incomplete, why} -> incomplete(order, why)
    end
  rescue
    e -> incomplete([], "edges unreadable: " <> Exception.message(e))
  end

  def compute(_report, _writers, _resolve), do: incomplete([], "no trace report")

  defp incomplete(order, why),
    do: %{
      complete: false,
      reason: why,
      direct: %{},
      absent: %{},
      looked: %{},
      loud: MapSet.new(),
      order: order
    }

  @doc """
  `reach*` of `app` (`:all`, or the members it reached, without itself),
  over complete edges `e` (`compute/2`).
  """
  @spec reach(t(), String.t()) :: MapSet.t() | :all
  def reach(%{complete: true} = e, app) do
    case walk([app], e, MapSet.new([app])) do
      :all -> :all
      seen -> MapSet.delete(seen, app)
    end
  end

  def reach(_e, _app), do: :all

  # Depth-first over direct edges and the loud members before each node.
  defp walk([], _e, seen), do: seen

  defp walk([app | rest], e, seen) do
    case Map.get(e.direct, app, :all) do
      :all ->
        :all

      direct ->
        next =
          direct
          |> MapSet.union(loud_before(e, app))
          |> Enum.reject(&MapSet.member?(seen, &1))

        walk(next ++ rest, e, MapSet.union(seen, MapSet.new(next)))
    end
  end

  defp loud_before(e, app) do
    {before, _} = Enum.split_while(e.order, &(&1 != app))
    before |> Enum.filter(&MapSet.member?(e.loud, &1)) |> MapSet.new()
  end

  @doc """
  The names nothing defined that the package's compile, or any window it
  reached, looked up: `:many` past #{@max_names} or when a line was cut.
  """
  @spec absent(t(), String.t(), MapSet.t() | :all) :: [String.t()] | :many
  def absent(%{complete: true} = e, app, reached) when is_struct(reached, MapSet) do
    names =
      [app | MapSet.to_list(reached)]
      |> Enum.flat_map(&Map.get(e.absent, &1, []))

    cond do
      :many in names -> :many
      length(Enum.uniq(names)) > @max_names -> :many
      true -> names |> Enum.uniq() |> Enum.sort()
    end
  end

  def absent(_e, _app, _reached), do: :many

  @doc """
  Every module name the package's compile, or any window it reached, looked
  up, other than the package's own and the toolchain's: those nothing
  defined (`absent/3`) and those a closure member defined. What a client
  holds a drifted member's modules against. `:many` past #{@max_names}.
  """
  @spec names(t(), String.t(), MapSet.t() | :all) :: [String.t()] | :many
  def names(%{complete: true} = e, app, reached) when is_struct(reached, MapSet) do
    looked =
      [app | MapSet.to_list(reached)]
      |> Enum.flat_map(&Map.get(e.looked, &1, []))

    with absent when is_list(absent) <- absent(e, app, reached),
         false <- :many in looked do
      names = absent ++ for({name, member} <- looked, member != app, do: name)
      names = names |> Enum.uniq() |> Enum.sort()
      if length(names) > @max_names, do: :many, else: names
    else
      _ -> :many
    end
  end

  def names(_e, _app, _reached), do: :many

  # Per app, the looked-up names a member defined, as `{name, member}`: the
  # Mix VM's lines and a child VM's name facts the resolver gave a member.
  defp looked(by_app, children, resolve, order) do
    Map.new(order, fn app ->
      main =
        by_app
        |> Map.get(app, [])
        |> Enum.flat_map(fn
          %{"looked_truncated" => true} -> [:many]
          %{"looked" => pairs} when is_list(pairs) -> for [n, m] <- pairs, do: {n, m}
          _ -> [:many]
        end)

      child =
        case Map.get(children, app) do
          %{facts: facts} ->
            for %{"kind" => "name", "name" => name} <- facts,
                is_binary(name),
                not String.starts_with?(name, "app:"),
                {:member, m} <- [resolve.(name)],
                do: {name, m}

          _ ->
            []
        end

      {app, main ++ child}
    end)
  end

  # --- reading -------------------------------------------------------------

  defp closure_order(%Report{closure: %{"deps" => deps}}) when is_list(deps),
    do: for(%{"app" => app} when is_binary(app) <- deps, do: app)

  defp closure_order(_report), do: []

  defp edges(%Report{edges: %{main: _, children: _, problems: []} = edges}), do: {:ok, edges}
  defp edges(%Report{edges: %{problems: [why | _]}}), do: {:incomplete, why}
  defp edges(_report), do: {:incomplete, "no edge files"}

  defp main_file(%{main: nil}), do: {:incomplete, "no edge file of the Mix VM"}

  defp main_file(%{main: main}) do
    cond do
      main.problems != [] -> {:incomplete, hd(main.problems)}
      main.start == nil -> {:incomplete, "the edge file has no start line"}
      main.ending == nil -> {:incomplete, "the edge file has no end line"}
      problems(main.ending) != [] -> {:incomplete, hd(problems(main.ending))}
      gap = Enum.find(main.gaps, &(problems(&1) != [])) -> {:incomplete, hd(problems(gap))}
      (pre = pre_changes(main)) != [] -> {:incomplete, "before the first window: " <> hd(pre)}
      true -> {:ok, main}
    end
  end

  # What Mix's loading of the dependencies left that no window owns
  # (`:ncc_tracer_edges` pre_changes/2): exactly one `edges_pre` line, and
  # it must list nothing.
  defp pre_changes(main) do
    case for(%{"kind" => "edges_pre"} = l <- main.facts, do: l) do
      [%{"changed" => []}] -> []
      [%{"changed" => [why | _]}] when is_binary(why) -> [why]
      _ -> ["no single pre-window line"]
    end
  end

  # A write the judge could not place (outside every window, in a quiet
  # interval) may have set what any window read.
  defp writers_known(writers) do
    if Enum.any?(writers, &(&1 in [:outside, :quiet])),
      do: {:incomplete, "a write outside every window"},
      else: :ok
  end

  # One window line per closure member, in the closure's order; quiet lines
  # join their member's. Any problem in any line is incomplete.
  defp windows(main, order) do
    windows = for %{"seg" => "window"} = l <- main.lines, do: l["app"]

    cond do
      windows != order ->
        {:incomplete, "edge windows do not match the closure"}

      bad = Enum.find(main.lines, &(problems(&1) != [] or not line_ok?(&1))) ->
        {:incomplete, "#{bad["app"]}: " <> (List.first(problems(bad)) || "malformed edge line")}

      true ->
        {:ok, Enum.group_by(main.lines, & &1["app"])}
    end
  end

  defp line_ok?(l) do
    is_binary(l["app"]) and is_map(l["reached"]) and is_list(l["absent"]) and is_list(l["all"]) and
      is_list(l["programs"]) and is_list(l["loud"]) and is_boolean(l["absent_truncated"])
  end

  defp problems(%{"problems" => problems}) when is_list(problems), do: problems
  defp problems(_line), do: ["malformed edge line"]

  # A child VM of an app outside the closure was started by some program
  # (elixir_make's `erl -eval`): only a window that ran a program, which
  # already reaches every member and is loud, explains it.
  defp strays(edges, by_app, order) do
    strays = Map.keys(edges.children) -- order
    programs? = Enum.any?(Map.values(by_app), &Enum.any?(&1, fn l -> other_programs(l) != [] end))

    if strays == [] or programs?,
      do: :ok,
      else: {:incomplete, "a child VM no window explains: " <> Enum.join(strays, ", ")}
  end

  defp gap_owners(main),
    do: for(%{"owners" => owners} <- main.gaps, o <- List.wrap(owners), is_binary(o), do: o)

  # --- per app -----------------------------------------------------------

  defp per_app(by_app, children, order) do
    Enum.reduce(order, {%{}, %{}, MapSet.new()}, fn app, {direct, absent, loud} ->
      lines = Map.get(by_app, app, [])
      {d, a, l} = app_edges(app, lines, Map.get(children, app))

      {Map.put(direct, app, d), Map.put(absent, app, a),
       if(l, do: MapSet.put(loud, app), else: loud)}
    end)
  end

  defp app_edges(app, lines, child) do
    reached =
      lines |> Enum.flat_map(&Map.keys(&1["reached"])) |> MapSet.new() |> MapSet.delete(app)

    all? = Enum.any?(lines, &(&1["all"] != []))
    absent = lines |> Enum.flat_map(&absent_of/1)
    loud? = Enum.any?(lines, &(&1["loud"] != []))
    programs? = Enum.any?(lines, &(other_programs(&1) != []))
    rebar3? = Enum.any?(lines, &(rebar3_programs(&1) != []))

    case {all? or programs?, child_edges(app, child, rebar3?)} do
      {true, {_direct, child_absent}} ->
        {:all, absent ++ child_absent, loud? or programs?}

      {false, {:all, child_absent}} ->
        {:all, absent ++ child_absent, loud?}

      {false, {child_direct, child_absent}} ->
        {MapSet.union(reached, child_direct), absent ++ child_absent, loud?}
    end
  end

  defp absent_of(%{"absent_truncated" => true}), do: [:many]
  defp absent_of(%{"absent" => names}), do: Enum.filter(names, &is_binary/1)

  defp other_programs(l), do: Enum.reject(l["programs"], &match?(%{"rebar3" => true}, &1))
  defp rebar3_programs(l), do: Enum.filter(l["programs"], &match?(%{"rebar3" => true}, &1))

  # A window that ran rebar3 needs its child VM's edges, whole: a child
  # writes every fact as it comes and a `mark` at each compile's return
  # (`:ncc_tracer_edges` child_open/3), so its edges count only when its
  # last mark covers every compile its trace recorded and no fact is a
  # problem. A child that ran a program, listed every version or could not
  # be read reached every member: `{:all, absent}`. Each looked-up name is
  # resolved here (`resolve`): a closure member's beam is that member, the
  # toolchain's is nothing, anything else is absent. A child is a VM of its
  # own: whatever it reached it cannot leave behind in the Mix VM, so an
  # unusable one is never loud.
  defp child_edges(_app, nil, false), do: {MapSet.new(), []}
  defp child_edges(_app, nil, true), do: {:all, []}
  defp child_edges(_app, {:all, absent}, _rebar3?), do: {:all, absent}
  defp child_edges(_app, {:ok, direct, absent}, _rebar3?), do: {direct, absent}

  # Every closure child VM's edges, by app.
  defp children(report, edges, resolve, members) do
    Map.new(edges.children, fn {app, file} ->
      {app, child(app, file, Map.get(report.children, app), resolve, members)}
    end)
  end

  defp child(app, file, traced, resolve, members) do
    {direct, absent} =
      Enum.reduce(file.facts, {MapSet.new(), []}, fn fact, acc ->
        fact(fact, acc, resolve, members)
      end)

    cond do
      file.problems != [] or file.start == nil -> {:all, []}
      not whole_child?(file.facts, traced) -> {:all, absent}
      true -> {:ok, MapSet.delete(direct, app), absent}
    end
  end

  # No fact that reaches everything, no mark with a problem, and the last
  # mark covering every compile the child's trace recorded.
  defp whole_child?(facts, traced) do
    compiles = length((traced && traced.compiles) || [])
    marks = for %{"kind" => "mark"} = m <- facts, do: m

    not Enum.any?(facts, &(&1["kind"] in ["problem", "all", "program"])) and
      Enum.all?(marks, &(problems(&1) == [])) and
      (compiles == 0 or match?(%{"compiles" => ^compiles}, List.last(marks)))
  end

  # Only closure members are edges. A touch the tracer mapped is always
  # one; an application resource looked up by name (`app:<name>`) counts
  # for a member's application and is the toolchain's otherwise (OTP's
  # `.app` files: rebar3 starts ssl and inets for itself).
  defp fact(%{"kind" => "touch", "member" => m}, {d, a}, _r, members) when is_binary(m),
    do: {put_member(d, m, members), a}

  defp fact(%{"kind" => "name", "name" => "app:" <> m}, {d, a}, _r, members),
    do: {put_member(d, m, members), a}

  defp fact(%{"kind" => "name", "name" => name}, {d, a}, resolve, members) when is_binary(name) do
    case resolve.(name) do
      {:member, m} -> {put_member(d, m, members), a}
      :ignore -> {d, a}
      :absent -> {d, [name | a]}
    end
  end

  defp fact(_fact, acc, _r, _members), do: acc

  defp put_member(d, m, members),
    do: if(MapSet.member?(members, m), do: MapSet.put(d, m), else: d)
end
