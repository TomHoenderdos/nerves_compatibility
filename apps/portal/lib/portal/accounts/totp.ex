defmodule Portal.Accounts.Totp do
  @moduledoc """
  TOTP as a second factor for password logins.

  Six digits is a million guesses, and an attacker who already holds the password
  will spend them, so verification locks the secret after five failures. Replay inside
  one 30-second window is blocked by handing `NimbleTOTP` the time of the last
  accepted code. TOTP never satisfies the admin passkey requirement
  (`Portal.Accounts.Mfa`).

  ## Concurrency

  `confirm/3` and `verify/3` read the secret (the HMAC check runs in Elixir), then
  write. Two calls can read the same row before either writes, so every write that
  must not double-apply is a compare-and-swap: an extra `WHERE`
  (`Ash.Changeset.filter/2`) on the condition that made it valid, so the loser matches
  zero rows. `failed_attempts` is incremented in the database, never from the struct.
  """

  require Ash.Expr
  require Ash.Query
  require Logger

  alias Ash.Error.Changes.StaleRecord
  alias Portal.Accounts.{TotpSecret, User}

  @max_failures 5
  @lockout_seconds 15 * 60
  @issuer "Nerves Compatibility Tracker"
  # Must match NimbleTOTP's own default `:period` (we never override it).
  @period_seconds 30

  @doc """
  Mints a new secret for `user`, replacing any existing one, and returns it
  with the `otpauth://` URI to render as a QR code.

  The secret is unconfirmed until `confirm/3` proves one working code.
  """
  @spec start_enrolment(User.t()) :: {:ok, %{secret: binary(), uri: String.t()}}
  def start_enrolment(%User{id: user_id} = user) do
    :ok = disable(user)

    secret = NimbleTOTP.secret()

    TotpSecret
    |> Ash.Changeset.for_create(:create, %{secret: secret, user_id: user_id})
    |> Ash.create!(domain: Portal.Accounts)

    {:ok, %{secret: secret, uri: otpauth_uri(user, secret)}}
  end

  @doc """
  The secret and `otpauth://` URI for an enrolment still waiting on its first
  code.

  Lets a mistyped confirmation be re-rendered against the same QR code and the
  same manual key instead of costing the secret. A confirmed secret answers
  `:error`: there is no enrolment in flight, and re-displaying it would put a
  live factor's seed back on screen.

  Returns the secret as well as the URI because the page shows both -- no
  authenticator accepts a whole `otpauth://` URI in its manual-entry field.
  """
  @spec enrolment(User.t()) :: {:ok, %{secret: binary(), uri: String.t()}} | :error
  def enrolment(%User{} = user) do
    case get_secret(user) do
      {:ok, %TotpSecret{confirmed_at: nil, secret: secret}} ->
        {:ok, %{secret: secret, uri: otpauth_uri(user, secret)}}

      _ ->
        :error
    end
  end

  @doc """
  Turns an enrolled-but-unconfirmed secret into a real factor.

  Stamps `last_used_at` so the confirming code cannot immediately be replayed
  as a login. The write is guarded by `is_nil(confirmed_at)` so two concurrent
  confirmations of the same secret can't both succeed — the second finds the
  row no longer unconfirmed and loses.
  """
  @spec confirm(User.t(), String.t(), DateTime.t()) ::
          :ok | {:error, :not_enrolled | :invalid_code}
  def confirm(%User{} = user, code, now \\ DateTime.utc_now()) do
    with {:ok, secret} <- get_secret(user),
         true <- valid_code?(secret, code, now) do
      secret
      |> Ash.Changeset.for_update(:confirm, %{
        confirmed_at: now,
        last_used_at: now,
        failed_attempts: 0
      })
      |> Ash.Changeset.filter(Ash.Expr.expr(is_nil(confirmed_at)))
      |> Ash.update(domain: Portal.Accounts)
      |> case do
        {:ok, _updated} -> :ok
        {:error, error} -> confirmation_error(error)
      end
    else
      :error -> {:error, :not_enrolled}
      false -> {:error, :invalid_code}
    end
  end

  @doc """
  Checks a code against the user's confirmed secret.
  """
  @spec verify(User.t(), String.t(), DateTime.t()) ::
          :ok | {:error, :not_enrolled | :invalid_code | {:locked, DateTime.t()}}
  def verify(%User{} = user, code, now \\ DateTime.utc_now()) do
    with {:ok, secret} <- confirmed_secret(user),
         :ok <- check_lock(secret, now) do
      if valid_code?(secret, code, now) do
        claim_window(secret, user, now)
      else
        record_failure(secret, user, now)
      end
    end
  end

  @spec confirmed?(User.t()) :: boolean()
  def confirmed?(%User{} = user), do: match?({:ok, _}, confirmed_secret(user))

  @spec get_secret(User.t()) :: {:ok, TotpSecret.t()} | :error
  def get_secret(%User{id: user_id}) do
    TotpSecret
    |> Ash.Query.filter(user_id == ^user_id)
    |> Ash.read(domain: Portal.Accounts)
    |> case do
      {:ok, [secret]} -> {:ok, secret}
      _ -> :error
    end
  end

  @doc """
  Removes `user`'s authenticator app, returning the user.

  A confirmed one is a second factor, and may be on a lost or stolen phone,
  so every session on the account ends with it
  (`Portal.Accounts.revoke_sessions_with/2`); the user comes back revoked for
  the caller to re-stamp its own session. An enrolment never confirmed was
  never a factor, and goes without revoking anything.
  """
  @spec remove(User.t()) :: {:ok, User.t()} | {:error, term()}
  def remove(%User{} = user) do
    case get_secret(user) do
      {:ok, %TotpSecret{confirmed_at: %DateTime{}} = secret} ->
        Portal.Accounts.revoke_sessions_with(user, fn ->
          Ash.destroy(secret, domain: Portal.Accounts)
        end)

      {:ok, secret} ->
        Ash.destroy!(secret, domain: Portal.Accounts)
        {:ok, user}

      :error ->
        {:ok, user}
    end
  end

  @doc "`remove/1` for callers that do not need the user back."
  @spec disable(User.t()) :: :ok
  def disable(%User{} = user) do
    {:ok, _user} = remove(user)
    :ok
  end

  defp otpauth_uri(%User{} = user, secret) do
    NimbleTOTP.otpauth_uri("#{@issuer}:#{user.username}", secret, issuer: @issuer)
  end

  defp confirmed_secret(user) do
    case get_secret(user) do
      {:ok, %TotpSecret{confirmed_at: nil}} -> {:error, :not_enrolled}
      {:ok, secret} -> {:ok, secret}
      :error -> {:error, :not_enrolled}
    end
  end

  # Only the current step is accepted, by decision (RFC 6238 §5.2 would allow one back).
  # Accepting more needs a wider `claim_window/3` guard, or replay reopens.
  defp valid_code?(%TotpSecret{} = secret, code, now) when is_binary(code) do
    NimbleTOTP.valid?(secret.secret, String.trim(code),
      time: now,
      since: secret.last_used_at
    )
  end

  defp valid_code?(_secret, _code, _now), do: false

  defp check_lock(%TotpSecret{locked_until: nil}, _now), do: :ok

  defp check_lock(%TotpSecret{locked_until: until}, now) do
    if DateTime.compare(now, until) == :lt, do: {:error, {:locked, until}}, else: :ok
  end

  # The real replay guard: `valid_code?/3` reads a possibly stale struct, so
  # the `WHERE` makes at most one of two concurrent callers win the window.
  defp claim_window(secret, user, now) do
    boundary = step_start(now)

    secret
    |> Ash.Changeset.for_update(:record_success, %{
      last_used_at: now,
      failed_attempts: 0,
      locked_until: nil
    })
    |> Ash.Changeset.filter(Ash.Expr.expr(is_nil(last_used_at) or last_used_at < ^boundary))
    |> Ash.update(domain: Portal.Accounts)
    |> case do
      {:ok, _updated} ->
        :ok

      {:error, error} ->
        if stale?(error), do: record_failure(secret, user, now), else: raise(error)
    end
  end

  defp step_start(now) do
    unix = DateTime.to_unix(now)
    DateTime.from_unix!(div(unix, @period_seconds) * @period_seconds)
  end

  # Database-side increment, so concurrent failures never lose a count.
  defp record_failure(secret, user, now) do
    updated =
      secret
      |> Ash.Changeset.for_update(:record_failure, %{})
      |> Ash.Changeset.atomic_update(:failed_attempts, Ash.Expr.expr(failed_attempts + 1))
      |> Ash.update!(domain: Portal.Accounts)

    if updated.failed_attempts >= @max_failures do
      lock(updated, user, now)
    else
      {:error, :invalid_code}
    end
  end

  # Locks only if still at the threshold at write time; losing to a concurrent
  # reset or lock reports this attempt as merely invalid.
  defp lock(secret, user, now) do
    until = DateTime.add(now, @lockout_seconds, :second)

    secret
    |> Ash.Changeset.for_update(:record_failure, %{failed_attempts: 0, locked_until: until})
    |> Ash.Changeset.filter(Ash.Expr.expr(failed_attempts >= ^@max_failures))
    |> Ash.update(domain: Portal.Accounts)
    |> case do
      {:ok, _updated} ->
        Logger.warning(
          "TOTP locked for user #{user.username} until #{DateTime.to_iso8601(until)}"
        )

        {:error, {:locked, until}}

      {:error, error} ->
        if stale?(error), do: {:error, :invalid_code}, else: raise(error)
    end
  end

  # `Ash.update/2` wraps a lost compare-and-swap in `Ash.Error.Invalid`; any
  # other write failure must surface loudly.
  defp stale?(%Ash.Error.Invalid{errors: errors}) do
    Enum.any?(errors, &match?(%StaleRecord{}, &1))
  end

  defp stale?(_error), do: false

  defp confirmation_error(error) do
    if stale?(error), do: {:error, :invalid_code}, else: raise(error)
  end
end
