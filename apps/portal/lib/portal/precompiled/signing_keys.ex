defmodule Portal.Precompiled.SigningKeys do
  @moduledoc """
  The signing key list: which keys may sign batches, signed by the served
  root's intermediate role over the payload after `Envelope.prefix(:signing_keys)`.
  A job outside this host signs it every week and writes it to a public
  bucket this portal can only read; this module fetches it
  (`fetch_and_store/0`, every 15 minutes, https only), checks it, stores each
  new version exactly as fetched and serves the newest (`served/2`). The
  portal can at worst serve an older list, which clients refuse.

  The checks are the client's list rules, so nothing a client would refuse
  is stored or served: at most 65,536 bytes and 16 signature entries, at
  most 32 keys, a known key type only with a well-formed key of its keyid,
  `issued` at most 300 s ahead, unexpired, at most 35 days ahead of both now
  and `issued`, a version at least the root's `min_signing_keys_version`,
  and versions strictly rising (the same version again only with the same
  payload).

  Under a tiered served root, as on the client, a stored list counts (for
  the rollback check, `served/2` and `newest_verified/1`) only when that
  root's intermediate keys sign it. A list they sign marks every stored row
  they do not sign, of its version or higher, refused (`refused_at`); rows
  are never deleted, and `health/2` names refused and unsigned rows. So a
  row stored without a signature, whatever its version, never blocks an
  honest list. A row stored under a tiered root newer than the one a store
  checks under (a list stored ahead for a root about to ship) is left
  alone, and counts once that root is served.

  While the served root still has the legacy shape (a batch role, no
  intermediate role), a list is stored and served after every check but the
  signature, against the newest row: that root names no key it could be
  checked against (migration mode). A root of neither shape stores and
  serves nothing.
  """
  require Logger
  alias Portal.Precompiled.{Envelope, PublicKey, Root, Roots, SigningKeyList}

  @max_bytes 65_536
  @max_keys 32
  @max_version 9_223_372_036_854_775_807
  @max_ahead 35 * 86_400
  @skew 300
  @timeout 10_000
  @deadline 30_000
  @lock 0x5349_474E_4B45_5953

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
    case config()[:url] do
      url when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end

  defp config, do: Application.get_env(:portal, __MODULE__, [])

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
         # The column is a bigint; no honest list comes near it.
         true <- v <= @max_version || {:error, "signing key list version too large"},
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
  version: `:unchanged` when the stored list it is compared with is the same
  version with the same payload. Every refusal names its reason.
  """
  @spec store(binary(), map(), DateTime.t()) ::
          {:ok, :stored | :unchanged} | {:error, String.t()}
  def store(body, root, now) do
    with {:ok, list} <- checked(body, root),
         :ok <- dates(list, now),
         :ok <- at_least(list.version, Root.min_signing_keys_version(root)) do
      list |> store_locked(root) |> Portal.Repo.transaction() |> unwrap()
    end
  end

  @doc false
  # Inside a transaction: the lock every list store holds to commit; the batch store takes it too.
  @spec lock() :: :ok
  def lock do
    Portal.Repo.query!("SELECT pg_advisory_xact_lock($1)", [@lock])
    :ok
  end

  defp store_locked(list, root) do
    fn ->
      :ok = lock()
      if Root.shape(root) == :tiered, do: refuse_unsigned(list.version, root)

      # Refusals stand whatever the answer; only a failed insert undoes them.
      case against(list, counted_row(root), verified_under(root)) do
        {:error, {:not_stored, why}} -> Portal.Repo.rollback(why)
        answer -> answer
      end
    end
  end

  defp verified_under(%{"version" => v} = root) when is_integer(v),
    do: if(Root.shape(root) == :tiered, do: v)

  defp verified_under(_root), do: nil

  defp ahead?(%{root_version: v}, root), do: is_integer(v) and v > root["version"]

  defp unwrap({:ok, result}), do: result
  defp unwrap({:error, why}) when is_binary(why), do: {:error, why}
  defp unwrap({:error, other}), do: {:error, "signing key list not stored: #{one_line(other)}"}

  defp against(list, nil, under), do: insert(list, under)

  defp against(list, %{version: v}, _under) when list.version < v,
    do: {:error, "signing key list version #{list.version} is older than #{v}"}

  defp against(list, %{version: v, payload: p}, _under)
       when list.version == v and p == list.payload,
       do: {:ok, :unchanged}

  defp against(list, %{version: v}, _under) when list.version == v,
    do: {:error, "signing key list version #{v} conflicts with the stored one"}

  defp against(list, _row, under), do: insert(list, under)

  # Called only with a list the tiered root's intermediate keys sign.
  defp refuse_unsigned(version, root) do
    for row <- rows_from(version),
        not ahead?(row, root),
        not match?({:ok, _}, verify(row.body, root)) do
      Logger.warning(
        "precompiled signing key list version #{row.version} refused: the served root's " <>
          "intermediate keys do not sign it"
      )

      row
      |> Ash.Changeset.for_update(:refuse, %{refused_at: DateTime.utc_now()})
      |> Ash.update!(domain: Portal.Precompiled)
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

  defp insert(list, root_version) do
    SigningKeyList
    |> Ash.Changeset.for_create(:create, %{
      version: list.version,
      issued_at: list.issued,
      expires_at: list.expires,
      body: list.body,
      payload: list.payload,
      root_version: root_version
    })
    |> Ash.create(domain: Portal.Precompiled)
    |> case do
      {:ok, _} ->
        {:ok, :stored}

      {:error, error} ->
        {:error,
         {:not_stored, "signing key list version #{list.version} not stored: #{one_line(error)}"}}
    end
  end

  @doc false
  # An Ash error's message carries breadcrumbs and a stack; logs and job errors get one line.
  @spec one_line(term()) :: String.t()
  def one_line(%{errors: [_ | _] = errors}),
    do: errors |> Enum.map(&first_line/1) |> Enum.uniq() |> Enum.join("; ")

  def one_line(error) when is_exception(error), do: first_line(error)
  def one_line(other), do: inspect(other)

  # Ash messages open with breadcrumbs and indent their stack lines; keep the first other line.
  defp first_line(error) do
    error
    |> Exception.message()
    |> String.split("\n")
    |> Enum.reject(
      &(String.trim(&1) == "" or String.starts_with?(&1, [" ", "\t", "Bread Crumbs"]))
    )
    |> List.first("")
    |> String.trim_leading("* ")
  end

  @doc "The unrefused row of the highest version, or nil; signatures unchecked."
  @spec newest_row() :: SigningKeyList.t() | nil
  def newest_row do
    unrefused()
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(domain: Portal.Precompiled)
    |> List.first()
  end

  @doc "The newest unrefused list, parsed but not verified."
  @spec newest() :: {:ok, t()} | {:error, String.t()} | :none
  def newest do
    case newest_row() do
      nil -> :none
      row -> parse(row.body)
    end
  end

  @doc "The newest unrefused list `root`'s intermediate keys verify."
  @spec newest_verified(map()) :: {:ok, t()} | {:error, String.t()}
  def newest_verified(root) do
    with {:ok, _keys} <- intermediate_keys(root) do
      case first_verified(root) do
        {_row, list} -> {:ok, list}
        nil -> {:error, "no stored signing key list verifies under the served root"}
      end
    end
  end

  @doc """
  The row `keys/signing.json` serves under the served `root` at `now`: the
  stored list that counts (under a tiered root the newest its intermediate
  keys sign; under a legacy root the newest), while it is unexpired and at
  least the root's `min_signing_keys_version`. Otherwise the reason, and
  nothing is served: a list that fails these is one every client refuses.
  """
  @spec served(map(), DateTime.t()) :: {:ok, SigningKeyList.t()} | {:error, String.t()}
  def served(root, now) do
    with {%SigningKeyList{} = row, list} <-
           counted(root) || {:error, "no stored signing key list verifies under the served root"},
         :ok <- unexpired(list, now),
         :ok <- at_least(list.version, Root.min_signing_keys_version(root)) do
      {:ok, row}
    end
  end

  @doc """
  Health problems of the stored lists under a tiered `root` (the served one,
  or a candidate): a warning per refused row and per unrefused row its
  intermediate keys do not sign, except rows below the newest list they do
  sign (superseded, e.g. by an intermediate key rotation). `[]` under any
  other root.
  """
  @spec health(map(), term()) :: [{:warning, String.t()}]
  def health(root, root_version) do
    if Root.shape(root) == :tiered do
      # Lists below the one that counts are superseded (an intermediate key rotation leaves them).
      counted = counted_version(root)
      newer = if counted, do: counted + 1, else: 0

      refused =
        for row <- refused_rows(),
            counted == nil or row.version >= counted,
            do:
              {:warning,
               "refused signing key list version #{row.version} is stored: it was not signed " <>
                 "by the served root's intermediate keys"}

      unsigned =
        for row <- rows_from(newer),
            not match?({:ok, _}, verify(row.body, root)),
            do: {:warning, unsigned_text(row, root, root_version)}

      refused ++ unsigned
    else
      []
    end
  end

  defp unsigned_text(row, root, root_version) do
    if ahead?(row, root),
      do:
        "stored signing key list version #{row.version} waits for root version #{row.root_version}",
      else:
        "stored signing key list version #{row.version} does not verify under root " <>
          "version #{root_version}'s intermediate keys"
  end

  defp counted_version(root) do
    case first_verified(root) do
      {_row, list} -> list.version
      nil -> nil
    end
  end

  # The stored list that counts under `root`, with its row, or nil.
  defp counted(root) do
    case {Root.shape(root), newest_row()} do
      {:tiered, _} -> first_verified(root)
      {:legacy, %SigningKeyList{} = row} -> with {:ok, list} <- parse(row.body), do: {row, list}
      _ -> nil
    end
    |> case do
      {%SigningKeyList{}, _list} = found -> found
      _ -> nil
    end
  end

  defp counted_row(root) do
    case {Root.shape(root), counted(root)} do
      {_, {row, _list}} -> row
      {:legacy, nil} -> newest_row()
      _ -> nil
    end
  end

  # Newest first, loading one body at a time: the first usually verifies.
  defp first_verified(root) do
    unrefused()
    |> Ash.Query.select([:id, :version])
    |> Ash.Query.sort(version: :desc)
    |> Ash.read!(domain: Portal.Precompiled)
    |> Enum.find_value(fn %{id: id} ->
      row = Ash.get!(SigningKeyList, id, domain: Portal.Precompiled)

      case verify(row.body, root) do
        {:ok, list} -> {row, list}
        _ -> nil
      end
    end)
  end

  defp rows_from(version) do
    require Ash.Query

    unrefused()
    |> Ash.Query.filter(version >= ^version)
    |> Ash.read!(domain: Portal.Precompiled)
  end

  defp refused_rows do
    require Ash.Query

    SigningKeyList
    |> Ash.Query.filter(not is_nil(refused_at))
    |> Ash.Query.sort(version: :asc)
    |> Ash.read!(domain: Portal.Precompiled)
  end

  defp unrefused do
    require Ash.Query
    Ash.Query.filter(SigningKeyList, is_nil(refused_at))
  end

  @doc """
  GETs the configured https URL and stores the body under the served root
  (`store/3`). A stored or unchanged answer is recorded on this node
  (`last_fetch_ok/0`).
  """
  @spec fetch_and_store() :: {:ok, :stored | :unchanged} | {:error, term()}
  def fetch_and_store do
    with url when is_binary(url) <- url() || {:error, :no_url},
         :ok <- https(url),
         {:ok, body} <- get(url),
         {:ok, _v, _bytes, root} <- Roots.latest(),
         {:ok, _} = ok <- store(body, root, DateTime.utc_now()) do
      record_fetch_ok(DateTime.utc_now())
      ok
    end
  end

  @doc "When this node last fetched a list it stored or found unchanged; nil before the first."
  @spec last_fetch_ok() :: DateTime.t() | nil
  def last_fetch_ok do
    case :persistent_term.get({__MODULE__, :last_fetch_ok}, nil) do
      nil -> nil
      unix -> DateTime.from_unix!(unix)
    end
  end

  @doc false
  # A small integer: replacing it costs no global GC.
  @spec record_fetch_ok(DateTime.t()) :: :ok
  def record_fetch_ok(at),
    do: :persistent_term.put({__MODULE__, :last_fetch_ok}, DateTime.to_unix(at))

  @doc false
  # Tests: forget the last fetch.
  @spec reset_node_state() :: :ok
  def reset_node_state do
    :persistent_term.erase({__MODULE__, :last_fetch_ok})
    :ok
  end

  # Plain http only where test config allows it (a loopback fake).
  defp https(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> :ok
      %URI{scheme: "http"} -> if config()[:allow_http] == true, do: :ok, else: not_https()
      _ -> not_https()
    end
  end

  defp not_https, do: {:error, "signing key list URL must be https"}

  defp get(url) do
    deadline_ms = Keyword.get(config(), :deadline_ms, @deadline)
    deadline = System.monotonic_time(:millisecond) + deadline_ms

    case Req.get(url,
           decode_body: false,
           compressed: false,
           retry: false,
           redirect: false,
           receive_timeout: @timeout,
           connect_options: [timeout: @timeout],
           into: &capped(&1, &2, deadline)
         ) do
      {:ok, %{private: %{past_deadline: true}}} ->
        {:error, "signing key list fetch: past its #{div(deadline_ms, 1000)} s deadline"}

      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        {:ok, body}

      {:ok, %{status: status}} ->
        {:error, "signing key list fetch: HTTP #{status}"}

      {:error, e} ->
        {:error, "signing key list fetch: " <> one_line(e)}
    end
  end

  # Stops one chunk past the size cap (parse/1 then refuses the body as too
  # large) or at the deadline, so a trickling body cannot hold the job.
  defp capped({:data, data}, {req, resp}, deadline) do
    body = body_so_far(resp.body) <> data
    resp = %{resp | body: body}

    cond do
      System.monotonic_time(:millisecond) > deadline ->
        {:halt, {req, Req.Response.put_private(resp, :past_deadline, true)}}

      byte_size(body) > @max_bytes ->
        {:halt, {req, resp}}

      true ->
        {:cont, {req, resp}}
    end
  end

  defp body_so_far(body) when is_binary(body), do: body
  defp body_so_far(_), do: ""

  defp ok_or({:ok, _, _} = ok, _why), do: ok
  defp ok_or(_, why), do: {:error, why}
end
