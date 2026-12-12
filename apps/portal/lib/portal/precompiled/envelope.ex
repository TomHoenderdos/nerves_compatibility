defmodule Portal.Precompiled.Envelope do
  @moduledoc """
  Signed document envelope: `{"payload": base64url(bytes), "signatures":
  [{"keyid", "sig"}]}`. Nothing is canonicalised; the client decodes the
  payload only after verifying it.

  `verify/4` checks the prefixed form: each signature is over
  `prefix(kind) <> payload` (one of the four prefixes, nothing else), by an
  Ed25519 or ECDSA P-256 key (`Portal.Precompiled.PublicKey`) counted only
  under its own keyid, with at most `max_signatures/0` entries.
  `sign_legacy/2` and `verify_legacy/3` are the unprefixed Ed25519 form root
  versions 1 and 2 and pre-1.0 clients use.
  """

  alias Portal.Precompiled.PublicKey

  @prefixes %{
    root: "precompiled-root\n",
    signing_keys: "precompiled-signing-keys\n",
    batch: "precompiled-batch\n",
    offline: "precompiled-offline\n"
  }
  @prefix_values Map.values(@prefixes)
  @max_signatures 16

  @type kind :: :root | :signing_keys | :batch | :offline

  @doc "The domain-separation prefix every signature of `kind` covers."
  @spec prefix(kind()) :: binary()
  def prefix(kind), do: Map.fetch!(@prefixes, kind)

  @doc "Envelopes with more signature entries than this verify nothing."
  @spec max_signatures() :: pos_integer()
  def max_signatures, do: @max_signatures

  @spec wrap(binary(), [map()]) :: map()
  def wrap(payload, signatures) when is_binary(payload) and is_list(signatures),
    do: %{"payload" => Base.url_encode64(payload, padding: false), "signatures" => signatures}

  @doc """
  The payload and the sorted distinct keyids whose signature over
  `prefix <> payload` verifies under `keys`, when at least `threshold` do.
  Total: anything malformed is an error, never a raise.
  """
  @spec verify(term(), term(), term(), term()) ::
          {:ok, binary(), [String.t()]}
          | {:error, :bad_envelope | :too_many_signatures | :below_threshold}
  def verify(env, prefix, keys, threshold) when is_binary(env) do
    case JSON.decode(env) do
      {:ok, map} when is_map(map) -> verify(map, prefix, keys, threshold)
      _ -> {:error, :bad_envelope}
    end
  end

  def verify(%{"payload" => p, "signatures" => sigs}, prefix, keys, threshold)
      when is_binary(p) and is_list(sigs) and prefix in @prefix_values and is_map(keys) and
             is_integer(threshold) and threshold > 0 do
    with {:ok, count} <- count_entries(sigs),
         true <- count <= @max_signatures || {:error, :too_many_signatures},
         {:ok, payload} <- decode_payload(p) do
      signers = signers(sigs, prefix <> payload, keys)

      if length(signers) >= threshold,
        do: {:ok, payload, Enum.sort(signers)},
        else: {:error, :below_threshold}
    end
  end

  def verify(_env, _prefix, _keys, _threshold), do: {:error, :bad_envelope}

  defp signers(sigs, message, keys) do
    for %{"keyid" => id, "sig" => sig} <- sigs,
        is_binary(id) and is_binary(sig),
        {:ok, key} <- [Map.fetch(keys, id)],
        # A key counts only under the keyid its own bytes give.
        {:ok, ^id} <- [PublicKey.id(key)],
        {:ok, raw} <- [Base.url_decode64(sig, padding: false)],
        PublicKey.verify(key, message, raw),
        uniq: true,
        do: id
  end

  # Counted before any verify, and never walks far past the cap.
  defp count_entries(list), do: count_entries(list, 0)
  defp count_entries([], n), do: {:ok, n}
  defp count_entries([_ | _], n) when n >= @max_signatures, do: {:ok, n + 1}
  defp count_entries([_ | t], n), do: count_entries(t, n + 1)
  defp count_entries(_improper, _n), do: {:error, :bad_envelope}

  defp decode_payload(p) do
    case Base.url_decode64(p, padding: false) do
      {:ok, payload} -> {:ok, payload}
      :error -> {:error, :bad_envelope}
    end
  end

  @spec sign_legacy(binary(), [{String.t(), binary()}]) :: map()
  def sign_legacy(payload, signers) when is_binary(payload) do
    %{
      "payload" => Base.url_encode64(payload, padding: false),
      "signatures" =>
        for {keyid, private} <- signers do
          %{
            "keyid" => keyid,
            "sig" =>
              Base.url_encode64(:crypto.sign(:eddsa, :none, payload, [private, :ed25519]),
                padding: false
              )
          }
        end
    }
  end

  @spec verify_legacy(map() | binary(), %{String.t() => binary()}, pos_integer()) ::
          {:ok, binary()} | {:error, :bad_envelope | :below_threshold}
  def verify_legacy(envelope, keys, threshold) when is_binary(envelope) do
    case JSON.decode(envelope) do
      {:ok, map} when is_map(map) -> verify_legacy(map, keys, threshold)
      _ -> {:error, :bad_envelope}
    end
  end

  def verify_legacy(%{"payload" => p, "signatures" => sigs}, keys, threshold)
      when is_binary(p) and is_list(sigs) and is_map(keys) and is_integer(threshold) and
             threshold > 0 do
    case proper_list?(sigs) && Base.url_decode64(p, padding: false) do
      {:ok, payload} ->
        valid =
          sigs
          |> Enum.filter(&valid_signature?(&1, payload, keys))
          |> Enum.map(& &1["keyid"])
          |> Enum.uniq()

        if length(valid) >= threshold, do: {:ok, payload}, else: {:error, :below_threshold}

      _ ->
        {:error, :bad_envelope}
    end
  end

  def verify_legacy(_, _, _), do: {:error, :bad_envelope}

  defp valid_signature?(%{"keyid" => keyid, "sig" => sig}, payload, keys)
       when is_binary(keyid) and is_binary(sig) do
    # A key that is not raw bytes (a resolved key tuple, say) never counts.
    with {:ok, public} when is_binary(public) <- Map.fetch(keys, keyid),
         {:ok, raw} <- Base.url_decode64(sig, padding: false),
         true <- byte_size(public) == 32,
         true <- byte_size(raw) == 64 do
      :crypto.verify(:eddsa, :none, payload, raw, [public, :ed25519])
    else
      _ -> false
    end
  end

  defp valid_signature?(_, _, _), do: false

  defp proper_list?([]), do: true
  defp proper_list?([_ | t]), do: proper_list?(t)
  defp proper_list?(_), do: false
end
