defmodule PortalWeb.CinderTheme do
  @moduledoc """
  Cinder tables in the admin pages render as the admin kit's ledger tables
  (`.n-lt` in a `.n-tblbox` scroller, `assets/css/site-admin.css`), with the
  site's buttons, inputs and selects for pagination, filters and bulk
  actions. Built on Cinder's plain default theme, not `daisy_ui`, so no
  daisyUI class reaches the page through Cinder.
  """

  use Cinder.Theme

  # Table
  set :container_class, "n-cinder"
  set :controls_class, "n-cinder__controls"
  set :table_wrapper_class, "n-tblbox"
  set :table_class, "n-lt"
  set :th_class, ""
  set :empty_class, "n-lt__empty"
  set :error_container_class, "n-cinder__error"

  # Filters
  set :filter_container_class, "n-cinder__filters"
  set :filter_header_class, "n-cinder__filters-head"
  set :filter_title_class, "n-lab"
  set :filter_count_class, "n-pill n-pill--info"
  set :filter_clear_all_class, "n-btn n-btn--xs n-btn--ghost"
  set :filter_inputs_class, "n-cinder__inputs"
  set :filter_input_wrapper_class, "n-cinder__field"
  set :filter_label_class, "n-lab"
  set :filter_clear_button_class, "n-cinder__clear"
  set :filter_text_input_class, "n-input"
  set :filter_date_input_class, "n-input"
  set :filter_number_input_class, "n-input n-cinder__number"
  set :filter_select_input_class, "n-select"
  set :filter_select_container_class, "n-cinder__dropdown"
  set :filter_select_dropdown_class, "n-cinder__menu"
  set :filter_select_option_class, "n-cinder__option"
  set :filter_select_label_class, "n-cinder__option-label"
  set :filter_select_empty_class, "n-cinder__option-empty"
  set :filter_select_placeholder_class, "n-cinder__placeholder"
  # `.n-select` draws its own arrow.
  set :filter_select_arrow_class, ""
  set :filter_multiselect_container_class, "n-cinder__dropdown"
  set :filter_multiselect_dropdown_class, "n-cinder__menu"
  set :filter_multiselect_option_class, "n-cinder__option"
  set :filter_multiselect_label_class, "n-cinder__option-label"
  set :filter_multiselect_empty_class, "n-cinder__option-empty"
  set :filter_radio_group_container_class, "n-cinder__radios"
  set :filter_radio_group_option_class, "n-cinder__radio"
  set :filter_checkbox_container_class, "n-cinder__radios"
  set :filter_multicheckboxes_container_class, "n-cinder__radios"
  set :filter_multicheckboxes_option_class, "n-cinder__radio"
  set :filter_range_container_class, "n-cinder__range"
  set :filter_range_separator_class, "n-cinder__range-sep"
  set :search_input_class, "n-input"

  # Pagination
  set :pagination_wrapper_class, "n-cinder__pager"
  set :pagination_container_class, "n-cinder__pager-row"
  set :pagination_info_class, "n-cinder__pager-info"
  set :pagination_count_class, "n-cinder__pager-count"
  set :pagination_nav_class, "n-cinder__pager-nav"
  set :pagination_button_class, "n-btn n-btn--xs n-btn--ghost"
  set :pagination_current_class, "n-btn n-btn--xs n-cinder__pager-current"
  set :page_size_container_class, "n-cinder__pager-size"
  set :page_size_label_class, "n-lab"
  set :page_size_dropdown_class, "n-select n-cinder__pager-select"
  set :page_size_dropdown_container_class, "n-cinder__menu"
  set :page_size_option_class, "n-cinder__option"
  set :page_size_selected_class, "is-on"

  # Loading
  set :loading_overlay_class, "n-cinder__loading-at"
  set :loading_container_class, "n-cinder__loading"
  set :loading_spinner_class, "n-cinder__spinner"
  set :loading_spinner_circle_class, "n-cinder__spinner-track"

  # Selection and bulk actions. The bar shows above the table whether or
  # not rows are selected; `site-admin.css` tints it once one of its
  # buttons is enabled.
  set :selected_row_class, "is-selected"
  set :bulk_actions_container_class, "n-bulk n-bulk--cinder"
  set :button_class, "n-btn n-btn--xs"
  set :button_primary_class, ""
  set :button_secondary_class, "n-btn--ghost"
  set :button_danger_class, "n-btn--danger"
  set :button_disabled_class, ""
end
