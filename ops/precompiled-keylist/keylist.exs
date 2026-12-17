# The weekly precompiled signing key list job (a Cloud Run job). Dependency-
# free; run with `elixir` on OTP 27 or later (:json, :crypto, :public_key,
# :inets, :ssl):
#
#   elixir ops/precompiled-keylist/keylist.exs
#
# Env: KEYLIST_POLICY_BUCKET and KEYLIST_LISTS_BUCKET (required),
# KEYLIST_POLICY_OBJECT (default signing-keys.json), KEYLIST_ALLOW_SOFTWARE=1
# (a staging job only: lets the policy name SOFTWARE keys). Tests only:
# KEYLIST_METADATA_URL, KEYLIST_STORAGE_URL, KEYLIST_KMS_URL, each accepted
# only as http://127.0.0.1:<port>. KEYLIST_LIB=1 loads the module without
# running it.
#
# It reads the policy and the newest published list (signing/latest.json),
# verifies that list under the policy's intermediate, previous intermediate
# and pinned previous intermediate keys, promotes a numbered list one ahead
# of latest.json that a stopped run left behind, builds the next list, has
# each intermediate key version sign it in Cloud KMS, verifies every
# signature, then writes signing/<version>.json (never overwritten) and
# signing/latest.json (only over the generation it read). Its token comes
# from the metadata server. It prints keyids, versions and statuses; never a
# token. See README.md beside it for the policy.
#
# Exit codes: 0 a list written, 1 refused, 2 the newest published list does
# not verify (alert), 64 usage.

