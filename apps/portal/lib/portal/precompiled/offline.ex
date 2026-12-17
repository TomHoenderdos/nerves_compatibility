defmodule Portal.Precompiled.Offline do
  @moduledoc """
  The offline document of a bundle (`PRECOMPILED_API.md`, "Offline bundles"):
  the manifest hashes of the manifests a bundle holds, re-signed by the
  root's `offline` role, with no expiry, so a device that never reconnects
  can keep installing from it. Signed on the offline key holder's machine,
  never on a portal host.

  `check_bundle/2` is the signer's check and never trusts the bundle on its
  own: trust comes from the root the operator names. Under a legacy root
  the batch must verify, unprefixed, under its `batch` role; under a tiered
  root the bundle's `keys/signing.json` must verify under the root's
  intermediate role (at least its `min_signing_keys_version`), and the batch
  over `Envelope.prefix(:batch)` by a key that list makes usable. The batch
  must carry no `manifests_v2` (a portal
  before the single manifest format signed such a batch), and every
  manifest the bundle holds must hash to the batch's entry and be a document
  of the format the portal writes (`Portal.Precompiled.Manifests.format/0`,
  2 until client 1.0 is published); only those manifests are signed. The bundle's
  `root.json` must be that same root, byte for byte in its payload, and is
  never used to verify.
  """
  alias Portal.Precompiled.{Envelope, Manifests, Root, SigningKeys}

  # A Hex package name; anything else in a batch is never turned into a path.
  @package ~r/\A[a-z][a-z0-9_]*\z/
  @sha ~r/\A[0-9a-f]{64}\z/

  @spec payload(map(), pos_integer(), DateTime.t()) :: binary()
  def payload(batch, sequence, %DateTime{} = issued)
      when is_integer(sequence) and sequence > 0 do
    JSON.encode!(%{
      "version" => 1,
      "kind" => "offline",
      "sequence" => sequence,
      "issued" => DateTime.to_iso8601(issued),
      "manifests" => Map.get(batch, "manifests") || %{}
    })
  end

  @doc """
  Checks the bundle in `dir` against `trusted`, the bytes of a root envelope
  the operator trusts (the current production `root.json`). All trust comes
  from `trusted`: the batch must verify under its `batch` role (legacy) or
  through the bundle's signing key list (tiered), and the
  returned root, which the signer's key must be in the `offline` role of, is
  `trusted` itself. The bundle's `root.json` must be `trusted` (the same
  payload bytes); a newer one that follows it means `trusted` is stale.
  Returns the batch payload narrowed to the manifests the bundle holds, and
  the list it verified under (`nil` under a legacy root).
  Expiry plays no part: neither the root's, the list's nor the batch's.
  """
  @spec check_bundle(Path.t(), binary()) ::
          {:ok, %{batch: map(), root: map(), signing_keys: SigningKeys.t() | nil}}
          | {:error, String.t()}
  def check_bundle(dir, trusted) when is_binary(trusted) do
    with {:ok, root, trusted_bytes} <- trusted_root(trusted),
         :ok <- bundle_root(dir, root, trusted_bytes),
         {:ok, batch, list} <- verified_batch(dir, root),
         {:ok, scoped} <- scope(dir, batch) do
      {:ok, %{batch: scoped, root: root, signing_keys: list}}
    end
  end

  @doc """
  Verifies an `offline.json` envelope under `root`'s `offline` role and
  returns its payload: unprefixed under a legacy root; under a tiered root
  over the payload after `Envelope.prefix(:offline)`, by keys no other role
  names. No clock is read: the document has no expiry, and the root's expiry
  does not bound it.
  """
  @spec verify(map() | binary(), map()) :: {:ok, map()} | {:error, String.t()}
  def verify(env, root) do
    with {:role, {:ok, {keys, t}}} <- {:role, offline_keys(root)},
         {:sig, {:ok, bytes}} <- {:sig, verify_offline(Root.shape(root), env, keys, t)},
         {:ok, %{"kind" => "offline"} = doc} <- JSON.decode(bytes) do
      {:ok, doc}
    else
      {:role, _} -> {:error, "the root has no offline role"}
      {:sig, _} -> {:error, "offline.json does not verify under the root's offline role"}
      _ -> {:error, "offline.json is not an offline document"}
    end
  end

  defp offline_keys(root) do
    case Root.shape(root) do
      :legacy -> Root.role_keys(root, "offline")
      :tiered -> Root.own_keys(root, "offline")
      :unknown -> :error
    end
  end

  defp verify_offline(:legacy, env, keys, t), do: Envelope.verify_legacy(env, keys, t)

  defp verify_offline(:tiered, env, keys, t) do
    with {:ok, bytes, _signers} <- Envelope.verify(env, Envelope.prefix(:offline), keys, t),
         do: {:ok, bytes}
  end

  defp trusted_root(bytes) do
    case Root.verify_self(bytes) do
      {:ok, root, payload} -> {:ok, root, payload}
      :error -> {:error, "the trusted root does not verify under itself"}
    end
  end

  defp bundle_root(dir, trusted, trusted_bytes) do
    case read_json(dir, ["root.json"]) do
      {:ok, env} -> chain(env, trusted, trusted_bytes)
      :error -> {:error, "bundle root.json is missing or not an envelope"}
    end
  end

  # The bundle must carry the trusted root itself: the same payload bytes.
  # A newer root that follows it means the operator's root is stale, and is
  # refused rather than trusted (devices still adopt newer roots on their
  # side). A root that does not follow, or another root of the same
  # version, is refused as a forgery.
  defp chain(env, trusted, trusted_bytes) do
    case Root.verify_self(env) do
      {:ok, _, ^trusted_bytes} -> :ok
      {:ok, root, _} -> mismatch(env, root, trusted)
      :error -> {:error, "bundle root.json does not chain from the trusted root"}
    end
  end

  defp mismatch(env, %{"version" => v}, %{"version" => tv} = trusted)
       when is_integer(v) and is_integer(tv) do
    cond do
      v < tv ->
        {:error, "bundle root.json version #{v} is older than the trusted root (#{tv})"}

      v == tv ->
        {:error, "bundle root.json does not match the trusted root"}

      Root.follows(env, trusted) != :error ->
        {:error,
         "bundle root.json is version #{v}, newer than the trusted root (#{tv}): " <>
           "pass the current root.json as --root"}

      true ->
        {:error, "bundle root.json does not chain from the trusted root"}
    end
  end

  defp mismatch(_env, _root, _trusted),
    do: {:error, "bundle root.json does not chain from the trusted root"}

  # The era rule of the trusted root, never both: a legacy root's batch role
  # signs unprefixed; under a tiered root the bundle's list names the keys.
  defp verified_batch(dir, root) do
    case Root.shape(root) do
      :legacy -> with {:ok, batch} <- legacy_batch(dir, root), do: {:ok, batch, nil}
      :tiered -> tiered_batch(dir, root)
      :unknown -> {:error, "the trusted root has neither a batch nor an intermediate role"}
    end
  end

  defp legacy_batch(dir, root) do
    with {:ok, env} <- read_json(dir, ["batch.json"]),
         {:ok, {keys, t}} <- Root.role_keys(root, "batch"),
         {:ok, bytes} <- Envelope.verify_legacy(env, keys, t) do
      decoded_batch(bytes)
    else
      _ -> batch_refused()
    end
  end

  defp tiered_batch(dir, root) do
    with {:ok, list} <- bundle_list(dir, root),
         {:ok, env} <- read_json(dir, ["batch.json"]) |> or_refused(),
         keys = SigningKeys.usable_keys(list, root),
         {:ok, bytes, _signers} <-
           Envelope.verify(env, Envelope.prefix(:batch), keys, 1) |> or_refused(),
         {:ok, batch} <- decoded_batch(bytes) do
      {:ok, batch, list}
    end
  end

  # Dates are the caller's to judge (the signer's clock); the floor needs none.
  defp bundle_list(dir, root) do
    with {:read, {:ok, body}} <- {:read, read(dir, ["keys", "signing.json"])},
         {:verify, {:ok, list}} <- {:verify, SigningKeys.verify(body, root)} do
      at_floor(list, Root.min_signing_keys_version(root))
    else
      {:read, _} ->
        {:error, "bundle keys/signing.json is missing"}

      {:verify, _} ->
        {:error,
         "bundle keys/signing.json does not verify under the trusted root's intermediate role"}
    end
  end

  defp at_floor(%{version: v} = list, min) when v >= min, do: {:ok, list}

  defp at_floor(%{version: v}, min),
    do:
      {:error,
       "bundle keys/signing.json version #{v} is below the trusted root's " <>
         "min_signing_keys_version #{min}"}

  defp decoded_batch(bytes) do
    case JSON.decode(bytes) do
      {:ok, %{} = batch} -> current_batch(batch)
      _ -> batch_refused()
    end
  end

  defp or_refused({:ok, _} = ok), do: ok
  defp or_refused({:ok, _, _} = ok), do: ok
  defp or_refused(_), do: batch_refused()

  defp batch_refused, do: {:error, "batch.json does not verify under the trusted root"}

  # A batch an older release signed carries `manifests_v2`, and its
  # `manifests` names documents of a retired shape: the client refuses both
  # such a batch and an offline document made from it, as it would this one.
  defp current_batch(%{"manifests_v2" => _}),
    do: {:error, "batch.json is from a portal before the single manifest format"}

  defp current_batch(batch), do: {:ok, batch}

  # Keeps the entries whose manifest the bundle holds (`manifests/<pkg>.json`)
  # and whose bytes hash to the entry. A bundle need not hold every manifest
  # the batch names, only those its install needs; a held one that does not
  # match refuses the bundle.
  defp scope(dir, batch) do
    case held(dir, entries(batch)) do
      {:ok, kept} when kept == %{} -> {:error, "the bundle holds none of the batch's manifests"}
      {:ok, kept} -> {:ok, Map.put(batch, "manifests", kept)}
      error -> error
    end
  end

  defp entries(batch) do
    case Map.get(batch, "manifests") do
      %{} = map -> Enum.filter(map, &plain_entry?/1)
      _ -> []
    end
  end

  defp plain_entry?({name, sha}),
    do: is_binary(name) and is_binary(sha) and name =~ @package and sha =~ @sha

  defp held(dir, entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {name, sha}, {:ok, acc} ->
      case read(dir, ["manifests", name <> ".json"]) do
        {:ok, bytes} -> keep(acc, name, sha, bytes)
        {:error, _} -> {:cont, {:ok, acc}}
      end
    end)
  end

  # A held manifest must be the batch's bytes, and a document of the one
  # format clients read: a signed offline document never expires, so one
  # that names anything else would be dead on every device.
  defp keep(acc, name, sha, bytes) do
    cond do
      sha256(bytes) != sha ->
        {:halt, {:error, "manifest #{name} does not match the batch"}}

      not current_format?(bytes) ->
        {:halt, {:error, "manifest #{name} is not a manifest of format #{Manifests.format()}"}}

      true ->
        {:cont, {:ok, Map.put(acc, name, sha)}}
    end
  end

  defp current_format?(bytes) do
    format = Manifests.format()
    match?({:ok, %{"format" => ^format, "versions" => %{}}}, JSON.decode(bytes))
  end

  defp read_json(dir, parts) do
    with {:ok, body} <- read(dir, parts),
         {:ok, %{} = map} <- JSON.decode(body) do
      {:ok, map}
    else
      _ -> :error
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  # The bundle dir is the operator's command-line argument, and the names
  # joined to it are fixed or a package name checked against @package.
  defp read(dir, parts), do: File.read(Path.join([dir | parts]))

  defp sha256(b), do: Base.encode16(:crypto.hash(:sha256, b), case: :lower)
end
