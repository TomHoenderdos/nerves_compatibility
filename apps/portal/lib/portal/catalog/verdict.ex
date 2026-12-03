defmodule Portal.Catalog.Verdict do
  @moduledoc """
  The one verdict a package shows on the public pages: the home page's
  "Fresh off the bench" rows, the `/packages` rows, the `/packages` verdict
  filter and its chip counts, and the package page. Each of those once had
  its own rule, and a package whose latest run passed on some boards and
  skipped the rest read "compatible" on the home page, "not checked" on
  `/packages`, fell under no `/packages` chip, and had "compatibility
  issues" on its badge.

  The rule is the badge's (`PortalWeb.CatalogApiController`: only a fully
  clean run is compatible, and a run that skipped everything checked
  nothing) plus the package's basis (`native_components.compatibility_basis`),
  which marks a pure-Elixir or registry-assessed package as compatible
  without a firmware build. In order:

    * no results: `:none`
    * every result skipped (Nerves tooling, a retired release): `:not_checked`
    * basis `pure_elixir` or `registry_deps`: `:assumed`
    * every result passed: `:compatible`
    * anything else, including some boards passing and the rest skipped:
      `:issues`

  `Portal.Catalog.Browse` applies the same rule in SQL for the verdict
  filter and its counts, so the `/packages` chips list exactly the rows
  that show each pill.
  """

  @type t :: :compatible | :issues | :assumed | :not_checked | :none

  @assumed_bases ["pure_elixir", "registry_deps"]

  @doc """
  The verdict for the statuses of a package's latest run (strings or atoms)
  and its basis (`basis/1`, or `nil` when it has none).
  """
  @spec of(Enumerable.t(), String.t() | nil) :: t()
  def of(statuses, basis) do
    statuses = Enum.map(statuses, &to_string/1)

    cond do
      statuses == [] -> :none
      Enum.all?(statuses, &(&1 == "skipped")) -> :not_checked
      assumed_basis?(basis) -> :assumed
      Enum.all?(statuses, &(&1 == "pass")) -> :compatible
      true -> :issues
    end
  end

  @doc """
  The basis from a package's `native_components` map: `"firmware"`,
  `"pure_elixir"`, `"registry_deps"`, `"nerves_tooling"`, or `nil` when the
  map is `nil` or carries none.
  """
  @spec basis(map() | nil) :: String.t() | nil
  def basis(%{"compatibility_basis" => basis}) when is_binary(basis), do: basis
  def basis(_native), do: nil

  @doc "Whether `basis` makes a package assumed compatible without a firmware build."
  @spec assumed_basis?(String.t() | nil) :: boolean()
  def assumed_basis?(basis), do: basis in @assumed_bases
end
