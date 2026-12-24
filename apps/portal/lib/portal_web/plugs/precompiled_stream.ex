defmodule PortalWeb.Plugs.PrecompiledStream do
  @moduledoc """
  Names the precompiled stream a route serves in `:precompiled_stream`. A
  beta route answers 404 while the beta stream is off.
  """

  import Plug.Conn

  alias Portal.Precompiled.Beta

  def init(opts), do: Keyword.fetch!(opts, :stream)

  def call(conn, :official), do: assign(conn, :precompiled_stream, :official)

  def call(conn, :beta) do
    if Beta.enabled?() do
      assign(conn, :precompiled_stream, :beta)
    else
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(404, ~s({"error":"not found"}))
      |> halt()
    end
  end
end
