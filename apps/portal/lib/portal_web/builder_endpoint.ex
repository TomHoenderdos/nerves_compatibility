defmodule PortalWeb.BuilderEndpoint do
  @moduledoc """
  The mTLS listener remote builders talk to (`Portal.Builders.Listener`
  configures its `https:`). JSON and multipart bodies only; no sessions, static
  files or sockets.
  """
  use Phoenix.Endpoint, otp_app: :portal

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :builder_endpoint]

  # Bodies are parsed after the certificate check, so no anonymous spooling.
  plug PortalWeb.BuilderRouter
end
