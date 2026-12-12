defmodule Portal.Precompiled.SigningKeys do
  @moduledoc """
  The signing key list: which keys may sign batches, signed by the served
  root's intermediate role over `Envelope.prefix(:signing_keys) <> payload`.
  A job outside this host signs it every week and writes it to a public
  bucket this portal can only read; this module fetches it
  (`fetch_and_store/0`, every 15 minutes), checks it, stores each new version
  exactly as fetched and serves the newest (`served/2`). The portal can at
  worst serve an older list, which clients refuse.

  The checks are the client's list rules, so nothing a client would refuse
  is stored or served: at most 65,536 bytes and 16 signature entries, at
  most 32 keys, a known key type only with a well-formed key of its keyid,
  `issued` at most 300 s ahead, unexpired, at most 35 days ahead of both now
  and `issued`, a version at least the root's `min_signing_keys_version`,
  and versions strictly rising (the same version again only with the same
  payload).

  While the served root still has the legacy shape (a batch role, no
  intermediate role), a list is stored and served after every check but the
  signature: that root names no key it could be checked against (migration
  mode). A root of neither shape stores and serves nothing.
  """
  alias Portal.Precompiled.{Envelope, PublicKey, Root, Roots, SigningKeyList}

  @max_bytes 65_536
  @max_keys 32
  @max_ahead 35 * 86_400
  @skew 300
  @timeout 10_000

  @type t :: %{
          version: non_neg_integer(),
          issued: DateTime.t(),
          expires: DateTime.t(),
          keys: %{String.t() => %{key: PublicKey.t() | nil, status: term()}},
          payload: binary(),
          body: binary()
        }

  @doc "The public URL the list is fetched from (`PRECOMPILED_SIGNING_KEYS_URL`); nil when unset."
  @spec url() :: String.t() | nil
  def url do
    case Application.get_env(:portal, __MODULE__, [])[:url] do
      url when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end

  @doc "Size, signature count and fields of a list envelope; no signature check."
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(body) when is_binary(body) and byte_size(body) <= @max_bytes do
    with {:ok, %{"payload" => p, "signatures" => sigs}} when is_binary(p) and is_list(sigs) <-
           JSON.decode(body),
         true <-
           length(sigs) <= Envelope.max_signatures() ||
             {:error, "signing key list signature invalid: more than 16 signatures"},
         {:ok, payload} <- Base.url_decode64(p, padding: false),
         {:ok, %{"version" => v, "issued" => i, "expires" => e, "keys" => keys}}
         when is_integer(v) and v >= 0 and is_map(keys) and map_size(keys) <= @max_keys <-
           JSON.decode(payload),
         {:ok, issued} <- instant(i),
         {:ok, expires} <- instant(e),
         {:ok, parsed} <- parse_keys(keys) do
      {:ok,
       %{version: v, issued: issued, expires: expires, keys: parsed, payload: payload, body: body}}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _ -> {:error, "signing key list malformed"}
    end
  end

  def parse(body) when is_binary(body), do: {:error, "signing key list too large"}
  def parse(_body), do: {:error, "signing key list malformed"}

  # A known type must carry a well-formed key of its keyid, or the whole list
  # is refused; an unknown type is listed but never usable.
  defp parse_keys(keys) do
    Enum.reduce_while(keys, {:ok, %{}}, fn
      {id, %{"type" => t} = entry}, {:ok, acc} when t in ["ed25519", "ecdsa-p256-sha256"] ->
        case PublicKey.from_entry(entry, id) do
          {:ok, k} -> {:cont, {:ok, Map.put(acc, id, %{key: k, status: entry["status"]})}}
          :error -> {:halt, {:error, "signing key list malformed: key #{id}"}}
        end

      {id, %{} = entry}, {:ok, acc} when is_binary(id) ->
        {:cont, {:ok, Map.put(acc, id, %{key: nil, status: entry["status"]})}}

      _, _ ->
        {:halt, {:error, "signing key list malformed"}}
    end)
  end

  defp instant(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  defp instant(_), do: :error

  @doc "`parse/1`, then signed to threshold by the tiered `root`'s intermediate keys."
  @spec verify(term(), map()) :: {:ok, t()} | {:error, String.t()}
  def verify(body, root) do
    with {:ok, list} <- parse(body),
         {:ok, {keys, t}} <- intermediate_keys(root),
         {:ok, _payload, _signers} <-
           Envelope.verify(body, Envelope.prefix(:signing_keys), keys, t)
           |> ok_or("signing key list signature invalid") do
      {:ok, list}
    end
  end

  defp intermediate_keys(root) do
    with :tiered <- Root.shape(root),
         {:ok, {keys, t}} <- Root.intermediate_keys(root) do
      {:ok, {keys, t}}
    else
      _ -> {:error, "the served root has no intermediate role to check the signing key list"}
    end
  end

  @doc "The keys that may sign batches: status `active`, a known type, and no role of `root` names it."
  @spec usable_keys(t(), map()) :: %{String.t() => PublicKey.t()}
  def usable_keys(%{keys: keys}, root) do
    named = MapSet.new(Root.keyids(root))

    for {id, %{key: k, status: "active"}} <- keys,
        k != nil,
        not MapSet.member?(named, id),
        into: %{},
        do: {id, k}
  end

  @doc """
  Checks `body` under the served `root` at `now` and stores it as a new
  version: `:unchanged` when the newest stored list is the same version with
  the same payload. Every refusal names its reason.
  """
  @spec store(binary(), map(), DateTime.t()) ::
          {:ok, :stored | :unchanged} | {:error, String.t()}
  def store(body, root, now) do
    with {:ok, list} <- checked(body, root),
         :ok <- dates(list, now),
         :ok <- at_least(list.version, Root.min_signing_keys_version(root)) do
      case newest_row() do
        %{version: v} when list.version < v ->
          {:error, "signing key list version #{list.version} is older than #{v}"}

        %{version: v, payload: p} when list.version == v and p == list.payload ->
          {:ok, :unchanged}

        %{version: v} when list.version == v ->
          {:error, "signing key list version #{v} conflicts with the stored one"}

        _ ->
          insert(list)
      end
    end
  end

  # Migration mode: a legacy root names no intermediate key to verify against.
  defp checked(body, root) do
    if Root.shape(root) == :legacy, do: parse(body), else: verify(body, root)
  end

  # Exact instants, as the client compares them: whole seconds would let 300.5 s pass.
  defp dates(%{issued: i, expires: e} = list, now) do
    cond do
      after?(i, DateTime.add(now, @skew)) ->
        {:error, "signing key list issued at #{iso(i)} is in the future"}

      not after?(e, now) ->
        expired(list)

      after?(e, DateTime.add(now, @max_ahead)) or after?(e, DateTime.add(i, @max_ahead)) ->
        {:error, "signing key list expires too far ahead (#{iso(e)})"}

      true ->
        :ok
    end
  end

  defp unexpired(%{expires: e} = list, now), do: if(after?(e, now), do: :ok, else: expired(list))
  defp expired(%{expires: e}), do: {:error, "signing key list expired at #{iso(e)}"}

  defp at_least(v, min) when v < min,
    do: {:error, "signing key list version #{v} is older than #{min}"}

  defp at_least(_v, _min), do: :ok

  defp after?(a, b), do: DateTime.compare(a, b) == :gt
  defp iso(dt), do: DateTime.to_iso8601(dt)

  defp insert(list) do
    SigningKeyList
    |> Ash.Changeset.for_create(:create, %{
      version: list.version,
      issued_at: list.issued,
      expires_at: list.expires,
      body: list.body,
      payload: list.payload
    })
    |> Ash.create(domain: Portal.Precompiled)
    |> case do
      {:ok, _} -> {:ok, :stored}
      {:error, error} -> {:error, "signing key list not stored: " <> Exception.message(error)}
    end
  end

  @doc "The stored row of the highest version, or nil."
  @spec newest_row() :: SigningKeyList.t() | nil
  def newest_row do
    SigningKeyList
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(domain: Portal.Precompiled)
    |> List.first()
  end

  @doc "The newest stored list, parsed but not verified."
  @spec newest() :: {:ok, t()} | {:error, String.t()} | :none
  def newest do
    case newest_row() do
      nil -> :none
      row -> parse(row.body)
    end
  end

  @doc "The newest stored list when `root`'s intermediate keys verify it."
  @spec newest_verified(map()) :: {:ok, t()} | {:error, String.t()}
  def newest_verified(root) do
    case newest_row() do
      nil -> {:error, "no signing key list stored"}
      row -> verify(row.body, root)
    end
  end

  @doc """
  The row `keys/signing.json` serves under the served `root` at `now`: the
  newest stored list, while it is unexpired, at least the root's
  `min_signing_keys_version` and, under a tiered root, verified by its
  intermediate keys. Otherwise the reason, and nothing is served: a list
  that fails these is one every client refuses.
  """
  @spec served(map(), DateTime.t()) :: {:ok, SigningKeyList.t()} | {:error, String.t()}
  def served(root, now) do
    with %SigningKeyList{} = row <- newest_row() || {:error, "no signing key list stored"},
         {:ok, list} <- checked(row.body, root),
         :ok <- unexpired(list, now),
         :ok <- at_least(list.version, Root.min_signing_keys_version(root)) do
      {:ok, row}
    end
  end

  @doc "GETs the configured URL and stores the body under the served root (`store/3`)."
  @spec fetch_and_store() :: {:ok, :stored | :unchanged} | {:error, term()}
  def fetch_and_store do
    with url when is_binary(url) <- url() || {:error, :no_url},
         {:ok, body} <- get(url),
         {:ok, _v, _bytes, root} <- Roots.latest() do
      store(body, root, DateTime.utc_now())
    end
  end

  defp get(url) do
    case Req.get(url,
           decode_body: false,
           compressed: false,
           retry: false,
           redirect: false,
           receive_timeout: @timeout,
           connect_options: [timeout: @timeout],
           into: &capped/2
         ) do
      {:ok, %{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %{status: status}} -> {:error, "signing key list fetch: HTTP #{status}"}
      {:error, e} -> {:error, "signing key list fetch: " <> Exception.message(e)}
    end
  end

  # Stops reading one chunk past the cap: parse/1 then refuses the body as too large.
  defp capped({:data, data}, {req, resp}) do
    body = body_so_far(resp.body) <> data
    resp = %{resp | body: body}
    if byte_size(body) > @max_bytes, do: {:halt, {req, resp}}, else: {:cont, {req, resp}}
  end

  defp body_so_far(body) when is_binary(body), do: body
  defp body_so_far(_), do: ""

  defp ok_or({:ok, _, _} = ok, _why), do: ok
  defp ok_or(_, why), do: {:error, why}
end
