defmodule NccWorker.Portability.DefinedModules do
  @moduledoc """
  The modules a package's compile defined or loaded that its ebin does not
  hold. A client deciding a `probe` compile input needs every module a
  dependency can put in the user's VM, and the ebin is not all of it: a
  compile can define modules in memory (`Code.require_file/2`,
  `Code.compile_string/2`, `Module.create/3`, a beam loaded from outside a
  build ebin) that a later compile in the same VM finds.

  `of/2` lists every module the tracer saw loaded at the end of the Mix VM's
  compile (the end line's `in_memory`) that no build ebin, OTP, Elixir or
  Mix archive holds, whatever file it came from. Elixir's transient
  `elixir_compiler_<n>` modules are left out: every VM has its own. Listing
  more than the package defines is conservative. Over the tracer's cap, an
  invalid name, or no list gives `nil`.

  The portal serves the list beside the build's ebin
  (`build.defined_modules`); a client trusts the pair as the exact module
  list only for a build that matches its project.
  """

  alias Compatibility.CompileInputs
  alias NccWorker.Portability.Context

  @max 4000

  @doc "The modules the compile defined or loaded outside a build ebin, sorted, or `nil` (see the moduledoc)."
  @spec of(Context.t(), map() | nil) :: [String.t()] | nil
  def of(%Context{} = ctx, %{"in_memory" => items, "in_memory_over" => false})
      when is_list(items) and length(items) <= @max do
    if Context.dep?(ctx, ctx.package), do: listed(items)
  end

  def of(_ctx, _ending), do: nil

  defp listed(items) do
    modules = items |> Enum.map(&Map.get(&1, "module")) |> Enum.reject(&transient?/1)

    if Enum.all?(modules, &CompileInputs.module_name?/1),
      do: modules |> Enum.uniq() |> Enum.sort()
  end

  defp transient?("elixir_compiler_" <> n), do: n != "" and n =~ ~r/\A\d+\z/
  defp transient?(_module), do: false
end
