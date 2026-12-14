defmodule PortalWeb.UserAuth do
  @moduledoc """
  Session handling for logins, and the LiveView `on_mount` hook
  `:assign_current_user`. Controllers, LiveViews and
  `PortalWeb.Plugs.RequireAdmin` all derive the user through
  `Portal.Accounts.session_user/2`.

  Revoking: the session store is the signed cookie, so there is no server
  session to delete. Each login stamps `:session_started_at`, and a session
  older than the user's `sessions_valid_after` counts as signed out
  (`Portal.Accounts.revoke_sessions/1`). Admin reset, admin revoke, password
  change, passkey removal and "sign out everywhere" revoke; changes users make
  to their own account re-stamp the current session (`restamp_session/2`).
  Plain sign-out only clears this browser's cookie and disconnects live sockets.

  A half-finished login lives under `:pending_user_id`, never `:user_id`, so it
  grants nothing: every plug and hook reads `:user_id` alone.
  """

  use PortalWeb, :verified_routes

  import Phoenix.Component, only: [assign: 3]
  import Plug.Conn, except: [assign: 3]

  alias Portal.Accounts.User

  @pending_ttl_seconds 300

  def on_mount(:assign_current_user, _params, session, socket) do
    {:cont, assign(socket, :current_user, current_user_from_session(session))}
  end

  @doc """
  Signs `user` in, having proven `method`.
  """
  @spec complete_login(Plug.Conn.t(), User.t(), atom()) :: Plug.Conn.t()
  def complete_login(conn, %User{} = user, method) do
    conn
    # A no-op under the cookie store, kept for the day the store is server-side.
    |> configure_session(renew: true)
    |> put_session(:user_id, user.id)
    # Microseconds, matching `sessions_valid_after`.
    |> put_session(:session_started_at, System.system_time(:microsecond))
    |> put_session(:live_socket_id, Portal.Accounts.live_socket_id(user.id))
    # How the session was established, unlike `:reauth_method`. `RequireAdmin`
    # gates on this: a later step-up must neither grant nor revoke admin.
    |> put_session(:login_method, method)
    |> mark_reauth(method)
    |> drop_pending()
    # An abandoned provider sign-in must not later mint an account from here.
    |> delete_session(:pending_identity)
  end

  @doc """
  The user this conn's session belongs to, or `nil` if it is signed out or
  revoked (`Portal.Accounts.session_user/2`).
  """
  @spec current_user(Plug.Conn.t()) :: User.t() | nil
  def current_user(conn) do
    Portal.Accounts.session_user(
      get_session(conn, :user_id),
      get_session(conn, :session_started_at)
    )
  end

  @doc """
  Keeps this session valid across a revocation the user made from it.

  Call it after `Portal.Accounts.revoke_sessions/1`, or any change that
  revokes, ideally with the user that change returned. The new start is now,
  or the user's `sessions_valid_after` should the clock have stepped back
  past it.
  """
  @spec restamp_session(Plug.Conn.t(), User.t() | nil) :: Plug.Conn.t()
  def restamp_session(conn, user \\ nil) do
    now = System.system_time(:microsecond)

    started =
      case user do
        %User{sessions_valid_after: %DateTime{} = cutoff} ->
          max(now, DateTime.to_unix(cutoff, :microsecond))

        _other ->
          now
      end

    put_session(conn, :session_started_at, started)
  end

  @doc """
  Drops what signs this session in, leaving the CSRF token and the flash.

  For a session `current_user/1` refused: it grants nothing either way, and
  clearing it keeps a stale cookie from being carried around.
  """
  @spec drop_login(Plug.Conn.t()) :: Plug.Conn.t()
  def drop_login(conn) do
    conn
    |> delete_session(:user_id)
    |> delete_session(:session_started_at)
    |> delete_session(:live_socket_id)
    |> delete_session(:login_method)
    |> delete_session(:reauth_method)
    |> delete_session(:reauth_at)
  end

  @doc """
  The credential this session was signed in with, if any.
  """
  @spec login_method(Plug.Conn.t()) :: atom() | nil
  def login_method(conn), do: get_session(conn, :login_method)

  @doc """
  Records that `method` was proven just now, starting a fresh step-up window.
  """
  @spec mark_reauth(Plug.Conn.t(), atom()) :: Plug.Conn.t()
  def mark_reauth(conn, method) when is_atom(method) do
    conn
    |> put_session(:reauth_method, method)
    |> put_session(:reauth_at, System.system_time(:second))
  end

  @spec reauth_method(Plug.Conn.t()) :: atom() | nil
  def reauth_method(conn), do: get_session(conn, :reauth_method)

  @spec reauth_at(Plug.Conn.t()) :: integer() | nil
  def reauth_at(conn), do: get_session(conn, :reauth_at)

  @doc """
  Parks a password-authenticated user until they clear the second step.
  """
  @spec start_pending(Plug.Conn.t(), User.t()) :: Plug.Conn.t()
  def start_pending(conn, %User{} = user) do
    conn
    |> drop_login()
    |> put_session(:pending_user_id, user.id)
    |> put_session(:pending_started_at, System.system_time(:second))
  end

  @spec drop_pending(Plug.Conn.t()) :: Plug.Conn.t()
  def drop_pending(conn) do
    conn
    |> delete_session(:pending_user_id)
    |> delete_session(:pending_started_at)
  end

  @doc """
  The user waiting on a second factor, if the pending session is still valid.

  Expiry is checked here rather than at the call sites so there is one place
  for the five-minute rule to live, and so is revocation: a pending sign-in
  that started before the user's `sessions_valid_after` is refused.
  """
  @spec pending_user(Plug.Conn.t()) :: {:ok, User.t()} | :error
  def pending_user(conn) do
    with user_id when is_binary(user_id) <- get_session(conn, :pending_user_id),
         started when is_integer(started) <- get_session(conn, :pending_started_at),
         elapsed = System.system_time(:second) - started,
         true <- elapsed >= 0 and elapsed <= @pending_ttl_seconds,
         {:ok, %User{} = user} <- Portal.Accounts.get_user(user_id),
         # A revocation ends a half-finished sign-in too. Whole seconds,
         # floored: a sign-in in the same second as a revocation is refused.
         true <- Portal.Accounts.session_current?(user, started * 1_000_000) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  # An admin without a passkey sign-in goes to `/settings/security`, not to an
  # `/admin` that `RequireAdmin` would bounce with an error flash.
  @spec landing_path(User.t(), atom() | nil) :: String.t()
  def landing_path(user, method) do
    cond do
      user.password_reset_required -> ~p"/settings"
      not Portal.Accounts.admin?(user) -> ~p"/request-scan"
      not Portal.Accounts.Mfa.admin_satisfied?(user) -> ~p"/settings/security"
      method == :passkey -> ~p"/admin"
      true -> ~p"/settings/security"
    end
  end

  # A connected mount presents the session from the page, so check it again.
  defp current_user_from_session(session) do
    Portal.Accounts.session_user(session["user_id"], session["session_started_at"])
  end
end
