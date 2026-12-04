defmodule PortalWeb.CinderThemeTest do
  use ExUnit.Case, async: true

  @theme Cinder.Theme.merge(PortalWeb.CinderTheme)

  test "tables are ledger tables in a scroller" do
    assert @theme.table_class == "n-lt"
    assert @theme.table_wrapper_class == "n-tblbox"
  end

  test "pagination, filters and bulk actions use the site's controls" do
    assert @theme.pagination_button_class == "n-btn n-btn--xs n-btn--ghost"
    assert @theme.pagination_current_class =~ "n-btn n-btn--xs"
    assert @theme.filter_text_input_class =~ "n-input"
    assert @theme.filter_select_input_class =~ "n-select"
    assert @theme.button_class == "n-btn n-btn--xs"
    assert @theme.button_danger_class == "n-btn--danger"
  end

  # daisyUI goes once no admin page uses it (Task 7); nothing Cinder
  # renders may keep it alive.
  @daisy ~w(table table-zebra btn btn-sm btn-xs btn-primary btn-ghost btn-error btn-neutral
            btn-disabled input input-bordered input-sm select select-bordered select-sm card
            card-body card-border badge checkbox checkbox-sm radio radio-sm alert alert-error
            loading loading-spinner fieldset form-control label rounded-box)

  test "no daisyUI class is left in the theme" do
    for {key, value} <- @theme, is_binary(value), class <- String.split(value) do
      refute class in @daisy, "#{key} still carries daisyUI's #{class}"
      refute class =~ ~r/(^|:)(bg|text|border)-(base|primary)/, "#{key} carries #{class}"
    end
  end
end
