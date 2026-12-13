# The weekly precompiled signing key list job (a Cloud Run job). Dependency-
# free; run with `elixir` on OTP 27 or later (:json, :crypto, :public_key,
# :inets, :ssl):
#
#   elixir ops/precompiled-keylist/keylist.exs
#
# Env: KEYLIST_POLICY_BUCKET and KEYLIST_LISTS_BUCKET (required),
# KEYLIST_POLICY_OBJECT (default signing-keys.json). Tests only:
# KEYLIST_METADATA_URL, KEYLIST_STORAGE_URL, KEYLIST_KMS_URL, each accepted
# only as http://127.0.0.1:<port>. KEYLIST_LIB=1 loads the module without
# running it.
#
# It reads the policy and the newest published list (signing/latest.json),
# verifies that list under the policy's intermediate and previous
# intermediate keys, builds the next list, has each intermediate key version
# sign it in Cloud KMS, verifies every signature, then writes
# signing/<version>.json (never overwritten) and signing/latest.json. Its
# token comes from the metadata server. It prints keyids, versions and
# statuses; never a token.
#
# Exit codes: 0 a list written, 1 refused, 2 the newest published list does
# not verify (alert), 64 usage.

defmodule Keylist do
  @list_prefix "precompiled-signing-keys\n"
  @max_bytes 65_536
  @max_keys 32
  @max_days 30
  @max_signatures 16
  @max_sig_bytes 72
  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @segment "[A-Za-z0-9_-]+"
  @kms_name Regex.compile!(
              "\\Aprojects/#{@segment}/locations/#{@segment}/keyRings/#{@segment}" <>
                "/cryptoKeys/#{@segment}/cryptoKeyVersions/[0-9]+\\z"
            )
  @bucket ~r/\A[a-z0-9][a-z0-9_.-]{1,220}[a-z0-9]\z/
  @object ~r/\A[A-Za-z0-9_.\/-]{1,256}\z/
  @loopback ~r/\Ahttp:\/\/127\.0\.0\.1:[0-9]{1,5}\z/
  @urls [
    {"KEYLIST_METADATA_URL", :metadata, "http://metadata.google.internal"},
    {"KEYLIST_STORAGE_URL", :storage, "https://storage.googleapis.com"},
    {"KEYLIST_KMS_URL", :kms, "https://cloudkms.googleapis.com"}
  ]
  @fields ~w(intermediate previous_intermediate keys root_keyids validity_days allow_first_list protection_level)
  @levels ~w(HSM SOFTWARE)
  @statuses ~w(active revoked)
  @backoffs [1_000, 4_000]
  @no_first "no published list (signing/latest.json); allow_first_list is for the first list only"

  def main(argv) do
    env = System.get_env()

    case {argv, endpoints(env)} do
      {[_ | _], _} -> usage("it takes no arguments")
      {_, {:error, why}} -> usage(why)
      {[], {:ok, _}} -> finish(run(env, DateTime.utc_now() |> DateTime.truncate(:second)))
    end
  end

  defp usage(why) do
    IO.puts(:stderr, "usage: #{why} (see the head of keylist.exs)")
    System.halt(64)
  end

  defp finish({:ok, v}) do
    IO.puts("ok: signing key list version #{v} written")
    System.halt(0)
  end

  defp finish({:error, "the newest published list does not verify" <> _ = why}) do
    IO.puts(:stderr, why)
    System.halt(2)
  end

  defp finish({:error, why}) do
    IO.puts(:stderr, "refused: " <> why)
    System.halt(1)
  end

  def run(env, now) do
    with {:ok, ep} <- endpoints(env),
         :ok <- start_http(),
         {:ok, token} <- token(ep),
         {:ok, policy} <- read_policy(ep, token),
         {:ok, inter} <- public_keys(ep, token, policy, policy["intermediate"]),
         {:ok, prev} <- public_keys(ep, token, policy, policy["previous_intermediate"]),
         {:ok, latest} <- read_latest(ep, token, policy, inter ++ prev),
         {:ok, keys} <- signing_keys(ep, token, policy),
         ids = Enum.map(inter ++ prev, & &1.keyid),
         {:ok, payload, version} <-
           build(Map.put(policy, :intermediate_keyids, ids), latest, keys, now),
         {:ok, signatures} <- sign_all(ep, token, inter, payload),
         body = encode(%{"payload" => b64url(payload), "signatures" => signatures}),
         true <-
           byte_size(body) <= @max_bytes || {:error, "the list envelope exceeds 65,536 bytes"},
         :ok <- write(ep, token, ep.lists_bucket, "signing/#{version}.json", body, :create_only),
         :ok <- write(ep, token, ep.lists_bucket, "signing/latest.json", body, :replace) do
      for k <- Enum.sort_by(keys, & &1.keyid), do: IO.puts("listed #{k.keyid} #{k.status}")
      {:ok, version}
    end
  end

  @doc "Buckets, policy object and API base URLs from `env`."
  def endpoints(env) do
    with {:ok, policy_bucket} <- bucket(env, "KEYLIST_POLICY_BUCKET"),
         {:ok, lists_bucket} <- bucket(env, "KEYLIST_LISTS_BUCKET"),
         {:ok, object} <- policy_object(env),
         {:ok, urls} <- urls(env) do
      {:ok,
       Map.merge(urls, %{
         policy_bucket: policy_bucket,
         lists_bucket: lists_bucket,
         policy_object: object
       })}
    end
  end

  defp bucket(env, var) do
    case Map.get(env, var) do
      nil ->
        {:error, "#{var} is required"}

      b ->
        if b =~ @bucket and not String.contains?(b, ".."),
          do: {:ok, b},
          else: {:error, "#{var} is not a bucket name"}
    end
  end

  defp policy_object(env) do
    case Map.get(env, "KEYLIST_POLICY_OBJECT", "signing-keys.json") do
      o ->
        if o =~ @object and not String.contains?(o, ".."),
          do: {:ok, o},
          else: {:error, "KEYLIST_POLICY_OBJECT is not an object name"}
    end
  end

  # Overrides exist for the tests' loopback fake and nothing else.
  defp urls(env) do
    Enum.reduce_while(@urls, {:ok, %{}}, fn {var, key, default}, {:ok, acc} ->
      case Map.fetch(env, var) do
        :error ->
          {:cont, {:ok, Map.put(acc, key, default)}}

        {:ok, url} ->
          if url =~ @loopback,
            do: {:cont, {:ok, Map.put(acc, key, url)}},
            else:
              {:halt, {:error, "#{var} must be http://127.0.0.1:<port> (a test fake): #{url}"}}
      end
    end)
  end

  @doc "The job's access token, from the metadata server."
  def token(ep) do
    url = ep.metadata <> "/computeMetadata/v1/instance/service-accounts/default/token"

    case request(:get, url, [{~c"metadata-flavor", ~c"Google"}]) do
      {:ok, 200, body} ->
        case decode(body) do
          {:ok, %{"access_token" => t}} when is_binary(t) and t != "" -> {:ok, t}
          _ -> {:error, "the metadata server gave no token"}
        end

      {:ok, status, _} ->
        {:error, "the metadata server gave no token: HTTP #{status}"}

      {:error, why} ->
        {:error, "the metadata server: #{why}"}
    end
  end

  defp read_policy(ep, token) do
    with {:ok, bytes} <-
           get_object(ep, token, ep.policy_bucket, ep.policy_object) |> found("the policy"),
         true <- byte_size(bytes) <= @max_bytes || {:error, "the policy exceeds 65,536 bytes"},
         {:ok, doc} <- decode(bytes) |> or_error("the policy is not JSON") do
      check_policy(doc)
    end
  end

  defp found({:error, :not_found}, what), do: {:error, "#{what} is missing"}
  defp found(other, _what), do: other

  defp or_error(:error, why), do: {:error, why}
  defp or_error(ok, _why), do: ok

  defp check_policy(p) when is_map(p) do
    p =
      Map.merge(
        %{
          "previous_intermediate" => [],
          "allow_first_list" => false,
          "protection_level" => "HSM"
        },
        p
      )

    with [] <- Map.keys(p) -- @fields,
         :ok <- names(p["intermediate"], "intermediate", 1),
         :ok <- names(p["previous_intermediate"], "previous_intermediate", 0),
         :ok <- policy_keys(p["keys"]),
         true <-
           (is_list(p["root_keyids"]) and p["root_keyids"] != [] and
              Enum.all?(p["root_keyids"], &is_binary/1)) ||
             {:error, "root_keyids must list the keyids the newest root names"},
         true <- valid_days?(p["validity_days"]) || {:error, "validity_days must be 1..30"},
         true <-
           is_boolean(p["allow_first_list"]) || {:error, "allow_first_list must be true or false"},
         true <-
           p["protection_level"] in @levels ||
             {:error, "protection_level must be HSM or SOFTWARE"} do
      {:ok, p}
    else
      [field | _] -> {:error, "the policy has an unknown field: #{field}"}
      {:error, _} = e -> e
    end
  end

  defp check_policy(_p), do: {:error, "the policy is not a JSON object"}

  defp names(list, field, min) when is_list(list) do
    cond do
      length(list) < min ->
        {:error, "the policy names no #{field} key"}

      length(list) > @max_signatures ->
        {:error, "#{field}: more than 16 key versions"}

      bad = Enum.find(list, &(not kms_name?(&1))) ->
        {:error, "#{field}: #{inspect(bad)} is not a KMS key version name"}

      length(Enum.uniq(list)) != length(list) ->
        {:error, "#{field}: a key version is named twice"}

      true ->
        :ok
    end
  end

  defp names(_list, field, _min), do: {:error, "#{field} must be a list of KMS key version names"}

  defp policy_keys(keys) when is_list(keys) do
    cond do
      length(keys) > @max_keys ->
        {:error, "more than 32 keys"}

      bad = Enum.find(keys, &(not (is_map(&1) and map_size(&1) == 2 and kms_name?(&1["kms"])))) ->
        {:error, "keys: #{inspect(bad)} is not a KMS key version name with a status"}

      bad = Enum.find(keys, &(&1["status"] not in @statuses)) ->
        {:error, "#{bad["kms"]}: status must be active or revoked"}

      length(Enum.uniq_by(keys, & &1["kms"])) != length(keys) ->
        dup = keys |> Enum.map(& &1["kms"]) |> then(&(&1 -- Enum.uniq(&1))) |> hd()
        {:error, "#{dup} is listed twice"}

      true ->
        :ok
    end
  end

  defp policy_keys(_keys), do: {:error, "keys must be a list"}

  defp kms_name?(name), do: is_binary(name) and name =~ @kms_name

  defp valid_days?(days), do: is_integer(days) and days >= 1 and days <= @max_days

  defp public_keys(ep, token, policy, names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case public_key(ep, token, name, policy["protection_level"]) do
        {:ok, k} -> {:cont, {:ok, acc ++ [k]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp signing_keys(ep, token, policy) do
    with {:ok, found} <- public_keys(ep, token, policy, Enum.map(policy["keys"], & &1["kms"])) do
      {:ok,
       Enum.zip_with(found, policy["keys"], fn k, %{"status" => s} ->
         %{name: k.name, keyid: k.keyid, entry: k.entry, status: s}
       end)}
    end
  end

  defp public_key(ep, token, name, level) do
    with {:ok, 200, body} <-
           request(:get, "#{ep.kms}/v1/#{name}/publicKey", auth(token))
           |> http("#{name}: publicKey"),
         {:ok, %{"pem" => pem} = reply} when is_binary(pem) <-
           decode(body) |> or_error("#{name}: malformed publicKey reply"),
         true <-
           reply["name"] == name || {:error, "#{name}: the KMS reply names another key version"},
         true <-
           (reply["algorithm"] == "EC_SIGN_P256_SHA256" and reply["protectionLevel"] == level) ||
             {:error, "#{name} is not EC_SIGN_P256_SHA256 at #{level}"},
         true <- crc_ok?(pem, reply["pemCrc32c"], true) || {:error, "#{name}: PEM CRC32C differs"},
         {:ok, der, point} <- spki(pem) |> or_error("#{name}: not a P-256 public key") do
      keyid = hex(:crypto.hash(:sha256, der))
      entry = %{"type" => "ecdsa-p256-sha256", "public" => b64url(der)}
      {:ok, %{name: name, keyid: keyid, der: der, point: point, entry: entry}}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _ -> {:error, "#{name}: malformed publicKey reply"}
    end
  end

  defp spki(pem) do
    case :public_key.pem_decode(pem) do
      [
        {:SubjectPublicKeyInfo, <<@spki_header::binary, 4, _::binary-size(64)>> = der,
         :not_encrypted}
      ] ->
        {:ok, der, binary_part(der, 26, 65)}

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp read_latest(ep, token, policy, verifiers) do
    case get_object(ep, token, ep.lists_bucket, "signing/latest.json") do
      {:error, :not_found} ->
        if policy["allow_first_list"], do: {:ok, nil}, else: {:error, @no_first}

      {:error, _} = e ->
        e

      {:ok, bytes} ->
        if policy["allow_first_list"],
          do:
            IO.puts(
              :stderr,
              "warning: allow_first_list is set while a list is published; remove it"
            )

        case verify_list(bytes, verifiers) do
          {:ok, doc} -> {:ok, doc}
          {:error, why} -> {:error, "the newest published list does not verify: #{why}"}
        end
    end
  end

  @doc "The payload of a list envelope one of `verifiers` signed over the list prefix."
  def verify_list(bytes, verifiers) do
    by_id = Map.new(verifiers, &{&1.keyid, &1})

    with true <- byte_size(bytes) <= @max_bytes || {:error, "it exceeds 65,536 bytes"},
         {:ok, %{"payload" => p, "signatures" => sigs}} when is_binary(p) and is_list(sigs) <-
           decode(bytes) |> or_error("malformed envelope"),
         true <- length(sigs) <= @max_signatures || {:error, "more than 16 signatures"},
         {:ok, payload} <- Base.url_decode64(p, padding: false) |> or_error("malformed payload"),
         [_ | _] <-
           signed_by(@list_prefix <> payload, sigs, by_id) ||
             {:error, "no signature by an intermediate key"},
         {:ok, %{"version" => v, "keys" => keys} = doc}
         when is_integer(v) and v >= 0 and is_map(keys) <-
           decode(payload) |> or_error("malformed payload"),
         true <-
           Enum.all?(keys, fn {id, e} -> is_binary(id) and is_map(e) end) ||
             {:error, "malformed keys"} do
      {:ok, doc}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "malformed list"}
    end
  end

  defp signed_by(msg, sigs, by_id) do
    ids =
      for %{"keyid" => id, "sig" => s} <- sigs,
          is_binary(id) and is_binary(s),
          k = Map.get(by_id, id),
          k != nil,
          {:ok, der} <- [Base.url_decode64(s, padding: false)],
          ecdsa_ok?(msg, der, k.point),
          uniq: true,
          do: id

    if ids == [], do: nil, else: ids
  end

  defp ecdsa_ok?(msg, der, point) do
    byte_size(der) <= @max_sig_bytes and
      :crypto.verify(:ecdsa, :sha256, msg, der, [point, :secp256r1])
  rescue
    _ -> false
  end

  @doc """
  The next list's payload and version from the policy, the newest list's
  payload (nil: none) and the policy keys (`%{name, keyid, entry, status}`).
  Pure.
  """
  def build(policy, latest, keys, now) do
    now = DateTime.truncate(now, :second)
    days = policy["validity_days"]
    root = MapSet.new(policy["root_keyids"] || [])
    inter_ids = MapSet.new(Map.get(policy, :intermediate_keyids, []))

    inter_names =
      MapSet.new((policy["intermediate"] || []) ++ (policy["previous_intermediate"] || []))

    old = if latest, do: latest["keys"], else: %{}
    ids = Enum.map(keys, & &1.keyid)

    checks = [
      fn -> valid_days?(days) || "validity_days must be 1..30" end,
      fn -> length(keys) <= @max_keys || "more than 32 keys" end,
      fn -> (latest != nil or policy["allow_first_list"] == true) || @no_first end,
      fn -> first(ids -- Enum.uniq(ids), &"#{&1} is listed twice") end,
      fn ->
        first(
          keys,
          &(&1.status not in @statuses),
          &"#{&1.keyid}: status must be active or revoked"
        )
      end,
      fn ->
        first(
          keys,
          &MapSet.member?(root, &1.keyid),
          &"the root names #{&1.keyid}; it cannot be a signing key"
        )
      end,
      fn ->
        first(
          keys,
          &(MapSet.member?(inter_ids, &1.keyid) or MapSet.member?(inter_names, &1.name)),
          &"#{&1.keyid} is an intermediate key; it cannot be a signing key"
        )
      end,
      fn ->
        first(
          keys,
          &(&1.status == "active" and get_in(old, [&1.keyid, "status"]) == "revoked"),
          &"a key the newest list marks revoked is active again: #{&1.keyid}"
        )
      end,
      fn ->
        first(
          Enum.sort(Map.keys(old) -- ids),
          &"a key the newest list has is missing from the policy: #{&1}"
        )
      end,
      fn -> Enum.any?(keys, &(&1.status == "active")) || "the policy has no active key" end
    ]

    with :ok <- run_checks(checks) do
      version = if latest, do: latest["version"] + 1, else: 1
      payload = payload(version, now, DateTime.add(now, days * 86_400, :second), keys)

      if byte_size(payload) <= @max_bytes,
        do: {:ok, payload, version},
        else: {:error, "the list payload exceeds 65,536 bytes"}
    end
  end

  defp run_checks(checks) do
    Enum.reduce_while(checks, :ok, fn check, :ok ->
      case check.() do
        true -> {:cont, :ok}
        :ok -> {:cont, :ok}
        why -> {:halt, {:error, why}}
      end
    end)
  end

  defp first(list, why), do: first(list, fn _ -> true end, why)

  defp first(list, pred, why) do
    case Enum.find(list, pred) do
      nil -> :ok
      hit -> why.(hit)
    end
  end

  # Ordered by hand: keys sorted by keyid, fields in the documented order.
  defp payload(version, issued, expires, keys) do
    entries =
      for k <- Enum.sort_by(keys, & &1.keyid) do
        {k.keyid,
         {:obj, [{"type", k.entry["type"]}, {"public", k.entry["public"]}, {"status", k.status}]}}
      end

    {:obj,
     [
       {"version", version},
       {"issued", DateTime.to_iso8601(issued)},
       {"expires", DateTime.to_iso8601(expires)},
       {"keys", {:obj, entries}}
     ]}
    |> ordered()
    |> IO.iodata_to_binary()
  end

  defp ordered({:obj, pairs}),
    do: [
      "{",
      Enum.map_intersperse(pairs, ",", fn {k, v} -> [:json.encode(k), ":", ordered(v)] end),
      "}"
    ]

  defp ordered(v), do: :json.encode(v)

  defp sign_all(ep, token, inter, payload) do
    msg = @list_prefix <> payload
    digest = :crypto.hash(:sha256, msg)

    Enum.reduce_while(inter, {:ok, []}, fn k, {:ok, acc} ->
      case sign(ep, token, k, msg, digest) do
        {:ok, sig} -> {:cont, {:ok, acc ++ [sig]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp sign(ep, token, k, msg, digest) do
    body =
      encode(%{
        "digest" => %{"sha256" => Base.encode64(digest)},
        "digestCrc32c" => Integer.to_string(crc32c(digest))
      })

    url = "#{ep.kms}/v1/#{k.name}:asymmetricSign"

    with {:ok, 200, reply} <-
           request(:post, url, auth(token), body) |> http("#{k.name}: asymmetricSign"),
         {:ok, %{"signature" => s64} = r} when is_binary(s64) <-
           decode(reply) |> or_error("#{k.name}: malformed asymmetricSign reply"),
         true <-
           r["name"] == k.name || {:error, "#{k.name}: the KMS reply names another key version"},
         true <-
           r["verifiedDigestCrc32c"] == true ||
             {:error, "#{k.name}: KMS did not verify the digest CRC32C"},
         {:ok, der} <- Base.decode64(s64) |> or_error("#{k.name}: malformed signature"),
         true <-
           crc_ok?(der, r["signatureCrc32c"], false) ||
             {:error, "#{k.name}: signature CRC32C differs"},
         true <-
           ecdsa_ok?(msg, der, k.point) ||
             {:error, "#{k.name}: the signature does not verify under its public key"} do
      {:ok, %{"keyid" => k.keyid, "sig" => b64url(der)}}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _ -> {:error, "#{k.name}: malformed asymmetricSign reply"}
    end
  end

  @doc "Uploads `body` as `bucket/name`; `:create_only` never replaces another object."
  def write(ep, token, bucket, name, body, mode) do
    query =
      "uploadType=media&name=#{enc(name)}" <>
        if(mode == :create_only, do: "&ifGenerationMatch=0", else: "")

    url = "#{ep.storage}/upload/storage/v1/b/#{bucket}/o?#{query}"
    headers = auth(token)

    case request(:post, url, headers, body) do
      {:ok, 200, _} ->
        :ok

      # A retried create may find its own first try's bytes.
      {:ok, 412, _} when mode == :create_only ->
        case get_object(ep, token, bucket, name) do
          {:ok, ^body} -> :ok
          _ -> {:error, "#{name} exists"}
        end

      {:ok, status, _} ->
        {:error, "writing #{name}: HTTP #{status}"}

      {:error, why} ->
        {:error, "writing #{name}: #{why}"}
    end
  end

  defp get_object(ep, token, bucket, name) do
    case request(
           :get,
           "#{ep.storage}/storage/v1/b/#{bucket}/o/#{enc(name)}?alt=media",
           auth(token)
         ) do
      {:ok, 200, body} -> {:ok, body}
      {:ok, 404, _} -> {:error, :not_found}
      {:ok, status, _} -> {:error, "reading #{name}: HTTP #{status}"}
      {:error, why} -> {:error, "reading #{name}: #{why}"}
    end
  end

  defp http({:ok, 200, _} = ok, _what), do: ok
  defp http({:ok, status, _}, what), do: {:error, "#{what}: HTTP #{status}"}
  defp http({:error, why}, what), do: {:error, "#{what}: #{why}"}

  defp auth(token), do: [{~c"authorization", String.to_charlist("Bearer " <> token)}]

  defp enc(name), do: URI.encode(name, &URI.char_unreserved?/1)

  defp start_http do
    with {:ok, _} <- Application.ensure_all_started(:inets),
         {:ok, _} <- Application.ensure_all_started(:ssl) do
      :ok
    else
      _ -> {:error, "cannot start :inets and :ssl"}
    end
  end

  # Retries transport errors, 429 and 5xx only; a reply never echoes a body.
  defp request(method, url, headers, body \\ nil) do
    attempt(fn -> once(method, url, headers, body) end, @backoffs)
  end

  defp attempt(fun, backoffs) do
    case {fun.(), backoffs} do
      {{:ok, status, _}, [pause | rest]} when status == 429 or status >= 500 ->
        Process.sleep(pause)
        attempt(fun, rest)

      {{:error, _}, [pause | rest]} ->
        Process.sleep(pause)
        attempt(fun, rest)

      {result, _} ->
        result
    end
  end

  defp once(method, url, headers, body) do
    req =
      if method == :post,
        do: {String.to_charlist(url), headers, ~c"application/json", body},
        else: {String.to_charlist(url), headers}

    with {:ok, opts} <- http_options(url) do
      case :httpc.request(method, req, opts, body_format: :binary) do
        {:ok, {{_, status, _}, _headers, reply}} -> {:ok, status, reply}
        {:error, _} -> {:error, "transport error"}
      end
    end
  end

  # TLS verified against the system CA store; without one, no connection.
  defp http_options("https://" <> _) do
    {:ok,
     [
       timeout: 10_000,
       connect_timeout: 5_000,
       autoredirect: false,
       ssl: [
         verify: :verify_peer,
         cacerts: :public_key.cacerts_get(),
         customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
       ]
     ]}
  rescue
    _ -> {:error, "no CA certificates"}
  end

  defp http_options(_url),
    do: {:ok, [timeout: 10_000, connect_timeout: 5_000, autoredirect: false]}

  defp crc_ok?(_bytes, nil, absent_ok?), do: absent_ok?

  defp crc_ok?(bytes, crc, _absent_ok?) when is_binary(crc) or is_integer(crc),
    do: Integer.to_string(crc32c(bytes)) == to_string(crc)

  defp crc_ok?(_bytes, _crc, _absent_ok?), do: false

  defp decode(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp encode(term), do: IO.iodata_to_binary(:json.encode(term))

  defp b64url(bin), do: Base.url_encode64(bin, padding: false)

  defp hex(bin), do: Base.encode16(bin, case: :lower)

  # CRC32C (Castagnoli), as Portal.Precompiled.Crc32c; the test compares them.
  import Bitwise
  @poly 0x82F63B78
  @table (for n <- 0..255 do
            Enum.reduce(1..8, n, fn _, c ->
              if (c &&& 1) == 1, do: bxor(c >>> 1, @poly), else: c >>> 1
            end)
          end)
         |> List.to_tuple()

  def crc32c(bin) when is_binary(bin), do: bxor(crc_update(bin, 0xFFFFFFFF), 0xFFFFFFFF)

  defp crc_update(<<b, rest::binary>>, crc),
    do: crc_update(rest, bxor(elem(@table, band(bxor(crc, b), 0xFF)), crc >>> 8))

  defp crc_update(<<>>, crc), do: crc
end

unless System.get_env("KEYLIST_LIB") == "1", do: Keylist.main(System.argv())
