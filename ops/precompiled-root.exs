# The precompiled root ceremony. Dependency-free; run with `elixir` on
# OTP 27 or later (:json, :crypto, :public_key):
#
#   elixir ops/precompiled-root.exs keygen --out PATH
#   elixir ops/precompiled-root.exs selftest --key PATH|- [--expect-keyid HEX]
#   elixir ops/precompiled-root.exs pem-keyid --pem FILE
#   elixir ops/precompiled-root.exs verify --dir ROOTS [--candidate ENVELOPE]
#       [--warn-days W] [--fail-days F] [--allow-expired]
#   elixir ops/precompiled-root.exs draft --dir ROOTS --version N
#       --root-key=B64 ... --root-threshold T
#       --intermediate-key=B64 ... [--intermediate-pem=FILE ...] --intermediate-threshold T
#       --min-signing-keys-version M
#       [--offline-key=B64 ... --offline-threshold T] [--days D] --out PAYLOAD
#   elixir ops/precompiled-root.exs draft --dir ROOTS --version N
#       --root-key=B64 ... --root-threshold T --batch-key=B64 ... --batch-threshold T
#       [--offline-key=B64 ... --offline-threshold T] [--days D] --out PAYLOAD
#   elixir ops/precompiled-root.exs sign --dir ROOTS --payload PAYLOAD --key PATH|-
#       [--envelope PARTIAL] [--legacy] --out ENVELOPE [--confirm SHA16]
#   elixir ops/precompiled-root.exs add-signature --dir ROOTS --payload PAYLOAD
#       --envelope PARTIAL --signature JSON --out ENVELOPE
#   elixir ops/precompiled-root.exs sign-list --dir ROOTS --keys FILE --version N
#       --previous LIST|--first [--days D] --key - --out FILE
#   elixir ops/precompiled-root.exs draft --genesis --dir EMPTY_DIR --version 1 ... --out PAYLOAD
#   elixir ops/precompiled-root.exs sign --genesis --dir EMPTY_DIR --payload PAYLOAD --key PATH|- \
#       --out EMPTY_DIR/1.json [--confirm SHA16]
#
# A root has one of two shapes. Tiered: root, intermediate and optional
# offline roles, a min_signing_keys_version, keys of type ed25519 or
# ecdsa-p256-sha256 (an intermediate key is either; `pem-keyid` reads a
# P-256 PEM as Cloud KMS gives it), signed over "precompiled-root\n" ||
# payload. Legacy (roots 1 and 2 of the production chain): root, batch and
# optional offline roles, ed25519 only, signed over the payload alone.
# `draft` writes a tiered root when given --intermediate-key, a legacy one
# when given --batch-key, never both in one root.
#
# The signature rule follows the era of the chain, never "try both": a
# legacy root counts legacy entries only; the first tiered root after a
# legacy one must carry prefixed entries to its own root role's threshold
# and, for pre-1.0 clients, legacy entries (`sign --legacy`) to its own and
# the previous root role's thresholds; every later root counts prefixed
# entries only. A legacy root after a tiered one is refused, and so is a
# root with both a batch and an intermediate role.
#
# --genesis makes version 1 of a new chain, for local development
# (PRECOMPILED_ROOTS_DIR) or for a deployment of your own (commit the chain
# to apps/portal/priv/precompiled/roots). Never for a chain that exists.
#
# `sign-list` is break-glass: it signs a signing key list with a local
# intermediate key (an Ed25519 or P-256 key file, on stdin only) when the
# scheduled list job cannot, refusing what that job refuses. --keys is a JSON
# array of {"type", "public", "status"}; --previous is the newest published
# list, for the rules between two lists, and is required: --first (no list
# published yet, every root's min_signing_keys_version 0) is the only
# alternative. It writes a list only when its one signature meets the
# newest root's intermediate threshold.
#
# ROOTS is the committed chain, apps/portal/priv/precompiled/roots. It never
# opens a network connection and refuses to run with :ssl, :inets or :httpc
# loaded. It prints public keys, keyids, digests and diffs. A private key is
# read only from the file, or stdin (`-`), that --key names, and is never
# printed. Key files have the portal's format (Portal.Precompiled.Keys, or
# Signer.Local's for P-256): {"type": "ed25519" | "ecdsa-p256-sha256",
# "public": b64url, "private": b64url}. Give a base64url key in the
# `--switch=VALUE` form: one may start with `-`.
#
# Exit codes: 0 ok, 1 refused, 2 sign needs --confirm, 3 network apps loaded,
# 64 usage.

