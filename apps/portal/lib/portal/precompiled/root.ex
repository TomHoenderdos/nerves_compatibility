defmodule Portal.Precompiled.Root do
  @moduledoc """
  Reading root documents: shape, role lookup, self-verification and the
  client's chain rule. The portal never writes a root: the committed chain
  (`Portal.Precompiled.Roots`) comes from the offline ceremony
  (`ops/precompiled-root.exs`), whose keys never touch a portal host.

  A root has one of two shapes (`shape/1`): legacy (a `batch` role and no
  `intermediate` role) or tiered (an `intermediate` role and no `batch`
  role). The signature rule follows the era of the chain, never "try both":

    * a legacy root counts unprefixed Ed25519 entries only
      (`Envelope.verify_legacy/3`);
    * a tiered root counts entries over the payload after `Envelope.prefix(:root)`
      only (`Envelope.verify/4`), by keys of either type;
    * the first tiered root after a legacy one must in addition carry
      unprefixed entries to its own root role's threshold and to the previous
      root's, so clients that know only the legacy rule can adopt it;
    * a legacy root after a tiered one never follows.

  Either shape lists at most 32 keys, and its envelope is at most 65,536
  bytes.
  """
  alias Portal.Precompiled.{Envelope, Keys, PublicKey}

  @max_keys 32
  @max_bytes 65_536

  @type shape :: :legacy | :tiered | :unknown
  @type keys :: %{String.t() => PublicKey.t()}

  @doc "`:legacy`, `:tiered`, or `:unknown` for a root with both, neither or no roles."
  @spec shape(term()) :: shape()
  def shape(%{"roles" => roles}) when is_map(roles) do
    case {Map.has_key?(roles, "batch"), Map.has_key?(roles, "intermediate")} do
      {true, false} -> :legacy
      {false, true} -> :tiered
      _ -> :unknown
    end
  end

  def shape(_root), do: :unknown

  @doc """
  The Ed25519 keys and threshold a decoded root names for `role`, each
  public key as its 32 raw bytes: the legacy rule's view of a role. `:error`
  when the role is absent or malformed. Keys the role names but the root
  does not list are left out, so they never count. A role whose keyids are
  not all strings is no role, as the client has it.
  """
  @spec role_keys(term(), String.t()) ::
          {:ok, {%{String.t() => binary()}, pos_integer()}} | :error
  def role_keys(root, role) do
    with {:ok, ids, t} <- role_entry(root, role), do: {:ok, {resolve(root, ids), t}}
  end

  # As the legacy client: a key counts only when its type is ed25519, its
  # public key is 32 bytes and its keyid is the lowercase hex sha256 of them.
  defp resolve(root, ids) do
    keys = if is_map(root["keys"]), do: root["keys"], else: %{}

    for id <- ids,
        %{"type" => "ed25519", "public" => pub} <- [Map.get(keys, id)],
        is_binary(pub),
        {:ok, raw} <- [Base.url_decode64(pub, padding: false)],
        byte_size(raw) == 32,
        Keys.keyid(raw) == id,
        into: %{},
        do: {id, raw}
  end

  @doc """
  The keys of either type and the threshold a decoded root names for
  `role` (`Portal.Precompiled.PublicKey`); otherwise as `role_keys/2`.
  """
  @spec role_public_keys(term(), String.t()) :: {:ok, {keys(), pos_integer()}} | :error
  def role_public_keys(root, role) do
    with {:ok, ids, t} <- role_entry(root, role),
         do: {:ok, {PublicKey.resolve(root["keys"], ids), t}}
  end

  @doc """
  The intermediate role's keys and threshold, without any key another role
  also names: such a key never signs a signing key list.
  """
  @spec intermediate_keys(term()) :: {:ok, {keys(), pos_integer()}} | :error
  def intermediate_keys(root), do: own_keys(root, "intermediate")

  @doc """
  `role_public_keys/2` without any key another role also names, as the
  client reads every role but `root`.
  """
  @spec own_keys(term(), String.t()) :: {:ok, {keys(), pos_integer()}} | :error
  def own_keys(root, role) do
    with {:ok, {keys, t}} <- role_public_keys(root, role) do
      others = for {name, ids} <- role_lists(root), name != role, id <- ids, do: id
      {:ok, {Map.drop(keys, others), t}}
    end
  end

  @doc "Every keyid any role names, once per role that names it."
  @spec keyids(term()) :: [String.t()]
  def keyids(root), do: for({_name, ids} <- role_lists(root), id <- ids, do: id)

  @doc "The root's `min_signing_keys_version`; 0 when absent or not a non-negative integer."
  @spec min_signing_keys_version(term()) :: non_neg_integer()
  def min_signing_keys_version(%{"min_signing_keys_version" => n}) when is_integer(n) and n >= 0,
    do: n

  def min_signing_keys_version(_root), do: 0

  @doc """
  A root envelope (a map, or its JSON bytes) that verifies under its own
  `root` role by the rule of its shape: `{:ok, root, payload_bytes}`. The
  role's keys are read from the unverified payload; the signature check then
  decides. A root of neither shape, one listing more than 32 keys, a
  tiered root whose `min_signing_keys_version` is present and not a
  non-negative integer, or an envelope over 65,536 bytes (a map: its JSON
  encoding) never verifies.
  """
  @spec verify_self(map() | binary()) :: {:ok, map(), binary()} | :error
  def verify_self(env) when is_binary(env) and byte_size(env) <= @max_bytes do
    case JSON.decode(env) do
      {:ok, map} when is_map(map) -> checked_self(map)
      _ -> :error
    end
  end

  def verify_self(env) when is_map(env) do
    if encoded_size(env) <= @max_bytes, do: checked_self(env), else: :error
  end

  def verify_self(_), do: :error

  defp checked_self(%{"payload" => p} = env) when is_binary(p) do
    with {:ok, bytes} <- Base.url_decode64(p, padding: false),
         {:ok, %{} = root} <- JSON.decode(bytes),
         true <- key_count(root) <= @max_keys,
         true <- min_ok?(shape(root), root),
         true <- signed_by(shape(root), env, root, bytes) do
      {:ok, root, bytes}
    else
      _ -> :error
    end
  end

  defp checked_self(_env), do: :error

  # As the client: a malformed floor refuses the tiered root rather than reading as 0.
  defp min_ok?(:tiered, %{"min_signing_keys_version" => n}), do: is_integer(n) and n >= 0
  defp min_ok?(_shape, _root), do: true

  defp key_count(%{"keys" => keys}) when is_map(keys), do: map_size(keys)
  defp key_count(_root), do: 0

  # Unencodable terms never come from JSON; they count as too long.
  defp encoded_size(env) do
    byte_size(JSON.encode!(env))
  rescue
    _ -> @max_bytes + 1
  end

  @doc """
  Whether the root envelope `env` may follow `current`, by the era rule (see
  the moduledoc): it verifies under its own root role, it is signed to
  `current`'s root role's threshold by the rule of the step, and its version
  is higher. Expiry is not part of the chain (see `PRECOMPILED_API.md`,
  "Offline bundles").
  """
  @spec follows(map() | binary(), map()) :: {:ok, map(), binary()} | :error
  def follows(env, %{"version" => cv} = current) when is_integer(cv) do
    with {:ok, %{"version" => v} = root, bytes} when is_integer(v) and v > cv <- verify_self(env),
         true <- step(shape(current), shape(root), env, current, root, bytes) do
      {:ok, root, bytes}
    else
      _ -> :error
    end
  end

  def follows(_, _), do: :error

  defp signed_by(:legacy, env, root, bytes), do: legacy_signed?(env, root, bytes)
  defp signed_by(:tiered, env, root, bytes), do: prefixed_signed?(env, root, bytes)
  defp signed_by(:unknown, _env, _root, _bytes), do: false

  # `next` has already verified under its own root role by the rule of its shape.
  defp step(:legacy, :legacy, env, current, _next, bytes), do: legacy_signed?(env, current, bytes)

  # The one dual step: pre-1.0 clients adopt the first tiered root on its unprefixed entries.
  defp step(:legacy, :tiered, env, current, next, bytes),
    do: legacy_signed?(env, current, bytes) and legacy_signed?(env, next, bytes)

  defp step(:tiered, :tiered, env, current, _next, bytes),
    do: prefixed_signed?(env, current, bytes)

  defp step(_current_shape, _next_shape, _env, _current, _next, _bytes), do: false

  defp legacy_signed?(env, root, bytes) do
    with {:ok, {keys, t}} <- role_keys(root, "root"),
         {:ok, ^bytes} <- Envelope.verify_legacy(env, keys, t) do
      true
    else
      _ -> false
    end
  end

  defp prefixed_signed?(env, root, bytes) do
    with {:ok, {keys, t}} <- role_public_keys(root, "root"),
         {:ok, ^bytes, _signers} <- Envelope.verify(env, Envelope.prefix(:root), keys, t) do
      true
    else
      _ -> false
    end
  end

  defp role_entry(%{"roles" => roles}, role) when is_map(roles) do
    case Map.get(roles, role) do
      %{"keyids" => ids, "threshold" => t} when is_integer(t) and t > 0 ->
        if PublicKey.proper_list?(ids) and Enum.all?(ids, &is_binary/1),
          do: {:ok, ids, t},
          else: :error

      _ ->
        :error
    end
  end

  defp role_entry(_root, _role), do: :error

  # Each role's string keyids; a role without a proper keyid list names nothing.
  defp role_lists(%{"roles" => roles}) when is_map(roles) do
    for {name, %{"keyids" => ids}} <- roles,
        PublicKey.proper_list?(ids),
        do: {name, Enum.filter(ids, &is_binary/1)}
  end

  defp role_lists(_root), do: []
end
