defmodule Portal.PrecompiledTrust do
  @moduledoc """
  Test trust material: Ed25519 and P-256 keys, root envelopes of the legacy
  and the tiered shape, and the config that
  points the portal at them. The only code in the umbrella that writes a
  root, and test-only: the portal never builds one (`Portal.Precompiled.Root`);
  real roots come from the offline ceremony (`ops/precompiled-root.exs`).
  """
  import ExUnit.Callbacks, only: [on_exit: 1]
  alias Portal.Precompiled.{Envelope, Keys, PublicKey}

  @doc "A new Ed25519 key, `%{keyid, public, private}`."
  def key, do: Keys.generate()

  @doc "A new P-256 key: `%{type, keyid, public (91-byte DER), point, private}`."
  def p256_key do
    {point, private} = :crypto.generate_key(:ecdh, :secp256r1)
    der = Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200") <> point

    %{
      type: "ecdsa-p256-sha256",
      keyid: PublicKey.keyid(der),
      public: der,
      point: point,
      private: private
    }
  end

  @doc "A key's entry in a document's `keys` map, for either key type."
  def entry(%{type: "ecdsa-p256-sha256", public: der}),
    do: %{"type" => "ecdsa-p256-sha256", "public" => Base.url_encode64(der, padding: false)}

  def entry(%{public: pub}),
    do: %{"type" => "ed25519", "public" => Base.url_encode64(pub, padding: false)}

  @doc "A document's `keys` map for `keys`."
  def entries(keys), do: Map.new(keys, &{&1.keyid, entry(&1)})

  @doc "An envelope map: each key signs `prefix(kind) <> payload` (`kind` :none: no prefix)."
  def sign_kind(payload, keys, kind) do
    prefix = if kind == :none, do: "", else: Envelope.prefix(kind)

    Envelope.wrap(
      payload,
      for k <- keys do
        sig =
          case k do
            %{type: "ecdsa-p256-sha256", private: p} ->
              :crypto.sign(:ecdsa, :sha256, prefix <> payload, [p, :secp256r1])

            %{private: p} ->
              :crypto.sign(:eddsa, :none, prefix <> payload, [p, :ed25519])
          end

        %{"keyid" => k.keyid, "sig" => Base.url_encode64(sig, padding: false)}
      end
    )
  end

  @roles [
    {"root", :root, :root_threshold},
    {"batch", :batch, :batch_threshold},
    {"offline", :offline, :offline_threshold}
  ]

  @doc """
  Root payload bytes. `spec`: `version`, `expires` (a DateTime), `root` and
  `batch` (lists of keys), optional `offline` (keys), `issued` (a DateTime,
  default one minute ago; `false` for none, as root v1 has), and
  `root_threshold`, `batch_threshold`, `offline_threshold` (default 1).
  """
  def root_payload(spec) do
    roles =
      for {name, field, t} <- @roles, keys = Map.get(spec, field), keys != nil, into: %{} do
        {name, %{"keyids" => Enum.map(keys, & &1.keyid), "threshold" => Map.get(spec, t, 1)}}
      end

    keys =
      for {_, field, _} <- @roles, k <- Map.get(spec, field) || [], into: %{} do
        {k.keyid, %{"type" => "ed25519", "public" => Base.url_encode64(k.public, padding: false)}}
      end

    %{
      "version" => spec.version,
      "expires" => DateTime.to_iso8601(spec.expires),
      "keys" => keys,
      "roles" => roles
    }
    |> put_issued(Map.get(spec, :issued, DateTime.add(DateTime.utc_now(), -60, :second)))
    |> JSON.encode!()
  end

  defp put_issued(doc, false), do: doc
  defp put_issued(doc, %DateTime{} = at), do: Map.put(doc, "issued", DateTime.to_iso8601(at))

  @doc "The JSON bytes of an envelope over `payload`, one signature per key in `signers`."
  def envelope(payload, signers),
    do:
      payload
      |> Envelope.sign_legacy(Enum.map(signers, &{&1.keyid, &1.private}))
      |> JSON.encode!()

  @doc "`root_payload(spec)` signed by `signers`, as JSON bytes."
  def root_envelope(spec, signers), do: envelope(root_payload(spec), signers)

  @tiered_roles [
    {"root", :root, :root_threshold},
    {"intermediate", :intermediate, :intermediate_threshold},
    {"offline", :offline, :offline_threshold}
  ]

  @doc """
  Tiered root payload bytes: roles `root`, `intermediate` and optional
  `offline`, no `batch`. `spec`: `version`, `expires` (a DateTime), `root`
  and `intermediate` (keys of either type), optional `offline`, `issued` (as
  `root_payload/1`), `root_threshold`, `intermediate_threshold`,
  `offline_threshold` (default 1) and `min` (`min_signing_keys_version`,
  left out when absent).
  """
  def tiered_root_payload(spec) do
    roles =
      for {name, field, t} <- @tiered_roles,
          keys = Map.get(spec, field),
          keys != nil,
          into: %{} do
        {name, %{"keyids" => Enum.map(keys, & &1.keyid), "threshold" => Map.get(spec, t, 1)}}
      end

    keys =
      for {_, field, _} <- @tiered_roles,
          k <- Map.get(spec, field) || [],
          into: %{},
          do: {k.keyid, entry(k)}

    %{
      "version" => spec.version,
      "expires" => DateTime.to_iso8601(spec.expires),
      "keys" => keys,
      "roles" => roles
    }
    |> put_issued(Map.get(spec, :issued, DateTime.add(DateTime.utc_now(), -60, :second)))
    |> put_min(Map.get(spec, :min))
    |> JSON.encode!()
  end

  defp put_min(doc, nil), do: doc
  defp put_min(doc, n), do: Map.put(doc, "min_signing_keys_version", n)

  @doc """
  `tiered_root_payload(spec)` as envelope JSON bytes: a prefixed root
  signature by each of `signers`, then an unprefixed (legacy) one by each of
  `legacy_signers`.
  """
  def tiered_root_envelope(spec, signers, legacy_signers \\ []) do
    payload = tiered_root_payload(spec)
    %{"signatures" => prefixed} = env = sign_kind(payload, signers, :root)
    %{"signatures" => legacy} = sign_kind(payload, legacy_signers, :none)
    JSON.encode!(%{env | "signatures" => prefixed ++ legacy})
  end

  @doc """
  Signing key list payload bytes. `spec`: `version`, `issued` and `expires`
  (DateTimes), `keys` (`[{key, status}]`; status `nil` leaves it out) and
  optional `extra` (a map merged into the payload last).
  """
  def list_payload(spec) do
    keys =
      for {k, status} <- spec.keys, into: %{} do
        entry = entry(k)
        {k.keyid, if(status == nil, do: entry, else: Map.put(entry, "status", status))}
      end

    %{
      "version" => spec.version,
      "issued" => DateTime.to_iso8601(spec.issued),
      "expires" => DateTime.to_iso8601(spec.expires),
      "keys" => keys
    }
    |> Map.merge(Map.get(spec, :extra, %{}))
    |> JSON.encode!()
  end

  @doc "`list_payload(spec)` as envelope JSON bytes, each of `signers` signing over the list prefix."
  def list_envelope(spec, signers),
    do: spec |> list_payload() |> sign_kind(signers, :signing_keys) |> JSON.encode!()

  @doc "Inserts the list `body` as a stored row with no check but parsing, for tests."
  def store_list!(body) do
    {:ok, list} = Portal.Precompiled.SigningKeys.parse(body)

    Portal.Precompiled.SigningKeyList
    |> Ash.Changeset.for_create(:create, %{
      version: list.version,
      issued_at: list.issued,
      expires_at: list.expires,
      body: body,
      payload: list.payload
    })
    |> Ash.create!(domain: Portal.Precompiled)
  end

  @doc "Writes `envelopes` as `dir/1.json`, `dir/2.json`, ... and points the portal at `dir`."
  def write_roots!(dir, envelopes) do
    File.mkdir_p!(dir)

    envelopes
    |> Enum.with_index(1)
    |> Enum.each(fn {bytes, n} -> File.write!(Path.join(dir, "#{n}.json"), bytes) end)

    roots_dir!(dir)
  end

  @doc "Points the portal's served roots at `dir` for this test."
  def roots_dir!(dir), do: put_env!(Portal.Precompiled.Roots, dir: dir)

  @doc """
  A fresh batch key at `dir/signing.key`, configured as the only signing
  key, and `dir/roots/1.json`: a root naming that key in its root and batch
  roles, self-signed, with `issued` (so a 1.0 client accepts it too),
  expiring `opts[:expires]` (default a year from now). The portal serves
  that root.
  """
  def signing_key!(dir, opts \\ []) do
    key = key()
    path = Path.join(dir, "signing.key")
    Keys.write!(path, key)
    expires = Keyword.get(opts, :expires, DateTime.add(DateTime.utc_now(), 365, :day))
    root = root_envelope(%{version: 1, expires: expires, root: [key], batch: [key]}, [key])
    roots = Path.join(dir, "roots")
    write_roots!(roots, [root])
    key_paths!([path])
    %{key: key, key_path: path, roots_dir: roots, root: root}
  end

  @doc "Configures `paths` as the batch signing keys for this test (`[]`: none)."
  def key_paths!(paths), do: put_env!(:precompiled_signing, key_paths: paths)

  @doc "The one-key root v1 shape the old `Root.payload/3` wrote: `keyid` in root and batch, threshold 1."
  def payload(keyid, public, %DateTime{} = expires) do
    payload(%{
      version: 1,
      expires: expires,
      keys: [{keyid, public}],
      roles: %{"root" => {[keyid], 1}, "batch" => {[keyid], 1}}
    })
  end

  @doc "The old `Root.payload/1`: any key set and roles, `{ids, threshold}` per role; no `issued`."
  def payload(%{version: v, expires: %DateTime{} = exp, keys: keys, roles: roles})
      when is_integer(v) and v > 0 do
    JSON.encode!(%{
      "version" => v,
      "expires" => DateTime.to_iso8601(exp),
      "keys" =>
        Map.new(keys, fn {id, pub} ->
          {id, %{"type" => "ed25519", "public" => Base.url_encode64(pub, padding: false)}}
        end),
      "roles" =>
        Map.new(roles, fn {name, {ids, t}} -> {name, %{"keyids" => ids, "threshold" => t}} end)
    })
  end

  @doc "As `put_env!/2`, with `opts` merged into the keyword list `key` holds now."
  def merge_env!(key, opts) do
    current = Application.get_env(:portal, key, [])
    put_env!(key, Keyword.merge(current, opts))
  end

  @doc false
  def put_env!(key, value) do
    old = Application.fetch_env(:portal, key)

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:portal, key, v)
        :error -> Application.delete_env(:portal, key)
      end
    end)

    Application.put_env(:portal, key, value)
  end
end
