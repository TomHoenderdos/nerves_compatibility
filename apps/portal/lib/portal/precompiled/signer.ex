defmodule Portal.Precompiled.Signer do
  @moduledoc """
  Signs batches, and nothing else: `sign_batch/3` is the only caller of a
  backend, and every message it signs is `Envelope.prefix(:batch) <>
  payload`. Two backends: `Signer.Kms` (Cloud KMS, production) and
  `Signer.Local` (a key file: tests, development, break-glass). A backend
  signs the whole message it is given.

  `sign_batch/3` signs for one stream (`opts[:stream]`, `:official` by
  default; `Portal.Precompiled.Stream`). Each stream has its own served root,
  batch table and node state below; a beta refusal's text starts with
  `"beta: "`. It refuses (logged at `:error`) at the first check that fails,
  in this order:

    1. a served root (`Portal.Precompiled.Roots.latest/1`);
    2. the payload is at most 8 MiB and of the batch shape
       (`Portal.Precompiled.BatchShape`);
    3. its sequence is the newest stored batch's + 1 (read here from
       `Batches.latest/1`; a `previous` that is not that batch refuses), and
       not below the last sequence this node signed;
    4. `issued` is within 120 s of this node's clock, and `expires` is
       `issued` + 24 h exactly;
    5. at most one signature per 5 minutes per node, except a retry of the
       sequence this node signed last;
    6. the keys (`mode/1`). Tiered root: each configured key is `active` in
       the signing key list the portal serves (`SigningKeys.served/2`, signed
       by the root's intermediate keys), and that list does not expire before
       the batch. File keys are ignored. Legacy root (migration mode): the
       file keys (`PRECOMPILED_SIGNING_KEY`) meet the root's batch role, as
       before, and each configured key is `active` in the newest stored list,
       which no root can verify yet;
    7. after signing, each backend signature verifies with its keyid's key
       from that list, and the whole envelope verifies as a client would
       (tiered: under the list; migration: the file keys under the batch role
       and the backend signatures under the list).

  Once signed, the sequence and time are recorded for checks 3 and 5,
  whether the signature then passes check 7 or not (an ETS table, node
  memory: a restart forgets it, and check 3's "newest stored + 1" still
  holds). The caller stores the batch with its digest and signer
  names in one transaction, after `confirm/1`: under the signing key list's
  advisory lock, held to commit, the list the batch was checked against must
  still be the one that counts, with every signer active, or nothing is
  stored. One `sign_batch/3` runs at a time per node (a `:global` lock that
  dies with its process, shared by both streams); a second call meanwhile
  is refused.

  Config (`config :portal, Portal.Precompiled.Signer`): `kms_keys`
  (`PRECOMPILED_KMS_KEYS`), `credential_path`, `local_key_path`,
  `break_glass`, `env`, and for `Signer.Kms` `kms_url`, `token_url`,
  `backoff_ms`, `timeout_ms`, which default when absent.
  """
  require Logger
  alias Portal.Precompiled.{BatchShape, Envelope, Keys, Root, Roots, SigningKeys}
  alias Portal.Precompiled.Signer.{Kms, Local}

  @node_table Module.concat(__MODULE__, Node)
  @rate_seconds 300
  @skew_seconds 120
  @ttl_seconds 24 * 3600

  @type refusal :: {:refused, String.t()} | :kms_unavailable | :no_signer
  @type signed :: %{
          envelope: map(),
          digest: String.t(),
          signer_refs: [String.t()],
          recheck: %{
            stream: Portal.Precompiled.Stream.t(),
            mode: :tiered | :migration,
            list_version: non_neg_integer() | nil,
            keyids: [String.t()]
          }
        }

  @doc "Signature bytes over the whole `message`: DER for P-256, 64 bytes for Ed25519."
  @callback sign(ref :: term(), message :: binary()) :: {:ok, binary()} | {:error, term()}

  @type signer :: %{backend: module(), ref: term(), keyid: String.t(), name: String.t()}

  @doc """
  The configured signers: the KMS key versions of `kms_keys` in order, then
  the local key when one is configured and `Signer.Local` would sign now
  (outside `:prod`, or on the break-glass date). `name` is what a batch stores as
  its signer: the KMS key version name, or `"local:<keyid>"`.
  """
  @spec configured() :: {:ok, [signer()]} | {:error, String.t()}
  def configured do
    with {:ok, kms} <- Kms.parse_keys(config(:kms_keys)),
         {:ok, local} <- local() do
      {:ok,
       for({name, keyid} <- kms, do: %{backend: Kms, ref: name, keyid: keyid, name: name}) ++
         local}
    end
  end

  # In :prod past the break-glass date the local key is left out, so a deleted key file never blocks KMS.
  defp local do
    path = config(:local_key_path)

    if is_binary(path) and path != "" and Local.allowed?(),
      do: local_signer(path, Local.read(path)),
      else: {:ok, []}
  end

  defp local_signer(path, {:ok, k}),
    do: {:ok, [%{backend: Local, ref: path, keyid: k.keyid, name: "local:" <> k.keyid}]}

  defp local_signer(_path, {:error, _}),
    do: {:error, "PRECOMPILED_LOCAL_SIGNING_KEY is unreadable"}

  @doc """
  The local key path to configure: in `:prod` only while `date` is today's
  UTC date, else nil. `config/runtime.exs` states the same rule itself and
  calls nothing of the portal (none of it is loaded there); its tests
  evaluate that file and check it calls no portal module.
  """
  @spec local_key_path_for(atom(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def local_key_path_for(:prod, path, date) when is_binary(path),
    do: if(date == Date.to_iso8601(Date.utc_today()), do: path)

  def local_key_path_for(:prod, _path, _date), do: nil
  def local_key_path_for(_env, path, _date), do: path

  @doc """
  The signing mode a served root puts the signer in: `:tiered` (an
  intermediate role, no batch role), `:migration` (a batch role, no
  intermediate role), `:none` (neither shape: nothing is signed).
  """
  @spec mode(term()) :: :migration | :tiered | :none
  def mode(root) do
    case Root.shape(root) do
      :tiered -> :tiered
      :legacy -> :migration
      :unknown -> :none
    end
  end

  @doc "Checks, signs and checks again one batch payload; see the moduledoc."
  @spec sign_batch(
          term(),
          Portal.Precompiled.Batch.t() | Portal.Precompiled.BetaBatch.t() | nil,
          keyword()
        ) ::
          {:ok, signed()} | {:error, refusal()}
  def sign_batch(payload, previous, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    stream = Keyword.get(opts, :stream, :official)
    # One call at a time per node; the lock dies with its process (a killed job).
    lock = {{__MODULE__, :sign_batch}, self()}

    case :global.trans(lock, fn -> checked_sign(payload, previous, now, stream) end, [node()], 0) do
      :aborted -> benign("another batch is being signed on this node")
      result -> result
    end
    |> logged(stream)
  end

  defp checked_sign(payload, previous, now, stream) do
    with {:ok, root} <- served_root(stream),
         {:ok, doc} <- refuse_error(BatchShape.check(payload)),
         :ok <- sequence(doc, previous, stream),
         :ok <- times(doc, now),
         :ok <- rate(doc, now, stream),
         {:ok, plan} <- plan(root, doc, now),
         message = Envelope.prefix(:batch) <> payload,
         {:ok, legacy, entries} <- sign_all(plan, payload, message),
         # Counted once signed, kept or not: a refused signature still spends the rate.
         true <- :ets.insert(@node_table, {{:last, stream}, doc["sequence"], now}),
         env = Envelope.wrap(payload, legacy ++ entries),
         :ok <- each_verifies(plan, entries, message),
         :ok <- as_client(plan, env, payload) do
      digest = Base.encode16(:crypto.hash(:sha256, message), case: :lower)

      {:ok,
       %{
         envelope: env,
         digest: digest,
         signer_refs: Enum.map(plan.signers, & &1.name),
         recheck: %{
           stream: stream,
           mode: plan.mode,
           list_version: plan.list && plan.list.version,
           keyids: Enum.map(plan.signers, & &1.keyid)
         }
       }}
    end
  end

  @doc false
  # Inside the caller's store transaction: takes the signing key list's lock
  # (held to commit) and refuses unless the list the batch was checked against
  # still counts and still has every signer active. A list stored while KMS
  # signed would otherwise let a batch by a just-revoked key be stored.
  # The root is the one the batch's stream serves.
  @spec confirm(signed()) :: :ok | {:error, {:refused, String.t()}}
  def confirm(%{recheck: %{keyids: []}}), do: :ok

  def confirm(%{recheck: %{mode: mode, list_version: v, keyids: ids} = recheck}) do
    stream = Map.get(recheck, :stream, :official)
    :ok = SigningKeys.lock()

    result =
      with {:ok, root} <- served_root(stream),
           true <- mode(root) == mode || refused("the served root changed while signing"),
           {:ok, list, keys} <- current_list(mode, root),
           true <-
             list.version == v ||
               refused(
                 "signing key list version #{list.version} replaced version #{v} while signing"
               ),
           do: all_active(Enum.map(ids, &%{keyid: &1}), keys, list)

    with {:error, {:refused, why}} <- result do
      why = tagged(stream, why)
      Logger.error("Precompiled batch not stored: #{why}")
      record_refusal(why)
      refused(why)
    end
  end

  defp current_list(:tiered, root) do
    with {:ok, list} <- served_list(root, DateTime.utc_now()),
         do: {:ok, list, SigningKeys.usable_keys(list, root)}
  end

  defp current_list(:migration, root) do
    case SigningKeys.newest() do
      {:ok, list} -> {:ok, list, SigningKeys.usable_keys(list, root)}
      :none -> refused("no signing key list is stored any more")
      {:error, why} -> refused("the stored signing key list is unusable: #{why}")
    end
  end

  @doc false
  # Before a render: whether a batch signed now would pass the key checks.
  # `:ok`, or the refusal `sign_batch/3` would give.
  @spec ready?(Portal.Precompiled.Stream.t()) :: :ok | {:error, refusal()}
  def ready?(stream \\ :official) do
    now = DateTime.utc_now()
    probe = %{"expires" => DateTime.to_iso8601(DateTime.add(now, @ttl_seconds))}

    with {:ok, root} <- served_root(stream),
         {:ok, _plan} <- plan(root, probe, now) do
      :ok
    end
    |> logged(stream)
  end

  @doc false
  # Called once from `Portal.Application.start/2`, whose process owns it.
  @spec create_node_table() :: :ok
  def create_node_table do
    _ = :ets.new(@node_table, [:named_table, :public, :set])
    :ok
  end

  @doc false
  # Tests: forget the last sequence this node signed and the last refusal.
  @spec reset_node_state() :: :ok
  def reset_node_state do
    true = :ets.delete_all_objects(@node_table)
    :persistent_term.erase({__MODULE__, :last_refusal})
    :ok
  end

  @doc """
  The last refusal on this node (sign, readiness or store), when it happened
  and its level: `:warning` for the benign ones the next run settles (another
  call holds the node, the 5-minute rate, a previous batch that is no longer
  the newest), `:error` for every other; or nil.
  """
  @spec last_refusal() :: {DateTime.t(), String.t(), :warning | :error} | nil
  def last_refusal, do: :persistent_term.get({__MODULE__, :last_refusal}, nil)

  # Refusal texts carry keyids, versions and shown paths only, never key material.
  defp record_refusal(why, level \\ :error),
    do:
      :persistent_term.put(
        {__MODULE__, :last_refusal},
        {DateTime.utc_now(), String.slice(why, 0, 300), level}
      )

  defp logged({:error, {:refused, why, :benign}}, stream) do
    why = tagged(stream, why)
    Logger.warning("Precompiled batch not signed: #{why}")
    record_refusal(why, :warning)
    {:error, {:refused, why}}
  end

  defp logged({:error, {:refused, why}}, stream) do
    why = tagged(stream, why)
    Logger.error("Precompiled batch not signed: #{why}")
    record_refusal(why)
    refused(why)
  end

  defp logged({:error, :kms_unavailable} = error, stream) do
    why = tagged(stream, "KMS unavailable")
    Logger.error("Precompiled batch not signed: #{why}")
    record_refusal(why)
    error
  end

  defp logged(result, _stream), do: result

  # So `last_refusal/0` says which stream refused.
  defp tagged(:official, why), do: why
  defp tagged(:beta, why), do: "beta: " <> why

  defp refused(why), do: {:error, {:refused, why}}
  # Classified where made; `logged/2` returns it as a plain refusal.
  defp benign(why), do: {:error, {:refused, why, :benign}}
  defp refuse_error({:error, why}) when is_binary(why), do: refused(why)
  defp refuse_error(ok), do: ok

  defp served_root(stream) do
    case Roots.latest(stream) do
      {:ok, _version, _bytes, root} -> {:ok, root}
      {:error, why} -> refused("no served root (#{why})")
    end
  end

  # The newest stored batch is read here, whatever the caller passed.
  defp sequence(%{"sequence" => seq}, previous, stream) do
    newest = sequence_of(Portal.Precompiled.Batches.latest(stream))
    given = sequence_of(previous)
    next = (newest || 0) + 1

    case last_signed(stream) do
      _ when given != newest ->
        benign(
          "the previous batch given (#{inspect(given)}) is not the newest stored (#{inspect(newest)})"
        )

      _ when seq != next ->
        refused("batch sequence #{seq} is not the newest stored + 1 (#{next})")

      {last, _at} when seq < last ->
        refused("batch sequence #{seq} is below the last this node signed (#{last})")

      _ ->
        :ok
    end
  end

  defp sequence_of(nil), do: nil
  defp sequence_of(%{sequence: seq}), do: seq

  defp times(%{"issued" => i, "expires" => e}, now) do
    {:ok, issued, _} = DateTime.from_iso8601(i)
    {:ok, expires, _} = DateTime.from_iso8601(e)

    cond do
      abs(DateTime.diff(issued, now, :microsecond)) > @skew_seconds * 1_000_000 ->
        refused("batch issued at #{i} is not within #{@skew_seconds} s of this node's clock")

      DateTime.diff(expires, issued, :microsecond) != @ttl_seconds * 1_000_000 ->
        refused("batch expiry is not issued + 24 h")

      true ->
        :ok
    end
  end

  defp rate(%{"sequence" => seq}, now, stream) do
    case last_signed(stream) do
      {^seq, _at} ->
        :ok

      {_last, at} ->
        if DateTime.diff(now, at, :microsecond) >= @rate_seconds * 1_000_000,
          do: :ok,
          else: benign("batch signing rate: one per 5 minutes per node")

      nil ->
        :ok
    end
  end

  defp last_signed(stream) do
    case :ets.lookup(@node_table, {:last, stream}) do
      [{_key, seq, at}] -> {seq, at}
      [] -> nil
    end
  end

  defp plan(root, doc, now) do
    case mode(root) do
      :tiered -> tiered_plan(root, doc, now)
      :migration -> migration_plan(root)
      :none -> refused("the served root has neither a batch nor an intermediate role")
    end
  end

  # File keys are never read here: a tiered root's clients count no unprefixed signature.
  defp tiered_plan(root, doc, now) do
    with {:ok, signers} <- signers(),
         {:ok, list} <- served_list(root, now),
         keys = SigningKeys.usable_keys(list, root),
         :ok <- all_active(signers, keys, list),
         :ok <- outlives(list, doc),
         :ok <- capped(signers, []) do
      {:ok, %{mode: :tiered, root: root, keys: keys, list: list, files: [], signers: signers}}
    end
  end

  defp migration_plan(root) do
    with {:ok, {named, t}} <- batch_role(root),
         {:ok, signers} <- configured() |> refuse_error(),
         {:ok, files} <- file_keys(signers),
         :ok <- files_meet(files, named, t),
         {:ok, list, keys} <- stored_list(signers, root),
         :ok <- all_active(signers, keys, list),
         :ok <- capped(signers, files) do
      {:ok,
       %{
         mode: :migration,
         root: root,
         role: {named, t},
         keys: keys,
         list: list,
         files: files,
         signers: signers
       }}
    end
  end

  defp signers do
    case configured() do
      {:ok, []} -> {:error, :no_signer}
      {:ok, signers} -> {:ok, signers}
      {:error, why} -> refused(why)
    end
  end

  # The list keys/signing.json serves: a client verifies the batch under it.
  defp served_list(root, now) do
    with {:ok, row} <- SigningKeys.served(root, now),
         {:ok, list} <- SigningKeys.verify(row.body, root) do
      {:ok, list}
    else
      {:error, why} -> refused("no usable signing key list: #{why}")
    end
  end

  defp all_active(signers, keys, list) do
    case Enum.find(signers, &(not Map.has_key?(keys, &1.keyid))) do
      nil ->
        :ok

      s ->
        refused(
          "signing key #{s.keyid} is not active in signing key list version #{list.version}"
        )
    end
  end

  defp outlives(list, %{"expires" => e}) do
    {:ok, expires, _} = DateTime.from_iso8601(e)

    if DateTime.compare(list.expires, expires) == :lt,
      do: refused("signing key list expires before this batch"),
      else: :ok
  end

  defp capped(signers, files) do
    if length(signers) + length(files) <= Envelope.max_signatures(),
      do: :ok,
      else: refused("more than #{Envelope.max_signatures()} signatures configured")
  end

  defp batch_role(root) do
    case Root.role_keys(root, "batch") do
      {:ok, role} -> {:ok, role}
      :error -> refused("the served root's batch role is malformed")
    end
  end

  defp file_keys(signers) do
    case Keys.load_all() do
      {:ok, keys} ->
        {:ok, keys}

      {:error, :no_key} when signers == [] ->
        {:error, :no_signer}

      {:error, :no_key} ->
        {:ok, []}

      {:error, {:unreadable, path}} ->
        refused("the signing key at #{Keys.shown_path(path)} is configured but unreadable")
    end
  end

  # A batch the served root's batch role cannot verify would be refused by
  # every client that holds that root: none is signed.
  defp files_meet(files, named, t) do
    meeting = Enum.count(files, &(Map.get(named, &1.keyid) == &1.public))

    if meeting >= t,
      do: :ok,
      else:
        refused(
          "the loaded file keys meet #{meeting} of the #{t} signatures the served root's batch role needs"
        )
  end

  # Migration mode: the newest stored list, which no root can verify yet.
  defp stored_list([], _root), do: {:ok, nil, %{}}

  defp stored_list([s | _], root) do
    case SigningKeys.newest() do
      {:ok, list} -> {:ok, list, SigningKeys.usable_keys(list, root)}
      :none -> refused("no signing key list is stored to check signing key #{s.keyid} against")
      {:error, why} -> refused("the stored signing key list is unusable: #{why}")
    end
  end

  # File keys sign unprefixed (legacy clients); every backend signs the prefixed message.
  defp sign_all(plan, payload, message) do
    %{"signatures" => legacy} =
      Envelope.sign_legacy(payload, Enum.map(plan.files, &{&1.keyid, &1.private}))

    plan.signers
    |> Enum.reduce_while({:ok, []}, fn s, {:ok, acc} ->
      case s.backend.sign(s.ref, message) do
        {:ok, sig} when is_binary(sig) ->
          {:cont, {:ok, [%{"keyid" => s.keyid, "sig" => b64(sig)} | acc]}}

        {:error, :kms_unavailable} ->
          {:halt, {:error, :kms_unavailable}}

        {:error, {:kms_refused, why}} ->
          {:halt, refused("KMS: #{why}")}

        {:error, why} when is_atom(why) ->
          {:halt, refused("signing key #{s.keyid}: #{why}")}

        _ ->
          {:halt, refused("signing key #{s.keyid}: signing failed")}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, legacy, Enum.reverse(entries)}
      error -> error
    end
  end

  defp each_verifies(plan, entries, message) do
    Enum.find_value(entries, :ok, fn %{"keyid" => id, "sig" => sig} ->
      with {:ok, key} <- Map.fetch(plan.keys, id),
           {:ok, raw} <- Base.url_decode64(sig, padding: false),
           true <- Portal.Precompiled.PublicKey.verify(key, message, raw) do
        nil
      else
        _ ->
          refused(
            "signature by #{id} does not verify against signing key list version #{plan.list.version}"
          )
      end
    end)
  end

  # From the JSON bytes a client receives.
  defp as_client(plan, env, payload) do
    bytes = JSON.encode!(env)
    ids = MapSet.new(plan.signers, & &1.keyid)

    if legacy_ok?(plan, bytes, payload) and prefixed_ok?(plan, ids, bytes, payload),
      do: :ok,
      else: refused("the signed batch does not verify under the served root")
  end

  defp legacy_ok?(%{mode: :migration, role: {named, t}}, bytes, payload),
    do: Envelope.verify_legacy(bytes, named, t) == {:ok, payload}

  defp legacy_ok?(%{mode: :tiered}, _bytes, _payload), do: true

  defp prefixed_ok?(%{mode: :migration, signers: []}, _ids, _bytes, _payload), do: true

  defp prefixed_ok?(plan, ids, bytes, payload) do
    case Envelope.verify(bytes, Envelope.prefix(:batch), plan.keys, 1) do
      {:ok, ^payload, signed} -> MapSet.subset?(ids, MapSet.new(signed))
      _ -> false
    end
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  defp config(key), do: Application.get_env(:portal, __MODULE__, [])[key]
end
