defmodule Portal.ManifestView do
  @moduledoc """
  A format-3 manifest version read as a client reads it: its `builds`
  entries by kind (`Portal.Precompiled.ManifestEntry.kind/1`), closure flag
  and mode, in list order.

      ManifestView.entries(version)                       # regular, not closure-only, no options
      ManifestView.entries(version, closure: true)        # regular closure-only builds
      ManifestView.entries(version, sibling: true)        # regular deterministic siblings
      ManifestView.entries(version, kind: :foreign)       # foreign, not closure-only, no options
      ManifestView.entries(version, kind: :host_native)
      ManifestView.entries(version, :all)                 # every entry

  `version` may be a version object, a manifest and a version string, or
  nil (no entries).
  """

  alias Portal.Precompiled.ManifestEntry

  def entries(version, filters \\ [])

  def entries(nil, _filters), do: []
  def entries(%{"builds" => builds}, :all), do: builds

  def entries(%{"builds" => builds}, filters) do
    kind = Keyword.get(filters, :kind, :regular)
    closure = Keyword.get(filters, :closure, false)
    sibling = Keyword.get(filters, :sibling, false)

    Enum.filter(builds, fn entry ->
      ManifestEntry.kind(entry) == kind and Map.get(entry, "closure_only", false) == closure and
        ManifestEntry.sibling?(entry) == sibling
    end)
  end

  @doc "The entries of `version` of `manifest`, as `entries/2`."
  def entries(manifest, version, filters),
    do: manifest |> version(version) |> entries(filters)

  @doc "The version object `version` of `manifest`, nil when either is absent."
  def version(nil, _version), do: nil
  def version(%{"versions" => versions}, version), do: Map.get(versions, version)
end
