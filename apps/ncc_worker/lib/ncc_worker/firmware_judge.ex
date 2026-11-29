defmodule NccWorker.FirmwareJudge do
  @moduledoc """
  The classes of a firmware target's trace verdict that withhold its files
  (stream S8 phase 2). `NccWorker.FirmwareInputs` traces each passing
  target's compile with the toolchain judge in target mode
  (`NccWorker.Portability.target_inputs/3`), whose rules are the toolchain
  build's own. A refusal in one of these channels withholds the target as
  it withholds a toolchain build, because `mix firmware` ran the same code:

    * `"probe"`: a compile-time probe (`NccWorker.Portability.Probes`): of a
      module the trace loaded, of an OTP application or a dependency outside
      the closure, of whether a module is loaded, a call into a module the
      trace loaded, a list of the loaded modules;
    * `"plugins_hooks"`: a rebar3 rule (`NccWorker.Portability.Rebar`): its
      plugins, hooks, `rebar.config.script` or `platform_define`, or a
      plugin release that is not the reviewed one;
    * `"taint"`: a closure dependency's taint whose own reason is one of
      those two.

  Any other refusal (a host read, native code, a baked build path) is no
  class: on the target such a read may be the target's own, and it is not a
  decided firmware channel.

  A refusal whose wide class (`"probe"`) comes only from the probes its
  trace kept for compile inputs, and whose reason is a natively built
  dependency's source tree, names those releases (`causes/2`, stream S17).
  """

  alias NccWorker.Portability

  @typedoc "A release of the closure, by its app name in the lock."
  @type cause :: %{app: String.t(), version: String.t()}

  @taint "closure dependency observed the host: "
  @probe [
    "compile-time probe",
    "compile-time call into a module the trace loaded",
    "compile-time list of the loaded modules",
    "unreadable probe event"
  ]
  @plugins_hooks ["rebar3 build ", "rebar3 plugin"]

  @doc """
  The classes `texts` (a verdict's `texts/1`) hit, sorted and unique: any of
  `"plugins_hooks"`, `"probe"`, `"taint"`. A text another app of the closure
  owns (`"<app>: <text>"`, the worker's owner prefix, S8 review R5) is that
  dependency's taint when its own text is a probe or a rebar3 rule: it holds
  the target's system only, not every system of the version (N9). A text of
  `package`'s own, of the `outside` window, or with no owner is the
  package's. With no `package`, every text counts as the package's.
  """
  @spec classes([String.t()], String.t() | nil) :: [String.t()]
  def classes(texts, package \\ nil) do
    texts
    |> Enum.flat_map(&class(&1, package))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp class(text, package) do
    case {String.split(text, @taint, parts: 2), owner(text)} do
      {[_, rest], _owner} -> taint(rest)
      {[_], {app, rest}} when package != nil and app not in [package, "outside"] -> dep(rest)
      {[_], _owner} -> own(text)
    end
  end

  @doc """
  The closure dependencies whose taint gives `texts` the `"taint"` class
  (`classes/2`), by application name, sorted and unique (stream S12). The
  portal scopes a taint refusal to the closures that hold one of them at the
  same release (`Portal.Precompiled.FirmwareRefusal`).
  """
  @spec taints([String.t()], String.t() | nil) :: [String.t()]
  def taints(texts, package \\ nil) do
    texts
    |> Enum.flat_map(&tainting(&1, package))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp tainting(text, package) do
    case {String.split(text, @taint, parts: 2), owner(text)} do
      {[_, rest], _owner} ->
        if taint(rest) == [], do: [], else: [rest |> String.split(" (", parts: 2) |> hd()]

      {[_], {app, rest}} when package != nil and app not in [package, "outside"] ->
        if dep(rest) == [], do: [], else: [app]

      _ ->
        []
    end
  end

  @doc """
  The releases whose source trees alone refused a firmware target's
  `verdict` (stream S17), `[%{app, version}]` sorted by app, or nil. Only
  when all of these hold:

    * its reason is the native output check's for a natively built
      dependency's source tree (`NccWorker.Portability`, whose
      `native_causes` names each such release only when every check before
      it passed, each is a locked Hex release of a dependency, never the
      package's own tree, and no beam of the package's ebin is foreign), the
      first release's;
    * its classes (`classes/2` of `texts/1`, `package`'s) are exactly
      `["probe"]`;
    * without its `probe_refusals` its texts hit no class: the class comes
      only from the probes its trace kept for compile inputs (S12 fix round
      1, review W3), which the same judge records as items on a pass, and
      no probe refused on its merits.

  Such a refusal is wide, as every `"probe"` one is, and the portal holds
  every build of the version that is no judge pass on every target. A
  judge pass of the same worker image whose closures hold none of these
  releases it leaves served (`Portal.Precompiled.FirmwareRefusal`). Any
  other verdict, a pass included, names none.
  """
  @spec causes(map(), String.t()) :: [cause()] | nil
  def causes(verdict, package) when is_map(verdict) and is_binary(package) do
    with :skip <- Map.get(verdict, :status),
         [%{app: app} | _] = causes <- Map.get(verdict, :native_causes),
         true <- Enum.all?(causes, &cause?/1),
         true <- Map.get(verdict, :reason) == Portability.native_tree_reason(app),
         ["probe"] <- classes(texts(verdict), package),
         [] <- classes(texts(Map.put(verdict, :probe_refusals, [])), package) do
      causes |> Enum.uniq() |> Enum.sort_by(& &1.app)
    else
      _ -> nil
    end
  end

  def causes(_verdict, _package), do: nil

  defp cause?(%{app: app, version: version}) when is_binary(app) and is_binary(version),
    do: Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, app) and version != ""

  defp cause?(_cause), do: false

  defp taint(rest), do: if(own(inner(rest)) == [], do: [], else: ["taint"])
  defp dep(rest), do: if(own(rest) == [], do: [], else: ["taint"])

  # `"<app>: <rest>"`, an app name before the first ": ".
  defp owner(text) do
    case Regex.run(~r/\A([a-z][a-z0-9_]*): (.*)\z/s, text) do
      [_, app, rest] -> {app, rest}
      nil -> nil
    end
  end

  defp own(text) do
    cond do
      Enum.any?(@plugins_hooks, &String.contains?(text, &1)) -> ["plugins_hooks"]
      Enum.any?(@probe, &String.contains?(text, &1)) -> ["probe"]
      true -> []
    end
  end

  # "<app> (<its own reason>)": everything in the outer parentheses.
  defp inner(rest) do
    case String.split(rest, " (", parts: 2) do
      [_app, inner] -> inner
      [_app] -> ""
    end
  end

  @doc """
  Every text of a verdict that may name a refusal: its `reason`, its
  `refusal_texts` (a target verdict's every refusal, uncut:
  `NccWorker.Portability.target_inputs/3`), each `observations["refusals"]`
  reason, each `observations["problems"]` entry (where a could-not-judge
  verdict names its causes), each `observations["rebar"]` refusal (the
  package's and each dependency's rebar3 rule, which an earlier reason
  hides) and each `observations["taint"]` entry, as the R3 refusal names
  it. A refusal or rebar3 record keeps its owner as a prefix, `"<app>: "`.
  So does each of its `probe_refusals` (S12 fix round 1, review W3): a probe
  the trace kept as an observation for a compile input
  (`NccWorker.Portability`, `probe_inputs`) is no item on a refused verdict,
  so it is the refusal it replaced, whatever the verdict's own reason.
  Anything that is not a string is left out, and each text is kept once.
  """
  @spec texts(map()) :: [String.t()]
  def texts(verdict) do
    obs = Map.get(verdict, :observations)
    obs = if is_map(obs), do: obs, else: %{}

    refusals =
      for %{"reason" => r} = e <- list(obs["refusals"]), is_binary(r), do: owned(e["owner"], r)

    problems = for p <- list(obs["problems"]), is_binary(p), do: p

    taint =
      for {app, why} <- map(obs["taint"]),
          is_binary(app) and is_binary(why),
          do: "#{@taint}#{app} (#{why})"

    uncut = for t <- list(Map.get(verdict, :refusal_texts)), is_binary(t), do: t
    probes = for t <- list(Map.get(verdict, :probe_refusals)), is_binary(t), do: t
    rebar = for {app, r} <- map(obs["rebar"]), is_binary(r), do: owned(app, r)

    (Enum.filter([Map.get(verdict, :reason)], &is_binary/1) ++
       uncut ++ probes ++ refusals ++ problems ++ rebar ++ taint)
    |> Enum.uniq()
  end

  defp owned(owner, text) when is_binary(owner), do: "#{owner}: #{text}"
  defp owned(_owner, text), do: text

  defp list(value) when is_list(value), do: value
  defp list(_value), do: []

  defp map(value) when is_map(value), do: Enum.sort(value)
  defp map(_value), do: []
end
