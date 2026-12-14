defmodule PortalWeb.RequestRedirectController do
  @moduledoc """
  `/requests/:id`: sends links already shared (confirmations, admin pages,
  bookmarks) to the package page, which now shows a package's builds.
  """

  use PortalWeb, :controller

  def show(conn, %{"id" => id}) do
    case Portal.ScanRequests.get_request(id) do
      {:ok, request} ->
        redirect(conn, to: ~p"/packages/#{request.package_name}")

      {:error, _reason} ->
        conn
        |> put_flash(:error, "Request not found")
        |> redirect(to: ~p"/packages")
    end
  end
end
