defmodule PortalWeb.AdminKit do
  @moduledoc """
  The pieces an admin page is built from, in the public look
  (`docs/DESIGN_SYSTEM.md` section 9, CSS in `assets/css/site-admin.css`):
  panels, KPI cells, segmented controls, switches and bulk bars. They render
  inside `PortalWeb.AdminComponents.admin_layout/1`, whose `.n-site` scope
  carries the tokens they use.

  Tables need no component: a `<div class="n-tblbox">` around a
  `<table class="n-lt">` (cells `.n-lt__num`, `.n-lt__mono`, `.n-lt__pkg`),
  which is also what `PortalWeb.CinderTheme` renders.
  """

  use Phoenix.Component

  @doc """
  A panel: a titled `section` with a head row (the `h2`, and `aside` on the
  right) over a padded body.

  `id` is the section's; the heading gets `<id>-title`. `body={false}`
  leaves the padded body out, so a `.n-tblbox` table touches the panel's
  edges. `strong` is the ink-bordered variant for what must stand out (a
  one-time secret). A panel without `title` has no head and is named by
  `label`.
  """
  attr :id, :string, required: true
  attr :title, :string, default: nil
  attr :label, :string, default: nil, doc: "aria-label when there is no title"
  attr :strong, :boolean, default: false
  attr :body, :boolean, default: true
  attr :class, :any, default: nil
  attr :rest, :global
  slot :aside
  slot :inner_block, required: true

  def panel(assigns) do
    ~H"""
    <section
      id={@id}
      class={["n-panel", @strong && "n-panel--strong", @class]}
      aria-labelledby={@title && "#{@id}-title"}
      aria-label={!@title && @label}
      {@rest}
    >
      <div :if={@title} class="n-panel__head">
        <h2 id={"#{@id}-title"} class="n-panel__title">{@title}</h2>
        <div :if={@aside != []} class="n-panel__aside">{render_slot(@aside)}</div>
      </div>
      <div :if={@body} class="n-panel__body">{render_slot(@inner_block)}</div>
      <%= if !@body do %>
        {render_slot(@inner_block)}
      <% end %>
    </section>
    """
  end

  @doc """
  A row of KPI cells split by rules, for inside a panel. Four columns
  unless `cols` says otherwise; two below 960px.
  """
  attr :cols, :integer, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def kpis(assigns) do
    assigns =
      assign(
        assigns,
        :cols_style,
        if(assigns.cols, do: [style: "--n-kpis: #{assigns.cols}"], else: [])
      )

    ~H"""
    <div class={["n-kpis", @class]} {@cols_style} {@rest}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc """
  One KPI cell: a large `value` over a `label`. With `href` the cell links
  to its tab. `text` sets a value that is words ("12 min ago") smaller.
  """
  attr :value, :any, required: true
  attr :label, :string, required: true
  attr :href, :string, default: nil
  attr :text, :boolean, default: false
  attr :rest, :global

  def kpi(assigns) do
    ~H"""
    <a :if={@href} href={@href} class={["n-kpi", @text && "n-kpi--text"]} {@rest}>
      <b class="n-kpi__value">{@value}</b>
      <span class="n-kpi__label">{@label}</span>
    </a>
    <div :if={!@href} class={["n-kpi", @text && "n-kpi--text"]} {@rest}>
      <b class="n-kpi__value">{@value}</b>
      <span class="n-kpi__label">{@label}</span>
    </div>
    """
  end

  @doc """
  A segmented control: one choice of `options` (`[{value, label}]`), the
  chosen one (`value`, compared as strings) an ink pill.

  With `event` the options are buttons in a `radiogroup` that push `event`
  with `phx-value-<name>` set to the option's value (`target` sets
  `phx-target`). With `patch_fun` (`value -> path`) they are patch links
  instead, the chosen one `aria-current="true"`, for state kept in the URL.
  """
  attr :name, :string, required: true
  attr :options, :list, required: true
  attr :value, :any, default: nil
  attr :event, :string, default: nil
  attr :target, :any, default: nil
  attr :patch_fun, :any, default: nil
  attr :label, :string, default: nil, doc: "aria-label of the group"
  attr :class, :any, default: nil
  attr :rest, :global

  def seg(%{patch_fun: patch_fun} = assigns) when is_function(patch_fun, 1) do
    ~H"""
    <div class={["n-seg", @class]} role="group" aria-label={@label} {@rest}>
      <.link
        :for={{value, label} <- @options}
        patch={@patch_fun.(value)}
        class={["n-seg__opt", chosen?(value, @value) && "is-on"]}
        aria-current={if chosen?(value, @value), do: "true"}
      >
        {label}
      </.link>
    </div>
    """
  end

  def seg(assigns) do
    ~H"""
    <div class={["n-seg", @class]} role="radiogroup" aria-label={@label} {@rest}>
      <button
        :for={{value, label} <- @options}
        type="button"
        role="radio"
        aria-checked={to_string(chosen?(value, @value))}
        class={["n-seg__opt", chosen?(value, @value) && "is-on"]}
        phx-click={@event}
        phx-target={@target}
        {%{"phx-value-#{@name}" => to_string(value)}}
      >
        {label}
      </button>
    </div>
    """
  end

  defp chosen?(value, current), do: to_string(value) == to_string(current)

  @doc """
  An on/off switch: a `button[role=switch]`, green when `checked`. `label`
  is its accessible name; `phx-click`, `phx-value-*` and the like pass
  through.
  """
  attr :checked, :boolean, required: true
  attr :label, :string, required: true
  attr :type, :string, default: "button"
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled form name value)

  def switch(assigns) do
    ~H"""
    <button
      type={@type}
      role="switch"
      class={["n-switch", @class]}
      aria-checked={to_string(@checked)}
      aria-label={@label}
      {@rest}
    ></button>
    """
  end

  @doc """
  The strip of actions for a table's selected rows. `:top` (over the
  table, shown while rows are selected): a sky strip with "<count>
  selected". `:bottom` (under the table): a sheet strip headed "With
  selected", its actions disabled by the caller until rows are chosen.
  """
  attr :position, :atom, default: :top, values: [:top, :bottom]
  attr :count, :integer, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def bulk_bar(assigns) do
    ~H"""
    <div class={["n-bulk", "n-bulk--#{@position}", @class]} {@rest}>
      <b :if={@position == :top and @count} class="n-bulk__count">{@count} selected</b>
      <span :if={@position == :bottom} class="n-lab">With selected</span>
      {render_slot(@inner_block)}
    </div>
    """
  end
end
