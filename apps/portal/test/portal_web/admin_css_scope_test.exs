defmodule PortalWeb.AdminCssScopeTest do
  @moduledoc """
  `site-admin.css` loads on every page, public ones included. A rule there
  that names only classes the public stylesheets also define restyles public
  pages (it happened with `.n-panel`, `.n-seg` and `.n-switch`). Every
  selector in it must therefore sit under `.n-adm` or name at least one class
  no other `site*.css` file defines.
  """
  use ExUnit.Case, async: true

  @css_dir Path.expand("../../assets/css", __DIR__)

  test "every admin rule is scoped to admin markup" do
    public =
      @css_dir
      |> Path.join("site*.css")
      |> Path.wildcard()
      |> Enum.reject(&(Path.basename(&1) == "site-admin.css"))
      |> Enum.flat_map(&selectors/1)
      |> Enum.flat_map(&classes/1)
      |> MapSet.new()

    leaks =
      @css_dir
      |> Path.join("site-admin.css")
      |> selectors()
      |> Enum.reject(&String.contains?(&1, ".n-adm "))
      |> Enum.reject(&(&1 =~ ~r/\.n-adm(?![\w-])/))
      |> Enum.reject(fn selector ->
        selector |> classes() |> Enum.any?(&(not MapSet.member?(public, &1)))
      end)

    assert leaks == [],
           "these site-admin.css selectors name only classes public pages use too:\n" <>
             Enum.join(leaks, "\n")
  end

  defp selectors(path) do
    css = path |> File.read!() |> String.replace(~r{/\*.*?\*/}s, "")

    ~r/([^{}]+)\{/
    |> Regex.scan(css, capture: :all_but_first)
    |> Enum.map(fn [selector] -> String.trim(selector) end)
    |> Enum.reject(&String.starts_with?(&1, "@"))
    |> Enum.reject(&(&1 =~ ~r/^(from|to|\d+%)$/))
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
  end

  defp classes(selector) do
    ~r/\.(n-[A-Za-z0-9_-]+)/
    |> Regex.scan(selector, capture: :all_but_first)
    |> List.flatten()
  end
end
