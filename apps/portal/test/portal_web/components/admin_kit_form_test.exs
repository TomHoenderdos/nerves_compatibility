defmodule PortalWeb.AdminKitFormTest do
  # The kit's form fields (`seg form`, `switch_input`) submit through a real
  # LiveView form, with the values the page's handlers read.
  use PortalWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  defmodule FormLive do
    use Phoenix.LiveView
    import PortalWeb.AdminKit

    def mount(_params, %{"test_pid" => pid}, socket) do
      {:ok, assign(socket, test_pid: pid, mode: "auto", enabled: true)}
    end

    def render(assigns) do
      ~H"""
      <form id="kit-form" phx-submit="save" phx-change="change">
        <input type="hidden" name="argus[enabled]" value="false" />
        <.switch_input
          id="argus-enabled"
          name="argus[enabled]"
          checked={@enabled}
          label="Run argus"
        />
        <.seg
          name="remote_form[remote_mode]"
          label="Mode"
          value={@mode}
          options={[{"off", "off"}, {"auto", "auto"}, {"on", "on"}]}
          form
        />
        <button type="submit">Save</button>
      </form>
      """
    end

    def handle_event(event, params, socket) do
      send(socket.assigns.test_pid, {event, Map.drop(params, ["_target"])})
      {:noreply, socket}
    end
  end

  test "the chosen radio and the switch submit with the form", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, FormLive, session: %{"test_pid" => self()})

    view |> form("#kit-form") |> render_submit()

    assert_received {"save",
                     %{
                       "argus" => %{"enabled" => "true"},
                       "remote_form" => %{"remote_mode" => "auto"}
                     }}

    view
    |> form("#kit-form", %{
      "argus" => %{"enabled" => "false"},
      "remote_form" => %{"remote_mode" => "on"}
    })
    |> render_change()

    assert_received {"change",
                     %{
                       "argus" => %{"enabled" => "false"},
                       "remote_form" => %{"remote_mode" => "on"}
                     }}
  end
end
