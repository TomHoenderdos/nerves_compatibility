defmodule Compatibility.HexRegistryKey do
  @moduledoc """
  The public key every registry check here verifies hex.pm's registry
  files with: `Portal.HexRegistry`, `Portal.HexDeps` and
  `NccAgent.HexRegistry`.

  It is hex.pm's single RSA registry key, the `repo_public_key` that
  hex_core 0.21 defaulted to. hex_core 0.22 defaults to hex.pm's root keys
  instead (`repo_public_key` is `undefined` there), which verify through
  signed key lists (`registry-signing-keys.md` in hexpm/specifications) and
  not through this key. hex.pm still fills the `signature` field with this
  key, and stops one month after the Gleam release that supports root keys
  (hex.pm blog, "Security incident follow-up", 2026-12-07). Before then the
  checks above move to root keys and this module goes.
  """

  @key """
  -----BEGIN PUBLIC KEY-----
  MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEApqREcFDt5vV21JVe2QNB
  Edvzk6w36aNFhVGWN5toNJRjRJ6m4hIuG4KaXtDWVLjnvct6MYMfqhC79HAGwyF+
  IqR6Q6a5bbFSsImgBJwz1oadoVKD6ZNetAuCIK84cjMrEFRkELtEIPNHblCzUkkM
  3rS9+DPlnfG8hBvGi6tvQIuZmXGCxF/73hU0/MyGhbmEjIKRtG6b0sJYKelRLTPW
  XgK7s5pESgiwf2YC/2MGDXjAJfpfCd0RpLdvd4eRiXtVlE9qO9bND94E7PgQ/xqZ
  J1i2xWFndWa6nfFnRxZmCStCOZWYYPlaxr+FZceFbpMwzTNs4g3d4tLNUcbKAIH4
  0wIDAQAB
  -----END PUBLIC KEY-----\
  """

  @doc "hex.pm's RSA registry key, PEM-encoded."
  @spec pem() :: binary()
  def pem, do: @key
end