defmodule PrecompiledRoot do
  import Bitwise

  @policy_days 365
  @cap_seconds 400 * 86_400
  @skew_seconds 300
  @max_key_bytes 4096
  @max_doc_bytes 65_536
  @max_keys 32
  @max_signatures 16
  # Above 2^53 - 1 JSON tools lose precision; a typo must not pin clients.
  @max_json_int 9_007_199_254_740_991
  @list_max_days 30
  @max_version_step 10_000_000
  @statuses ~w(active revoked)
  @name ~r/\A([1-9][0-9]{0,5})\.json\z/

  @usage "usage: elixir ops/precompiled-root.exs keygen|selftest|pem-keyid|verify|draft|sign|add-signature|sign-list ... (see the head of this file)"

  # Conventions shared with Portal.Precompiled.{Keys, PublicKey, Envelope,
  # Root}, copied so this script needs nothing; the portal's test of this
  # script checks that they agree.

  @prefixes %{
    root: "precompiled-root\n",
    signing_keys: "precompiled-signing-keys\n",
    batch: "precompiled-batch\n",
    offline: "precompiled-offline\n"
  }

  @p256_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @ed_p (1 <<< 255) - 19
  # y of the order-8 points; the other small-order y are 0, 1 and p - 1.
  @ed_y8 0x05FC536D880238B13933C6D305ACDFD5F098EFF289F4C345B027B2C28F95E826
  @ed_small_y [0, 1, @ed_p - 1, @ed_y8, @ed_p - @ed_y8]
  @ed_d 0x52036CEE2B6FFE738CC740797779E89800700A4D4141D8AB75EB4DCA135978A3
  @p256_p 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
  @p256_b 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B

  def prefix(kind), do: Map.fetch!(@prefixes, kind)

  def keyid(public) when byte_size(public) == 32,
    do: Base.encode16(:crypto.hash(:sha256, public), case: :lower)

  def p256_keyid(<<@p256_header::binary, _point::binary-size(65)>> = der), do: sha256(der)

  def b64(bin), do: Base.url_encode64(bin, padding: false)

  def sha256(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)

  # --- public keys, as Portal.Precompiled.PublicKey

  # The keyid of an acceptable key: an Ed25519 point that decodes and is not
  # of small order, or a P-256 point on the curve.
  def key_id({:ed25519, <<n::little-256>> = raw}) do
    y = n &&& (1 <<< 255) - 1

    if y < @ed_p and y not in @ed_small_y and ed_decodes?(y),
      do: {:ok, sha256(raw)},
      else: :error
  end

  def key_id({:p256, <<4, x::256, y::256>> = point}) do
    if x < @p256_p and y < @p256_p and
         rem(y * y - (x * x * x - 3 * x + @p256_b), @p256_p) == 0,
       do: {:ok, sha256(@p256_header <> point)},
       else: :error
  end

  def key_id(_key), do: :error

  defp ed_decodes?(y) do
    y2 = rem(y * y, @ed_p)
    u = rem(rem(y2 - 1 + @ed_p, @ed_p) * mod_pow(rem(@ed_d * y2 + 1, @ed_p), @ed_p - 2), @ed_p)
    u == 0 or mod_pow(u, div(@ed_p - 1, 2)) == 1
  end

  defp mod_pow(base, exp) do
    case :crypto.mod_pow(base, exp, @ed_p) do
      bin when is_binary(bin) -> :binary.decode_unsigned(bin)
      _ -> -1
    end
  end

  def from_entry(%{"type" => "ed25519", "public" => pub}, id)
      when is_binary(pub) and is_binary(id) do
    with {:ok, raw} <- Base.url_decode64(pub, padding: false),
         {:ok, ^id} <- key_id({:ed25519, raw}) do
      {:ok, {:ed25519, raw}}
    else
      _ -> :error
    end
  end

  def from_entry(%{"type" => "ecdsa-p256-sha256", "public" => pub}, id)
      when is_binary(pub) and is_binary(id) do
    with {:ok, der} <- Base.url_decode64(pub, padding: false),
         <<@p256_header::binary, point::binary-size(65)>> <- der,
         {:ok, ^id} <- key_id({:p256, point}) do
      {:ok, {:p256, point}}
    else
      _ -> :error
    end
  end

  def from_entry(_entry, _id), do: :error

  def key_verify({:ed25519, pub} = key, msg, sig)
      when is_binary(msg) and is_binary(sig) and byte_size(sig) == 64,
      do:
        key_id(key) != :error and
          safe(fn -> :crypto.verify(:eddsa, :none, msg, sig, [pub, :ed25519]) end)

  # Every DER length up to 72 must pass: most KMS signatures are shorter.
  def key_verify({:p256, point} = key, msg, sig)
      when is_binary(msg) and is_binary(sig) and byte_size(sig) in 8..72,
      do:
        key_id(key) != :error and
          safe(fn -> :crypto.verify(:ecdsa, :sha256, msg, sig, [point, :secp256r1]) end)

  def key_verify(_key, _msg, _sig), do: false

  defp safe(fun) do
    fun.() == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp proper_list?([]), do: true
  defp proper_list?([_ | t]), do: proper_list?(t)
  defp proper_list?(_), do: false

  # --- envelopes

  # Legacy: unprefixed Ed25519 entries (Envelope.sign_legacy/verify_legacy).
  def signature(payload, key), do: entry!(:legacy, payload, key)

  def envelope(payload, signers),
    do: %{"payload" => b64(payload), "signatures" => Enum.map(signers, &signature(payload, &1))}

  def legacy_envelope(payload, signers), do: envelope(payload, signers)

  def prefixed_signature(kind, payload, key), do: entry!(kind, payload, key)

  defp entry!(kind, payload, key) do
    case sign_entry(kind, payload, key) do
      {:ok, entry} -> entry
      {:error, why} -> raise why
    end
  end

  # One entry by `key`: unprefixed for `:legacy`, else over prefix(kind) <> payload.
  # A raise in :crypto.sign carries the private key in its frame: nothing escapes.
  def sign_entry(kind, payload, %{keyid: id} = key) do
    msg = if kind == :legacy, do: payload, else: prefix(kind) <> payload
    {:ok, %{"keyid" => id, "sig" => b64(sign_raw(msg, key))}}
  rescue
    _ -> {:error, "signing failed; nothing written"}
  catch
    _, _ -> {:error, "signing failed; nothing written"}
  end

  defp sign_raw(msg, %{alg: :p256, private: p}),
    do: :crypto.sign(:ecdsa, :sha256, msg, [p, :secp256r1])

  defp sign_raw(msg, %{private: p}), do: :crypto.sign(:eddsa, :none, msg, [p, :ed25519])

  def verify(%{"payload" => p, "signatures" => sigs}, keys, t)
      when is_binary(p) and is_list(sigs) and is_integer(t) and t > 0 do
    case Base.url_decode64(p, padding: false) do
      {:ok, payload} ->
        valid =
          sigs
          |> Enum.filter(&valid?(&1, payload, keys))
          |> Enum.map(& &1["keyid"])
          |> Enum.uniq()

        if length(valid) >= t, do: {:ok, payload}, else: {:error, :below_threshold}

      :error ->
        {:error, :bad_envelope}
    end
  end

  def verify(_, _, _), do: {:error, :bad_envelope}

  defp valid?(%{"keyid" => id, "sig" => sig}, payload, keys)
       when is_binary(id) and is_binary(sig) do
    with {:ok, pub} when is_binary(pub) <- Map.fetch(keys, id),
         {:ok, raw} <- Base.url_decode64(sig, padding: false),
         true <- byte_size(pub) == 32 and byte_size(raw) == 64 do
      :crypto.verify(:eddsa, :none, payload, raw, [pub, :ed25519])
    else
      _ -> false
    end
  end

  defp valid?(_, _, _), do: false

  # Prefixed (Envelope.verify/4): at most 16 entries, counted before any
  # verify; a key counts only under the keyid its own bytes give.
  def verify_prefixed(%{"payload" => p, "signatures" => sigs}, prefix, keys, t)
      when is_binary(p) and is_list(sigs) and is_binary(prefix) and is_map(keys) and
             is_integer(t) and t > 0 do
    with {:ok, n} <- count_entries(sigs, 0),
         true <- n <= @max_signatures || {:error, :too_many_signatures},
         {:ok, payload} <- decode_b64(p) do
      ids = prefixed_signers(sigs, prefix <> payload, keys)

      if length(ids) >= t,
        do: {:ok, payload, Enum.sort(ids)},
        else: {:error, :below_threshold}
    end
  end

  def verify_prefixed(_env, _prefix, _keys, _t), do: {:error, :bad_envelope}

  defp prefixed_signers(sigs, msg, keys) do
    for %{"keyid" => id, "sig" => sig} <- sigs,
        is_binary(id) and is_binary(sig),
        {:ok, key} <- [Map.fetch(keys, id)],
        {:ok, ^id} <- [key_id(key)],
        {:ok, raw} <- [Base.url_decode64(sig, padding: false)],
        key_verify(key, msg, raw),
        uniq: true,
        do: id
  end

  defp count_entries([], n), do: {:ok, n}
  defp count_entries([_ | _], n) when n >= @max_signatures, do: {:ok, n + 1}
  defp count_entries([_ | t], n), do: count_entries(t, n + 1)
  defp count_entries(_improper, _n), do: {:error, :bad_envelope}

  defp decode_b64(p) do
    case Base.url_decode64(p, padding: false) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :bad_envelope}
    end
  end

  # --- roots, as Portal.Precompiled.Root

  def shape(%{"roles" => roles}) when is_map(roles) do
    case {Map.has_key?(roles, "batch"), Map.has_key?(roles, "intermediate")} do
      {true, false} -> :legacy
      {false, true} -> :tiered
      _ -> :unknown
    end
  end

  def shape(_root), do: :unknown

  # The legacy view of a role: Ed25519 raw keys, as the pre-1.0 client.
  # As the client: a key counts only when its type is ed25519 and its keyid is
  # the sha256 of its 32 bytes; a role whose keyids are not all strings is no role.
  def role_keys(root, role) do
    with {:ok, ids, t} <- role_entry(root, role), do: {:ok, {resolve(root, ids), t}}
  end

  defp resolve(root, ids) do
    keys = if is_map(root["keys"]), do: root["keys"], else: %{}

    for id <- ids,
        %{"type" => "ed25519", "public" => pub} <- [Map.get(keys, id)],
        is_binary(pub),
        {:ok, raw} <- [Base.url_decode64(pub, padding: false)],
        byte_size(raw) == 32,
        keyid(raw) == id,
        into: %{},
        do: {id, raw}
  end

  # Keys of either type for a role, as the tiered rule reads them.
  def role_public_keys(root, role) do
    with {:ok, ids, t} <- role_entry(root, role) do
      keys = if is_map(root["keys"]), do: root["keys"], else: %{}

      resolved =
        for id <- ids, {:ok, k} <- [from_entry(Map.get(keys, id), id)], into: %{}, do: {id, k}

      {:ok, {resolved, t}}
    end
  end

  # A role's keys without any key another role names, as the client reads
  # every role but `root`.
  def own_keys(root, role) do
    with {:ok, {keys, t}} <- role_public_keys(root, role) do
      others = for {name, ids} <- role_lists(root), name != role, id <- ids, do: id
      {:ok, {Map.drop(keys, others), t}}
    end
  end

  def keyids(root), do: for({_name, ids} <- role_lists(root), id <- ids, do: id)

  def min_version(%{"min_signing_keys_version" => n}) when is_integer(n) and n >= 0, do: n
  def min_version(_root), do: 0

  defp role_entry(%{"roles" => roles}, role) when is_map(roles) do
    case Map.get(roles, role) do
      %{"keyids" => ids, "threshold" => t} when is_integer(t) and t > 0 ->
        if proper_list?(ids) and Enum.all?(ids, &is_binary/1), do: {:ok, ids, t}, else: :error

      _ ->
        :error
    end
  end

  defp role_entry(_root, _role), do: :error

  defp role_lists(%{"roles" => roles}) when is_map(roles) do
    for {name, %{"keyids" => ids}} <- roles,
        proper_list?(ids),
        do: {name, Enum.filter(ids, &is_binary/1)}
  end

  defp role_lists(_root), do: []

  def decode(bin) when is_binary(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  end

  def encode(term), do: IO.iodata_to_binary(:json.encode(term))

  def payload_of(%{"payload" => p}), do: Base.url_decode64!(p, padding: false)

  def self_verify(env) do
    case self_check(env) do
      {:ok, root, bytes} -> {:ok, root, bytes}
      _ -> :error
    end
  end

  # As Root.verify_self/1, with the reason: an envelope of at most 65,536
  # bytes, at most 32 keys, one of the two shapes, a well-formed
  # min_signing_keys_version (tiered), signed under its own root role by the
  # rule of its shape.
  def self_check(%{"payload" => p} = env) when is_binary(p) do
    with true <-
           encoded_size(env) <= @max_doc_bytes || {:error, "its envelope exceeds 65,536 bytes"},
         {:ok, bytes} <-
           Base.url_decode64(p, padding: false) |> or_why("its payload is not base64url"),
         {:ok, %{} = root} <- decode(bytes) |> or_why("its payload is not a JSON object"),
         true <- key_count(root) <= @max_keys || {:error, "it lists more than 32 keys"},
         {:ok, shape} <- known_shape(root),
         :ok <- min_well_formed(shape, root),
         :ok <- signed_by_own(shape, env, root, bytes) do
      {:ok, root, bytes}
    else
      {:ok, _not_a_map} -> {:error, "its payload is not a JSON object"}
      {:error, why} -> {:error, why}
    end
  end

  def self_check(_env), do: {:error, "is not an envelope"}

  defp or_why(:error, why), do: {:error, why}
  defp or_why(ok, _why), do: ok

  defp encoded_size(env) do
    byte_size(encode(env))
  rescue
    _ -> @max_doc_bytes + 1
  end

  defp key_count(%{"keys" => keys}) when is_map(keys), do: map_size(keys)
  defp key_count(_root), do: 0

  defp known_shape(root) do
    case shape(root) do
      :unknown ->
        {:error, "it has both a batch and an intermediate role, or neither: no client reads it"}

      s ->
        {:ok, s}
    end
  end

  # As the client a malformed floor refuses the root; the 2^53 bound is this
  # script's own, stricter than the portal and the client.
  defp min_well_formed(:tiered, %{"min_signing_keys_version" => n}) do
    if is_integer(n) and n >= 0 and n <= @max_json_int,
      do: :ok,
      else:
        {:error,
         "its min_signing_keys_version is not a non-negative integer below 2^53: #{inspect(n)}"}
  end

  defp min_well_formed(_shape, _root), do: :ok

  defp signed_by_own(:legacy, env, root, bytes) do
    with {:ok, {keys, t}} <- role_keys(root, "root"),
         {:ok, ^bytes} <- verify(env, keys, t) do
      :ok
    else
      _ -> {:error, "does not verify under its own root role (legacy entries)"}
    end
  end

  defp signed_by_own(:tiered, env, root, bytes) do
    with {:ok, {keys, t}} <- role_public_keys(root, "root"),
         {:ok, ^bytes, _} <- verify_prefixed(env, prefix(:root), keys, t) do
      :ok
    else
      {:error, :too_many_signatures} ->
        {:error, "it carries more than #{@max_signatures} signature entries"}

      _ ->
        {:error, "does not verify under its own root role (prefixed entries)"}
    end
  end

  # The next root on the wire: the next version, verified by the rule of
  # its shape, and signed to `current`'s root role by the rule of the step.
  def follows(env, %{"version" => cv} = current) when is_integer(cv) do
    case chain_check(env, current) do
      {:ok, root, bytes, _label} -> {:ok, root, bytes}
      _ -> :error
    end
  end

  def follows(_env, _current), do: :error

  defp chain_check(env, %{"version" => cv} = current) do
    with {:ok, next, bytes} <- self_check(env),
         v = next["version"],
         true <- (is_integer(v) and v == cv + 1) || {:error, "does not follow v#{cv}"},
         {:ok, label} <- era_step(shape(current), shape(next), env, current, next, bytes) do
      {:ok, next, bytes, label}
    end
  end

  # The era rule (Root.follows/2): `next` has verified under its own root
  # role by the rule of its shape already.
  defp era_step(:legacy, :legacy, env, current, _next, bytes),
    do:
      need(
        [{:legacy, current, "is not signed to v#{current["version"]}'s root role threshold"}],
        env,
        bytes,
        "(legacy)"
      )

  defp era_step(:legacy, :tiered, env, current, next, bytes),
    do:
      need(
        [
          {:legacy, current,
           "its legacy entries do not reach v#{current["version"]}'s root role threshold: " <>
             "pre-1.0 clients cannot adopt it"},
          {:legacy, next,
           "its legacy entries do not reach its own root role threshold: " <>
             "pre-1.0 clients cannot adopt it"}
        ],
        env,
        bytes,
        "(prefixed) + (legacy) for pre-1.0 clients"
      )

  defp era_step(:tiered, :tiered, env, current, _next, bytes),
    do:
      need(
        [
          {:prefixed, current,
           "is not signed to v#{current["version"]}'s root role threshold (prefixed entries)"}
        ],
        env,
        bytes,
        "(prefixed)"
      )

  defp era_step(:tiered, :legacy, _env, current, _next, _bytes),
    do: {:error, "is a legacy root after the tiered v#{current["version"]}: no client follows it"}

  defp era_step(_current, _next, _env, current, _next_root, _bytes),
    do: {:error, "v#{current["version"]} is a root of neither shape"}

  defp need(rules, env, bytes, label) do
    Enum.reduce_while(rules, {:ok, label}, fn {flavour, root, why}, ok ->
      case tally(flavour, env, root, bytes) do
        {n, t} when n >= t -> {:cont, ok}
        {n, t} -> {:halt, {:error, "#{why} (#{n} of #{t})"}}
        nil -> {:halt, {:error, why}}
      end
    end)
  end

  # {distinct keyids with a valid entry of `flavour` under root's root role,
  # its threshold}, or nil when that role is malformed.
  defp tally(:legacy, env, root, payload) do
    case role_keys(root, "root") do
      {:ok, {keys, t}} when is_integer(t) ->
        n =
          env["signatures"]
          |> entries()
          |> Enum.filter(&valid?(&1, payload, keys))
          |> Enum.map(& &1["keyid"])
          |> Enum.uniq()
          |> length()

        {n, t}

      _ ->
        nil
    end
  end

  defp tally(:prefixed, env, root, payload) do
    case role_public_keys(root, "root") do
      {:ok, {keys, t}} when is_integer(t) ->
        {length(prefixed_signers(entries(env["signatures"]), prefix(:root) <> payload, keys)), t}

      _ ->
        nil
    end
  end

  defp entries(sigs), do: if(proper_list?(sigs), do: sigs, else: [])

  def instant(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  def instant(_), do: :error

  def iso(dt), do: DateTime.to_iso8601(dt)

  # Every root after version 1 has `issued`, lives at most 400 days, and is
  # not issued in the future; so does a version 1 that has `issued`.
  # As the client: only a version 1 without `issued` is exempt.
  def dates(%{"version" => 1} = root, _now) when not is_map_key(root, "issued"), do: :ok

  def dates(root, now) do
    with {:ok, issued} <- instant(root["issued"]),
         {:ok, expires} <- instant(root["expires"]),
         life = DateTime.diff(expires, issued),
         true <- life > 0 and life <= @cap_seconds,
         true <- DateTime.diff(issued, now) <= @skew_seconds do
      :ok
    else
      _ -> {:error, "issued missing, in the future, or a lifetime over 400 days"}
    end
  end

  # The committed chain: [{version, bytes, envelope}], 1..N without a gap.
  def load_dir(dir) do
    with {:ok, names} <- ls(dir) do
      versions =
        for(name <- names, [_, v] <- [Regex.run(@name, name)], do: String.to_integer(v))
        |> Enum.sort()

      cond do
        versions == [] ->
          {:error, "no root in #{dir}"}

        versions != Enum.to_list(1..length(versions)) ->
          {:error,
           "root versions in #{dir} are not 1..#{length(versions)} without a gap: #{inspect(versions)}"}

        true ->
          Enum.reduce_while(versions, {:ok, []}, fn v, {:ok, acc} ->
            path = Path.join(dir, "#{v}.json")

            with {:ok, bytes} <- read_doc(path),
                 {:ok, %{} = env} <- decode(bytes) do
              {:cont, {:ok, acc ++ [{v, bytes, env}]}}
            else
              {:error, why} -> {:halt, {:error, why}}
              _ -> {:halt, {:error, "#{path} is not JSON"}}
            end
          end)
      end
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> {:ok, names}
      {:error, reason} -> {:error, "cannot list #{dir}: #{:file.format_error(reason)}"}
    end
  end

  def read_doc(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: s}} when s <= @max_doc_bytes -> File.read(path)
      _ -> {:error, "#{path} is not a regular file of at most #{@max_doc_bytes} bytes"}
    end
  end

  # Folds the chain as a client does, one line per step. The final root's
  # expiry is the caller's to judge.
  def fold(entries, now) do
    case fold_all(entries, now) do
      {:ok, lines, roots} -> {:ok, lines, List.last(roots)}
      error -> error
    end
  end

  defp fold_all(entries, now) do
    entries
    |> Enum.reduce_while({[], []}, fn {v, _bytes, env}, {lines, roots} ->
      case step(v, env, List.last(roots), now) do
        {:ok, root, line} -> {:cont, {lines ++ [line], roots ++ [root]}}
        {:error, why} -> {:halt, {:error, lines ++ ["v#{v} FAIL: #{why}"]}}
      end
    end)
    |> case do
      {:error, lines} -> {:error, lines}
      {lines, roots} -> {:ok, lines, roots}
    end
  end

  defp step(v, env, prev, now) do
    with {:self, {:ok, root, bytes}} <- {:self, self_check(env)},
         {:version, ^v} <- {:version, root["version"]},
         {:chain, {:ok, label}} <- {:chain, step_label(env, prev, root, bytes)},
         {:floor, :ok} <- {:floor, if(prev, do: not_lowered(root, prev), else: :ok)},
         {:dates, :ok} <- {:dates, dates(root, now)},
         {:roles, :ok} <- {:roles, roles_well_formed(root)} do
      {:ok, root, "v#{v} ok #{label}: " <> describe(root, env)}
    else
      {:self, {:error, why}} -> {:error, why}
      {:version, other} -> {:error, "its payload says version #{inspect(other)}"}
      {:chain, {:error, why}} -> {:error, why}
      {:floor, {:error, why}} -> {:error, why}
      {:dates, {:error, why}} -> {:error, why}
      {:roles, {:error, why}} -> {:error, why}
    end
  end

  defp step_label(_env, nil, root, _bytes),
    do: {:ok, if(shape(root) == :legacy, do: "(legacy)", else: "(prefixed)")}

  defp step_label(env, prev, root, bytes),
    do: era_step(shape(prev), shape(root), env, prev, root, bytes)

  # The signing role (batch, or intermediate) is needed and the offline role
  # optional; a role that is present but malformed is refused, as a client
  # would ignore it. An intermediate or offline role with fewer usable keys
  # than its threshold would verify no list or offline document: refused too.
  defp roles_well_formed(root) do
    roles = if is_map(root["roles"]), do: root["roles"], else: %{}

    {needed, lookup} =
      case shape(root) do
        :legacy -> {"batch", &role_keys/2}
        :tiered -> {"intermediate", &role_public_keys/2}
      end

    malformed =
      Enum.find_value([needed, "offline"], :ok, fn role ->
        if (role == needed or Map.has_key?(roles, role)) and lookup.(root, role) == :error,
          do: {:error, "its #{role} role is malformed or missing"}
      end)

    with :ok <- malformed,
         :ok <- usable(root, "intermediate", "no signing key list would verify"),
         do: usable(root, "offline", "no offline document would verify")
  end

  # Keys another role also names never count here (the client drops them).
  defp usable(root, role, why) do
    case is_map(root["roles"]) and Map.has_key?(root["roles"], role) and own_keys(root, role) do
      {:ok, {keys, t}} when map_size(keys) < t ->
        {:error,
         "its #{role} role names #{map_size(keys)} usable keys for threshold #{t}: #{why}"}

      _ ->
        :ok
    end
  end

  @roles ["root", "batch", "intermediate", "offline"]

  defp describe(root, env) do
    roles =
      for role <- @roles, r = get_in(root, ["roles", role]), is_map(r) do
        "#{role} #{inspect(r["keyids"])} t=#{r["threshold"]}"
      end

    min =
      if shape(root) == :tiered,
        do: ["min_signing_keys_version #{min_version(root)}"],
        else: []

    signers = env["signatures"] |> entries() |> Enum.map(&(is_map(&1) && &1["keyid"]))
    "#{Enum.join(roles ++ min, "; ")}; expires #{root["expires"]}; signed by #{inspect(signers)}"
  end

  # Lines naming what changes from `current` to `next`.
  def diff(current, next) do
    [
      "root v#{current["version"]} -> v#{next["version"]}",
      "  issued:  #{next["issued"]}",
      "  expires: #{current["expires"]} -> #{next["expires"]}"
    ] ++
      Enum.flat_map(@roles, &role_diff(&1, current, next)) ++
      if(shape(current) == :tiered or shape(next) == :tiered,
        do: [
          "  min_signing_keys_version: #{min_version(current)} -> #{min_version(next)}"
        ],
        else: []
      )
  end

  defp role_diff(role, current, next) do
    old = get_in(current, ["roles", role])
    new = get_in(next, ["roles", role])

    if old == nil and new == nil do
      if role in ["batch", "intermediate"], do: [], else: ["  #{role} role: none"]
    else
      old_ids = (old && old["keyids"]) || []
      new_ids = (new && new["keyids"]) || []

      [
        "  #{role} role: threshold #{(old && old["threshold"]) || "-"} -> #{(new && new["threshold"]) || "-"}"
      ] ++
        for(id <- new_ids, id in old_ids, do: "      #{id} (kept)") ++
        for(id <- old_ids, id not in new_ids, do: "    - #{id} (removed)") ++
        for(id <- new_ids, id not in old_ids, do: "    + #{id} (added)")
    end
  end

  # The rows a signer reads: how far `env` is from each threshold `next`
  # needs, by the rule of the step.
  def status(env, current, next) do
    payload = payload_of(env)
    {cv, nv} = {current["version"], next["version"]}

    rows =
      case {shape(current), shape(next)} do
        {_, :legacy} ->
          [
            {"v#{cv}'s root role (the chain)", current, :legacy},
            {"v#{nv}'s root role (its own)", next, :legacy}
          ]

        {:legacy, :tiered} ->
          [
            {"v#{nv}'s root role (its own, prefixed)", next, :prefixed},
            {"v#{cv}'s root role (the chain, legacy for pre-1.0 clients)", current, :legacy},
            {"v#{nv}'s root role (its own, legacy for pre-1.0 clients)", next, :legacy}
          ]

        _ ->
          [
            {"v#{cv}'s root role (the chain, prefixed)", current, :prefixed},
            {"v#{nv}'s root role (its own, prefixed)", next, :prefixed}
          ]
      end

    for {label, root, flavour} <- rows,
        {n, t} when is_integer(t) <- [tally(flavour, env, root, payload)] do
      "  #{label}: #{n} of #{t}" <> if(n >= t, do: " ok", else: " MISSING")
    end
  end

  # --- entry points

  def main(argv) do
    # A crash dump of this VM could hold a private key read from --key.
    System.put_env("ERL_CRASH_DUMP_SECONDS", "0")
    System.put_env("ERL_CRASH_DUMP", "/dev/null")

    case Enum.filter([:ssl, :inets, :httpc], &(:code.is_loaded(&1) != false)) do
      [] ->
        run(argv)

      loaded ->
        fail(
          "refusing to run with #{Enum.join(loaded, ", ")} loaded: this script must reach no network",
          3
        )
    end
  end

  def run(argv) do
    cmd(argv)
  catch
    {:usage, why} -> fail(why, 64)
  end

  defp cmd(["keygen" | args]) do
    opts = parse(args, out: :string)
    path = required!(opts, :out)

    cond do
      match?({:ok, _}, File.lstat(path)) ->
        fail("#{path} exists; refusing to overwrite")

      inside_git?(path) == :inside ->
        fail(
          "#{path} is inside a git work tree; write the key outside every repository (a RAM disk)"
        )

      inside_git?(path) == :unknown ->
        fail(
          "cannot tell whether #{path} is inside a git repository (git missing or failing); " <>
            "refusing to write a key there"
        )

      true ->
        {public, private} = :crypto.generate_key(:eddsa, :ed25519)
        write_key!(path, public, private)
        IO.puts("keyid:  #{keyid(public)}")
        IO.puts("public: #{b64(public)}")

        IO.puts(
          "wrote #{path} (mode 0600): store it in the password manager, then delete this file"
        )

        0
    end
  end

  defp cmd(["selftest" | args]) do
    opts = parse(args, key: :string, expect_keyid: :string)

    with {:ok, key} <- read_key(required!(opts, :key)) do
      challenge = :crypto.strong_rand_bytes(32)

      cond do
        verify(envelope(challenge, [key]), %{key.keyid => key.public}, 1) != {:ok, challenge} ->
          fail("the key does not verify its own signature")

        opts[:expect_keyid] not in [nil, key.keyid] ->
          fail("this key is #{key.keyid}, not the expected #{opts[:expect_keyid]}")

        true ->
          IO.puts("ok keyid #{key.keyid}")
          0
      end
    else
      {:error, why} -> fail(why)
    end
  end

  defp cmd(["pem-keyid" | args]) do
    opts = parse(args, pem: :string)

    case read_pem(required!(opts, :pem)) do
      {:ok, der} ->
        IO.puts("keyid: #{p256_keyid(der)}")
        IO.puts("public: #{b64(der)}")
        0

      {:error, why} ->
        fail(why)
    end
  end

  defp cmd(["verify" | args]) do
    opts =
      parse(args,
        dir: :string,
        candidate: :string,
        warn_days: :integer,
        fail_days: :integer,
        allow_expired: :boolean,
        now: :string
      )

    now = now!(opts)

    with {:ok, entries} <- load_dir(required!(opts, :dir)),
         {:ok, entries} <- add_candidate(entries, opts[:candidate]) do
      case fold(entries, now) do
        {:ok, lines, final} ->
          Enum.each(lines, &IO.puts/1)

          expiry_gate(
            final,
            now,
            opts[:warn_days] || 90,
            opts[:fail_days] || 0,
            opts[:allow_expired] == true
          )

        {:error, lines} ->
          Enum.each(lines, &IO.puts/1)
          fail("::error::the root chain does not verify: " <> List.last(lines))
      end
    else
      {:error, why} -> fail(why)
    end
  end

  defp cmd(["draft" | args]) do
    opts =
      parse(args,
        dir: :string,
        version: :integer,
        root_key: :keep,
        root_threshold: :integer,
        batch_key: :keep,
        batch_threshold: :integer,
        intermediate_key: :keep,
        intermediate_pem: :keep,
        intermediate_threshold: :integer,
        min_signing_keys_version: :integer,
        offline_key: :keep,
        offline_threshold: :integer,
        days: :integer,
        out: :string,
        now: :string,
        genesis: :boolean
      )

    mode = draft_mode!(opts)
    now = now!(opts)
    out = required!(opts, :out)
    days = opts[:days] || @policy_days

    with {:ok, current} <- base_root(required!(opts, :dir), now, opts[:genesis] == true),
         :ok <- next_version(current, required!(opts, :version)),
         :ok <-
           if(days in 1..@policy_days,
             do: :ok,
             else: {:error, "--days must be 1..#{@policy_days}"}
           ),
         :ok <- era_allows(current, mode),
         {:ok, min} <- min_field(opts, mode, current),
         {:ok, roles, keys} <- roles(opts, mode),
         :ok <- not_exists(out) do
      payload =
        %{
          "version" => current["version"] + 1,
          "issued" => iso(now),
          "expires" => iso(DateTime.add(now, days * 86_400)),
          "keys" => keys,
          "roles" => roles
        }
        |> Map.merge(min)
        |> encode()

      File.write!(out, payload)
      Enum.each(diff(current, :json.decode(payload)), &IO.puts/1)

      for id <- get_in(roles, ["intermediate", "keyids"]) || [],
          do: IO.puts("intermediate key #{id} (#{keys[id]["type"]})")

      IO.puts("payload sha256: #{sha256(payload)}")
      IO.puts("wrote #{out}")
      0
    else
      {:error, why} -> fail(why)
    end
  end

  defp cmd(["sign" | args]) do
    opts =
      parse(args,
        dir: :string,
        payload: :string,
        key: :string,
        envelope: :string,
        out: :string,
        confirm: :string,
        now: :string,
        genesis: :boolean,
        legacy: :boolean
      )

    now = now!(opts)
    out = required!(opts, :out)
    key_arg = required!(opts, :key)
    legacy? = opts[:legacy] == true

    with {:ok, current} <- base_root(required!(opts, :dir), now, opts[:genesis] == true),
         {:ok, payload} <- read_doc(required!(opts, :payload)),
         {:ok, next} <- next_payload(payload, current, now),
         :ok <- legacy_allowed(legacy?, current, next),
         :ok <- not_exists(out) do
      sha = sha256(payload)
      short = String.slice(sha, 0, 16)
      Enum.each(diff(current, next), &IO.puts/1)
      IO.puts("payload sha256: #{sha}")

      case opts[:confirm] do
        nil ->
          fail("read the diff above; to sign, run again with --confirm #{short}", 2)

        ^short ->
          sign_with(key_arg, payload, current, next, opts[:envelope], out, legacy?)

        other ->
          fail("--confirm #{other} does not match this payload (#{short})", 2)
      end
    else
      {:error, why} -> fail(why)
    end
  end

  defp cmd(["add-signature" | args]) do
    opts =
      parse(args,
        dir: :string,
        payload: :string,
        envelope: :string,
        signature: :string,
        out: :string,
        now: :string
      )

    now = now!(opts)
    out = required!(opts, :out)

    with {:ok, current} <- current_root(required!(opts, :dir), now),
         {:ok, payload} <- read_doc(required!(opts, :payload)),
         {:ok, next} <- next_payload(payload, current, now),
         {:ok, env} <- start_envelope(required!(opts, :envelope), payload),
         {:ok, sig} <- signature_arg(required!(opts, :signature)),
         {:ok, flavour} <- sig_flavour(sig, payload, current, next),
         :ok <- not_signed_as(env, sig["keyid"], flavour, payload, current, next),
         env = Map.update!(env, "signatures", &(&1 ++ [sig])),
         :ok <- within_caps(env),
         :ok <- not_exists(out) do
      File.write!(out, encode(env))
      IO.puts("added the #{flavour} signature of #{sig["keyid"]}")
      Enum.each(status(env, current, next), &IO.puts/1)
      IO.puts("wrote #{out}")
      0
    else
      {:error, why} -> fail(why)
    end
  end

  defp cmd(["sign-list" | args]) do
    opts =
      parse(args,
        dir: :string,
        keys: :string,
        version: :integer,
        previous: :string,
        first: :boolean,
        days: :integer,
        key: :string,
        out: :string,
        now: :string
      )

    now = now!(opts)
    out = required!(opts, :out)
    version = required!(opts, :version)
    days = opts[:days] || @list_max_days

    if required!(opts, :key) != "-",
      do: throw({:usage, "--key takes - only: pipe the intermediate key file on stdin"})

    first? = opts[:first] == true

    case {opts[:previous], first?} do
      {nil, false} ->
        throw(
          {:usage,
           "--previous LIST (the newest published list) is required; --first is for the very first list only"}
        )

      {p, true} when p != nil ->
        throw({:usage, "--previous and --first do not mix"})

      _ ->
        :ok
    end

    with {:ok, roots} <- committed_roots(required!(opts, :dir), now),
         newest = List.last(roots),
         floor = chain_floor(roots),
         :ok <- first_allowed(first?, floor),
         {:ok, listed} <- read_list_keys(required!(opts, :keys)),
         true <- days in 1..@list_max_days || {:error, "--days must be 1..#{@list_max_days}"},
         :ok <- not_exists(out),
         {:ok, key} <- read_key("-", [:ed25519, :p256]),
         {:ok, previous} <- read_previous(opts[:previous], roots, key),
         :ok <- list_version_ok(version, floor, previous),
         :ok <- list_rules(listed, key, roots, newest, previous),
         :ok <- list_signer(key, newest),
         expires = DateTime.add(now, days * 86_400),
         {:ok, payload} <- list_payload(version, now, expires, listed),
         {:ok, entry} <- sign_entry(:signing_keys, payload, key),
         env = %{"payload" => b64(payload), "signatures" => [entry]},
         {:ok, ^payload, _} <-
           verify_prefixed(env, prefix(:signing_keys), %{key.keyid => key_tuple(key)}, 1)
           |> or_error("the new signature does not verify; nothing written"),
         :ok <- list_threshold(env, key, newest),
         body = encode(env),
         true <-
           byte_size(body) <= @max_doc_bytes || {:error, "the list envelope exceeds 65,536 bytes"} do
      File.write!(out, body)
      IO.puts("signing key list version #{version}: issued #{iso(now)}, expires #{iso(expires)}")
      for k <- Enum.sort_by(listed, & &1.keyid), do: IO.puts("listed #{k.keyid} #{k.status}")
      IO.puts("signed by #{key.keyid} (#{key.type})")
      IO.puts("payload sha256: #{sha256(payload)}")
      IO.puts("wrote #{out}")
      0
    else
      {:error, why} -> fail(why)
    end
  end

  defp cmd(_), do: fail(@usage, 64)

  defp or_error({:error, _}, why), do: {:error, why}
  defp or_error(ok, _why), do: ok

  defp add_candidate(entries, nil), do: {:ok, entries}

  defp add_candidate(entries, path) do
    with {:ok, bytes} <- read_doc(path),
         {:ok, %{} = env} <- decode(bytes) do
      {:ok, entries ++ [{length(entries) + 1, bytes, env}]}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "#{path} is not JSON"}
    end
  end

  # `allow_expired`: an expired newest root is a warning, not a failure, so
  # the deploy gate can be lifted for an unrelated fix (the chain must still
  # verify); the scheduled check never passes it and keeps alerting.
  defp expiry_gate(final, now, warn, fail_below, allow_expired) do
    v = final["version"]

    case instant(final["expires"]) do
      {:ok, exp} ->
        days = DateTime.diff(exp, now, :day)

        cond do
          DateTime.compare(exp, now) != :gt and allow_expired ->
            IO.puts(
              "::warning::root v#{v} expired at #{final["expires"]}: clients compile from source until the next root is published"
            )

            0

          DateTime.compare(exp, now) != :gt ->
            fail("::error::root v#{v} expired at #{final["expires"]}")

          days < fail_below ->
            fail(
              "::error::root v#{v} expires in #{days} days (#{final["expires"]}); the gate is #{fail_below} days: sign the next root"
            )

          days < warn ->
            IO.puts(
              "::warning::root v#{v} expires in #{days} days (#{final["expires"]}): sign the next root"
            )

            0

          true ->
            IO.puts("root v#{v} expires in #{days} days")
            0
        end

      :error ->
        fail("::error::root v#{v} has no readable expiry")
    end
  end

  # Every committed root, after folding the whole chain (an expired newest
  # one is allowed: a late re-sign must still be possible).
  defp committed_roots(dir, now) do
    with {:ok, entries} <- load_dir(dir) do
      case fold_all(entries, now) do
        {:ok, _lines, roots} -> {:ok, roots}
        {:error, lines} -> {:error, "the committed chain does not verify: " <> List.last(lines)}
      end
    end
  end

  defp current_root(dir, now) do
    with {:ok, roots} <- committed_roots(dir, now), do: {:ok, List.last(roots)}
  end

  # The root a draft follows: the newest committed one, or for --genesis an
  # empty "version 0" with no roles, in a dir that must hold no root yet.
  defp base_root(dir, now, false), do: current_root(dir, now)

  defp base_root(dir, _now, true) do
    case load_dir(dir) do
      {:error, "no root in " <> _} -> {:ok, %{"version" => 0, "roles" => %{}, "keys" => %{}}}
      {:ok, _} -> {:error, "#{dir} already holds a root: --genesis starts a new chain only"}
      {:error, why} -> {:error, why}
    end
  end

  defp next_version(current, v) do
    if v == current["version"] + 1,
      do: :ok,
      else: {:error, "--version must be #{current["version"] + 1}: versions are contiguous"}
  end

  defp not_exists(path) do
    if match?({:ok, _}, File.lstat(path)),
      do: {:error, "#{path} exists; refusing to overwrite"},
      else: :ok
  end

  # A payload `sign` and `add-signature` accept: the next version, of a shape
  # the era allows, within the root rules.
  defp next_payload(payload, current, now) do
    with {:ok, %{} = next} <- decode(payload) |> or_why("the payload is not a JSON object"),
         :ok <- next_version(current, next["version"]),
         :ok <- payload_rules(next, current),
         :ok <- dates(next, now) do
      {:ok, next}
    else
      {:ok, _} -> {:error, "the payload is not a JSON object"}
      {:error, why} -> {:error, why}
    end
  end

  defp payload_rules(next, current) do
    cond do
      shape(next) == :unknown ->
        {:error,
         "the payload is not a root of either shape: it needs a batch or an intermediate role, not both"}

      shape(current) == :tiered and shape(next) == :legacy ->
        {:error, "a legacy root cannot follow the tiered v#{current["version"]}"}

      key_count(next) > @max_keys ->
        {:error, "the payload lists more than #{@max_keys} keys"}

      shape(next) == :legacy and
          (role_keys(next, "root") == :error or role_keys(next, "batch") == :error) ->
        {:error, "the payload is not a root with root and batch roles"}

      shape(next) == :tiered and
          (role_public_keys(next, "root") == :error or
             role_public_keys(next, "intermediate") == :error) ->
        {:error, "the payload is not a root with root and intermediate roles"}

      true ->
        with :ok <- payload_keys(next),
             :ok <- roles_well_formed(next),
             :ok <- min_well_formed(shape(next), next),
             do: not_lowered(next, current)
    end
  end

  # `draft`'s key rules, for a payload written by hand: every named key valid
  # (Ed25519 outside the intermediate role) and no key in two roles.
  defp payload_keys(next) do
    keys = if is_map(next["keys"]), do: next["keys"], else: %{}
    named = for {name, ids} <- role_lists(next), do: {name, Enum.uniq(ids)}

    bad =
      Enum.find_value(named, fn {name, ids} ->
        Enum.find_value(ids, &key_rule(name, &1, Map.get(keys, &1)))
      end)

    bad || disjoint(for {name, ids} <- named, do: {name, Enum.map(ids, &{&1, nil}), nil})
  end

  defp key_rule(name, id, entry) do
    case {checked(entry, id, name), entry} do
      {{:error, why}, _} ->
        {:error, why}

      {_, %{"type" => type}} when name != "intermediate" and type != "ed25519" ->
        {:error, "the #{name} key #{id} is not an Ed25519 key"}

      _ ->
        nil
    end
  end

  defp not_lowered(next, current) do
    if min_version(next) < min_version(current),
      do:
        {:error,
         "min_signing_keys_version #{min_version(next)} lowers v#{current["version"]}'s " <>
           "#{min_version(current)}: a later root never lowers it"},
      else: :ok
  end

  defp legacy_allowed(false, _current, _next), do: :ok

  defp legacy_allowed(true, current, next) do
    if shape(current) == :legacy and shape(next) == :tiered,
      do: :ok,
      else:
        {:error,
         "--legacy adds entries for pre-1.0 clients to the first tiered root after a legacy " <>
           "one only; v#{next["version"]} is not that root"}
  end

  # --- draft

  defp draft_mode!(opts) do
    legacy? = Enum.any?([:batch_key, :batch_threshold], &Keyword.has_key?(opts, &1))

    tiered? =
      Enum.any?(
        [
          :intermediate_key,
          :intermediate_pem,
          :intermediate_threshold,
          :min_signing_keys_version
        ],
        &Keyword.has_key?(opts, &1)
      )

    cond do
      legacy? and tiered? ->
        throw(
          {:usage,
           "--batch-key (a legacy root) does not mix with --intermediate-key, " <>
             "--intermediate-pem or --min-signing-keys-version (a tiered root)"}
        )

      tiered? ->
        :tiered

      true ->
        :legacy
    end
  end

  defp era_allows(current, :legacy) do
    if shape(current) == :tiered,
      do:
        {:error,
         "v#{current["version"]} is a tiered root: a legacy root cannot follow it (use --intermediate-key)"},
      else: :ok
  end

  defp era_allows(_current, :tiered), do: :ok

  defp min_field(_opts, :legacy, _current), do: {:ok, %{}}

  defp min_field(opts, :tiered, current) do
    m = required!(opts, :min_signing_keys_version)

    cond do
      m < 0 or m > @max_json_int ->
        {:error, "--min-signing-keys-version must be 0..#{@max_json_int}"}

      m < min_version(current) ->
        {:error,
         "--min-signing-keys-version #{m} lowers v#{current["version"]}'s " <>
           "min_signing_keys_version #{min_version(current)}: a later root never lowers it"}

      true ->
        {:ok, %{"min_signing_keys_version" => m}}
    end
  end

  defp roles(opts, mode) do
    signing =
      case mode do
        :legacy -> {"batch", :batch_key, :batch_threshold}
        :tiered -> {"intermediate", :intermediate_key, :intermediate_threshold}
      end

    with {:ok, root} <- role(opts, {"root", :root_key, :root_threshold}, true),
         {:ok, sign} <- role(opts, signing, true),
         {:ok, offline} <- role(opts, {"offline", :offline_key, :offline_threshold}, false),
         named = Enum.reject([root, sign, offline], &is_nil/1),
         :ok <- disjoint(named) do
      roles =
        for {name, ids_keys, t} <- named,
            into: %{},
            do: {name, %{"keyids" => Enum.map(ids_keys, &elem(&1, 0)), "threshold" => t}}

      keys = for {_, ids_keys, _} <- named, {id, entry} <- ids_keys, into: %{}, do: {id, entry}

      if map_size(keys) <= @max_keys,
        do: {:ok, roles, keys},
        else:
          {:error,
           "a root lists at most #{@max_keys} keys; this one would list #{map_size(keys)}"}
    end
  end

  defp role(opts, {name, key_switch, t_switch}, required?) do
    pems = if name == "intermediate", do: Keyword.get_values(opts, :intermediate_pem), else: []

    case {Keyword.get_values(opts, key_switch), pems} do
      {[], []} when required? ->
        {:error, "--#{name}-key is required, once per key"}

      {[], []} ->
        {:ok, nil}

      {pubs, pems} ->
        t = opts[t_switch] || throw({:usage, "--#{name}-threshold is required"})

        with {:ok, ids_keys} <- decode_publics(pubs, pems, name) do
          if t >= 1 and t <= length(ids_keys),
            do: {:ok, {name, ids_keys, t}},
            else: {:error, "the #{name} threshold #{t} is not 1..#{length(ids_keys)}"}
        end
    end
  end

  defp decode_publics(pubs, pems, name) do
    decoded =
      Enum.map(pubs, &public_entry(&1, name)) ++
        Enum.map(pems, fn path ->
          with {:ok, der} <- read_pem(path), do: public_entry(b64(der), name)
        end)

    Enum.reduce_while(decoded, {:ok, []}, fn
      {:ok, id, entry}, {:ok, acc} ->
        if List.keymember?(acc, id, 0),
          do: {:halt, {:error, "the #{name} role names #{id} twice"}},
          else: {:cont, {:ok, acc ++ [{id, entry}]}}

      {:error, why}, _ ->
        {:halt, {:error, why}}
    end)
  end

  # An Ed25519 key for any role; an intermediate key may also be a P-256
  # DER SubjectPublicKeyInfo. The key must be one the client accepts.
  defp public_entry(b, name) do
    case Base.url_decode64(b, padding: false) do
      {:ok, <<_::binary-size(32)>> = raw} ->
        checked(%{"type" => "ed25519", "public" => b64(raw)}, sha256(raw), name)

      {:ok, <<@p256_header::binary, _::binary-size(65)>> = der} when name == "intermediate" ->
        checked(%{"type" => "ecdsa-p256-sha256", "public" => b64(der)}, sha256(der), name)

      _ when name == "intermediate" ->
        {:error,
         "an intermediate key is not a base64url Ed25519 public key (32 bytes) or " <>
           "P-256 DER SubjectPublicKeyInfo (91 bytes)"}

      _ ->
        {:error, "a #{name} key is not a 32-byte base64url Ed25519 public key"}
    end
  end

  defp checked(entry, id, name) do
    case from_entry(entry, id) do
      {:ok, _} ->
        {:ok, id, entry}

      :error ->
        {:error, "the #{name} key #{id} is a weak or malformed point that no client accepts"}
    end
  end

  # Every role has keys of its own: a signing key never signs a root, an
  # offline key never signs a batch.
  defp disjoint(named) do
    named
    |> Enum.flat_map(fn {name, ids_keys, _} -> for {id, _} <- ids_keys, do: {id, name} end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.find(fn {_id, names} -> length(names) > 1 end)
    |> case do
      nil ->
        :ok

      {id, names} ->
        {:error, "key #{id} is named by more than one role (#{Enum.join(names, ", ")})"}
    end
  end

  # A P-256 public key PEM, as Cloud KMS getPublicKey writes it.
  defp read_pem(path) do
    with {:ok, %File.Stat{type: :regular, size: s}} when s <= @max_key_bytes <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         [{:SubjectPublicKeyInfo, <<@p256_header::binary, point::binary-size(65)>> = der, _}] <-
           pem_entries(bytes),
         {:ok, _} <- key_id({:p256, point}) do
      {:ok, der}
    else
      _ -> {:error, "#{path} is not a P-256 public key PEM"}
    end
  end

  defp pem_entries(bytes) do
    :public_key.pem_decode(bytes)
  rescue
    _ -> []
  end

  # --- sign

  defp sign_with(key_arg, payload, current, next, partial, out, legacy?) do
    with {:ok, key} <- read_key(key_arg),
         :ok <- signer_allowed(key, current, next),
         {:ok, env} <- start_envelope(partial, payload),
         :ok <- not_signed(env, key.keyid),
         {:ok, added} <- new_entries(next, payload, key, legacy?),
         env = Map.update!(env, "signatures", &(&1 ++ added)),
         :ok <- within_caps(env),
         :ok <- own_entries_verify(added, next, payload, key) do
      File.write!(out, encode(env))
      IO.puts("signed by #{key.keyid}" <> if(legacy?, do: " (prefixed and legacy)", else: ""))
      Enum.each(status(env, current, next), &IO.puts/1)
      IO.puts("wrote #{out}")
      0
    else
      {:error, why} -> fail(why)
    end
  end

  defp new_entries(next, payload, key, legacy?) do
    kinds =
      case shape(next) do
        :legacy -> [:legacy]
        :tiered -> [:root] ++ if(legacy?, do: [:legacy], else: [])
      end

    Enum.reduce_while(kinds, {:ok, []}, fn kind, {:ok, acc} ->
      case sign_entry(kind, payload, key) do
        {:ok, entry} -> {:cont, {:ok, acc ++ [entry]}}
        error -> {:halt, error}
      end
    end)
  end

  defp own_entries_verify(added, next, payload, key) do
    ok? =
      case {shape(next), added} do
        {:legacy, [legacy]} ->
          valid?(legacy, payload, %{key.keyid => key.public})

        {:tiered, [prefixed | legacy]} ->
          {:ok, raw} = Base.url_decode64(prefixed["sig"], padding: false)

          key_verify({:ed25519, key.public}, prefix(:root) <> payload, raw) and
            Enum.all?(legacy, &valid?(&1, payload, %{key.keyid => key.public}))
      end

    if ok?, do: :ok, else: {:error, "the new signature does not verify; nothing written"}
  end

  # What every client caps: 16 signature entries, 65,536 bytes.
  defp within_caps(env) do
    cond do
      length(env["signatures"]) > @max_signatures ->
        {:error,
         "the envelope would carry more than #{@max_signatures} signature entries: clients refuse it"}

      byte_size(encode(env)) > @max_doc_bytes ->
        {:error, "the envelope would exceed #{@max_doc_bytes} bytes: clients refuse it"}

      true ->
        :ok
    end
  end

  defp signer_allowed(key, current, next) do
    id = key.keyid
    public = key.public

    in_role? = fn root ->
      match?({:ok, {%{^id => ^public}, _}}, role_keys(root, "root")) or
        match?({:ok, {%{^id => {:ed25519, ^public}}, _}}, role_public_keys(root, "root"))
    end

    if in_role?.(current) or in_role?.(next),
      do: :ok,
      else:
        {:error,
         "key #{key.keyid} is in neither v#{current["version"]}'s nor v#{next["version"]}'s root role"}
  end

  defp start_envelope(nil, payload), do: {:ok, %{"payload" => b64(payload), "signatures" => []}}

  defp start_envelope(path, payload) do
    with {:ok, bytes} <- read_doc(path),
         {:ok, %{"payload" => p, "signatures" => sigs} = env} when is_list(sigs) <- decode(bytes),
         true <- proper_list?(sigs) do
      if p == b64(payload),
        do: {:ok, env},
        else: {:error, "#{path} is an envelope over other bytes than the payload"}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "#{path} is not an envelope"}
    end
  end

  defp not_signed(env, keyid) do
    if Enum.any?(env["signatures"], &(is_map(&1) and &1["keyid"] == keyid)),
      do: {:error, "#{keyid} already signed this envelope"},
      else: :ok
  end

  defp signature_arg(text) do
    case decode(String.trim(text)) do
      {:ok, %{"keyid" => id, "sig" => s}} when is_binary(id) and is_binary(s) ->
        {:ok, %{"keyid" => id, "sig" => s}}

      _ ->
        {:error, "--signature must be a JSON object {\"keyid\": ..., \"sig\": ...}"}
    end
  end

  # The flavours an entry may have on `next`, each with the keys it counts
  # under (the era rule).
  defp flavours(current, next) do
    legacy_keys = fn roots ->
      for root <- roots, {:ok, {k, _}} <- [role_keys(root, "root")], reduce: %{} do
        acc -> Map.merge(acc, k)
      end
    end

    public_keys = fn roots ->
      for root <- roots, {:ok, {k, _}} <- [role_public_keys(root, "root")], reduce: %{} do
        acc -> Map.merge(acc, k)
      end
    end

    case {shape(current), shape(next)} do
      {_, :legacy} ->
        [legacy: legacy_keys.([current, next])]

      {:legacy, :tiered} ->
        [prefixed: public_keys.([next]), legacy: legacy_keys.([current, next])]

      {:tiered, :tiered} ->
        [prefixed: public_keys.([current, next])]

      _ ->
        [prefixed: public_keys.([next])]
    end
  end

  defp flavour_of(sig, payload, flavours) do
    Enum.find_value(flavours, fn {flavour, keys} ->
      if entry_valid?(flavour, sig, payload, keys), do: flavour
    end)
  end

  defp entry_valid?(:legacy, sig, payload, keys), do: valid?(sig, payload, keys)

  defp entry_valid?(:prefixed, %{"keyid" => id, "sig" => s}, payload, keys)
       when is_binary(id) and is_binary(s) do
    with {:ok, k} <- Map.fetch(keys, id),
         {:ok, ^id} <- key_id(k),
         {:ok, raw} <- Base.url_decode64(s, padding: false) do
      key_verify(k, prefix(:root) <> payload, raw)
    else
      _ -> false
    end
  end

  defp entry_valid?(_flavour, _sig, _payload, _keys), do: false

  defp sig_flavour(sig, payload, current, next) do
    case flavour_of(sig, payload, flavours(current, next)) do
      nil ->
        {:error,
         "the signature does not verify over this payload under a key of either root role"}

      flavour ->
        {:ok, flavour}
    end
  end

  # One entry per keyid and flavour; an entry of that keyid that verifies in
  # no flavour counts as taken too.
  defp not_signed_as(env, keyid, flavour, payload, current, next) do
    fl = flavours(current, next)

    taken? =
      Enum.any?(env["signatures"], fn e ->
        is_map(e) and e["keyid"] == keyid and flavour_of(e, payload, fl) in [flavour, nil]
      end)

    if taken?, do: {:error, "#{keyid} already signed this envelope"}, else: :ok
  end

  # --- sign-list

  # Each entry of --keys: {"type", "public", "status"}, a key the client accepts.
  defp read_list_keys(path) do
    with {:ok, bytes} <- read_doc(path),
         {:ok, list} when is_list(list) <- decode(bytes) do
      list
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, []}, fn {e, i}, {:ok, acc} ->
        case list_key(e) do
          {:ok, k} ->
            {:cont, {:ok, acc ++ [k]}}

          :error ->
            {:halt,
             {:error,
              "--keys entry #{i} is not {\"type\", \"public\", \"status\"} with a key the client accepts"}}
        end
      end)
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "--keys must be a JSON array of {\"type\", \"public\", \"status\"}"}
    end
  end

  defp list_key(%{"type" => type, "public" => pub, "status" => status} = e)
       when map_size(e) == 3 and is_binary(pub) and is_binary(status) do
    entry = %{"type" => type, "public" => pub}

    with {:ok, bytes} <- Base.url_decode64(pub, padding: false),
         id = sha256(bytes),
         {:ok, _} <- from_entry(entry, id) do
      {:ok, %{keyid: id, entry: entry, status: status}}
    else
      _ -> :error
    end
  end

  defp list_key(_e), do: :error

  # The newest published list, for the rules between two lists. It must be
  # signed by an intermediate key of a committed root, or by this key.
  defp read_previous(nil, _roots, _key), do: {:ok, nil}

  defp read_previous(path, roots, key) do
    verifiers = Map.put(chain_intermediates(roots), key.keyid, key_tuple(key))

    with {:ok, bytes} <- read_doc(path),
         {:ok, %{} = env} <- decode(bytes),
         {:ok, payload, signers} <- verify_prefixed(env, prefix(:signing_keys), verifiers, 1),
         {:ok, %{"version" => v, "keys" => keys} = doc} when is_integer(v) and is_map(keys) <-
           decode(payload) do
      newest = Map.keys(chain_intermediates([List.last(roots)]))

      # An old (perhaps compromised) intermediate key must show.
      for id <- signers do
        whose =
          cond do
            id in newest -> "an intermediate key of the newest root"
            id == key.keyid -> "the signing key"
            true -> "NOT named by the newest root: an earlier root's intermediate key"
          end

        IO.puts("previous list version #{v} verified by #{id} (#{whose})")
      end

      {:ok, doc}
    else
      _ ->
        {:error,
         "--previous does not verify under an intermediate key of a committed root or under the signing key"}
    end
  end

  defp chain_intermediates(roots) do
    for root <- roots,
        shape(root) == :tiered,
        {:ok, {keys, _}} <- [own_keys(root, "intermediate")],
        reduce: %{} do
      acc -> Map.merge(acc, keys)
    end
  end

  # The highest floor any committed root names: a client keeps the maximum.
  defp chain_floor(roots), do: roots |> Enum.map(&min_version/1) |> Enum.max(fn -> 0 end)

  # As the job's allow_first_list: only before any list was published, and a
  # root with a floor above 0 says one was.
  defp first_allowed(false, _floor), do: :ok

  defp first_allowed(true, 0) do
    IO.puts(
      :stderr,
      "warning: --first: no previous list; the rules between two lists are not checked"
    )

    :ok
  end

  defp first_allowed(true, floor),
    do:
      {:error,
       "a committed root names min_signing_keys_version #{floor}: lists were published; " <>
         "give the newest with --previous instead of --first"}

  defp list_version_ok(version, floor, previous) do
    base = max(floor, (previous && previous["version"]) || 0)

    cond do
      version < 1 or version > @max_json_int ->
        {:error, "--version must be 1..#{@max_json_int}"}

      version < floor ->
        {:error,
         "--version #{version} is below the chain's min_signing_keys_version #{floor}: " <>
           "every client would refuse the list"}

      previous != nil and version <= previous["version"] ->
        {:error, "--version #{version} must be above the previous list's #{previous["version"]}"}

      # As the job: a typo must not pin every client.
      version > base + @max_version_step ->
        {:error,
         "--version #{version} is more than 10,000,000 above #{base} " <>
           "(the previous list's version or the chain's floor)"}

      true ->
        :ok
    end
  end

  # What the scheduled job refuses when it builds a list.
  defp list_rules(listed, key, roots, newest, previous) do
    ids = Enum.map(listed, & &1.keyid)
    inter = Map.keys(chain_intermediates(roots)) ++ [key.keyid]
    named = keyids(newest)
    old = (previous && previous["keys"]) || %{}

    checks = [
      fn -> length(listed) <= @max_keys || "more than 32 keys" end,
      fn -> first(ids -- Enum.uniq(ids), &"#{&1} is listed twice") end,
      fn ->
        first(
          Enum.filter(listed, &(&1.status not in @statuses)),
          &"#{&1.keyid}: status must be active or revoked"
        )
      end,
      fn ->
        first(
          Enum.filter(ids, &(&1 in inter)),
          &"#{&1} is an intermediate key; it cannot be a signing key"
        )
      end,
      fn ->
        first(
          Enum.filter(ids, &(&1 in named)),
          &"the root names #{&1}; it cannot be a signing key"
        )
      end,
      fn ->
        first(
          Enum.filter(listed, &(&1.status == "active" and status_of(old, &1.keyid) == "revoked")),
          &"a key the previous list marks revoked is active again: #{&1.keyid}"
        )
      end,
      fn ->
        first(
          Enum.sort(Map.keys(old) -- ids),
          &"a key the previous list has is missing from --keys: #{&1}"
        )
      end,
      fn -> Enum.any?(listed, &(&1.status == "active")) || "--keys has no active key" end
    ]

    Enum.reduce_while(checks, :ok, fn check, :ok ->
      case check.() do
        ok when ok in [true, :ok] -> {:cont, :ok}
        why -> {:halt, {:error, why}}
      end
    end)
  end

  defp first([], _why), do: :ok
  defp first([hit | _], why), do: why.(hit)

  defp status_of(keys, id) do
    case Map.get(keys, id) do
      %{"status" => s} -> s
      _ -> nil
    end
  end

  # The signing key must be an intermediate key: never one the newest root
  # names in another role. One it does not name at all (the break-glass key
  # before its root is served) signs, with a warning.
  defp list_signer(key, newest) do
    other =
      for {name, ids} <- role_lists(newest), name != "intermediate", key.keyid in ids, do: name

    intermediate? =
      case own_keys(newest, "intermediate") do
        {:ok, {keys, _}} -> Map.has_key?(keys, key.keyid)
        :error -> false
      end

    cond do
      other != [] ->
        {:error,
         "the signing key #{key.keyid} is named by the newest root's #{Enum.join(other, ", ")} role: " <>
           "only an intermediate key signs a signing key list"}

      not intermediate? ->
        IO.puts(
          :stderr,
          "warning: the newest committed root (v#{newest["version"]}) does not name #{key.keyid} " <>
            "as an intermediate key; clients verify this list only under a root that does"
        )

        :ok

      true ->
        :ok
    end
  end

  # A list the newest root's intermediate role would refuse is never written.
  # This script signs with one key; several holders would need a co-signing step.
  defp list_threshold(env, key, newest) do
    case own_keys(newest, "intermediate") do
      {:ok, {keys, t}} when is_map_key(keys, key.keyid) ->
        case verify_prefixed(env, prefix(:signing_keys), keys, t) do
          {:ok, _, _} ->
            :ok

          _ ->
            {:error,
             "the newest root's intermediate role needs #{t} signatures; this list carries 1 " <>
               "(#{t - 1} more needed): nothing written"}
        end

      _ ->
        :ok
    end
  end

  # The scheduled job's layout: keys sorted by keyid, fields in order.
  defp list_payload(version, issued, expires, listed) do
    entries =
      for k <- Enum.sort_by(listed, & &1.keyid) do
        {k.keyid,
         {:obj, [{"type", k.entry["type"]}, {"public", k.entry["public"]}, {"status", k.status}]}}
      end

    payload =
      {:obj,
       [
         {"version", version},
         {"issued", iso(issued)},
         {"expires", iso(expires)},
         {"keys", {:obj, entries}}
       ]}
      |> ordered()
      |> IO.iodata_to_binary()

    if byte_size(payload) <= @max_doc_bytes,
      do: {:ok, payload},
      else: {:error, "the list payload exceeds 65,536 bytes"}
  end

  defp ordered({:obj, pairs}),
    do: [
      "{",
      Enum.map_intersperse(pairs, ",", fn {k, v} -> [:json.encode(k), ":", ordered(v)] end),
      "}"
    ]

  defp ordered(v), do: :json.encode(v)

  # --- keys

  defp key_tuple(%{alg: :p256, public: <<@p256_header::binary, point::binary-size(65)>>}),
    do: {:p256, point}

  defp key_tuple(%{public: public}), do: {:ed25519, public}

  defp write_key!(path, public, private) do
    File.mkdir_p!(Path.dirname(path))
    File.touch!(path)
    File.chmod!(path, 0o600)

    File.write!(
      path,
      encode(%{"type" => "ed25519", "public" => b64(public), "private" => b64(private)})
    )
  end

  # The nearest directory that exists: `keygen` creates missing parents, so a
  # path under a new subdirectory of a work tree is inside it too.
  # :outside only when git answers that the dir is in no repository; a path
  # through a `.git` dir, a work tree, or git missing or failing is refused.
  defp inside_git?(path) do
    expanded = Path.expand(path)
    dir = expanded |> Path.dirname() |> existing_ancestor()

    cond do
      ".git" in Path.split(expanded) ->
        :inside

      true ->
        case System.cmd("git", ["-C", dir, "rev-parse", "--is-inside-work-tree"],
               stderr_to_stdout: true,
               env: [{"LC_ALL", "C"}]
             ) do
          {"true\n", 0} -> :inside
          {"false\n", 0} -> :inside
          {out, 128} -> if out =~ "not a git repository", do: :outside, else: :unknown
          _ -> :unknown
        end
    end
  rescue
    _ -> :unknown
  end

  defp existing_ancestor(dir) do
    parent = Path.dirname(dir)
    if File.dir?(dir) or parent == dir, do: dir, else: existing_ancestor(parent)
  end

  # Root keys are Ed25519; `sign-list` also takes a P-256 intermediate key.
  def read_key(arg), do: read_key(arg, [:ed25519])

  def read_key("-", types) do
    case IO.read(:stdio, :eof) do
      data when is_binary(data) and byte_size(data) <= @max_key_bytes -> parse_key(data, types)
      _ -> {:error, "no key on stdin, or more than #{@max_key_bytes} bytes"}
    end
  end

  def read_key(path, types) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: s}} when s <= @max_key_bytes ->
        path |> File.read!() |> parse_key(types)

      _ ->
        {:error, unreadable_key(path)}
    end
  end

  # Never the argument itself: it may be key material pasted where a path
  # belongs, which is then in argv and shell history already.
  def unreadable_key(arg) do
    hint =
      if String.starts_with?(String.trim_leading(arg), "{"),
        do:
          " The argument looks like key material: it is now in your shell history and " <>
            "process list; treat the key as exposed.",
        else: ""

    "cannot read the key file; give a path, or - for stdin (a regular file of at most " <>
      "#{@max_key_bytes} bytes)." <> hint
  end

  # The private half must give the public half: a mixed-up file fails here.
  # Nothing about the private half reaches an error.
  defp parse_key(data, types) do
    with {:ok, %{"type" => type, "public" => pub, "private" => priv}} <-
           decode(String.trim(data)),
         true <- is_binary(pub) and is_binary(priv),
         {:ok, alg} <- key_alg(type, types),
         {:ok, public} <- Base.url_decode64(pub, padding: false),
         {:ok, private} <- Base.url_decode64(priv, padding: false),
         true <- byte_size(private) == 32,
         tuple = key_tuple(%{alg: alg, public: public}),
         {:ok, id} <- key_id(tuple),
         true <- gives?(tuple, private) do
      {:ok, %{type: type, alg: alg, keyid: id, public: public, private: private}}
    else
      _ -> {:error, key_error(types)}
    end
  rescue
    _ -> {:error, key_error(types)}
  end

  defp key_alg("ed25519", types), do: if(:ed25519 in types, do: {:ok, :ed25519}, else: :error)
  defp key_alg("ecdsa-p256-sha256", types), do: if(:p256 in types, do: {:ok, :p256}, else: :error)
  defp key_alg(_type, _types), do: :error

  defp gives?({:ed25519, public}, private),
    do: match?({^public, _}, :crypto.generate_key(:eddsa, :ed25519, private))

  defp gives?({:p256, point}, private),
    do: match?({^point, _}, :crypto.generate_key(:ecdh, :secp256r1, private))

  defp key_error([:ed25519]), do: "not an Ed25519 key file"
  defp key_error(_types), do: "not an Ed25519 or P-256 key file"

  # --- options

  defp parse(args, switches) do
    case OptionParser.parse(args, strict: switches) do
      {opts, [], []} ->
        opts

      {_, rest, invalid} ->
        throw({:usage, unknown_arguments(Enum.map(invalid, &elem(&1, 0)), rest)})
    end
  end

  # Names a switch only when it looks like one, and counts positional
  # arguments: either may be key material typed in the wrong place.
  defp unknown_arguments(switches, rest) do
    named = for s <- switches, Regex.match?(~r/\A--[a-z][a-z0-9-]{0,30}\z/, s), do: s
    hidden = length(switches) - length(named)

    parts =
      named ++
        if(hidden > 0, do: ["#{hidden} switch(es) not shown"], else: []) ++
        if(rest != [], do: ["#{length(rest)} positional argument(s), not shown"], else: [])

    "unknown arguments: " <> Enum.join(parts, ", ")
  end

  defp required!(opts, key),
    do:
      opts[key] ||
        throw({:usage, "--#{key |> Atom.to_string() |> String.replace("_", "-")} is required"})

  defp now!(opts) do
    case opts[:now] do
      nil ->
        DateTime.utc_now() |> DateTime.truncate(:second)

      s ->
        case instant(s) do
          {:ok, dt} -> dt
          :error -> throw({:usage, "--now must be an ISO 8601 instant"})
        end
    end
  end

  defp fail(why, code \\ 1) do
    IO.puts(:stderr, if(String.starts_with?(why, "::"), do: why, else: "error: " <> why))
    code
  end
end

if System.get_env("PRECOMPILED_ROOT_LIB") != "1" do
  System.halt(PrecompiledRoot.main(System.argv()))
end
