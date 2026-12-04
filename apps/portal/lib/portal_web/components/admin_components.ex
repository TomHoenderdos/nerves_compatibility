defmodule PortalWeb.AdminComponents do
  @moduledoc """
  The admin pages' chrome: the shell (site layout, section rail, page
  head), date format and row labels. Shared by the controller-rendered
  admin tabs and the admin LiveViews, so moving a tab from one to the other
  does not change how the page around it looks. The components inside a
  page (panels, KPI cells, segmented controls, switches, bulk bars) are in
  `PortalWeb.AdminKit`.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS
  alias PortalWeb.Layouts

  # The rail's groups, in order (DESIGN_SYSTEM.md section 9). Oban Web
  # stays its own app in its own look, so its tab only links out.
  @admin_groups [
    {"Builds",
     [
       {:overview, "Overview", "/admin"},
       {:queue, "Queue", "/admin/queue"},
       {:builders, "Builders", "/admin/builders"},
       {:memory, "Memory", "/admin/memory"}
     ]},
    {"Packages",
     [
       {:failures, "Failures", "/admin/failures"},
       {:not_precompiled, "Not precompiled", "/admin/not-precompiled"},
       {:reports, "Reports", "/admin/reports"}
     ]},
    {"Argus",
     [
       {:argus, "Settings", "/admin/argus"},
       {:triage, "Triage", "/admin/argus/findings"}
     ]},
    {"Site",
     [
       {:users, "Users", "/admin/users"},
       {:maintenance, "Maintenance", "/admin/maintenance"},
       {:oban, "Oban ↗", "/admin/oban"}
     ]}
  ]

  @doc """
  The frame every admin section renders in: the public site layout (header
  with "Admin" current, footer, the light `.n-site` scope), a left rail of
  the sections in four groups (`admin_tabs/1`), which below 960px becomes
  one `<details>` section menu, and the page head: the section's group as
  eyebrow, the title and a lede line.

  `counts` puts a number beside a tab, e.g. `%{queue: 14}`.
  """
  attr :flash, :map, required: true
  attr :current_user, :any, required: true
  attr :section, :atom, required: true
  attr :title, :string, required: true
  attr :counts, :map, default: %{}, doc: "section => number shown beside its tab"
  slot :lede, doc: "the line under the title"
  slot :subtitle, doc: "the same as `lede`; the name the pages use today"
  slot :inner_block, required: true

  def admin_layout(assigns) do
    assigns =
      assigns
      |> assign(:group, group_label(assigns.section))
      |> assign(:lede_slot, assigns.lede ++ assigns.subtitle)

    ~H"""
    <Layouts.site flash={@flash} active={:admin} current_user={@current_user} wide>
      <div class="n-wrap n-adm">
        <.admin_tabs section={@section} counts={@counts} />

        <div class="n-adm__content">
          <.rail_menu section={@section} counts={@counts} />

          <div class="n-adm__head">
            <span class="n-eyebrow">{@group}</span>
            <h1 class="n-adm__title">{@title}</h1>
            <p :if={@lede_slot != []} class="n-adm__lede">{render_slot(@lede_slot)}</p>
          </div>

          {render_slot(@inner_block)}
        </div>
      </div>
    </Layouts.site>
    """
  end

  @doc """
  The rail: one link per admin section in four labelled groups, `section`
  marked current (`aria-current="page"`, `.is-on`). `admin_layout/1`
  renders it; the triage page still places it under its own header.
  """
  attr :section, :atom, required: true
  attr :counts, :map, default: %{}

  def admin_tabs(assigns) do
    assigns = assign(assigns, :groups, @admin_groups)

    ~H"""
    <nav id="admin-tabs" class="n-rail" aria-label="Admin">
      <.rail_groups groups={@groups} section={@section} counts={@counts} />
    </nav>
    """
  end

  # Under 960px the rail is hidden and this menu, above the content, holds
  # the same links. `open` is the visitor's: a LiveView patch must not
  # close it.
  attr :section, :atom, required: true
  attr :counts, :map, required: true

  defp rail_menu(assigns) do
    assigns =
      assigns
      |> assign(:groups, @admin_groups)
      |> assign(:current, tab_label(assigns.section))

    ~H"""
    <details
      id="admin-railmenu"
      class="n-railmenu"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary class="n-railmenu__summary">
        <span>
          <span class="n-lab">Admin</span>
          <span class="n-railmenu__sep" aria-hidden="true">·</span>
          {@current}
        </span>
        <svg width="12" height="8" viewBox="0 0 12 8" aria-hidden="true">
          <path d="M1 1l5 5 5-5" fill="none" stroke="currentColor" stroke-width="1.8" />
        </svg>
      </summary>
      <nav class="n-rail n-railmenu__nav" aria-label="Admin">
        <.rail_groups groups={@groups} section={@section} counts={@counts} />
      </nav>
    </details>
    """
  end

  attr :groups, :list, required: true
  attr :section, :atom, required: true
  attr :counts, :map, required: true

  defp rail_groups(assigns) do
    ~H"""
    <div :for={{group, tabs} <- @groups} class="n-rail__group">
      <span class="n-lab n-rail__label">{group}</span>
      <a
        :for={{key, label, path} <- tabs}
        href={path}
        class={["n-rail__link", key == @section && "is-on"]}
        aria-current={if key == @section, do: "page"}
      >
        {label}
        <span :if={Map.has_key?(@counts, key)} class="n-rail__count">{@counts[key]}</span>
      </a>
    </div>
    """
  end

  defp group_label(section) do
    Enum.find_value(@admin_groups, "Admin", fn {group, tabs} ->
      if List.keymember?(tabs, section, 0), do: group
    end)
  end

  defp tab_label(section) do
    Enum.find_value(@admin_groups, "", fn {_group, tabs} ->
      case List.keyfind(tabs, section, 0) do
        {_, label, _} -> label
        nil -> nil
      end
    end)
  end

  def format_datetime(%DateTime{} = datetime) do
    Calendar.strftime(datetime, "%Y-%m-%d %H:%M UTC")
  end

  def format_datetime(_datetime), do: "-"

  @doc "A toolchain such as `1.19/28` as a DOM id fragment, `1.19-28`."
  def toolchain_dom_id(toolchain), do: String.replace(toolchain, "/", "-")

  def verification_label(:hex_owner), do: "Hex.pm owner"
  def verification_label(:github_repo), do: "GitHub repository"
  def verification_label(:anonymous_turnstile), do: "Anonymous"
  def verification_label(:anonymous_manual), do: "Manual review"
  def verification_label(:admin_manual), do: "Admin"
  def verification_label(source), do: source |> to_string() |> String.replace("_", " ")

  def request_status_label(:pending), do: "Pending review"
  def request_status_label(:accepted), do: "Accepted"
  def request_status_label(:queued), do: "Queued"
  def request_status_label(:rejected), do: "Rejected"
  def request_status_label(status), do: status |> to_string() |> String.replace("_", " ")
end
