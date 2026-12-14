defmodule PortalWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :portal

  # Signed, not encrypted: the cookie can be read but not tampered with.
  @session_options [
    store: :cookie,
    key: "_portal_key",
    signing_salt: "9Jt1oB+T",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: [connect_info: [session: @session_options]]

  plug Plug.Static,
    at: "/",
    from: :portal,
    gzip: not code_reloading?,
    only: PortalWeb.static_paths(),
    raise_on_missing_only: code_reloading?

  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
  end

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  # Not on the miss report routes, which parse a capped body after rate limits.
  plug PortalWeb.Plugs.BodyParsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug PortalWeb.Router
end
