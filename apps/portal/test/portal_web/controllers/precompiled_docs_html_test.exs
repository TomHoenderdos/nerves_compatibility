defmodule PortalWeb.PrecompiledDocsHTMLTest do
  use ExUnit.Case, async: true

  alias PortalWeb.PrecompiledDocsHTML

  @page %{title: "Setup", html: {:safe, "<p>x</p>"}, toc: []}
  @docs %{version: "0.10.6", pages: %{"readme" => :failed, "setup" => @page}}

  test "pager/2 links the neighbours in the guide list's order" do
    assert [%{rel: "prev", slug: "readme", title: "← Overview"}] =
             PrecompiledDocsHTML.pager(@docs, "setup")
  end

  test "pager/2 has no links for a page the guide list does not have" do
    assert PrecompiledDocsHTML.pager(@docs, "elsewhere") == []
  end

  test "a page that failed is titled by its slug, the README as Overview" do
    assert PrecompiledDocsHTML.title(@docs, "readme") == "Overview"

    assert PrecompiledDocsHTML.title(
             %{@docs | pages: %{"troubleshooting" => :failed}},
             "troubleshooting"
           ) ==
             "Troubleshooting"
  end
end
