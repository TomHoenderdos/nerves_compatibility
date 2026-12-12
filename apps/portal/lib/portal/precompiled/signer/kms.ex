defmodule Portal.Precompiled.Signer.Kms do
  @moduledoc """
  Signs through Cloud KMS `asymmetricSign` (REST). The SHA-256 of the
  message goes out as `digest.sha256` with its CRC32C, and every reply is
  checked: its `name` must be the key version asked for,
  `verifiedDigestCrc32c` must be true, and `signatureCrc32c` must match the
  signature bytes. Anything else is refused.

  The access token comes from a service-account key file (`credential_path`,
  from systemd `LoadCredential=`), exchanged by a signed JWT (RS256) for a
  one-hour token. The token is cached until five minutes before it expires,
  under the token URL, the account, the key id and the SHA-256 of the key
  file, so a changed file never reuses another file's token. A 401 from KMS
  drops the cached token.

  At most four attempts per signature: the first, then one after each of
  the `backoff_ms` waits (default 1 s, 4 s, 16 s). Only transport errors,
  429 and 5xx are retried; anything else is refused at once. Each HTTP
  request is bounded by `timeout_ms` (default 10 s) for the connection and
  again for the whole response, from the request sent to its last byte, so
  a reply that drips never holds the caller; the pool checkout adds at most
  Finch's 5 s. An attempt is the sign request, preceded by a token request
  when no token is cached. A KMS that answers nothing costs
  4 x 10 s + 21 s = 61 s; the bound at worst is 4 x 2 x 25 s + 21 s, about
  3.7 min. URLs must be https, except plain http to a loopback address
  (tests).

  No error, log line or exception text carries the token, the JWT, the key
  file's contents or a path that looks like key material.
  """
  @behaviour Portal.Precompiled.Signer
  require Logger
  alias Portal.Precompiled.{Crc32c, Keys}

  @scope "https://www.googleapis.com/auth/cloudkms"
  @grant "urn:ietf:params:oauth:grant-type:jwt-bearer"
  @name ~r/\Aprojects\/[^\/:?#]+\/locations\/[^\/:?#]+\/keyRings\/[^\/:?#]+\/cryptoKeys\/[^\/:?#]+\/cryptoKeyVersions\/[0-9]+\z/
  @kms_url "https://cloudkms.googleapis.com"
  @timeout 10_000
  @backoff [1_000, 4_000, 16_000]
  # Finch's default pool checkout bound, which Req does not override here.
  @pool_timeout 5_000
  # A cached token is replaced this many seconds before it expires.
  @early 300
  @loopback ["127.0.0.1", "localhost", "::1"]
  @bad_name "malformed key version name"

  @doc "`PRECOMPILED_KMS_KEYS`: comma-separated `<key version name>=<keyid>` pairs."
  @spec parse_keys(String.t() | nil) :: {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  def parse_keys(nil), do: {:ok, []}

  def parse_keys(value) when is_binary(value) do
    pairs =
      value
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&String.split(&1, "=", parts: 2))

    cond do
      not Enum.all?(pairs, &match?([_, _], &1)) ->
        {:error, "PRECOMPILED_KMS_KEYS: each entry is <key version name>=<keyid>"}

      not Enum.all?(pairs, fn [n, id] -> n =~ @name and id =~ ~r/\A[0-9a-f]{64}\z/ end) ->
        {:error, "PRECOMPILED_KMS_KEYS: a malformed key version name or keyid"}

      length(Enum.uniq_by(pairs, &hd/1)) != length(pairs) ->
        {:error, "PRECOMPILED_KMS_KEYS: a key version named twice"}

      # One key behind two versions is an operator typo: refused before any signature.
      length(Enum.uniq_by(pairs, &List.last/1)) != length(pairs) ->
        {:error, "PRECOMPILED_KMS_KEYS: a keyid named twice"}

      true ->
        {:ok, Enum.map(pairs, &List.to_tuple/1)}
    end
  end

  @doc false
  @impl true
  @spec sign(String.t(), binary()) ::
          {:ok, binary()} | {:error, :kms_unavailable | {:kms_refused, String.t()}}
  def sign(name, message) when is_binary(name) and is_binary(message) do
    digest = :crypto.hash(:sha256, message)

    body = %{
      "digest" => %{"sha256" => Base.encode64(digest)},
      "digestCrc32c" => Integer.to_string(Crc32c.checksum(digest))
    }

    with true <- name =~ @name || {:error, {:kms_refused, @bad_name}, @bad_name},
         {:ok, reply} <- attempt(fn -> post_sign(name, body) end, backoffs()),
         {:ok, sig} <- check_reply(reply, name) do
      {:ok, sig}
    else
      {:error, error, why} -> fail(error, why)
    end
  rescue
    # Never let an exception's text (it may hold request options) reach a log.
    e -> fail({:kms_refused, "internal error"}, "internal error (#{inspect(e.__struct__)})")
  catch
    kind, _ -> fail({:kms_refused, "internal error"}, "internal error (#{kind})")
  end

  def sign(_name, _message), do: fail({:kms_refused, "bad arguments"}, "bad arguments")

  @doc """
  The PEM of a key version's public key (`getPublicKey`). Only the staging
  test calls it; the production account may not read public keys and gets
  `{:error, {:kms_refused, _}}`.
  """
  @spec public_key_pem(String.t()) ::
          {:ok, String.t()} | {:error, :kms_unavailable | {:kms_refused, String.t()}}
  def public_key_pem(name) when is_binary(name) do
    with true <- name =~ @name || {:error, {:kms_refused, @bad_name}, @bad_name},
         {:ok, reply} <- attempt(fn -> get_public_key(name) end, backoffs()),
         %{"pem" => pem} when is_binary(pem) <- reply,
         true <-
           reply["name"] == name ||
             {:error, {:kms_refused, "reply names another key version"}, nil},
         true <-
           pem_crc_ok?(pem, reply["pemCrc32c"]) ||
             {:error, {:kms_refused, "PEM CRC32C differs"}, nil} do
      {:ok, pem}
    else
      {:error, error, _why} -> {:error, error}
      _ -> {:error, {:kms_refused, "malformed public key reply"}}
    end
  rescue
    _ -> {:error, {:kms_refused, "internal error"}}
  catch
    _, _ -> {:error, {:kms_refused, "internal error"}}
  end

  @doc "The last signing failure on this node and when it happened, or nil."
  @spec last_error() :: {DateTime.t(), String.t()} | nil
  def last_error, do: :persistent_term.get({__MODULE__, :last_error}, nil)

  @doc false
  # The moduledoc's bound for one sign/2 at the production defaults.
  @spec worst_case_ms() :: pos_integer()
  def worst_case_ms do
    per_request = @pool_timeout + 2 * @timeout
    (length(@backoff) + 1) * 2 * per_request + Enum.sum(@backoff)
  end

  @doc false
  # Tests: forget the cached token and the last error.
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase({__MODULE__, :token})
    :persistent_term.erase({__MODULE__, :last_error})
    :ok
  end

  defp attempt(request, backoffs) do
    case request.() do
      {:ok, reply} ->
        {:ok, reply}

      {:retry, why} when backoffs != [] ->
        [wait | rest] = backoffs
        Logger.warning("precompiled KMS: #{why}; retrying in #{wait} ms")
        Process.sleep(wait)
        attempt(request, rest)

      {:retry, why} ->
        {:error, :kms_unavailable, why}

      {:refused, why} ->
        {:error, {:kms_refused, why}, why}
    end
  end

  defp post_sign(name, body) do
    with {:ok, base} <- endpoint(config(:kms_url, @kms_url), "KMS"),
         {:ok, token} <- token() do
      (base <> "/v1/" <> name <> ":asymmetricSign")
      |> Req.post([json: body, auth: {:bearer, token}] ++ req_options())
      |> forget_token_on_401()
      |> classify("KMS")
    end
  end

  defp get_public_key(name) do
    with {:ok, base} <- endpoint(config(:kms_url, @kms_url), "KMS"),
         {:ok, token} <- token() do
      (base <> "/v1/" <> name <> "/publicKey")
      |> Req.get([auth: {:bearer, token}] ++ req_options())
      |> forget_token_on_401()
      |> classify("KMS")
    end
  end

  defp req_options do
    timeout = config(:timeout_ms, @timeout)

    [
      retry: false,
      redirect: false,
      receive_timeout: timeout,
      request_timeout: timeout,
      connect_options: [timeout: timeout]
    ]
  end

  defp classify({:ok, %{status: 200, body: %{} = reply}}, _what), do: {:ok, reply}

  defp classify({:ok, %{status: 200}}, what),
    do: {:refused, "#{what} answered HTTP 200 without a JSON object"}

  defp classify({:ok, %{status: s}}, what) when s == 429 or s >= 500,
    do: {:retry, "#{what} answered HTTP #{s}"}

  defp classify({:ok, %{status: s}}, what), do: {:refused, "#{what} answered HTTP #{s}"}
  defp classify({:error, e}, what), do: {:retry, "#{what} transport: " <> transport(e)}

  # Only the reason atom or the exception's module: never a message that may quote the request.
  defp transport(%{reason: reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp transport(%{__struct__: module}), do: inspect(module)
  defp transport(_e), do: "error"

  defp forget_token_on_401({:ok, %{status: 401}} = resp) do
    :persistent_term.erase({__MODULE__, :token})
    resp
  end

  defp forget_token_on_401(resp), do: resp

  defp check_reply(reply, name) do
    with true <- reply["name"] == name || {:mismatch, "reply names another key version"},
         true <-
           reply["verifiedDigestCrc32c"] == true ||
             {:mismatch, "digest CRC32C not verified by KMS"},
         sig64 when is_binary(sig64) <- reply["signature"],
         {:ok, sig} <- Base.decode64(sig64),
         true <- byte_size(sig) in 8..72,
         true <- crc_ok?(sig, reply["signatureCrc32c"]) || {:mismatch, "signature CRC32C differs"} do
      {:ok, sig}
    else
      {:mismatch, why} -> {:error, {:kms_refused, why}, why}
      _ -> {:error, {:kms_refused, "malformed signature"}, "malformed signature"}
    end
  end

  # KMS sends int64 fields as JSON strings.
  defp crc_ok?(bytes, crc) when is_binary(crc) or is_integer(crc),
    do: Integer.to_string(Crc32c.checksum(bytes)) == to_string(crc)

  defp crc_ok?(_bytes, _crc), do: false

  defp pem_crc_ok?(_pem, nil), do: true
  defp pem_crc_ok?(pem, crc), do: crc_ok?(pem, crc)

  defp fail(error, why) do
    :persistent_term.put({__MODULE__, :last_error}, {DateTime.utc_now(), why})
    Logger.error("precompiled KMS signing failed: #{why}")
    {:error, error}
  end

  # Token

  defp token do
    with {:ok, cred} <- credential(),
         {:ok, token_url} <- endpoint(config(:token_url, cred.token_uri), "token") do
      cache_key = {token_url, cred.email, cred.kid, cred.sha}

      case cached_token(cache_key) do
        {:ok, token} -> {:ok, token}
        :none -> fetch_token(cred, token_url, cache_key)
      end
    end
  end

  defp cached_token(cache_key) do
    case :persistent_term.get({__MODULE__, :token}, nil) do
      {^cache_key, token, refresh_at} when is_binary(token) ->
        if now() < refresh_at, do: {:ok, token}, else: :none

      _ ->
        :none
    end
  end

  defp fetch_token(cred, token_url, cache_key) do
    resp =
      Req.post(token_url, [form: [grant_type: @grant, assertion: jwt(cred)]] ++ req_options())

    case classify(resp, "token endpoint") do
      {:ok, %{"access_token" => token, "expires_in" => seconds}}
      when is_binary(token) and token != "" and is_integer(seconds) and seconds > 0 ->
        if seconds > @early,
          do:
            :persistent_term.put(
              {__MODULE__, :token},
              {cache_key, token, now() + seconds - @early}
            )

        {:ok, token}

      {:ok, _reply} ->
        {:refused, "token endpoint answered without a token"}

      other ->
        other
    end
  end

  defp jwt(cred) do
    iat = System.os_time(:second)
    header = b64(JSON.encode!(%{"alg" => "RS256", "typ" => "JWT", "kid" => cred.kid}))

    claims =
      b64(
        JSON.encode!(%{
          "iss" => cred.email,
          "scope" => @scope,
          "aud" => cred.token_uri,
          "iat" => iat,
          "exp" => iat + 3600
        })
      )

    input = header <> "." <> claims
    input <> "." <> b64(:public_key.sign(input, :sha256, cred.key))
  end

  defp credential do
    case config(:credential_path, nil) do
      path when is_binary(path) and path != "" ->
        with {:ok, text} <- read_credential(path), do: parse_credential(text, path)

      _ ->
        {:refused, "no KMS credential configured"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  # The path comes from PRECOMPILED_KMS_CREDENTIAL or systemd's CREDENTIALS_DIRECTORY, not a request.
  defp read_credential(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      _ -> {:refused, "no KMS credential at #{Keys.shown_path(path)}"}
    end
  end

  defp parse_credential(text, path) do
    with {:ok, %{} = json} <- JSON.decode(text),
         %{"client_email" => email, "private_key_id" => kid, "private_key" => pem} <- json,
         uri when is_binary(uri) <- json["token_uri"],
         true <- Enum.all?([email, kid, pem], &is_binary/1),
         [entry] <- :public_key.pem_decode(pem),
         key when elem(key, 0) == :RSAPrivateKey <- :public_key.pem_entry_decode(entry) do
      {:ok,
       %{
         email: email,
         kid: kid,
         key: key,
         token_uri: uri,
         sha: :crypto.hash(:sha256, text)
       }}
    else
      _ -> malformed(path)
    end
  rescue
    _ -> malformed(path)
  catch
    _, _ -> malformed(path)
  end

  defp malformed(path),
    do: {:refused, "the KMS credential at #{Keys.shown_path(path)} is malformed"}

  defp endpoint(url, what) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        {:ok, String.trim_trailing(url, "/")}

      %URI{scheme: "http", host: host} when host in @loopback ->
        {:ok, String.trim_trailing(url, "/")}

      _ ->
        {:refused, "the #{what} URL must be https"}
    end
  end

  defp endpoint(_url, what), do: {:refused, "no #{what} URL"}

  defp now, do: System.monotonic_time(:second)

  defp backoffs, do: config(:backoff_ms, @backoff)

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)

  defp config(key, default) do
    case Application.get_env(:portal, Portal.Precompiled.Signer, [])[key] do
      nil -> default
      value -> value
    end
  end
end
