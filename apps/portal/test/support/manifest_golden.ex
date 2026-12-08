defmodule Portal.ManifestGolden do
  @moduledoc """
  The golden check of the manifest format 3 change (design slices P0 and
  P1), temporary.

  `Portal.Catalog` hands every manifest it renders in a test build to
  `observe/2`, with the plan it rendered from (`config/test.exs`,
  `:manifest_observer`). The golden is the format-2 document today's writer
  renders from that plan: `Portal.ManifestGolden.V2` is a verbatim copy of
  the format-2 render of `fb9b0bf9`. The check:

  - a format-2 render must equal the golden (slice P0: the copy is today's
    writer, on every fixture of the suite);
  - a format-3 render must equal `Portal.ManifestV3.from_v2(golden)`
    (slice P1: the new writer carries exactly the builds the old one did,
    in the same order, with `closure_only` exactly on the closure builds).

  It also checks the writer invariants of design 2.3 on the golden, list by
  list (I1-I6), and on the converted document. A mismatch raises in the
  rendering process and is kept; the suite ends with a summary line, and
  exits non-zero when any render mismatched, even one whose raise a caller
  swallowed.

  Fixtures name packages and runs with unique integers and random bytes, so
  a golden is computed in the same run from the same plan, not read from a
  file of an earlier run.
  """

  alias Portal.ManifestV3

  @table __MODULE__
  @options Compatibility.DeterministicBeams.options()

  @doc "Starts the counters and the end-of-suite summary (`test_helper.exs`)."
  def start do
    {:ok, _owner} =
      Agent.start(fn ->
        :ets.new(@table, [:named_table, :public, :set])
        :ets.insert(@table, [{:renders, 0}, {2, 0}, {3, 0}, {nil, 0}, {:mismatches, []}])
      end)

    ExUnit.after_suite(&report/1)
  end

  @doc """
  Runs `fun` with the check off in this process: for a test that forces a
  row to break an invariant, where today's writer would list the broken
  entry and the format-3 writer leaves it out.
  """
  def unchecked(fun) do
    Process.put({__MODULE__, :unchecked}, true)

    try do
      fun.()
    after
      Process.delete({__MODULE__, :unchecked})
    end
  end

  @doc "Checks `manifest` against the golden of `plan`; returns `manifest`."
  def observe(plan, manifest) do
    if Process.get({__MODULE__, :unchecked}), do: manifest, else: check(plan, manifest)
  end

  defp check(plan, manifest) do
    golden = __MODULE__.V2.render(plan)

    problems =
      case manifest do
        nil -> if golden == nil, do: [], else: [:missing]
        %{"format" => 2} -> diff(manifest, golden)
        %{"format" => 3} -> diff(manifest, ManifestV3.from_v2(golden))
        other -> [{:unknown_format, Map.get(other, "format")}]
      end

    problems = problems ++ invariants(plan, golden)
    count(manifest)

    if problems != [] do
      mismatch = %{package: plan.package, test: current_test(), problems: problems}
      :ets.insert(@table, {:mismatches, [mismatch | lookup(:mismatches)]})
      raise "manifest golden mismatch: #{inspect(mismatch, pretty: true, limit: :infinity)}"
    end

    manifest
  end

  @doc "How many renders were checked, by format, and the mismatches so far."
  def stats do
    %{
      renders: lookup(:renders),
      format_2: lookup(2),
      format_3: lookup(3),
      none: lookup(nil),
      mismatches: lookup(:mismatches)
    }
  end

  defp report(_suite) do
    %{mismatches: mismatches} = stats = stats()

    IO.puts(
      "\nmanifest golden: #{stats.renders} renders checked (#{stats.format_2} format 2, " <>
        "#{stats.format_3} format 3, #{stats.none} none), #{length(mismatches)} mismatches"
    )

    if mismatches != [] do
      IO.puts(inspect(Enum.reverse(mismatches), pretty: true, limit: :infinity))
      System.halt(1)
    end
  end

  defp count(manifest) do
    :ets.update_counter(@table, :renders, 1)
    :ets.update_counter(@table, manifest && manifest["format"], 1)
  rescue
    ArgumentError -> :ok
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  defp diff(same, same), do: []
  defp diff(manifest, expected), do: [{:differs, %{got: manifest, expected: expected}}]

  # Design 2.3 on the golden, list by list. The lists are the places of
  # today's writer, so this is the invariant the format-3 writer must keep
  # when it drops the lists.
  defp invariants(_plan, nil), do: []

  defp invariants(plan, %{"versions" => versions}) do
    list_problems =
      for {v, version} <- versions,
          {path, kind, sibling?} <- places(version),
          entry <- List.wrap(get_in(version, path)),
          problem <- entry_problems(entry, kind, sibling?),
          do: {v, path, problem, Map.get(entry, "target")}

    list_problems ++ closure_count(plan, versions)
  end

  defp places(version) do
    deterministic = Map.get(version, "deterministic") || %{}

    regular =
      for list <- ~w(builds builds_with_inputs builds_closure),
          do: [{[list], :regular, false}, {["deterministic", list], :regular, true}]

    nested =
      for object <- ["foreign_priv", "relocated"],
          kind = if(object == "foreign_priv", do: :foreign, else: :relocated),
          list <- ~w(builds builds_with_inputs builds_closure),
          do: [
            {[object, list], kind, false},
            {["deterministic", object, list], kind, true}
          ]

    unknown_deterministic =
      if Map.has_key?(deterministic, "relocated"),
        do: [{["deterministic", "relocated", "builds"], :none, true}],
        else: []

    List.flatten(regular ++ nested) ++
      [{["builds_host_native"], :host_native, false}] ++ unknown_deterministic
  end

  defp entry_problems(entry, kind, sibling?) do
    markers = markers(entry)
    options = options(entry)

    [
      markers != expected_markers(kind) && {:markers, markers, :in, kind},
      options_problem(sibling?, options),
      Map.has_key?(entry, "closure_only") && :closure_only_in_v2
    ]
    |> Enum.filter(& &1)
  end

  defp markers(entry) do
    [
      Map.get(entry, "target") == "host_native" && :host_native,
      foreign?(entry, Map.get(entry, "build")) && :foreign,
      Map.has_key?(entry, "relocation") && :relocated
    ]
    |> Enum.filter(& &1)
  end

  defp options(%{"build" => %{} = build}), do: Map.fetch(build, "erl_compiler_options")
  defp options(_entry), do: :error

  defp options_problem(true, options),
    do: if(valid_options?(options), do: false, else: {:sibling_options, options})

  defp options_problem(false, :error), do: false
  defp options_problem(false, options), do: {:options_outside_siblings, options}

  defp expected_markers(:regular), do: []
  defp expected_markers(kind), do: [kind]

  defp foreign?(entry, build) do
    Map.get(entry, "foreign_priv") not in [nil, []] or
      (is_map(build) and Map.has_key?(build, "foreign_priv_target"))
  end

  defp valid_options?({:ok, [_ | _] = options}), do: Enum.all?(options, &(&1 in @options))
  defp valid_options?(_options), do: false

  # I6: as many `builds_closure` entries as the plan has builds tagged
  # `:closure`, in the version lists and the siblings'.
  defp closure_count(plan, versions) do
    tagged =
      Enum.count(plan.builds ++ plan.deterministic, fn {tag, _build} ->
        tag == :closure or match?({_, :closure}, tag)
      end)

    listed =
      for {_v, version} <- versions,
          path <- [
            ["builds_closure"],
            ["foreign_priv", "builds_closure"],
            ["relocated", "builds_closure"],
            ["deterministic", "builds_closure"],
            ["deterministic", "foreign_priv", "builds_closure"]
          ],
          reduce: 0,
          do: (acc -> acc + length(List.wrap(get_in(version, path))))

    if tagged == listed, do: [], else: [{:closure_count, tagged: tagged, listed: listed}]
  end

  defp current_test do
    [self() | Process.get(:"$callers", [])]
    |> Enum.find_value(fn pid ->
      with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
           {ExUnit.Runner, %ExUnit.Test{module: module, name: name}} <-
             List.keyfind(dictionary, ExUnit.Runner, 0) do
        {module, name}
      else
        _ -> nil
      end
    end)
  end
