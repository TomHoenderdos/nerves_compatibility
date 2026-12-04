# The precompiled root ceremony. Dependency-free; run with `elixir` on
# OTP 27 or later (:json, :crypto):
#
#   elixir ops/precompiled-root.exs keygen --out PATH
#   elixir ops/precompiled-root.exs selftest --key PATH|- [--expect-keyid HEX]
#   elixir ops/precompiled-root.exs verify --dir ROOTS [--candidate ENVELOPE]
#       [--warn-days W] [--fail-days F] [--allow-expired]
#   elixir ops/precompiled-root.exs draft --dir ROOTS --version N
#       --root-key=B64 ... --root-threshold T --batch-key=B64 ... --batch-threshold T
#       [--offline-key=B64 ... --offline-threshold T] [--days D] --out PAYLOAD
#   elixir ops/precompiled-root.exs sign --dir ROOTS --payload PAYLOAD --key PATH|-
#       [--envelope PARTIAL] --out ENVELOPE [--confirm SHA16]
#   elixir ops/precompiled-root.exs draft --genesis --dir EMPTY_DIR --version 1 ... --out PAYLOAD
#   elixir ops/precompiled-root.exs sign --genesis --dir EMPTY_DIR --payload PAYLOAD --key PATH|- \
#       --out EMPTY_DIR/1.json [--confirm SHA16]
#
# --genesis makes version 1 of a new chain, for local development
# (PRECOMPILED_ROOTS_DIR) or for a deployment of your own (commit the chain
# to apps/portal/priv/precompiled/roots). Never for a chain that exists.
#   elixir ops/precompiled-root.exs add-signature --dir ROOTS --payload PAYLOAD
#       --envelope PARTIAL --signature JSON --out ENVELOPE
#
# ROOTS is the committed chain, apps/portal/priv/precompiled/roots. It never
# opens a network connection and refuses to run with :ssl, :inets or :httpc
# loaded. It prints public keys, keyids, digests and diffs. A private key is
# read only from the file, or stdin (`-`), that --key names, and is never
# printed. Key files have the portal's format (Portal.Precompiled.Keys):
# {"type": "ed25519", "public": b64url, "private": b64url}. Give a base64url
# key in the `--switch=VALUE` form: one may start with `-`.
#
# Exit codes: 0 ok, 1 refused, 2 sign needs --confirm, 3 network apps loaded,
# 64 usage.

