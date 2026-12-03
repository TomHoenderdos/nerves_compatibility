defmodule PortalWeb.ApiDocsHTML do
  @moduledoc "The `/api/docs` page."

  use PortalWeb, :html

  embed_templates "api_docs_html/*"

  @doc """
  Text from the spec, with its `backtick` spans set as code. HEEx escapes
  every segment, so a description can never inject markup.
  """
  attr :text, :string, default: nil

  def spec_text(assigns) do
    assigns = assign(assigns, :segments, segments(assigns.text))

    ~H"""
    <%= for {kind, text} <- @segments do %>
      <%= if kind == :code do %>
        <code class="n-inline-code">{text}</code>
      <% else %>
        {text}
      <% end %>
    <% end %>
    """
  end

  @doc "Paragraphs of a multi-paragraph description."
  def paragraphs(nil), do: []

  def paragraphs(text) do
    text
    |> String.split(~r/\n\s*\n/, trim: true)
    |> Enum.map(&String.trim/1)
  end

  defp segments(nil), do: []

  defp segments(text) do
    text
    |> String.split("`")
    |> Enum.with_index()
    |> Enum.reject(fn {segment, _index} -> segment == "" end)
    |> Enum.map(fn {segment, index} ->
      {if(rem(index, 2) == 1, do: :code, else: :text), segment}
    end)
  end

  @doc "A schema flattened into rows (`PortalWeb.ApiDocs.fields/2`) as a table."
  attr :id, :string, required: true
  attr :fields, :list, required: true

  def field_table(assigns) do
    ~H"""
    <div class="n-table-wrap">
      <table id={@id} class="n-table">
        <thead>
          <tr>
            <th>Field</th>
            <th>Type</th>
            <th>Description</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={field <- @fields}>
            <td class="n-table__mono" style={indent(field.depth)}>
              <span :if={field.depth > 0} class="n-table__dim">└ </span>{field.name}
              <span :if={field.required} class="n-required-tag" title="Always present">
                required
              </span>
            </td>
            <td class="n-table__mono n-table__dim">{field.type}</td>
            <td><.spec_text text={field.description} /></td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  # The table's own left padding (16px) plus 16px per nesting level, as an
  # inline style: a plain CSS class here would tie on specificity with
  # `.n-table td`'s padding and lose depending on source order.
  defp indent(depth), do: "padding-left: #{16 + depth * 16}px"

  @doc "Status-pill class per HTTP status class."
  def status_class("2" <> _), do: "n-status-pill n-status-pill--ok"
  def status_class("4" <> _), do: "n-status-pill n-status-pill--client"
  def status_class(_status), do: "n-status-pill n-status-pill--server"

  @doc "Method-tag class per HTTP verb."
  def method_class("GET"), do: "n-method n-method--get"
  def method_class("POST"), do: "n-method n-method--post"
  def method_class(_method), do: "n-method"
end
