defmodule Compatibility.OptionalDeps do
  @moduledoc """
  The optional dependencies a published build is never made with, shared by
  the worker that leaves them out (`NccWorker.Project.optional_deps_to_add/1`)
  and the portal that checks a build has the rest
  (`Portal.Catalog.Coverage`). One list on purpose: a name the worker skips
  but the portal still expects would count every build of that package as
  missing its optional dependencies.

  The worker adds unresolved optional dependencies so published files match
  an app that locks them. A client entry matches only when the whole added
  closure agrees with its lock, so an optional dependency most apps do not
  lock would make the entry miss for all of them. Those are:

    * dev and code-generation tooling (`igniter`, `sourceror`, `ex_doc`,
      `credo`, ...): declared optional so their tasks work in an app that has
      them.
    * alternatives an app picks one of (`picosat_elixir`, `simple_sat`):
      adding both builds a tree no app has.

  A module attribute, not config: it describes real application locks, not
  a deployment choice.
  """

  @never_added ~w(
    igniter sourceror rewrite ex_doc credo dialyxir stream_data excoveralls
    mix_test_watch benchee picosat_elixir simple_sat
  )

  @doc "Names, as application or Hex package name, never added to a build."
  @spec never_added() :: [String.t()]
  def never_added, do: @never_added
end