defmodule PrecompiledRoot do
  @policy_days 365
  @cap_seconds 400 * 86_400
  @skew_seconds 300
  @max_key_bytes 4096
  @max_doc_bytes 65_536
  @name ~r/\A([1-9][0-9]{0,5})\.json\z/

  @usage "usage: elixir ops/precompiled-root.exs keygen|selftest|verify|draft|sign|add-signature ... (see the head of this file)"

  # Conventions shared with Portal.Precompiled.{Keys, Envelope, Root},
  # copied so this script needs nothing; the portal's test of this script
  # checks that they agree.

  def keyid(public) when byte_size(public) == 32,
    do: Base.encode16(:crypto.hash(:sha256, public), case: :lower)

  def b64(bin), do: Base.url_encode64(bin, padding: false)

  def sha256(bin), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower)

  def signature(payload, %{keyid: id, private: private}),
    do: %{"keyid" => id, "sig" => b64(:crypto.sign(:eddsa, :none, payload, [private, :ed25519]))}

  def envelope(payload, signers),
    do: %{"payload" => b64(payload), "signatures" => Enum.map(signers, &signature(payload, &1))}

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
    with {:ok, pub} <- Map.fetch(keys, id),
         {:ok, raw} <- Base.url_decode64(sig, padding: false),
         true <- byte_size(pub) == 32 and byte_size(raw) == 64 do
      :crypto.verify(:eddsa, :none, payload, raw, [pub, :ed25519])
    else
      _ -> false
    end
  end

  defp valid?(_, _, _), do: false

  # As the client: a key counts only when its type is ed25519 and its keyid is
  # the sha256 of its 32 bytes.
  # As the client: a role whose keyids are not all strings is no role.
  def role_keys(root, role) do
    with %{"roles" => %{^role => %{"keyids" => ids, "threshold" => t}}}
         when is_list(ids) and is_integer(t) and t > 0 <- root,
         true <- Enum.all?(ids, &is_binary/1) do
      {:ok, {resolve(root, ids), t}}
    else
      _ -> :error
    end
  end

  defp resolve(root, ids) do
    for id <- ids,
        is_binary(id),
        %{"type" => "ed25519", "public" => pub} <- [get_in(root, ["keys", id])],
        is_binary(pub),
        {:ok, raw} <- [Base.url_decode64(pub, padding: false)],
        byte_size(raw) == 32,
        keyid(raw) == id,
        into: %{},
        do: {id, raw}
  end

  def decode(bin) when is_binary(bin) do
    {:ok, :json.decode(bin)}
  rescue
    _ -> :error
  end

  def encode(term), do: IO.iodata_to_binary(:json.encode(term))

  def payload_of(%{"payload" => p}), do: Base.url_decode64!(p, padding: false)

  def self_verify(%{"payload" => p} = env) when is_binary(p) do
    with {:ok, bytes} <- Base.url_decode64(p, padding: false),
         {:ok, %{} = root} <- decode(bytes),
         {:ok, {keys, t}} <- role_keys(root, "root"),
         {:ok, ^bytes} <- verify(env, keys, t) do
      {:ok, root, bytes}
    else
      _ -> :error
    end
  end

  def self_verify(_), do: :error

  # The next root on the wire: the next version, signed to its own root
  # role's threshold and to `current`'s.
  def follows(env, %{"version" => cv} = current) when is_integer(cv) do
    with {:ok, %{"version" => v} = root, bytes} when v == cv + 1 <- self_verify(env),
         {:ok, {keys, t}} <- role_keys(current, "root"),
         {:ok, ^bytes} <- verify(env, keys, t) do
      {:ok, root, bytes}
    else
      _ -> :error
    end
  end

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
    entries
    |> Enum.reduce_while({[], nil}, fn {v, _bytes, env}, {lines, prev} ->
      case step(v, env, prev, now) do
        {:ok, root, line} -> {:cont, {lines ++ [line], root}}
        {:error, why} -> {:halt, {:error, lines ++ ["v#{v} FAIL: #{why}"]}}
      end
    end)
    |> case do
      {:error, lines} -> {:error, lines}
      {lines, final} -> {:ok, lines, final}
    end
  end

  defp step(v, env, prev, now) do
    with {:self, {:ok, root, _}} <- {:self, self_verify(env)},
         {:version, ^v} <- {:version, root["version"]},
         {:chain, {:ok, _, _}} <-
           {:chain, if(prev, do: follows(env, prev), else: {:ok, root, nil})},
         {:dates, :ok} <- {:dates, dates(root, now)},
         {:roles, :ok} <- {:roles, roles_well_formed(root)} do
      {:ok, root, "v#{v} ok: " <> describe(root, env)}
    else
      {:roles, {:error, why}} -> {:error, why}
      {:self, _} -> {:error, "does not verify under its own root role"}
      {:version, other} -> {:error, "its payload says version #{inspect(other)}"}
      {:chain, _} -> {:error, "is not signed to v#{v - 1}'s root role threshold"}
      {:dates, {:error, why}} -> {:error, why}
    end
  end

  # The batch role is needed and the offline role optional; a role that is
  # present but malformed is refused, as a client would ignore it.
  defp roles_well_formed(root) do
    roles = if is_map(root["roles"]), do: root["roles"], else: %{}

    Enum.find_value(["batch", "offline"], :ok, fn role ->
      if (role == "batch" or Map.has_key?(roles, role)) and role_keys(root, role) == :error,
        do: {:error, "its #{role} role is malformed or missing"}
    end)
  end

  defp describe(root, env) do
    roles =
      for role <- ["root", "batch", "offline"], r = get_in(root, ["roles", role]), r != nil do
        "#{role} #{inspect(r["keyids"])} t=#{r["threshold"]}"
      end

    signers = env["signatures"] |> List.wrap() |> Enum.map(& &1["keyid"])
    "#{Enum.join(roles, "; ")}; expires #{root["expires"]}; signed by #{inspect(signers)}"
  end

  # Lines naming what changes from `current` to `next`.
  def diff(current, next) do
    [
      "root v#{current["version"]} -> v#{next["version"]}",
      "  issued:  #{next["issued"]}",
      "  expires: #{current["expires"]} -> #{next["expires"]}"
    ] ++ Enum.flat_map(["root", "batch", "offline"], &role_diff(&1, current, next))
  end

  defp role_diff(role, current, next) do
    old = get_in(current, ["roles", role])
    new = get_in(next, ["roles", role])

    if old == nil and new == nil do
      ["  #{role} role: none"]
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

  # How far `env` is from following `current` and from verifying as `next`.
  def status(env, current, next) do
    payload = payload_of(env)

    for {label, root} <- [
          {"v#{current["version"]}'s root role (the chain)", current},
          {"v#{next["version"]}'s root role (its own)", next}
        ],
        {:ok, {keys, t}} <- [role_keys(root, "root")] do
      n =
        env["signatures"]
        |> Enum.filter(&valid?(&1, payload, keys))
        |> Enum.map(& &1["keyid"])
        |> Enum.uniq()
        |> length()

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
          fail("::error::the root chain does not verify")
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
        offline_key: :keep,
        offline_threshold: :integer,
        days: :integer,
        out: :string,
        now: :string,
        genesis: :boolean
      )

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
         {:ok, roles, keys} <- roles(opts),
         :ok <- not_exists(out) do
      payload =
        encode(%{
          "version" => current["version"] + 1,
          "issued" => iso(now),
          "expires" => iso(DateTime.add(now, days * 86_400)),
          "keys" => keys,
          "roles" => roles
        })

      File.write!(out, payload)
      Enum.each(diff(current, :json.decode(payload)), &IO.puts/1)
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
        genesis: :boolean
      )

    now = now!(opts)
    out = required!(opts, :out)
    key_arg = required!(opts, :key)

    with {:ok, current} <- base_root(required!(opts, :dir), now, opts[:genesis] == true),
         {:ok, payload} <- read_doc(required!(opts, :payload)),
         {:ok, next} <- next_payload(payload, current, now),
         :ok <- not_exists(out) do
      sha = sha256(payload)
      short = String.slice(sha, 0, 16)
      Enum.each(diff(current, next), &IO.puts/1)
      IO.puts("payload sha256: #{sha}")

      case opts[:confirm] do
        nil ->
          fail("read the diff above; to sign, run again with --confirm #{short}", 2)

        ^short ->
          sign_with(key_arg, payload, current, next, opts[:envelope], out)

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
         :ok <- not_signed(env, sig["keyid"]),
         :ok <- sig_valid(sig, payload, current, next),
         :ok <- not_exists(out) do
      env = Map.update!(env, "signatures", &(&1 ++ [sig]))
      File.write!(out, encode(env))
      IO.puts("added the signature of #{sig["keyid"]}")
      Enum.each(status(env, current, next), &IO.puts/1)
      IO.puts("wrote #{out}")
      0
    else
      {:error, why} -> fail(why)
    end
  end

  defp cmd(_), do: fail(@usage, 64)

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

  # The newest committed root, after folding the whole chain (an expired
  # one is allowed: a late re-sign must still be possible).
  defp current_root(dir, now) do
    with {:ok, entries} <- load_dir(dir) do
      case fold(entries, now) do
        {:ok, _lines, final} -> {:ok, final}
        {:error, lines} -> {:error, "the committed chain does not verify: " <> List.last(lines)}
      end
    end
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

  defp next_payload(payload, current, now) do
    with {:ok, %{} = next} <- decode(payload),
         :ok <- next_version(current, next["version"]),
         {:ok, _} <- role_keys(next, "root"),
         {:ok, _} <- role_keys(next, "batch"),
         :ok <- dates(next, now) do
      {:ok, next}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "the payload is not a root with root and batch roles"}
    end
  end

  defp roles(opts) do
    with {:ok, root} <- role(opts, :root_key, :root_threshold, "root", true),
         {:ok, batch} <- role(opts, :batch_key, :batch_threshold, "batch", true),
         {:ok, offline} <- role(opts, :offline_key, :offline_threshold, "offline", false),
         named = Enum.reject([root, batch, offline], &is_nil/1),
         :ok <- disjoint(named) do
      roles =
        for {name, ids_keys, t} <- named,
            into: %{},
            do: {name, %{"keyids" => Enum.map(ids_keys, &elem(&1, 0)), "threshold" => t}}

      keys =
        for {_, ids_keys, _} <- named,
            {id, pub} <- ids_keys,
            into: %{},
            do: {id, %{"type" => "ed25519", "public" => b64(pub)}}

      {:ok, roles, keys}
    end
  end

  defp role(opts, key_switch, t_switch, name, required?) do
    case Keyword.get_values(opts, key_switch) do
      [] when required? ->
        {:error, "--#{name}-key is required, once per key"}

      [] ->
        {:ok, nil}

      pubs ->
        t = opts[t_switch] || throw({:usage, "--#{name}-threshold is required"})

        with {:ok, ids_keys} <- decode_publics(pubs, name) do
          if t >= 1 and t <= length(ids_keys),
            do: {:ok, {name, ids_keys, t}},
            else: {:error, "the #{name} threshold #{t} is not 1..#{length(ids_keys)}"}
        end
    end
  end

  defp decode_publics(pubs, name) do
    Enum.reduce_while(pubs, {:ok, []}, fn b, {:ok, acc} ->
      case Base.url_decode64(b, padding: false) do
        {:ok, raw} when byte_size(raw) == 32 ->
          id = keyid(raw)

          if List.keymember?(acc, id, 0),
            do: {:halt, {:error, "the #{name} role names #{id} twice"}},
            else: {:cont, {:ok, acc ++ [{id, raw}]}}

        _ ->
          {:halt, {:error, "a #{name} key is not a 32-byte base64url Ed25519 public key"}}
      end
    end)
  end

  # Every role has keys of its own: a batch key never signs a root, an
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

  defp sign_with(key_arg, payload, current, next, partial, out) do
    with {:ok, key} <- read_key(key_arg),
         :ok <- signer_allowed(key, current, next),
         {:ok, env} <- start_envelope(partial, payload),
         :ok <- not_signed(env, key.keyid) do
      env = Map.update!(env, "signatures", &(&1 ++ [signature(payload, key)]))
      {:ok, ^payload} = verify(env, %{key.keyid => key.public}, 1)
      File.write!(out, encode(env))
      IO.puts("signed by #{key.keyid}")
      Enum.each(status(env, current, next), &IO.puts/1)
      IO.puts("wrote #{out}")
      0
    else
      {:error, why} -> fail(why)
    end
  end

  defp signer_allowed(key, current, next) do
    id = key.keyid

    in_role? = fn root ->
      case role_keys(root, "root") do
        {:ok, {%{^id => pub}, _}} -> pub == key.public
        _ -> false
      end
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
         {:ok, %{"payload" => p, "signatures" => sigs} = env} when is_list(sigs) <- decode(bytes) do
      if p == b64(payload),
        do: {:ok, env},
        else: {:error, "#{path} is an envelope over other bytes than the payload"}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, "#{path} is not an envelope"}
    end
  end

  defp not_signed(env, keyid) do
    if Enum.any?(env["signatures"], &(&1["keyid"] == keyid)),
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

  defp sig_valid(sig, payload, current, next) do
    keys =
      for root <- [current, next], {:ok, {k, _}} <- [role_keys(root, "root")], reduce: %{} do
        acc -> Map.merge(acc, k)
      end

    if valid?(sig, payload, keys),
      do: :ok,
      else:
        {:error,
         "the signature does not verify over this payload under a key of either root role"}
  end

  # --- keys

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

  def read_key("-") do
    case IO.read(:stdio, :eof) do
      data when is_binary(data) and byte_size(data) <= @max_key_bytes -> parse_key(data)
      _ -> {:error, "no key on stdin, or more than #{@max_key_bytes} bytes"}
    end
  end

  def read_key(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: s}} when s <= @max_key_bytes ->
        path |> File.read!() |> parse_key()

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
  defp parse_key(data) do
    with {:ok, %{"type" => "ed25519", "public" => pub, "private" => priv}} <-
           decode(String.trim(data)),
         {:ok, public} <- Base.url_decode64(pub, padding: false),
         {:ok, private} <- Base.url_decode64(priv, padding: false),
         true <- byte_size(public) == 32 and byte_size(private) == 32,
         {^public, _} <- :crypto.generate_key(:eddsa, :ed25519, private) do
      {:ok, %{keyid: keyid(public), public: public, private: private}}
    else
      _ -> {:error, "not an Ed25519 key file"}
    end
  end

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
