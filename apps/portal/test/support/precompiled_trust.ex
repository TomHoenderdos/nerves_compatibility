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

  @doc """
  Serves a tiered root v1 from a fresh dir under `c.dir`: root keys `ra`, `rb`
  at threshold 2, intermediate key `i1`, expiring `c.now` + 300 days, and
  `opts[:min]` as its `min_signing_keys_version`. No list.
  """
  def tiered_root_only!(c, opts \\ []) do
    [ra, rb] = [key(), key()]
    i1 = p256_key()

    v =
      tiered_root_envelope(
        %{
          version: 1,
          expires: DateTime.add(c.now, 300, :day),
          root: [ra, rb],
          root_threshold: 2,
          intermediate: [i1],
          min: opts[:min]
        },
        [ra, rb]
      )

    write_roots!(Path.join(c.dir, "roots-#{System.unique_integer([:positive])}"), [v])
    %{ra: ra, rb: rb, i1: i1}
  end

  @doc """
  `tiered_root_only!/2`, then a signing key list of `list_keys`
  (`[{key, status}]`) signed by its intermediate key and stored. `opts`:
  `list_expires` (default `c.now` + 30 days), `list_version` (default a
  rising integer), `min` (the root's).
  """
  def tiered!(c, list_keys, opts \\ []) do
    %{i1: i1} = keys = tiered_root_only!(c, Keyword.take(opts, [:min]))
    list_exp = Keyword.get(opts, :list_expires, DateTime.add(c.now, 30, :day))
    # A rising version per call: a test that builds two chains stores two lists.
    version = Keyword.get(opts, :list_version, System.unique_integer([:positive, :monotonic]))

    store_list!(
      list_envelope(
        %{version: version, issued: DateTime.add(c.now, -60), expires: list_exp, keys: list_keys},
        [i1]
      )
    )

    keys
  end

  @doc """
  Serves a legacy root v1 (root key `ra`, batch key `b1`, expiring `c.now` +
  300 days), configures `b1` as the file key, and stores a signing key list
  version 1 naming `c.s1` active, signed by a fresh intermediate key `i1`
  (migration mode, with the KMS key the test configured).
  """
  def legacy_with_kms!(c) do
    [ra, b1] = [key(), key()]
    i1 = p256_key()
    n = System.unique_integer([:positive])

    root =
      root_envelope(
        %{version: 1, expires: DateTime.add(c.now, 300, :day), root: [ra], batch: [b1]},
        [ra]
      )

    write_roots!(Path.join(c.dir, "roots-legacy-#{n}"), [root])
    b1_path = Path.join(c.dir, "b1-#{n}.key")
    Keys.write!(b1_path, b1)
    key_paths!([b1_path])

    store_list!(
      list_envelope(
        %{
          version: 1,
          issued: DateTime.add(c.now, -60),
          expires: DateTime.add(c.now, 30, :day),
          keys: [{c.s1, "active"}]
        },
        [i1]
      )
    )

    %{ra: ra, b1: b1, i1: i1}
  end

  @doc """
  The tiered root that follows a legacy one, as JSON bytes: root role
  `c.ra` and a new key at threshold 2, both signing prefixed and unprefixed.
  `opts`: `intermediate` (default `[c.i1]`), `version` (2), `min` (1).
  """
  def dual_candidate!(c, opts \\ []) do
    r2 = key()

    tiered_root_envelope(
      %{
        version: Keyword.get(opts, :version, 2),
        issued: c.now,
        expires: DateTime.add(c.now, 365, :day),
        root: [c.ra, r2],
        root_threshold: 2,
        intermediate: Keyword.get(opts, :intermediate, [c.i1]),
        min: Keyword.get(opts, :min, 1)
      },
      [c.ra, r2],
      [c.ra, r2]
    )
  end

  @doc """
  An offline bundle under a tiered root in a fresh dir under `c.tmp_dir`:
  `root.json` (root key `ra`, intermediate key `i1`, offline key `o`),
  `keys/signing.json` (signing key `s1` active, signed by `i1`), `batch.json`
  signed by `s1` over the batch prefix, and one manifest `recon`. Returns
  the keys, `dir` and `trusted` (the root envelope bytes). `opts`:
  `offline` (the offline role's keys, default `[o]`), `min`, `list_version`
  (default 1), `list_issued`, `list_expires`, `list_keys` (`[{key,
  status}]`), `list_signers` (default `[i1]`), `batch_signers` (default
  `[s1]`), `batch_kind` (default `:batch`), `issued` (the batch's).
  """
  def tiered_bundle!(c, opts \\ []) do
    now = DateTime.utc_now()
    [ra, o] = [key(), key()]
    [i1, s1] = [p256_key(), p256_key()]
    k = %{ra: ra, o: o, i1: i1, s1: s1}

    trusted =
      tiered_root_envelope(
        %{
          version: 1,
          expires: DateTime.add(now, 365, :day),
          root: [ra],
          intermediate: [i1],
          offline: Keyword.get(opts, :offline, [o]),
          min: opts[:min]
        },
        [ra]
      )

    list =
      list_envelope(
        %{
          version: Keyword.get(opts, :list_version, 1),
          issued: Keyword.get(opts, :list_issued, DateTime.add(now, -60)),
          expires: Keyword.get(opts, :list_expires, DateTime.add(now, 30, :day)),
          keys: Keyword.get(opts, :list_keys, [{s1, "active"}])
        },
        Keyword.get(opts, :list_signers, [i1])
      )

    dir = Path.join(c.tmp_dir, "tiered-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "keys"))
    File.write!(Path.join(dir, "root.json"), trusted)
    File.write!(Path.join(dir, "keys/signing.json"), list)
    sha = write_manifest!(dir)

    batch =
      sign_kind(
        bundle_batch(sha, Keyword.get(opts, :issued, now)),
        Keyword.get(opts, :batch_signers, [s1]),
        Keyword.get(opts, :batch_kind, :batch)
      )

    File.write!(Path.join(dir, "batch.json"), JSON.encode!(batch))
    Map.merge(k, %{dir: dir, trusted: trusted, offline_key: o, sha: sha})
  end

  @doc """
  An offline bundle under a legacy root in a fresh dir under `c.tmp_dir`:
  root key `ra`, batch key `b1`, offline key `o`, `batch.json` signed by
  `b1` unprefixed, one manifest `recon`, no signing key list.
  """
  def legacy_bundle!(c) do
    now = DateTime.utc_now()
    [ra, b1, o] = [key(), key(), key()]

    trusted =
      root_envelope(
        %{
          version: 1,
          expires: DateTime.add(now, 365, :day),
          root: [ra],
          batch: [b1],
          offline: [o]
        },
        [ra]
      )

    dir = Path.join(c.tmp_dir, "legacy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "root.json"), trusted)
    sha = write_manifest!(dir)
    File.write!(Path.join(dir, "batch.json"), envelope(bundle_batch(sha, now), [b1]))
    %{dir: dir, trusted: trusted, ra: ra, b1: b1, o: o, offline_key: o, sha: sha}
  end

  defp write_manifest!(dir) do
    bytes = JSON.encode!(%{"format" => Portal.Precompiled.Manifests.format(), "versions" => %{}})
    File.mkdir_p!(Path.join(dir, "manifests"))
    File.write!(Path.join(dir, "manifests/recon.json"), bytes)
    Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  end

  defp bundle_batch(sha, issued) do
    JSON.encode!(%{
      "version" => 1,
      "sequence" => 1,
      "issued" => DateTime.to_iso8601(issued),
      "expires" => DateTime.to_iso8601(DateTime.add(issued, 24, :hour)),
      "manifests" => %{"recon" => sha}
    })
  end

  @doc "Stores a batch row: `sequence`, `issued_at` (expires 24 h later), an empty payload."
  def insert_batch!(opts) do
    issued = Keyword.fetch!(opts, :issued_at)

    Portal.Precompiled.Batch
    |> Ash.Changeset.for_create(:create, %{
      sequence: Keyword.fetch!(opts, :sequence),
      issued_at: issued,
      expires_at: DateTime.add(issued, 24, :hour),
      payload: "{}",
      signatures: [],
      manifest_count: 0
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

  @doc "Points the portal's next-root directory (read by the beta stream only) at `dir`."
  def roots_next_dir!(dir), do: merge_env!(Portal.Precompiled.Roots, next_dir: dir)

  @doc """
  A legacy root v1 served officially (`legacy_with_kms!/1`) and a tiered
  root v2 in a fresh next-root dir. Returns the keys plus `next`, the v2 bytes.
  """
  def beta_chain!(c) do
    keys = legacy_with_kms!(c)
    next = dual_candidate!(Map.merge(c, keys), version: 2)
    next_dir = Path.join(c.dir, "roots-next-#{System.unique_integer([:positive])}")
    File.mkdir_p!(next_dir)
    File.write!(Path.join(next_dir, "2.json"), next)
    roots_next_dir!(next_dir)
    Map.put(keys, :next, next)
  end

  @doc "Points the portal's served roots at `dir` for this test."
  def roots_dir!(dir), do: merge_env!(Portal.Precompiled.Roots, dir: dir)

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
