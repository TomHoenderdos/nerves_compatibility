defmodule Portal.Test.FakeGcp do
  @moduledoc """
  An in-process stand-in for the Google Cloud endpoints the precompiled
  signer and the signing key list job call: Cloud KMS `asymmetricSign` and
  `getPublicKey`, the OAuth JWT-bearer token endpoint, the metadata server's
  token endpoint, and a Cloud Storage object store (JSON API download and
  media upload). One Bandit server on a loopback port and one Agent, both
  linked to the caller.

  A queued fault (`fail/3`) replaces the answer to the next request whose
  path ends with the given suffix, one fault per request:

    * `{:status, n}` - HTTP `n` with `{"error": {"code": n}}`
    * `:hang` - no answer until well past the client's timeout
    * `:drip` - the right `asymmetricSign` reply, sent in ten chunks over
      `hang_ms` (default 2 s)
    * `:wrong_crc`, `:wrong_name`, `:unverified_digest` - an
      `asymmetricSign` reply with a wrong `signatureCrc32c`, the name of
      another key version, or `verifiedDigestCrc32c: false`
    * `:other_key` - an `asymmetricSign` reply, CRCs right, signed by a
      fresh key instead of the named one
    * `:wrong_name`, `:no_name` - a `publicKey` reply naming another key
      version, or no `name`
  """

  alias Portal.Precompiled.Crc32c

  @type t :: %{agent: pid(), base_url: String.t()}

  @spec start(keyword()) :: t()
  def start(opts \\ []) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          base_url: nil,
          hang_ms: Keyword.get(opts, :hang_ms, 2_000),
          token_lifetime: 3600,
          keys: %{},
          trusted: [],
          tokens: [],
          assertions: [],
          faults: %{},
          sign_calls: [],
          objects: %{},
          metadata: %{},
          generation: 0
        }
      end)

    {:ok, pid} =
      Bandit.start_link(
        plug: {Portal.Test.FakeGcp.Plug, agent},
        scheme: :http,
        ip: {127, 0, 0, 1},
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    base_url = "http://127.0.0.1:#{port}"
    Agent.update(agent, &%{&1 | base_url: base_url})
    %{agent: agent, base_url: base_url}
  end

  @doc "A P-256 KMS key version under `name`, in the shape of `Portal.PrecompiledTrust.p256_key/0`."
  @spec add_kms_key(t(), String.t(), :p256, String.t()) :: map()
  def add_kms_key(%{agent: agent}, name, :p256, protection \\ "HSM") do
    key = Portal.PrecompiledTrust.p256_key()

    Agent.update(agent, fn s ->
      put_in(s.keys[name], %{
        private: key.private,
        public_der: key.public,
        algorithm: "EC_SIGN_P256_SHA256",
        protection: protection
      })
    end)

    key
  end

  @doc "Queues `answers` for the next requests whose path ends with `suffix`."
  @spec fail(t(), String.t(), [term()]) :: :ok
  def fail(%{agent: agent}, suffix, answers) do
    Agent.update(agent, fn s ->
      %{s | faults: Map.update(s.faults, suffix, answers, &(&1 ++ answers))}
    end)
  end

  @doc "The `expires_in` of tokens issued from now on (default 3600)."
  @spec token_lifetime(t(), pos_integer()) :: :ok
  def token_lifetime(%{agent: agent}, seconds),
    do: Agent.update(agent, &%{&1 | token_lifetime: seconds})

  @doc "The decoded `asymmetricSign` request bodies, oldest first."
  @spec sign_calls(t()) :: [map()]
  def sign_calls(%{agent: agent}), do: agent |> Agent.get(& &1.sign_calls) |> Enum.reverse()

  @doc "Every access token issued, oldest first."
  @spec issued_tokens(t()) :: [String.t()]
  def issued_tokens(%{agent: agent}), do: agent |> Agent.get(& &1.tokens) |> Enum.reverse()

  @doc "Every JWT assertion the token endpoint received, oldest first."
  @spec assertions(t()) :: [String.t()]
  def assertions(%{agent: agent}), do: agent |> Agent.get(& &1.assertions) |> Enum.reverse()

  @spec put_object(t(), String.t(), String.t(), binary()) :: :ok
  def put_object(%{agent: agent}, bucket, name, bytes) do
    Agent.update(agent, fn s ->
      g = s.generation + 1
      %{s | generation: g, objects: Map.put(s.objects, {bucket, name}, {g, bytes})}
    end)
  end

  @doc "Deletes `bucket/name`, as the owner moving a planted object aside would."
  @spec delete_object(t(), String.t(), String.t()) :: :ok
  def delete_object(%{agent: agent}, bucket, name) do
    Agent.update(agent, fn s ->
      %{
        s
        | objects: Map.delete(s.objects, {bucket, name}),
          metadata: Map.delete(s.metadata, {bucket, name})
      }
    end)
  end

  @spec get_object(t(), String.t(), String.t()) :: {:ok, binary()} | {:error, :not_found}
  def get_object(%{agent: agent}, bucket, name) do
    case Agent.get(agent, &Map.get(&1.objects, {bucket, name})) do
      {_g, bytes} -> {:ok, bytes}
      nil -> {:error, :not_found}
    end
  end

  @doc "The metadata a multipart upload gave `bucket/name` (`%{}` for a media upload), or nil."
  @spec object_metadata(t(), String.t(), String.t()) :: map() | nil
  def object_metadata(%{agent: agent}, bucket, name),
    do: Agent.get(agent, &Map.get(&1.metadata, {bucket, name}))

  @doc """
  Writes `dir/sa.json`, a service-account key file whose fresh RSA-2048 key
  the fake trusts from now on, and returns its path.
  """
  @spec credential!(Path.t(), t()) :: Path.t()
  def credential!(dir, %{agent: agent, base_url: base_url}) do
    private = :public_key.generate_key({:rsa, 2048, 65_537})
    {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} = private
    Agent.update(agent, &%{&1 | trusted: [{:RSAPublicKey, n, e} | &1.trusted]})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, private)])
    path = Path.join(dir, "sa.json")

    File.write!(
      path,
      JSON.encode!(%{
        "type" => "service_account",
        "client_email" => "signer@test.invalid",
        "private_key_id" => "k1",
        "private_key" => pem,
        "token_uri" => base_url <> "/token"
      })
    )

    path
  end

  @doc false
  def crc(bytes), do: Integer.to_string(Crc32c.checksum(bytes))
