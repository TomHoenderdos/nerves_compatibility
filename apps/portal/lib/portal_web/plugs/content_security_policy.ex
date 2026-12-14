defmodule PortalWeb.Plugs.ContentSecurityPolicy do
  @moduledoc """
  Sets a strict `content-security-policy` header with a fresh per-request
  nonce, assigned as `:csp_nonce` for inline `<script>` tags (Oban Web's root
  layout reads it via `csp_nonce_assign_key: :csp_nonce` in the router).

  `script-src` is `'self'` plus the nonce, never `'unsafe-inline'` or
  `'unsafe-eval'`. The only other script origin is the Umami tag
  (`PortalWeb.Layouts.umami_script_host/0`), added only when it is configured.

  Place it after `plug :put_secure_browser_headers`, whose default policy it
  overwrites.
  """

  import Plug.Conn

  @base_uri "base-uri 'self'"
  @object_src "object-src 'none'"
  # Not `'none'`: `/admin/monitor` frames `/admin/oban` from the same origin.
  @frame_ancestors "frame-ancestors 'self'"

  def init(opts), do: opts

  def call(conn, _opts) do
    nonce = nonce()

    script_src = Enum.join(["'self'", "'nonce-#{nonce}'" | extra_script_src()], " ")

    policy =
      Enum.join([@base_uri, @object_src, @frame_ancestors, "script-src " <> script_src], "; ")

    conn
    |> assign(:csp_nonce, nonce)
    |> put_resp_header("content-security-policy", policy)
  end

  defp nonce, do: Base.encode64(:crypto.strong_rand_bytes(16))

  defp extra_script_src do
    if Application.get_env(:portal, :umami_website_id) do
      [PortalWeb.Layouts.umami_script_host()]
    else
      []
    end
  end
end
