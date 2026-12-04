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
  attr :style, :string, default: nil, doc: "merged after the `cols` style"
  attr :rest, :global
  slot :inner_block, required: true

  def kpis(assigns) do
    style =
      [assigns.cols && "--n-kpis: #{assigns.cols}", assigns.style]
      |> Enum.filter(& &1)
      |> Enum.join("; ")

    assigns = assign(assigns, :style_attr, if(style == "", do: [], else: [style: style]))

    ~H"""
    <div class={["n-kpis", @class]} {@style_attr} {@rest}>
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
  attr :class, :any, default: nil
  attr :rest, :global

  def kpi(assigns) do
    ~H"""
    <a :if={@href} href={@href} class={["n-kpi", @text && "n-kpi--text", @class]} {@rest}>
      <b class="n-kpi__value">{@value}</b>
      <span class="n-kpi__label">{@label}</span>
    </a>
    <div :if={!@href} class={["n-kpi", @text && "n-kpi--text", @class]} {@rest}>
      <b class="n-kpi__value">{@value}</b>
      <span class="n-kpi__label">{@label}</span>
    </div>
    """
  end

  @doc """
  A segmented control: one choice of `options` (`[{value, label}]`), the
  chosen one (`value`, compared as strings) an ink pill.

  Give it exactly one way to act:

    * `event`: buttons in a `radiogroup` that push `event` with
      `phx-value-<name>` set to the option's value (`target` sets
      `phx-target`).
    * `patch_fun` (`value -> path`): patch links, the chosen one
      `aria-current="true"`, for state kept in the URL.
    * `form`: a radio input per option, named `name`, so the choice submits
      with the surrounding form (`phx-submit`, `phx-change` or a plain POST).

  With none of them it raises, rather than render buttons that do nothing.

  `option_id` gives each option an id (on the button, the link, or the
  radio input): a prefix (`option_id="memory-kind"` gives
  `memory-kind-<value>`) or a function `value -> id`.
  """
  attr :name, :string, required: true
  attr :options, :list, required: true
  attr :value, :any, default: nil
  attr :event, :string, default: nil
  attr :target, :any, default: nil
  attr :patch_fun, :any, default: nil
  attr :form, :boolean, default: false, doc: "radio inputs that submit with the form"
  attr :label, :string, default: nil, doc: "aria-label of the group"

  attr :option_id, :any,
    default: nil,
    doc: "an id per option: a prefix (`<prefix>-<value>`) or a function `value -> id`"

  attr :class, :any, default: nil
  attr :rest, :global

  def seg(%{form: true} = assigns) do
    ~H"""
    <div class={["n-adm-seg", @class]} role="radiogroup" aria-label={@label} {@rest}>
      <label :for={{value, label} <- @options} class="n-adm-seg__opt">
        <input
          type="radio"
          id={option_id(@option_id, value)}
          class="sr-only"
          name={@name}
          value={to_string(value)}
          checked={chosen?(value, @value)}
        />
        <span>{label}</span>
      </label>
    </div>
    """
  end

  def seg(%{patch_fun: patch_fun} = assigns) when is_function(patch_fun, 1) do
    ~H"""
    <div class={["n-adm-seg", @class]} role="group" aria-label={@label} {@rest}>
      <.link
        :for={{value, label} <- @options}
        id={option_id(@option_id, value)}
        patch={@patch_fun.(value)}
        class={["n-adm-seg__opt", chosen?(value, @value) && "is-on"]}
        aria-current={if chosen?(value, @value), do: "true"}
      >
        {label}
      </.link>
    </div>
    """
  end

  def seg(%{event: event} = assigns) when is_binary(event) and event != "" do
    ~H"""
    <div class={["n-adm-seg", @class]} role="radiogroup" aria-label={@label} {@rest}>
      <button
        :for={{value, label} <- @options}
        id={option_id(@option_id, value)}
        type="button"
        role="radio"
        aria-checked={to_string(chosen?(value, @value))}
        class={["n-adm-seg__opt", chosen?(value, @value) && "is-on"]}
        phx-click={@event}
        phx-target={@target}
        {%{"phx-value-#{@name}" => to_string(value)}}
      >
        {label}
      </button>
    </div>
    """
  end

  def seg(%{name: name}) do
    raise ArgumentError,
          "seg #{inspect(name)} needs `event`, `patch_fun` or `form`, or its options do nothing"
  end

  defp chosen?(value, current), do: to_string(value) == to_string(current)

  defp option_id(nil, _value), do: nil
  defp option_id(prefix, value) when is_binary(prefix), do: "#{prefix}-#{value}"
  defp option_id(fun, value) when is_function(fun, 1), do: fun.(value)

  @doc """
  An on/off switch: a `button[role=switch]`, green when `checked`. `label`
  is its accessible name; `phx-click`, `phx-value-*` and the like pass
  through. For a switch inside a form, `switch_input/1`.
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
      class={["n-adm-switch", @class]}
      aria-checked={to_string(@checked)}
      aria-label={@label}
      {@rest}
    ></button>
    """
  end

  @doc """
  The same switch as a form field: an `input[type=checkbox][role=switch]`
  named `name` that submits `value` when on. No hidden "off" input: a form
  that needs one keeps its own before this.
  """
  attr :name, :string, required: true
  attr :value, :string, default: "true"
  attr :checked, :boolean, required: true
  attr :label, :string, required: true
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(disabled form)

  def switch_input(assigns) do
    ~H"""
    <input
      type="checkbox"
      role="switch"
      id={@id}
      class={["n-adm-switch", @class]}
      name={@name}
      value={@value}
      checked={@checked}
      aria-label={@label}
      {@rest}
    />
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
