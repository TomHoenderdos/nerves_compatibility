defmodule PortalWeb.LayoutsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  test "app shell renders the Nerves Compatibility nav, not the Phoenix scaffold nav" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <PortalWeb.Layouts.app flash={%{}}>
        <p>content here</p>
      </PortalWeb.Layouts.app>
      """)

    assert html =~ "site-nav"
    assert html =~ "Nerves Compatibility"
    assert html =~ "content here"
    refute html =~ "Get Started"
    refute html =~ "phoenixframework.org"
  end

  # The flash is a toast in the site look: a `.n-notice` card (info sky,
  # error danger) with its title, message and close button, no daisyUI.
  test "the flash renders site-look toasts for info and error" do
    assigns = %{}

    doc =
      rendered_to_string(~H"""
      <PortalWeb.Layouts.flash_group flash={%{"info" => "Saved.", "error" => "Nope."}} />
      """)
      |> LazyHTML.from_fragment()

    info = LazyHTML.query(doc, ~s(#flash-info.n-toast[role="alert"] > .n-notice.n-notice--info))
    assert info |> LazyHTML.text() |> String.trim() == "Saved."
    assert LazyHTML.query(info, "button.n-toast__close[aria-label='close']") |> Enum.count() == 1

    error =
      LazyHTML.query(doc, ~s(#flash-error.n-toast[role="alert"] > .n-notice.n-notice--danger))

    assert error |> LazyHTML.text() |> String.trim() == "Nope."

    html = LazyHTML.to_html(doc)

    for daisy <- ~w(toast-top toast-end alert-info alert-error) do
      refute html =~ daisy
    end

    assert LazyHTML.query(doc, "#client-error.n-toast[hidden] .n-toast__title")
           |> LazyHTML.text() == "We can't find the internet"
  end

  # Regression: the `hidden` attribute is the only thing keeping these toasts off
  # the page, so `JS.remove_attribute("hidden")` without a `to:` -- which targets
  # the element carrying the binding -- un-hid the server-error toast on *every*
  # disconnect, an ordinary reload included. Each command in the chain has to name
  # the same selector as the `show/1` it is piped onto.
  test "a disconnect toast un-hides only itself, and only for its own error class" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <PortalWeb.Layouts.flash_group flash={%{}} id="flash-group" />
      """)

    for kind <- ~w(client server) do
      selector = ".phx-#{kind}-error ##{kind}-error"

      commands =
        Regex.run(~r/id="#{kind}-error".*?phx-disconnected="([^"]*)"/s, html)
        |> List.last()
        |> String.replace("&quot;", ~s("))
        |> String.replace("&amp;", "&")
        |> Jason.decode!()

      assert Enum.any?(commands, fn [name, _] -> name == "remove_attr" end),
             "#{kind}-error no longer removes the hidden attribute"

      for [name, opts] <- commands do
        assert opts["to"] == selector,
               "#{kind}-error runs #{name} against #{inspect(opts["to"])} " <>
                 "rather than #{selector}, so it fires on any disconnect"
      end
    end
  end
end
