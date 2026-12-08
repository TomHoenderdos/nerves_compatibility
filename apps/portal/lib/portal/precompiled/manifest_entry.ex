defmodule Portal.Precompiled.ManifestEntry do
  @moduledoc """
  One entry of a format-3 manifest's `builds` list (`PRECOMPILED_API.md`,
  "Manifest"): its kind, read from its own fields as a client reads it, and
  the writer's invariants (manifest format 3 design, 2.3).

  A format-3 version has one list. A client sorts its entries into tiers by
  their own fields, so a field the writer leaves out or adds moves a build
  to another tier, or out of the closure-only or deterministic set. For
  three of the invariants a client cannot see the break, because the
  missing field is the evidence:

  - I1: an entry the writer places as regular carries no kind marker and no
    `build.erl_compiler_options`.
  - I2: an entry the writer places as a deterministic sibling carries
    `build.erl_compiler_options`, exactly
    `Compatibility.DeterministicBeams.options/0`, the only value a client's
    deterministic rule takes. Without it a project that does not compile
    with the option would take beams compiled with it.
  - I6: `closure_only: true` is on exactly the entries the writer places as
    closure builds (pinned, world and firmware `without` builds). Without it
    a device, which has no closure rule, would take one.

  The others keep a client's miss reasons equal (I3: a foreign entry has no
  `relocation`; I4: a relocated entry has no options; I5: a host-native one
  has neither). `render/2` checks all of them and refuses an entry that
  breaks one; the writer then leaves it out, so a break costs that one
  build, never a wrong one.
  """

  @options Compatibility.DeterministicBeams.options()

  @type kind :: :regular | :host_native | :foreign | :relocated | :malformed

  @typedoc """
  Where the writer puts a build: the kind its tag says, whether it is a
  deterministic sibling, and whether it is a closure build.
  """
  @type place :: %{
          kind: :regular | :host_native | :foreign | :relocated,
          sibling: boolean(),
          closure: boolean()
        }

  @doc """
  The kind of `entry`, from its own fields (design 2.3). Each of
  `target: "host_native"`, a foreign marker (a non-empty `foreign_priv`
  list, or a string `build.foreign_priv_target`) and a `relocation` map is
  one marker; none is regular, one is its kind, two or more are malformed.
  So is a `relocation` that is not a map, a `foreign_priv` that is not a
  list, nil or empty, a `build.foreign_priv_target` that is not a string, a
  `closure_only` that is not a boolean, and a `build` that is not a map.
  So is `target: "host"`, the name a host project's own system has: no
  build is made for it, and the regular target rule would match it on any
  host (as the client's `kind/1`). A non-string `target` counts as no
  marker: a target rule refuses it.
  """
  @spec kind(term()) :: kind()
  def kind(%{"build" => %{} = build} = entry) do
    markers = [host_native(entry), foreign(entry, build), relocated(entry), closure_flag(entry)]

    if :malformed in markers,
      do: :malformed,
      else: markers |> Enum.reject(&is_nil/1) |> one_kind()
  end

  def kind(_entry), do: :malformed

  defp one_kind([]), do: :regular
  defp one_kind([kind]), do: kind
  defp one_kind(_kinds), do: :malformed

  defp host_native(%{"target" => "host_native"}), do: :host_native
  defp host_native(%{"target" => "host"}), do: :malformed
  defp host_native(_entry), do: nil

  defp foreign(entry, build) do
    case {foreign_entries(entry), foreign_target(build)} do
      {:malformed, _} -> :malformed
      {_, :malformed} -> :malformed
      {nil, nil} -> nil
      _ -> :foreign
    end
  end

  defp foreign_entries(entry) do
    case Map.fetch(entry, "foreign_priv") do
      :error -> nil
      {:ok, nil} -> nil
      {:ok, []} -> nil
      {:ok, [_ | _]} -> :foreign
      {:ok, _other} -> :malformed
    end
  end

  defp foreign_target(build) do
    case Map.fetch(build, "foreign_priv_target") do
      :error -> nil
      {:ok, target} when is_binary(target) -> :foreign
      {:ok, _other} -> :malformed
    end
  end

  defp relocated(entry) do
    case Map.fetch(entry, "relocation") do
      :error -> nil
      {:ok, %{}} -> :relocated
      {:ok, _other} -> :malformed
    end
  end

  # Not a kind: only its value can make an entry malformed.
  defp closure_flag(entry) do
    case Map.fetch(entry, "closure_only") do
      :error -> nil
      {:ok, flag} when is_boolean(flag) -> nil
      {:ok, _other} -> :malformed
    end
  end

  @doc """
  The entry of `build`, a rendered build with the writer's own atom keys,
  at `place`: the atom keys dropped and `closure_only: true` added for a
  closure build. `{:error, reason}` when it breaks an invariant (`check/2`).
  """
  @spec render(place(), map()) :: {:ok, map()} | {:error, term()}
  def render(place, build) do
    entry =
      build
      |> Map.drop([:closure_only, :foreign, :relocated])
      |> put_closure_only(place.closure)

    with :ok <- check(place, entry), do: {:ok, entry}
  end

  defp put_closure_only(entry, true), do: Map.put(entry, "closure_only", true)
  defp put_closure_only(entry, false), do: entry

  @doc """
  `:ok` when `entry` keeps every invariant at `place`, else the first it
  breaks (design 2.3): its kind is malformed, or another than its place
  says (I1, I3, I5); a sibling without a valid `erl_compiler_options` list
  (I2) or of a kind that has none (I4); any other entry with the key at all
  (I1, I4, I5); `closure_only` other than `true` on a closure build, or
  present on any other (I6).
  """
  @spec check(place(), map()) :: :ok | {:error, term()}
  def check(place, entry) do
    case kind(entry) do
      :malformed -> {:error, :malformed}
      kind when kind != place.kind -> {:error, {:kind, kind}}
      _kind -> check_options(place, entry) || check_closure(place, entry) || :ok
    end
  end

  defp check_options(%{sibling: true, kind: kind}, _entry) when kind not in [:regular, :foreign],
    do: {:error, :sibling_kind}

  defp check_options(%{sibling: true}, %{"build" => build}) do
    if valid_options?(Map.get(build, "erl_compiler_options")),
      do: nil,
      else: {:error, :sibling_options}
  end

  defp check_options(%{sibling: false}, %{"build" => build}) do
    if Map.has_key?(build, "erl_compiler_options"), do: {:error, :options}
  end

  # Exactly the options, as the client's `deterministic_ok/2` compares them:
  # anything else would only miss there.
  defp valid_options?(options), do: options == @options

  defp check_closure(%{closure: true}, %{"closure_only" => true}), do: nil
  defp check_closure(%{closure: true}, _entry), do: {:error, :closure_only}

  defp check_closure(%{closure: false}, entry) do
    if Map.has_key?(entry, "closure_only"), do: {:error, :closure_only}
  end

  @doc "Whether `entry` is a deterministic sibling: it has `build.erl_compiler_options`."
  @spec sibling?(map()) :: boolean()
  def sibling?(%{"build" => %{} = build}), do: Map.get(build, "erl_compiler_options") != nil
  def sibling?(_entry), do: false
end