end

defmodule Portal.Test.FakeGcp.Plug do
  @moduledoc "The plug behind `Portal.Test.FakeGcp`."

  @behaviour Plug

  import Plug.Conn
  alias Portal.Test.FakeGcp

  @impl Plug
  def init(agent), do: agent

  @impl Plug
  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, body, conn} = read_body(conn, length: 16_000_000)
    path = conn.request_path
    if String.ends_with?(path, ":asymmetricSign"), do: record_sign(agent, body)

    case pop_fault(agent, path) do
      {:status, n} -> json(conn, n, %{"error" => %{"code" => n}})
      :hang -> hang(conn, agent)
      fault -> route(conn, agent, conn.method, path, body, fault)
    end
  end

  defp route(conn, agent, "POST", "/token", body, _fault) do
    form = URI.decode_query(body)
    state = Agent.get(agent, & &1)

    if form["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer" and
         valid_jwt?(form["assertion"], state) do
      Agent.update(agent, &%{&1 | assertions: [form["assertion"] | &1.assertions]})
      token = issue(agent, "tok-")

      json(conn, 200, %{
        "access_token" => token,
        "expires_in" => state.token_lifetime,
        "token_type" => "Bearer"
      })
    else
      json(conn, 401, %{"error" => "invalid_grant"})
    end
  end

  defp route(
         conn,
         agent,
         "GET",
         "/computeMetadata/v1/instance/service-accounts/default/token",
         _body,
         _fault
       ) do
    if get_req_header(conn, "metadata-flavor") == ["Google"] do
      json(conn, 200, %{"access_token" => issue(agent, "meta-"), "expires_in" => 3600})
    else
      json(conn, 403, %{"error" => "missing Metadata-Flavor"})
    end
  end

  defp route(conn, agent, "POST", "/v1/" <> rest, body, fault) do
    with [name, "asymmetricSign"] <- String.split(rest, ":", parts: 2),
         true <- authorized?(conn, agent) || :unauthorized,
         %{} = key <- Agent.get(agent, &Map.get(&1.keys, name)) || :not_found,
         {:ok, %{"digest" => %{"sha256" => d64}, "digestCrc32c" => dcrc}} <- JSON.decode(body),
         {:ok, digest} <- Base.decode64(d64),
         true <- FakeGcp.crc(digest) == dcrc || :bad_crc do
      private =
        if fault == :other_key,
          do: elem(:crypto.generate_key(:ecdh, :secp256r1), 1),
          else: key.private

      sig = :crypto.sign(:ecdsa, :sha256, {:digest, digest}, [private, :secp256r1])

      reply = %{
        "signature" => Base.encode64(sig),
        "signatureCrc32c" => FakeGcp.crc(sig),
        "verifiedDigestCrc32c" => true,
        "name" => name,
        "protectionLevel" => key.protection
      }

      if fault == :drip,
        do: drip(conn, agent, JSON.encode!(reply)),
        else: json(conn, 200, apply_fault(reply, fault))
    else
      :unauthorized -> json(conn, 401, %{"error" => %{"code" => 401}})
      :not_found -> json(conn, 404, %{"error" => %{"code" => 404}})
      _ -> json(conn, 400, %{"error" => %{"code" => 400}})
    end
  end

  defp route(conn, agent, "GET", "/v1/" <> rest, _body, fault) do
    with true <- String.ends_with?(rest, "/publicKey") || :not_found,
         true <- authorized?(conn, agent) || :unauthorized,
         name = String.replace_suffix(rest, "/publicKey", ""),
         %{} = key <- Agent.get(agent, &Map.get(&1.keys, name)) || :not_found do
      pem = :public_key.pem_encode([{:SubjectPublicKeyInfo, key.public_der, :not_encrypted}])

      reply = %{
        "pem" => pem,
        "algorithm" => key.algorithm,
        "protectionLevel" => key.protection,
        "name" => name
      }

      json(
        conn,
        200,
        if(fault == :no_name, do: Map.delete(reply, "name"), else: apply_fault(reply, fault))
      )
    else
      :unauthorized -> json(conn, 401, %{"error" => %{"code" => 401}})
      _ -> json(conn, 404, %{"error" => %{"code" => 404}})
    end
  end

  defp route(conn, agent, "GET", "/storage/v1/b/" <> rest, _body, _fault) do
    with [bucket, object] <- String.split(rest, "/o/", parts: 2),
         true <- no_or_valid_auth?(conn, agent) || :unauthorized,
         {g, bytes} <-
           Agent.get(agent, &Map.get(&1.objects, {URI.decode(bucket), URI.decode(object)})) do
      conn
      |> put_resp_header("x-goog-generation", Integer.to_string(g))
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, bytes)
    else
      :unauthorized -> json(conn, 401, %{"error" => %{"code" => 401}})
      _ -> json(conn, 404, %{"error" => %{"code" => 404}})
    end
  end

  defp route(conn, agent, "POST", "/upload/storage/v1/b/" <> rest, body, _fault) do
    with [bucket, "o"] <- String.split(rest, "/", parts: 2),
         true <- authorized?(conn, agent) || :unauthorized,
         {:ok, name, meta, body} <- upload_parts(conn, body) do
      bucket = URI.decode(bucket)
      match = conn.query_params["ifGenerationMatch"]

      result = Agent.get_and_update(agent, &store(&1, bucket, name, match, body, meta))

      case result do
        {:ok, g} ->
          json(conn, 200, %{"bucket" => bucket, "name" => name, "generation" => "#{g}"})

        :precondition ->
          json(conn, 412, %{"error" => %{"code" => 412}})
      end
    else
      :unauthorized -> json(conn, 401, %{"error" => %{"code" => 401}})
      _ -> json(conn, 400, %{"error" => %{"code" => 400}})
    end
  end

  defp route(conn, _agent, _method, _path, _body, _fault),
    do: json(conn, 404, %{"error" => %{"code" => 404}})

  defp store(s, bucket, name, match, body, meta) do
    if precondition_ok?(match, Map.get(s.objects, {bucket, name})) do
      g = s.generation + 1

      {{:ok, g},
       %{
         s
         | generation: g,
           objects: Map.put(s.objects, {bucket, name}, {g, body}),
           metadata: Map.put(s.metadata, {bucket, name}, meta)
       }}
    else
      {:precondition, s}
    end
  end

  # A media upload names the object in the query; a multipart one in its
  # first (JSON metadata) part, the bytes in the second.
  defp upload_parts(conn, body) do
    case conn.query_params["uploadType"] do
      "multipart" ->
        with [type] <- get_req_header(conn, "content-type"),
             [_, boundary] <- Regex.run(~r/\Amultipart\/related; *boundary=([^;\s]+)\z/, type),
             ["", meta_part, media_part, "--\r\n"] <-
               String.split(body, "--" <> boundary),
             [_, meta_json] <- String.split(meta_part, "\r\n\r\n", parts: 2),
             [_, media] <- String.split(media_part, "\r\n\r\n", parts: 2),
             {:ok, %{"name" => name} = meta} when is_binary(name) <-
               JSON.decode(String.trim_trailing(meta_json, "\r\n")) do
          {:ok, name, meta, String.replace_suffix(media, "\r\n", "")}
        else
          _ -> :bad_multipart
        end

      _ ->
        case conn.query_params["name"] do
          name when is_binary(name) -> {:ok, name, %{}, body}
          _ -> :no_name
        end
    end
  end

  defp precondition_ok?(nil, _current), do: true
  defp precondition_ok?("0", current), do: current == nil
  defp precondition_ok?(g, {current_g, _}), do: g == Integer.to_string(current_g)
  defp precondition_ok?(_g, nil), do: false

  defp apply_fault(reply, nil), do: reply
  defp apply_fault(reply, :other_key), do: reply

  defp apply_fault(reply, :wrong_crc),
    do: %{
      reply
      | "signatureCrc32c" => Integer.to_string(String.to_integer(reply["signatureCrc32c"]) + 1)
    }

  defp apply_fault(reply, :wrong_name) do
    [prefix, v] = String.split(reply["name"], "cryptoKeyVersions/")

    %{
      reply
      | "name" => prefix <> "cryptoKeyVersions/" <> Integer.to_string(String.to_integer(v) + 1)
    }
  end

  defp apply_fault(reply, :unverified_digest), do: %{reply | "verifiedDigestCrc32c" => false}

  defp valid_jwt?(assertion, state) when is_binary(assertion) do
    with [h, c, s] <- String.split(assertion, "."),
         {:ok, header} <- decode_part(h),
         {:ok, claims} <- decode_part(c),
         {:ok, sig} <- Base.url_decode64(s, padding: false),
         %{"alg" => "RS256", "typ" => "JWT"} <- header,
         %{"aud" => aud, "iat" => iat, "exp" => exp, "scope" => scope, "iss" => iss} <- claims do
      aud == state.base_url <> "/token" and is_integer(iat) and is_integer(exp) and
        exp - iat <= 3600 and exp > iat and is_binary(iss) and is_binary(scope) and
        scope =~ "cloudkms" and
        Enum.any?(state.trusted, &:public_key.verify(h <> "." <> c, :sha256, sig, &1))
    else
      _ -> false
    end
  end

  defp valid_jwt?(_assertion, _state), do: false

  defp decode_part(part) do
    with {:ok, bytes} <- Base.url_decode64(part, padding: false), do: JSON.decode(bytes)
  end

  defp issue(agent, prefix) do
    Agent.get_and_update(agent, fn s ->
      token = prefix <> Integer.to_string(length(s.tokens) + 1)
      {token, %{s | tokens: [token | s.tokens]}}
    end)
  end

  defp authorized?(conn, agent) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> token in Agent.get(agent, & &1.tokens)
      _ -> false
    end
  end

  defp no_or_valid_auth?(conn, agent),
    do: get_req_header(conn, "authorization") == [] or authorized?(conn, agent)

  defp record_sign(agent, body) do
    decoded =
      case JSON.decode(body) do
        {:ok, %{} = map} -> map
        _ -> %{"raw" => body}
      end

    Agent.update(agent, &%{&1 | sign_calls: [decoded | &1.sign_calls]})
  end

  defp pop_fault(agent, path), do: Agent.get_and_update(agent, &take_fault(&1, path))

  defp take_fault(s, path) do
    hit =
      Enum.find(s.faults, fn {suffix, answers} ->
        answers != [] and String.ends_with?(path, suffix)
      end)

    case hit do
      {suffix, [fault | rest]} -> {fault, %{s | faults: Map.put(s.faults, suffix, rest)}}
      nil -> {nil, s}
    end
  end

  defp drip(conn, agent, body) do
    conn = conn |> put_resp_content_type("application/json") |> send_chunked(200)
    pause = div(Agent.get(agent, & &1.hang_ms), 10)
    size = div(byte_size(body), 10) + 1

    body
    |> chunks(size)
    |> Enum.reduce(conn, &drip_chunk(&2, &1, pause))
  end

  defp chunks(<<>>, _size), do: []
  defp chunks(bin, size) when byte_size(bin) <= size, do: [bin]

  defp chunks(bin, size) do
    <<part::binary-size(^size), rest::binary>> = bin
    [part | chunks(rest, size)]
  end

  defp drip_chunk(:closed, _part, _pause), do: :closed

  defp drip_chunk(conn, part, pause) do
    Process.sleep(pause)

    case chunk(conn, part) do
      {:ok, conn} -> conn
      {:error, _} -> :closed
    end
  end

  defp hang(conn, agent) do
    Process.sleep(Agent.get(agent, & &1.hang_ms))
    json(conn, 504, %{"error" => %{"code" => 504}})
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end
end
