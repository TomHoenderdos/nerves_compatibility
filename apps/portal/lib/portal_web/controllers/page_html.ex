defmodule PortalWeb.PageHTML do
  @moduledoc """
  Pages rendered by `PortalWeb.PageController`, from the `page_html` directory.
  """
  use PortalWeb, :html

  # The request-scan template shares its labels with the admin Queue tab.
  import PortalWeb.AdminComponents
  import PortalWeb.AdminKit

  embed_templates "page_html/*"
end