end

defmodule Portal.ManifestGolden.V2 do
  @moduledoc """
  The format-2 render of `Portal.Catalog` at `fb9b0bf9` (`manifest/1`,
  `version_builds/1` and the `put_*` functions), copied verbatim but for
  `"format" => 2`, from the plan `Portal.Catalog` renders. The golden of
  `Portal.ManifestGolden`. Temporary.
  """

  def render(%{builds: [], host_native: [], deterministic: []}), do: nil

  def render(%{builds: builds, host_native: host_native, deterministic: deterministic}) do
    %{
      "format" => 2,
      "versions" =>
        builds
        |> Enum.group_by(fn {_list, {version, _at, _build}} -> version end)
        |> Map.new(fn {version, list} -> {version, version_builds(list)} end)
        |> put_host_native(host_native)
        |> put_deterministic(deterministic),
      "updated_at" =>
        (builds ++ deterministic ++ Enum.map(host_native, &{:host_native, &1}))
        |> Enum.map(fn {_list, {_version, at, _build}} -> at end)
        |> Enum.reject(&is_nil/1)
        |> Enum.max(DateTime, fn -> nil end)
        |> iso8601()
    }
  end

  defp put_deterministic(versions, deterministic) do
    deterministic
    |> Enum.group_by(fn {_list, {version, _at, _build}} -> version end)
    |> Enum.reduce(versions, fn {version, list}, acc ->
      lists = version_builds(list)

      Map.update(
        acc,
        version,
        %{"builds" => [], "deterministic" => lists},
        &Map.put(&1, "deterministic", lists)
      )
    end)
  end

  defp version_builds(list) do
    pick = fn tag ->
      for(
        {^tag, {_version, _at, build}} <- list,
        do: Map.drop(build, [:closure_only, :foreign, :relocated])
      )
      |> Enum.sort_by(&build_order/1)
    end

    %{"builds" => pick.(:plain)}
    |> put_list("builds_with_inputs", pick.(:checked))
    |> put_list("builds_closure", pick.(:closure))
    |> put_foreign_lists(pick)
    |> put_relocated_lists(pick)
  end

  defp put_relocated_lists(version, pick) do
    case {pick.({:relocated, :plain}), pick.({:relocated, :checked}),
          pick.({:relocated, :closure})} do
      {[], [], []} ->
        version

      {plain, checked, closure} ->
        lists =
          %{"builds" => plain}
          |> put_list("builds_with_inputs", checked)
          |> put_list("builds_closure", closure)

        Map.put(version, "relocated", lists)
    end
  end

  defp put_foreign_lists(version, pick) do
    case {pick.({:foreign, :plain}), pick.({:foreign, :checked}), pick.({:foreign, :closure})} do
      {[], [], []} ->
        version

      {plain, checked, closure} ->
        lists =
          %{"builds" => plain}
          |> put_list("builds_with_inputs", checked)
          |> put_list("builds_closure", closure)

        Map.put(version, "foreign_priv", lists)
    end
  end

  defp put_host_native(versions, host_native) do
    host_native
    |> Enum.group_by(fn {version, _at, _build} -> version end)
    |> Enum.reduce(versions, fn {version, list}, acc ->
      entries = list |> Enum.map(&elem(&1, 2)) |> Enum.sort_by(&host_native_order/1)

      Map.update(
        acc,
        version,
        %{"builds" => [], "builds_host_native" => entries},
        &Map.put(&1, "builds_host_native", entries)
      )
    end)
  end

  defp host_native_order(%{"build" => build}),
    do: {build["triple"], build["elixir"], build["otp"], build["run_id"] || ""}

  defp put_list(version, _key, []), do: version
  defp put_list(version, key, builds), do: Map.put(version, key, builds)

  defp build_order(%{"target" => target, "build" => build}),
    do: {target, build["elixir"], build["otp"], build["run_id"] || ""}

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
end
