defmodule PortalWeb.Plugs.BodyParsers do
  @moduledoc """
  The endpoint's `Plug.Parsers`, except on `/api/precompiled/reports` and its
  beta twin: those routes parse a 256 KiB-capped body after their rate limits
  (`PortalWeb.Plugs.ReportBody`), so no client body is read before a limit.
  """

  @behaviour Plug

  @impl true
  def init(opts), do: Plug.Parsers.init(opts)

  @impl true
  def call(conn, opts) do
    if report_route?(conn.path_info), do: conn, else: Plug.Parsers.call(conn, opts)
  end

  # The router decodes `path_info`: `/api/precompiled/%72eports` matches too.
  defp report_route?(path_info) do
    case Enum.map(path_info, &decode/1) do
      ["api", "precompiled", "reports" | _] -> true
      ["api", "precompiled", "beta", "reports" | _] -> true
      _ -> false
    end
  end

  defp decode(segment) do
    URI.decode(segment)
  rescue
    ArgumentError -> segment
  end
end
