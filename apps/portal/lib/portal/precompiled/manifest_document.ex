defmodule Portal.Precompiled.ManifestDocument do
  @moduledoc """
  The format-3 manifest document of one package (`PRECOMPILED_API.md`,
  "Manifest"), from the plan `Portal.Catalog.precompiled_manifest/1` builds:

      %{"format" => 3, "versions" => %{v => %{"builds" => [entry, ...]}}, "updated_at" => ...}

  One list per version holds every build of it. A client reads each entry's
  kind and mode from its own fields (`Portal.Precompiled.ManifestEntry`) and
  judges the kinds as tiers in this order: regular, host-native, foreign,
  relocated. The writer keeps the order a client's pick depends on: within
  a version the entries come by place (regular without inputs to check,
  with inputs to check, closure; host-native; the same three of foreign
  and then of relocated builds; then the same three of regular siblings
  and of foreign siblings), and within a place sorted by target, Elixir,
  OTP and run id (host-native ones by triple, Elixir, OTP and run id).

  Every entry goes through `Portal.Precompiled.ManifestEntry.render/2`; one
  that breaks an invariant is left out and logged with `Logger.error`, never
  served in another place.
  """

  require Logger

  alias Portal.Precompiled.{ManifestEntry, Manifests}

  @typedoc """
  A build as `Portal.Catalog` tags it: `{version, finished_at, build}`, the
  build a manifest entry with the writer's own atom keys (`:closure_only`,
  `:foreign`, `:relocated`).
  """
  @type build :: {String.t(), DateTime.t() | nil, map()}

  @typedoc """
  What one package's manifest lists. `builds` and `deterministic` are tagged
  with their place: `:plain`, `:checked` or `:closure`, wrapped as
  `{:foreign, tag}` or `{:relocated, tag}` for those kinds. `host_native`
  builds are untagged.
  """
  @type plan :: %{
          package: String.t(),
          builds: [{term(), build()}],
          host_native: [build()],
          deterministic: [{term(), build()}]
        }

  @lists [:plain, :checked, :closure]

  # Places in the order their entries are listed (design 3.3). No sibling
  # of a relocated build is ever served (`ManifestEntry.check/2`, I4); its
  # place is here so one is logged when it is left out.
  @places Enum.map(@lists, &{:builds, &1}) ++
            [:host_native] ++
            for(kind <- [:foreign, :relocated], tag <- @lists, do: {:builds, {kind, tag}}) ++
            Enum.map(@lists, &{:deterministic, &1}) ++
            for(kind <- [:foreign, :relocated], tag <- @lists, do: {:deterministic, {kind, tag}})

  @doc "The manifest of `plan`, nil when it lists nothing."
  @spec render(plan()) :: map() | nil
  def render(%{builds: [], host_native: [], deterministic: []}), do: nil

  def render(plan) do
    items = items(plan)
    known = MapSet.new(@places)

    {items, unknown} = Enum.split_with(items, fn {place, _build} -> place in known end)
    Enum.each(unknown, fn {place, build} -> dropped(plan.package, place, build, :unknown_tag) end)

    kept =
      for {place, listed} <- items,
          entry = entry(plan.package, place, listed),
          entry != nil,
          do: {place, listed, entry}

    %{
      "format" => Manifests.format(),
      "versions" => versions(plan, kept),
      "updated_at" =>
        kept
        |> Enum.map(fn {_place, {_version, at, _build}, _entry} -> at end)
        |> Enum.reject(&is_nil/1)
        |> Enum.max(DateTime, fn -> nil end)
        |> iso8601()
    }
  end

  defp items(plan) do
    Enum.map(plan.builds, fn {tag, build} -> {{:builds, tag}, build} end) ++
      Enum.map(plan.host_native, &{:host_native, &1}) ++
      Enum.map(plan.deterministic, fn {tag, build} -> {{:deterministic, tag}, build} end)
  end

  # Every version the plan lists keeps its `builds` key, even when an
  # invariant left all of its entries out.
  defp versions(plan, kept) do
    by_version = Enum.group_by(kept, fn {_place, {version, _at, _build}, _entry} -> version end)

    plan
    |> items()
    |> Enum.map(fn {_place, {version, _at, _build}} -> version end)
    |> Enum.uniq()
    |> Map.new(fn version ->
      {version, %{"builds" => version_entries(Map.get(by_version, version, []))}}
    end)
  end

  defp version_entries(kept) do
    by_place = Enum.group_by(kept, &elem(&1, 0), &elem(&1, 2))

    Enum.flat_map(@places, fn place ->
      by_place |> Map.get(place, []) |> Enum.sort_by(&order(place, &1))
    end)
  end

  defp entry(package, place, {_version, _at, build} = listed) do
    case ManifestEntry.render(place_of(place), build) do
      {:ok, entry} ->
        entry

      {:error, reason} ->
        dropped(package, place, listed, reason)
        nil
    end
  end

  defp place_of(:host_native), do: %{kind: :host_native, sibling: false, closure: false}

  defp place_of({source, tag}) do
    {kind, list} =
      case tag do
        {kind, list} -> {kind, list}
        list -> {:regular, list}
      end

    %{kind: kind, sibling: source == :deterministic, closure: list == :closure}
  end

  # Reads only what is there: the entry being logged may be one whose
  # `build` is no map, which is why it is left out.
  defp dropped(package, place, {version, _at, entry}, reason) do
    Logger.error(
      "manifest entry left out: package=#{package} version=#{version} " <>
        "place=#{inspect(place)} target=#{inspect(field(entry, "target"))} " <>
        "run_id=#{inspect(entry |> field("build") |> field("run_id"))} reason=#{inspect(reason)}"
    )
  end

  defp field(%{} = map, key), do: Map.get(map, key)
  defp field(_other, _key), do: nil

  # The sort within a place: target, Elixir, OTP, run id (host-native
  # builds by triple first). A client's pick takes the first of equal
  # builds, so this order decides which of them a client installs.
  defp order(:host_native, %{"build" => build}),
    do: {build["triple"], build["elixir"], build["otp"], build["run_id"] || ""}

  defp order(_place, %{"build" => build} = entry),
    do: {entry["target"], build["elixir"], build["otp"], build["run_id"] || ""}

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
end
