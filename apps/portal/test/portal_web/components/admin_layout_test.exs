defmodule PortalWeb.AdminLayoutTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  @admin %Portal.Accounts.User{is_admin: true}

  @rail [
    {"Builds",
     [
       {"Overview", "/admin"},
       {"Queue", "/admin/queue"},
       {"Builders", "/admin/builders"},
       {"Memory", "/admin/memory"}
     ]},
    {"Packages",
     [
       {"Failures", "/admin/failures"},
       {"Not precompiled", "/admin/not-precompiled"},
       {"Reports", "/admin/reports"}
     ]},
    {"Argus", [{"Settings", "/admin/argus"}, {"Triage", "/admin/argus/findings"}]},
    {"Site",
     [{"Users", "/admin/users"}, {"Maintenance", "/admin/maintenance"}, {"Oban ↗", "/admin/oban"}]}
  ]

  defp render_admin(assigns) do
    assigns = Map.merge(%{counts: %{}}, assigns)

    ~H"""
    <PortalWeb.AdminComponents.admin_layout
      flash={%{}}
      current_user={@current_user}
      section={@section}
      title={@title}
      counts={@counts}
    >
      <:subtitle>One lede line.</:subtitle>
      <p id="slot">content</p>
    </PortalWeb.AdminComponents.admin_layout>
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp texts(nodes), do: Enum.map(nodes, &String.trim(LazyHTML.text(&1)))

  test "renders inside the public site layout with Admin current in the header" do
    doc = render_admin(%{current_user: @admin, section: :queue, title: "Queue"})

    assert LazyHTML.query(doc, ~s(#n-site.n-site[data-theme="light"] .n-adm #slot))
           |> Enum.count() == 1

    assert LazyHTML.query(doc, "#site-header") |> Enum.count() == 1
    assert LazyHTML.query(doc, "footer") |> Enum.count() >= 1

    # Once in the bar, once in the card; both current, both active-styled.
    current = LazyHTML.query(doc, ~s(#site-header a.is-on[aria-current="page"][href="/admin"]))
    assert Enum.count(current) == 2

    # Nothing else in the header is current.
    assert LazyHTML.query(doc, ~s(#site-header [aria-current])) |> Enum.count() == 2
  end

  test "leaves the old admin chrome and the theme toggle out" do
    html =
      render_admin(%{current_user: @admin, section: :overview, title: "Overview"})
      |> LazyHTML.to_html()

    refute html =~ ~s(class="site-nav")
    refute html =~ "theme-toggle"
    refute html =~ "data-phx-theme"
  end

  test "the rail lists the four groups and their tabs in order" do
    doc = render_admin(%{current_user: @admin, section: :queue, title: "Queue"})

    rail = LazyHTML.query(doc, ~s(nav#admin-tabs.n-rail[aria-label="Admin"]))
    assert Enum.count(rail) == 1

    groups = LazyHTML.query(rail, ".n-rail__group")

    assert texts(LazyHTML.query(rail, ".n-rail__group > .n-rail__label")) ==
             Enum.map(@rail, &elem(&1, 0))

    for {group, {_label, tabs}} <- Enum.zip(groups, @rail) do
      links = LazyHTML.query(group, "a")
      assert texts(links) == Enum.map(tabs, &elem(&1, 0))

      assert Enum.map(links, &(&1 |> LazyHTML.attribute("href") |> hd())) ==
               Enum.map(tabs, &elem(&1, 1))
    end
  end

  test "marks the current tab, and only it" do
    for {section, href} <- [
          queue: "/admin/queue",
          argus: "/admin/argus",
          triage: "/admin/argus/findings"
        ] do
      doc = render_admin(%{current_user: @admin, section: section, title: "T"})

      current = LazyHTML.query(doc, ~s(#admin-tabs a[aria-current="page"]))
      assert Enum.count(current) == 1
      assert LazyHTML.attribute(current, "href") == [href]
      assert LazyHTML.attribute(current, "class") |> hd() =~ "is-on"
      assert LazyHTML.query(doc, "#admin-tabs a.is-on") |> Enum.count() == 1
    end
  end

  test "shows a count beside a tab when the page passes one" do
    doc =
      render_admin(%{
        current_user: @admin,
        section: :queue,
        title: "Queue",
        counts: %{queue: 14, triage: 41}
      })

    assert texts(LazyHTML.query(doc, ~s(#admin-tabs a[href="/admin/queue"] .n-rail__count))) == [
             "14"
           ]

    assert texts(
             LazyHTML.query(doc, ~s(#admin-tabs a[href="/admin/argus/findings"] .n-rail__count))
           ) ==
             ["41"]

    assert LazyHTML.query(doc, "#admin-tabs .n-rail__count") |> Enum.count() == 2
  end

  test "the section menu for narrow screens holds the same links" do
    doc = render_admin(%{current_user: @admin, section: :reports, title: "Reports"})

    menu = LazyHTML.query(doc, "details.n-railmenu")
    assert Enum.count(menu) == 1
    assert LazyHTML.attribute(menu, "open") == []

    summary = menu |> LazyHTML.query("summary") |> LazyHTML.text() |> String.split()
    assert summary == ["Admin", "·", "Reports"]

    rail_hrefs = doc |> LazyHTML.query("#admin-tabs a") |> LazyHTML.attribute("href")
    menu_hrefs = menu |> LazyHTML.query("a") |> LazyHTML.attribute("href")
    assert menu_hrefs == rail_hrefs

    current = LazyHTML.query(menu, ~s(a[aria-current="page"]))
    assert LazyHTML.attribute(current, "href") == ["/admin/reports"]
  end

  test "the page head: the tab's group as eyebrow, the title, the lede" do
    doc =
      render_admin(%{current_user: @admin, section: :not_precompiled, title: "Not precompiled"})

    head = LazyHTML.query(doc, ".n-adm__content > .n-adm__head")
    assert texts(LazyHTML.query(head, ".n-eyebrow")) == ["Packages"]
    assert texts(LazyHTML.query(head, "h1")) == ["Not precompiled"]
    assert texts(LazyHTML.query(head, ".n-adm__lede")) == ["One lede line."]

    assert LazyHTML.query(doc, ".n-adm__content > #slot") |> Enum.count() == 1
  end

  test "a page without a lede renders no empty lede" do
    assigns = %{}

    doc =
      ~H"""
      <PortalWeb.AdminComponents.admin_layout
        flash={%{}}
        current_user={%Portal.Accounts.User{is_admin: true}}
        section={:users}
        title="Users"
      >
        <p>content</p>
      </PortalWeb.AdminComponents.admin_layout>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(doc, ".n-adm__lede") |> Enum.count() == 0
    assert texts(LazyHTML.query(doc, ".n-adm__head .n-eyebrow")) == ["Site"]
  end

  test "takes the lede under its own name too" do
    assigns = %{}

    doc =
      ~H"""
      <PortalWeb.AdminComponents.admin_layout
        flash={%{}}
        current_user={%Portal.Accounts.User{is_admin: true}}
        section={:builders}
        title="Builders"
      >
        <:lede>Remote builders.</:lede>
        <p>content</p>
      </PortalWeb.AdminComponents.admin_layout>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert texts(LazyHTML.query(doc, ".n-adm__lede")) == ["Remote builders."]
  end
end
