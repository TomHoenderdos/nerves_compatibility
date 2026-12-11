defmodule Portal.Precompiled.ManifestDocument do
  @moduledoc """
  The manifest document of one package (`PRECOMPILED_API.md`, "Manifest"),
  from the plan `Portal.Catalog.precompiled_manifest/1` builds, in the format
  `Portal.Precompiled.Manifests.format/0` names: 2 until client 1.0 is
  published, then 3 (set `config :portal, Portal.Precompiled.Manifests,
  format: 3`).

  Format 3 has one list per version:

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

  Format 2, which client 0.10.6 reads, puts each place in a list of its
  own, as the portal wrote before format 3: per version `builds` (always,
  possibly empty), `builds_with_inputs`, `builds_closure`,
  `builds_host_native`, objects `foreign_priv` and `relocated` of the same
  three lists, and a `deterministic` object of the siblings' lists; a list
  or object without a build is left out. Its entries are format 3's without
  `closure_only`, which the list says. Client 0.10.6 knows no OTP compiler
  floor (`Portal.Precompiled.OtpFloors`) and takes a build by OTP major
  alone, so format 2 lists only builds whose compiler is on the fixed side
  of its major's floor, or of a major without one (`OtpFloors.side/2` of
  `build.otp_compiler`, or of a host-native build's `build.otp_full`): never
  one below the floor or of unknown side.

  In both formats every entry goes through
  `Portal.Precompiled.ManifestEntry.render/2`; one that breaks an invariant
  is left out and logged with `Logger.error`, never served in another place.
  """

  require Logger

  alias Portal.Precompiled.{ManifestEntry, Manifests, OtpFloors}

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
    format = Manifests.format()
    items = items(plan)
    known = MapSet.new(@places)

    {items, unknown} = Enum.split_with(items, fn {place, _build} -> place in known end)
    Enum.each(unknown, fn {place, build} -> dropped(plan.package, place, build, :unknown_tag) end)

    kept =
      for {place, listed} <- items,
          entry = entry(plan.package, place, listed),
          entry != nil,
          listed?(format, place, entry),
          do: {place, listed, entry}

    %{
      "format" => format,
      "versions" => versions(format, plan, kept),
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

  # Format 2 only: a build whose compiler is on the fixed side of its OTP
  # major's floor, or of a major without one. Client 0.10.6 takes a build
  # by OTP major alone, so one below the floor, or of unknown side, would
  # reach users on the fixed OTP. A host-native build's compiler is its own
  # `otp_full`, as the plan keys it (`Portal.Catalog`).
  defp listed?(3, _place, _entry), do: true

  defp listed?(2, place, %{"build" => build}) do
    release = if place == :host_native, do: build["otp_full"], else: build["otp_compiler"]
    OtpFloors.side(release, build["otp"]) in [:with, :none]
  end

  # Every version the plan lists keeps its `builds` key, even when an
  # invariant (or, in format 2, the floor) left all of its entries out.
  defp versions(format, plan, kept) do
    by_version = Enum.group_by(kept, fn {_place, {version, _at, _build}, _entry} -> version end)

    plan
    |> items()
    |> Enum.map(fn {_place, {version, _at, _build}} -> version end)
    |> Enum.uniq()
    |> Map.new(fn version -> {version, version(format, Map.get(by_version, version, []))} end)
  end

  defp version(3, kept), do: %{"builds" => version_entries(kept)}

  defp version(2, kept) do
    by_place =
      Enum.group_by(kept, &elem(&1, 0), fn {_place, _listed, entry} ->
        Map.delete(entry, "closure_only")
      end)

    pick = fn place -> by_place |> Map.get(place, []) |> Enum.sort_by(&order(place, &1)) end

    pick
    |> lists_object(:builds)
    |> put_list("builds_host_native", pick.(:host_native))
    |> put_object("deterministic", lists_object(pick, :deterministic))
  end

  defp version_entries(kept) do
    by_place = Enum.group_by(kept, &elem(&1, 0), &elem(&1, 2))

    Enum.flat_map(@places, fn place ->
      by_place |> Map.get(place, []) |> Enum.sort_by(&order(place, &1))
    end)
  end

  # Format 2: the lists of `source` (a version's own builds, or its
  # siblings), with the `foreign_priv` and `relocated` objects of the same
  # lists. `builds` is always there; any other list or object only with a
  # build in it.
  defp lists_object(pick, source) do
    pick
    |> lists(source, & &1)
    |> put_object("foreign_priv", lists(pick, source, &{:foreign, &1}))
    |> put_object("relocated", lists(pick, source, &{:relocated, &1}))
  end

  defp lists(pick, source, tag) do
    %{"builds" => pick.({source, tag.(:plain)})}
    |> put_list("builds_with_inputs", pick.({source, tag.(:checked)}))
    |> put_list("builds_closure", pick.({source, tag.(:closure)}))
  end

  defp put_list(object, _key, []), do: object
  defp put_list(object, key, entries), do: Map.put(object, key, entries)

  defp put_object(object, _key, %{"builds" => []} = lists) when map_size(lists) == 1, do: object
  defp put_object(object, key, lists), do: Map.put(object, key, lists)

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
