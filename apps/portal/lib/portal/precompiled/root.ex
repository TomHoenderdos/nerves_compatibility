defmodule Portal.Precompiled.Root do
  @moduledoc """
  Reading root documents: role lookup, self-verification and the client's
  chain rule. The portal never writes a root: the committed chain
  (`Portal.Precompiled.Roots`) comes from the offline ceremony
  (`ops/precompiled-root.exs`), whose keys never touch a portal host.
  """
  alias Portal.Precompiled.{Envelope, Keys}

  @type role :: {[String.t()], pos_integer()}

  @doc """
  The keys and threshold a decoded root names for `role`, with each public
  key decoded. `:error` when the role is absent or malformed. Keys the role
  names but the root does not list are left out, so they never count. A role
  whose keyids are not all strings is no role, as the client has it.
  """
  @spec role_keys(map(), String.t()) :: {:ok, {%{String.t() => binary()}, pos_integer()}} | :error
  def role_keys(root, role) do
    with %{"roles" => %{^role => %{"keyids" => ids, "threshold" => t}}}
         when is_list(ids) and is_integer(t) and t > 0 <- root,
         true <- Enum.all?(ids, &is_binary/1) do
      {:ok, {resolve(root, ids), t}}
    else
      _ -> :error
    end
  end

  # As the client: a key counts only when its type is ed25519, its public key
  # is 32 bytes and its keyid is the lowercase hex sha256 of those bytes.
  defp resolve(root, ids) do
    for id <- ids,
        is_binary(id),
        %{"type" => "ed25519", "public" => pub} <- [get_in(root, ["keys", id])],
        is_binary(pub),
        {:ok, raw} <- [Base.url_decode64(pub, padding: false)],
        byte_size(raw) == 32,
        Keys.keyid(raw) == id,
        into: %{},
        do: {id, raw}
  end

  @doc """
  A root envelope (a map, or its JSON bytes) that verifies under its own
  `root` role: `{:ok, root, payload_bytes}`. The role's keys are read from
  the unverified payload; the signature check then decides.
  """
  @spec verify_self(map() | binary()) :: {:ok, map(), binary()} | :error
  def verify_self(env) when is_binary(env) do
    case JSON.decode(env) do
      {:ok, map} when is_map(map) -> verify_self(map)
      _ -> :error
    end
  end

  def verify_self(%{"payload" => p} = env) when is_binary(p) do
    with {:ok, bytes} <- Base.url_decode64(p, padding: false),
         {:ok, %{} = root} <- JSON.decode(bytes),
         {:ok, {keys, t}} <- role_keys(root, "root"),
         {:ok, ^bytes} <- Envelope.verify_legacy(env, keys, t) do
      {:ok, root, bytes}
    else
      _ -> :error
    end
  end

  def verify_self(_), do: :error

  @doc """
  Whether the root envelope `env` may follow `current`, by the client's chain
  rule: it verifies under its own root role and under `current`'s, and its
  version is higher. Expiry is not part of the chain (see `PRECOMPILED_API.md`,
  "Offline bundles").
  """
  @spec follows(map() | binary(), map()) :: {:ok, map(), binary()} | :error
  def follows(env, %{"version" => cv} = current) when is_integer(cv) do
    with {:ok, %{"version" => v} = root, bytes} when is_integer(v) and v > cv <- verify_self(env),
         {:ok, {keys, t}} <- role_keys(current, "root"),
         {:ok, ^bytes} <- Envelope.verify_legacy(env, keys, t) do
      {:ok, root, bytes}
    else
      _ -> :error
    end
  end

  def follows(_, _), do: :error
end