defmodule Keylist do
  @list_prefix "precompiled-signing-keys\n"
  @max_bytes 65_536
  @max_keys 32
  @min_days 7
  @max_days 30
  @max_list_seconds 35 * 86_400
  @max_signatures 16
  @max_sig_bytes 72
  @max_version 9_223_372_036_854_775_807
  # Above 2^53 - 1 JSON tools lose precision; a typo must not pin clients.
  @max_min_version 9_007_199_254_740_991
  @max_min_step 10_000_000
  @p256_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @ed25519_header Base.decode16!("302A300506032B6570032100")
  @segment "[A-Za-z0-9_-]+"
  @kms_name Regex.compile!(
              "\\Aprojects/#{@segment}/locations/#{@segment}/keyRings/#{@segment}" <>
                "/cryptoKeys/#{@segment}/cryptoKeyVersions/[0-9]+\\z"
            )
  @keyid ~r/\A[0-9a-f]{64}\z/
  @bucket ~r/\A[a-z0-9][a-z0-9_.-]{1,220}[a-z0-9]\z/
  @object ~r/\A[A-Za-z0-9_.\/-]{1,256}\z/
  @loopback ~r/\Ahttp:\/\/127\.0\.0\.1:[0-9]{1,5}\z/
  @urls [
    {"KEYLIST_METADATA_URL", :metadata, "http://metadata.google.internal"},
    {"KEYLIST_STORAGE_URL", :storage, "https://storage.googleapis.com"},
    {"KEYLIST_KMS_URL", :kms, "https://cloudkms.googleapis.com"}
  ]
  @fields ~w(intermediate previous_intermediate previous_intermediate_public keys root_keyids
             validity_days allow_first_list protection_level min_version)
  @levels ~w(HSM SOFTWARE)
  @statuses ~w(active revoked)
  @backoffs [1_000, 4_000]
  @latest "signing/latest.json"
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

  defp finish({:error, "usage: " <> why}), do: usage(why)

  defp finish({:error, why} = result) do
    case exit_code(result) do
      2 -> IO.puts(:stderr, why)
      _ -> IO.puts(:stderr, "refused: " <> why)
    end

    System.halt(exit_code(result))
  end

  @doc "The exit code of `run/2`'s result: 0, 1 refused, 2 alert, 64 usage."
  def exit_code({:ok, _}), do: 0
  def exit_code({:error, "usage: " <> _}), do: 64

  def exit_code({:error, why}) do
    # An object in the bucket no run of this job would have written.
    if String.starts_with?(why, "the newest published list does not verify") or
         why =~ ~r/\Asigning\/[0-9]+\.json exists and cannot be promoted: /,
       do: 2,
       else: 1
  end

  def run(env, now) do
    with {:ok, ep} <- endpoints(env),
         :ok <- start_http(),
         {:ok, token} <- token(ep),
         {:ok, policy} <- read_policy(ep, token),
         :ok <- software(ep, policy),
         {:ok, inter} <- public_keys(ep, token, policy, policy["intermediate"]),
         :ok <- in_root(inter, policy),
         {:ok, prev} <- public_keys(ep, token, policy, policy["previous_intermediate"]),
         verifiers = inter ++ prev ++ policy.pinned,
         {:ok, latest, gen} <- read_latest(ep, token, policy, verifiers),
         {:ok, stopped} <- stopped_list(ep, token, policy, {inter, verifiers}, latest),
         {:ok, keys} <- signing_keys(ep, token, policy, latest, stopped),
         policy =
           policy
           |> Map.put(:intermediate_keyids, Enum.map(verifiers, & &1.keyid))
           |> Map.put(:stopped, stopped),
         # The policy's own checks, before anything is promoted.
         {:ok, _, _} <- build(policy, latest, keys, now),
         {:ok, latest, gen, policy} <- settle(ep, token, policy, keys, latest, gen, now),
         {:ok, payload, version} <- build(policy, latest, keys, now),
         {:ok, signatures} <- sign_all(ep, token, inter, payload),
         body = encode(%{"payload" => b64url(payload), "signatures" => signatures}),
         true <-
           byte_size(body) <= @max_bytes || {:error, "the list envelope exceeds 65,536 bytes"},
         {:ok, _} <-
           write(ep, token, ep.lists_bucket, "signing/#{version}.json", body, :create_only),
         {:ok, _} <-
           write(ep, token, ep.lists_bucket, @latest, body, {:generation, gen},
             cache_control: "no-store"
           ) do
      for k <- Enum.sort_by(keys, & &1.keyid), do: IO.puts("listed #{k.keyid} #{k.status}")
      {:ok, version}
    end
  end

  @doc "Buckets, policy object, API base URLs and the SOFTWARE switch from `env`."
  def endpoints(env) do
    with {:ok, policy_bucket} <- bucket(env, "KEYLIST_POLICY_BUCKET"),
         {:ok, lists_bucket} <- bucket(env, "KEYLIST_LISTS_BUCKET"),
         {:ok, object} <- policy_object(env),
         {:ok, software} <- allow_software(env),
         {:ok, urls} <- urls(env) do
      {:ok,
       Map.merge(urls, %{
         policy_bucket: policy_bucket,
         lists_bucket: lists_bucket,
         policy_object: object,
         allow_software: software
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
    o = Map.get(env, "KEYLIST_POLICY_OBJECT", "signing-keys.json")

    if o =~ @object and not String.contains?(o, ".."),
      do: {:ok, o},
      else: {:error, "KEYLIST_POLICY_OBJECT is not an object name"}
  end

  defp allow_software(env) do
    case Map.get(env, "KEYLIST_ALLOW_SOFTWARE") do
      nil -> {:ok, false}
      "1" -> {:ok, true}
      _ -> {:error, "KEYLIST_ALLOW_SOFTWARE must be 1 or unset"}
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

  # The policy alone cannot lower the tier: the job's own env must agree.
  defp software(ep, %{"protection_level" => "SOFTWARE"}) do
    if ep.allow_software do
      IO.puts(:stderr, "warning: protection_level SOFTWARE: keys outside an HSM, staging only")
      :ok
    else
      {:error, "usage: protection_level SOFTWARE needs KEYLIST_ALLOW_SOFTWARE=1"}
    end
  end

  defp software(_ep, _policy), do: :ok

  @doc "The job's access token, from the metadata server."
  def token(ep) do
    url = ep.metadata <> "/computeMetadata/v1/instance/service-accounts/default/token"

    case request(:get, url, [{~c"metadata-flavor", ~c"Google"}]) do
      {:ok, 200, body, _} ->
        case decode(body) do
          {:ok, %{"access_token" => t}} when is_binary(t) and t != "" -> {:ok, t}
          _ -> {:error, "the metadata server gave no token"}
        end

      {:ok, status, _, _} ->
        {:error, "the metadata server gave no token: HTTP #{status}"}

      {:error, why} ->
        {:error, "the metadata server: #{why}"}
    end
  end

  defp read_policy(ep, token) do
    with {:ok, bytes, _gen} <-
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
          "previous_intermediate_public" => [],
          "allow_first_list" => false,
          "protection_level" => "HSM",
          "min_version" => 0
        },
        p
      )

    with [] <- Map.keys(p) -- @fields,
         :ok <- names(p["intermediate"], "intermediate", 1),
         :ok <- names(p["previous_intermediate"], "previous_intermediate", 0),
         {:ok, pinned} <- pinned(p["previous_intermediate_public"]),
         :ok <- policy_keys(p["keys"]),
         :ok <- root_keyids(p["root_keyids"]),
         :ok <- days(p["validity_days"]),
         true <-
           is_boolean(p["allow_first_list"]) || {:error, "allow_first_list must be true or false"},
         true <-
           p["protection_level"] in @levels ||
             {:error, "protection_level must be HSM or SOFTWARE"},
         true <-
           (is_integer(p["min_version"]) and p["min_version"] >= 0 and
              p["min_version"] <= @max_version) ||
             {:error, "min_version must be a non-negative integer"} do
      {:ok, Map.put(p, :pinned, pinned)}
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

  defp names(_list, field, _min),
    do: {:error, "#{field} must be a list of KMS key version names"}

  # Public keys of intermediate keys KMS no longer serves (a compromised or
  # offline one): they verify the newest published list and nothing else.
  defp pinned(list) when is_list(list) and length(list) <= @max_signatures do
    Enum.reduce_while(list, {:ok, []}, fn entry, {:ok, acc} ->
      case pinned_key(entry) do
        {:ok, k} ->
          {:cont, {:ok, acc ++ [k]}}

        :error ->
          {:halt,
           {:error, "previous_intermediate_public: an entry is not a P-256 or Ed25519 public key"}}
      end
    end)
  end

  defp pinned(_list),
    do: {:error, "previous_intermediate_public must be a list of at most 16 public keys"}

  defp pinned_key(pem) when is_binary(pem) do
    case :public_key.pem_decode(pem) do
      [{:SubjectPublicKeyInfo, <<@ed25519_header::binary, raw::binary-size(32)>>, _}] ->
        verifier(%{"type" => "ed25519", "public" => b64url(raw)})

      [{:SubjectPublicKeyInfo, der, _}] ->
        verifier(%{"type" => "ecdsa-p256-sha256", "public" => b64url(der)})

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp pinned_key(%{} = entry), do: verifier(entry)
  defp pinned_key(_entry), do: :error

  # A document key entry as a verifier, keyid by the conventions of both types.
  defp verifier(%{"type" => "ecdsa-p256-sha256", "public" => pub}) when is_binary(pub) do
    case Base.url_decode64(pub, padding: false) do
      {:ok, <<@p256_header::binary, 4, _::binary-size(64)>> = der} ->
        {:ok, %{keyid: hex(sha256(der)), alg: :p256, pub: binary_part(der, 26, 65)}}

      _ ->
        :error
    end
  end

  defp verifier(%{"type" => "ed25519", "public" => pub}) when is_binary(pub) do
    case Base.url_decode64(pub, padding: false) do
      {:ok, <<_::binary-size(32)>> = raw} ->
        {:ok, %{keyid: hex(sha256(raw)), alg: :ed25519, pub: raw}}

      _ ->
        :error
    end
  end

  defp verifier(_entry), do: :error

  defp policy_keys(keys) when is_list(keys) do
    cond do
      length(keys) > @max_keys -> {:error, "more than 32 keys"}
      true -> Enum.reduce_while(keys, :ok, &policy_key/2) |> unique(keys)
    end
  end

  defp policy_keys(_keys), do: {:error, "keys must be a list"}

  # Active keys are read from KMS by name; revoked ones are named by keyid
  # and copied from the newest list, since KMS stops serving a disabled key.
  defp policy_key(%{"kms" => name, "status" => "active"} = k, :ok) when map_size(k) == 2 do
    if kms_name?(name),
      do: {:cont, :ok},
      else: {:halt, {:error, "keys: #{inspect(name)} is not a KMS key version name"}}
  end

  defp policy_key(%{"keyid" => id, "status" => "revoked"} = k, :ok) when map_size(k) == 2 do
    if is_binary(id) and id =~ @keyid,
      do: {:cont, :ok},
      else: {:halt, {:error, "keys: a revoked keyid must be 64 lowercase hex"}}
  end

  defp policy_key(%{"kms" => name, "status" => "revoked"}, :ok),
    do: {:halt, {:error, "#{inspect(name)}: a revoked key is named by keyid, not read from KMS"}}

  defp policy_key(%{"keyid" => id, "status" => "active"}, :ok),
    do: {:halt, {:error, "#{inspect(id)}: an active key is named by kms"}}

  defp policy_key(%{"status" => s} = k, :ok) when s not in @statuses,
    do: {:halt, {:error, "#{inspect(k["kms"] || k["keyid"])}: status must be active or revoked"}}

  defp policy_key(k, :ok),
    do: {:halt, {:error, "keys: #{inspect(k)} is not a KMS key version name with a status"}}

  defp unique(:ok, keys) do
    names = for k <- keys, do: k["kms"] || k["keyid"]

    case names -- Enum.uniq(names) do
      [] -> :ok
      [dup | _] -> {:error, "#{dup} is listed twice"}
    end
  end

  defp unique(error, _keys), do: error

  defp root_keyids([_ | _] = ids) do
    if Enum.all?(ids, &(is_binary(&1) and &1 =~ @keyid)),
      do: :ok,
      else: {:error, "root_keyids must be keyids of 64 lowercase hex"}
  end

  defp root_keyids(_ids),
    do: {:error, "root_keyids must list the keyids the newest root names"}

  defp in_root(inter, policy) do
    case Enum.find(inter, &(&1.keyid not in policy["root_keyids"])) do
      nil -> :ok
      k -> {:error, "intermediate key #{k.keyid} is not in root_keyids"}
    end
  end

  defp kms_name?(name), do: is_binary(name) and name =~ @kms_name

  # The portal signs no batch in a list's last 24 h; a week covers the weekly run.
  defp days(d) when is_integer(d) and d < @min_days,
    do:
      {:error,
       "usage: validity_days must be at least 7: the portal signs no batch in a list's last 24 h"}

  defp days(d) when is_integer(d) and d <= @max_days, do: :ok
  defp days(_d), do: {:error, "validity_days must be 7..30"}

  defp public_keys(ep, token, policy, names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case public_key(ep, token, name, policy["protection_level"]) do
        {:ok, k} -> {:cont, {:ok, acc ++ [k]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  # A revoked key's entry comes from the newest list, or from a stopped run's
  # list (verified as this job's own) for a key only that one has.
  defp signing_keys(ep, token, policy, latest, stopped) do
    old = Map.merge((stopped && stopped.doc["keys"]) || %{}, (latest && latest["keys"]) || %{})

    Enum.reduce_while(policy["keys"], {:ok, []}, fn k, {:ok, acc} ->
      case signing_key(ep, token, policy, old, k) do
        {:ok, key} -> {:cont, {:ok, acc ++ [key]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp signing_key(ep, token, policy, _old, %{"kms" => name, "status" => s}) do
    with {:ok, k} <- public_key(ep, token, name, policy["protection_level"]) do
      {:ok, %{name: name, keyid: k.keyid, entry: k.entry, status: s}}
    end
  end

  defp signing_key(_ep, _token, _policy, old, %{"keyid" => id, "status" => "revoked"}) do
    with %{"type" => type, "public" => pub} = e when is_map(e) <- Map.get(old, id),
         {:ok, %{keyid: ^id}} <- verifier(e) do
      {:ok, %{name: nil, keyid: id, entry: %{"type" => type, "public" => pub}, status: "revoked"}}
    else
      nil -> {:error, "#{id} is revoked in the policy but not in the newest list"}
      _ -> {:error, "#{id}: the newest list's entry is not a valid key of that keyid"}
    end
  end

  defp public_key(ep, token, name, level) do
    with {:ok, 200, body, _} <-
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
      keyid = hex(sha256(der))
      entry = %{"type" => "ecdsa-p256-sha256", "public" => b64url(der)}
      {:ok, %{name: name, keyid: keyid, alg: :p256, pub: point, entry: entry}}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _ -> {:error, "#{name}: malformed publicKey reply"}
    end
  end

  defp spki(pem) do
    case :public_key.pem_decode(pem) do
      [{:SubjectPublicKeyInfo, <<@p256_header::binary, 4, _::binary-size(64)>> = der, _}] ->
        {:ok, der, binary_part(der, 26, 65)}

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp read_latest(ep, token, policy, verifiers) do
    case get_object(ep, token, ep.lists_bucket, @latest) do
      {:error, :not_found} ->
        if policy["allow_first_list"], do: {:ok, nil, "0"}, else: {:error, @no_first}

      {:error, _} = e ->
        e

      {:ok, _bytes, nil} ->
        {:error, "reading #{@latest}: no generation in the reply"}

      {:ok, bytes, gen} ->
        if policy["allow_first_list"],
          do:
            IO.puts(
              :stderr,
              "warning: allow_first_list is set while a list is published; remove it"
            )

        case verify_list(bytes, verifiers) do
          {:ok, doc, signers} ->
            log_pinned(signers, policy.pinned, @latest)
            {:ok, doc, gen}

          {:error, why} ->
            {:error, "the newest published list does not verify: #{why}"}
        end
    end
  end

  defp log_pinned(signers, pinned, what) do
    for %{keyid: id} <- pinned,
        id in signers,
        do: IO.puts(:stderr, "warning: used previous_intermediate_public #{id} to verify #{what}")
  end

  # A run that stopped between its two writes left signing/<target>.json
  # ahead of latest.json at n, target being the version a run writes now:
  # max(n + 1, min_version). Only a list this job could have written there
  # (signed by exactly the intermediate keys, version, dates) is its own;
  # anything else is an alert.
  defp stopped_list(_ep, _token, _policy, _verifiers, nil), do: {:ok, nil}

  defp stopped_list(ep, token, policy, {inter, verifiers}, latest) do
    next = latest["version"] + 1
    target = max(next, policy["min_version"])
    name = "signing/#{target}.json"

    with :ok <- nothing_at(ep, token, next, target, policy) do
      case get_object(ep, token, ep.lists_bucket, name) do
        {:error, :not_found} ->
          {:ok, nil}

        {:error, _} = e ->
          e

        {:ok, bytes, _} ->
          with {:ok, doc, _signers} <-
                 verify_list(bytes, verifiers) |> prefix("it does not verify: "),
               :ok <- signed_by_exactly(bytes, inter),
               :ok <- successor(latest, doc, target) do
            {:ok, %{name: name, doc: doc, bytes: bytes}}
          else
            {:error, why} -> {:error, "#{name} exists and cannot be promoted: #{why}"}
          end
      end
    end
  end

  # A recovery run starts from a list the owner restored; an object at
  # n + 1 below its target is not trusted.
  defp nothing_at(_ep, _token, next, target, _policy) when target == next, do: :ok

  defp nothing_at(ep, token, next, _target, policy) do
    name = "signing/#{next}.json"

    case get_object(ep, token, ep.lists_bucket, name) do
      {:error, :not_found} ->
        :ok

      {:error, _} = e ->
        e

      {:ok, _, _} ->
        {:error,
         "#{name} exists and cannot be promoted: this is a recovery run " <>
           "(min_version #{policy["min_version"]}); move it aside"}
    end
  end

  # The stopped list becomes latest.json when it is what this run would
  # write; stale (an expired list, or keys the policy has since changed) it
  # is skipped, and the next list goes above it, bound by its keys too.
  defp settle(_ep, _token, %{stopped: nil} = policy, _keys, latest, gen, _now),
    do: {:ok, latest, gen, policy}

  defp settle(ep, token, %{stopped: stopped} = policy, keys, latest, gen, now) do
    case stale(stopped.doc, keys, now) do
      nil ->
        with {:ok, new_gen} <-
               write(ep, token, ep.lists_bucket, @latest, stopped.bytes, {:generation, gen},
                 cache_control: "no-store"
               ) do
          IO.puts("promoted #{stopped.name} to #{@latest}")
          {:ok, stopped.doc, new_gen, policy}
        end

      why ->
        IO.puts(:stderr, "warning: skipped #{stopped.name} (stale: #{why})")
        {:ok, latest, gen, Map.put(policy, :above, stopped.doc["version"])}
    end
  end

  defp stale(doc, keys, now) do
    expected = Map.new(keys, &{&1.keyid, Map.put(&1.entry, "status", &1.status)})

    cond do
      DateTime.compare(elem(instant(doc["expires"]), 1), now) != :gt -> "it has expired"
      doc["keys"] != expected -> "its keys are not the ones this policy lists"
      true -> nil
    end
  end

  # The job's own stopped run signed with every current intermediate key and
  # nothing else; a pinned or previous key never vouches for a stopped list.
  defp signed_by_exactly(bytes, inter) do
    want = inter |> Enum.map(& &1.keyid) |> Enum.sort()
    by_id = Map.new(inter, &{&1.keyid, &1})

    with {:ok, %{"payload" => p, "signatures" => sigs}} <- decode(bytes),
         {:ok, payload} <- Base.url_decode64(p, padding: false),
         named = for(%{"keyid" => id} <- sigs, do: id),
         true <- length(named) == length(sigs) and Enum.sort(named) == want,
         verified = signed_by(@list_prefix <> payload, sigs, by_id) || [],
         true <- Enum.sort(verified) == want do
      :ok
    else
      _ -> {:error, "it is not signed by exactly the intermediate keys"}
    end
  end

  defp prefix({:error, why}, text), do: {:error, text <> why}
  defp prefix(ok, _text), do: ok

  defp successor(latest, doc, next) do
    with true <-
           doc["version"] == next || {:error, "its version is #{doc["version"]}, not #{next}"},
         {:ok, issued} <- instant(doc["issued"]),
         {:ok, expires} <- instant(doc["expires"]),
         {:ok, newest_issued} <- instant(latest["issued"]),
         seconds = DateTime.diff(expires, issued),
         true <-
           (seconds > 0 and seconds <= @max_list_seconds) ||
             {:error, "it lasts more than 35 days"},
         true <-
           DateTime.compare(issued, newest_issued) != :lt ||
             {:error, "it was issued before the newest list"} do
      :ok
    end
  end

  defp instant(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> {:error, "its dates are malformed"}
    end
  end

  defp instant(_s), do: {:error, "its dates are malformed"}

  # The rules between a list and the next: no revoked key active again, no
  # key dropped.
  defp transition(old, keys, what, whose \\ "the newest list") do
    ids = Enum.map(keys, & &1.keyid)

    again =
      Enum.find(keys, &(&1.status == "active" and get_in(old, [&1.keyid, "status"]) == "revoked"))

    cond do
      again ->
        {:error, "a key #{whose} marks revoked is active again: #{again.keyid}"}

      dropped = Enum.min(Map.keys(old) -- ids, fn -> nil end) ->
        {:error, "a key #{whose} has is missing from #{what}: #{dropped}"}

      true ->
        :ok
    end
  end

  @doc """
  The payload of a list envelope that one of `verifiers` signed over the list
  prefix, and the keyids whose signatures verified.
  """
  def verify_list(bytes, verifiers) do
    by_id = Map.new(verifiers, &{&1.keyid, &1})

    with true <- byte_size(bytes) <= @max_bytes || {:error, "it exceeds 65,536 bytes"},
         {:ok, %{"payload" => p, "signatures" => sigs}} when is_binary(p) and is_list(sigs) <-
           decode(bytes) |> or_error("malformed envelope"),
         true <- length(sigs) <= @max_signatures || {:error, "more than 16 signatures"},
         {:ok, payload} <- Base.url_decode64(p, padding: false) |> or_error("malformed payload"),
         [_ | _] = signers <-
           signed_by(@list_prefix <> payload, sigs, by_id) ||
             {:error, "no signature by an intermediate key"},
         {:ok, %{"version" => v, "keys" => keys} = doc}
         when is_integer(v) and v >= 0 and v < @max_version and is_map(keys) <-
           decode(payload) |> or_error("malformed payload"),
         true <-
           Enum.all?(keys, fn {id, e} -> is_binary(id) and is_map(e) end) ||
             {:error, "malformed keys"} do
      {:ok, doc, signers}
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
          {:ok, sig} <- [Base.url_decode64(s, padding: false)],
          sig_ok?(msg, sig, k),
          uniq: true,
          do: id

    if ids == [], do: nil, else: ids
  end

  defp sig_ok?(msg, der, %{alg: :p256, pub: point}) do
    byte_size(der) <= @max_sig_bytes and
      :crypto.verify(:ecdsa, :sha256, msg, der, [point, :secp256r1])
  rescue
    _ -> false
  end

  defp sig_ok?(msg, sig, %{alg: :ed25519, pub: raw}) do
    byte_size(sig) == 64 and :crypto.verify(:eddsa, :none, msg, sig, [raw, :ed25519])
  rescue
    _ -> false
  end

  @doc """
  The next list's payload and version from the policy, the newest list's
  payload (nil: none) and the policy keys (`%{name, keyid, entry, status}`;
  `name` nil for a key copied from the newest list). Pure.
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
      fn -> days(days) end,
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
          &(MapSet.member?(inter_ids, &1.keyid) or MapSet.member?(inter_names, &1.name)),
          &"#{&1.keyid} is an intermediate key; it cannot be a signing key"
        )
      end,
      fn ->
        first(
          keys,
          &MapSet.member?(root, &1.keyid),
          &"the root names #{&1.keyid}; it cannot be a signing key"
        )
      end,
      fn -> transition(old, keys, "the policy") end,
      fn ->
        case policy[:stopped] do
          %{name: name, doc: doc} -> transition(doc["keys"], keys, "the policy", name)
          _ -> :ok
        end
      end,
      fn -> Enum.any?(keys, &(&1.status == "active")) || "the policy has no active key" end,
      fn ->
        (policy["min_version"] || 0) <= @max_min_version ||
          "usage: min_version must be at most #{@max_min_version}"
      end,
      fn ->
        base = if latest, do: latest["version"], else: 0
        min = policy["min_version"] || 0

        min <= base + @max_min_step ||
          "usage: min_version #{min} is more than 10,000,000 above the newest list's version #{base}"
      end
    ]

    with :ok <- run_checks(checks) do
      newest = if latest, do: latest["version"] + 1, else: 1
      version = Enum.max([newest, policy["min_version"] || 0, (policy[:above] || 0) + 1])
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
        {:error, why} -> {:halt, {:error, why}}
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
    digest = sha256(msg)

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

    with {:ok, 200, reply, _} <-
           request(:post, url, auth(token), {~c"application/json", body})
           |> http("#{k.name}: asymmetricSign"),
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
           sig_ok?(msg, der, k) ||
             {:error, "#{k.name}: the signature does not verify under its public key"} do
      {:ok, %{"keyid" => k.keyid, "sig" => b64url(der)}}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _ -> {:error, "#{k.name}: malformed asymmetricSign reply"}
    end
  end

  @doc """
  Uploads `body` as `bucket/name` (a multipart upload, so it can carry
  `opts[:cache_control]`): `:create_only` never replaces an object,
  `{:generation, g}` replaces only generation `g` ("0": none yet). The new
  generation, or an error.
  """
  def write(ep, token, bucket, name, body, mode, opts \\ []) do
    boundary = "keylist-" <> hex(:crypto.strong_rand_bytes(16))

    meta =
      %{"name" => name, "contentType" => "application/json"}
      |> then(&if(c = opts[:cache_control], do: Map.put(&1, "cacheControl", c), else: &1))

    multipart = [
      "--#{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n",
      encode(meta),
      "\r\n--#{boundary}\r\nContent-Type: application/json\r\n\r\n",
      body,
      "\r\n--#{boundary}--\r\n"
    ]

    match =
      case mode do
        :create_only -> "&ifGenerationMatch=0"
        {:generation, g} -> "&ifGenerationMatch=#{enc(g)}"
      end

    url = "#{ep.storage}/upload/storage/v1/b/#{bucket}/o?uploadType=multipart#{match}"
    type = String.to_charlist("multipart/related; boundary=#{boundary}")

    case request(:post, url, auth(token), {type, IO.iodata_to_binary(multipart)}) do
      {:ok, 200, reply, _} ->
        case decode(reply) do
          {:ok, %{"generation" => g}} when is_binary(g) -> {:ok, g}
          _ -> {:error, "writing #{name}: no generation in the reply"}
        end

      # A retried write may find its own first try's bytes.
      {:ok, 412, _, _} ->
        case {get_object(ep, token, bucket, name), mode} do
          {{:ok, ^body, g}, _} -> {:ok, g}
          {_, :create_only} -> {:error, "#{name} exists"}
          _ -> {:error, "#{name} changed while the job ran"}
        end

      {:ok, status, _, _} ->
        {:error, "writing #{name}: HTTP #{status}"}

      {:error, why} ->
        {:error, "writing #{name}: #{why}"}
    end
  end

  defp get_object(ep, token, bucket, name) do
    url = "#{ep.storage}/storage/v1/b/#{bucket}/o/#{enc(name)}?alt=media"

    case request(:get, url, auth(token)) do
      {:ok, 200, body, headers} -> {:ok, body, header(headers, ~c"x-goog-generation")}
      {:ok, 404, _, _} -> {:error, :not_found}
      {:ok, status, _, _} -> {:error, "reading #{name}: HTTP #{status}"}
      {:error, why} -> {:error, "reading #{name}: #{why}"}
    end
  end

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, value} -> to_string(value)
      nil -> nil
    end
  end

  defp http({:ok, 200, _, _} = ok, _what), do: ok
  defp http({:ok, status, _, _}, what), do: {:error, "#{what}: HTTP #{status}"}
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
      {{:ok, status, _, _}, [pause | rest]} when status == 429 or status >= 500 ->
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
      case body do
        {type, bytes} -> {String.to_charlist(url), headers, type, bytes}
        nil -> {String.to_charlist(url), headers}
      end

    with {:ok, opts} <- http_options(url) do
      case :httpc.request(method, req, opts, body_format: :binary) do
        {:ok, {{_, status, _}, reply_headers, reply}} -> {:ok, status, reply, reply_headers}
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
         customize_hostname_check: [
           match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
         ]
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

  defp sha256(bin), do: :crypto.hash(:sha256, bin)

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
