defmodule PortalWeb.ProviderAuthController.UnknownProvider do
  @moduledoc """
  `/auth/:provider/...` named a provider this app does not know. Raised rather
  than rendered, so the endpoint answers 404 via `:plug_status` like any other
  missing route.
  """

  defexception message: "unknown identity provider", plug_status: 404
end
