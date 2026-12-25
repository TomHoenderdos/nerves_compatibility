defmodule Portal.Precompiled.Health do
  @moduledoc """
  Whether the trust chain this portal serves works. The admin Overview
  shows it. Every served root: its expiry (a warning below 90 days, an
  error below 30), the newest batch's age (a warning over 60 minutes, an
  error over 6 hours; no row before the first batch), a KMS error of the
  past hour (`Signer.Kms.last_error/0`, node-local) and the last signer refusal
  (`Signer.last_refusal/0`; its benign ones only warn), and an error while
  `PRECOMPILED_BREAK_GLASS` is set.

  By the served root's shape:

    * legacy: whether the loaded file keys meet its batch role (an error
      below the threshold, a warning for a loaded key the role does not
      name). Once a KMS or local key is configured or a signing key list is
      stored, a warning that the portal is in migration mode, and an error
      per configured key the newest stored list does not make active;
    * tiered: the signing key list that counts (the newest stored list its
      intermediate keys sign) must exist, verify, be at least its
      `min_signing_keys_version` and not expire within 14 days (a warning)
      or 7 (an error); a signer must be configured, each key active in that
      list. A warning per stored list that is refused or that its
      intermediate keys do not sign (`SigningKeys.health/2`). A warning
      when `PRECOMPILED_SIGNING_KEYS_URL` is unset or no list fetch
      succeeded on this node in the past hour (`SigningKeys.last_fetch_ok/0`,
      node-local; counted from node start before the first).

  `candidate/2` runs the root checks on a root not yet committed, the next
  version: it must follow the served root, carry `issued`, live at most 400
  days, not lower `min_signing_keys_version`, and, if legacy, accept the
  loaded file keys; if tiered, verify the stored list that counts now with
  its intermediate role and make every configured key active. Run it over
  rpc on the web host before a new root is published.

  While the beta stream is on, the same checks run over its own root and
  newest batch, as rows prefixed `beta:`.
  """
  alias Portal.Precompiled.{Batch, Beta, BetaBatch, Keys, Root, Roots, Signer, SigningKeys}

  @warn_days 90
  @error_days 30
  @cap_seconds 400 * 86_400
  @skew_seconds 300
  @list_warn_days 14
  @list_error_days 7
  @migration "migration mode: the served root has no intermediate role; " <>
               "KMS signatures checked against the stored list only"

  @type level :: :ok | :warning | :error
  @type t :: %{
          level: level(),
          root_version: pos_integer() | nil,
          root_expires: DateTime.t() | nil,
          problems: [{:warning | :error, String.t()}]
        }

  @spec status(DateTime.t()) :: t()
  def status(now \\ DateTime.utc_now()) do
    case Roots.latest() do
      {:ok, version, _bytes, root} ->
        report(
          version,
          root,
          expiry(version, root, now) ++
            signing(version, root, now) ++
            SigningKeys.health(root, version) ++
            node_rows(now) ++ break_glass() ++ beta_rows(now)
        )

      {:error, why} ->
        report(nil, nil, [{:error, "no served root: " <> why}])
    end
  end

  @spec candidate(binary(), DateTime.t()) :: t()
  def candidate(bytes, now \\ DateTime.utc_now()) when is_binary(bytes) do
    with {:ok, served_version, _served_bytes, served} <- Roots.latest(),
         {:ok, root, _payload} <- Root.verify_self(bytes) do
      version = root["version"]

      follows =
        cond do
          version != served_version + 1 ->
            [{:error, "candidate is version #{inspect(version)}, not #{served_version + 1}"}]

          Root.follows(bytes, served) == :error ->
            [
              {:error,
               "candidate does not follow root version #{served_version}: " <>
                 "not signed to its root role's threshold"}
            ]

          true ->
            []
        end

      report(
        version,
        root,
        follows ++
          min_version(served, root) ++
          dates(root, now) ++
          expiry(version, root, now) ++
          candidate_signing(version, root, served, now) ++ SigningKeys.health(root, version)
      )
    else
      {:error, why} when is_binary(why) -> report(nil, nil, [{:error, "no served root: " <> why}])
      :error -> report(nil, nil, [{:error, "candidate does not verify under its own root role"}])
    end
  end

  defp report(version, root, problems) do
    level =
      cond do
        Enum.any?(problems, &match?({:error, _}, &1)) -> :error
        problems != [] -> :warning
        true -> :ok
      end

    %{
      level: level,
      root_version: version,
      root_expires: root && instant(root["expires"]),
      problems: problems
    }
  end

  defp expiry(version, root, now) do
    case instant(root["expires"]) do
      nil ->
        [{:error, "root version #{version} has no readable expiry"}]

      expires ->
        days = DateTime.diff(expires, now, :day)

        cond do
          DateTime.compare(expires, now) != :gt ->
            [
              {:error,
               "root version #{version} expired at #{DateTime.to_iso8601(expires)}: every client compiles from source"}
            ]

          days < @error_days ->
            [{:error, "root version #{version} expires in #{days} days: sign the next root now"}]

          days < @warn_days ->
            [{:warning, "root version #{version} expires in #{days} days: sign the next root"}]

          true ->
            []
        end
    end
  end

  # Clients keep the highest value of every root they adopted; a lower one is an operator slip.
  defp min_version(served, root) do
    {from, to} = {Root.min_signing_keys_version(served), Root.min_signing_keys_version(root)}

    if to < from,
      do: [{:error, "candidate lowers min_signing_keys_version from #{from} to #{to}"}],
      else: []
  end

  defp dates(root, now) do
    issued = instant(root["issued"])
    expires = instant(root["expires"])

    cond do
      issued == nil ->
        [{:error, "candidate has no issued time"}]

      expires == nil ->
        []

      DateTime.diff(expires, issued) > @cap_seconds ->
        [{:error, "candidate lives more than 400 days"}]

      DateTime.diff(issued, now) > @skew_seconds ->
        [{:error, "candidate is issued in the future"}]

      true ->
        []
    end
  end

  defp keys(version, root) do
    case {Keys.load_all(), Root.role_keys(root, "batch")} do
      {{:error, :no_key}, _} ->
        [{:error, "no batch signing key loaded (PRECOMPILED_SIGNING_KEY)"}]

      {{:error, {:unreadable, path}}, _} ->
        [{:error, "batch signing key #{Keys.shown_path(path)} is unreadable"}]

      {{:ok, _}, :error} ->
        [{:error, "root version #{version} has no batch role"}]

      {{:ok, loaded}, {:ok, {named, t}}} ->
        {in_role, outside} = Enum.split_with(loaded, &(Map.get(named, &1.keyid) == &1.public))

        below =
          if length(in_role) < t,
            do: [
              {:error,
               "the loaded batch keys (#{Enum.map_join(loaded, ", ", & &1.keyid)}) meet " <>
                 "#{length(in_role)} of #{t} signatures root version #{version}'s batch role needs: " <>
                 "no batch is signed"}
            ],
            else: []

        extra =
          for k <- outside,
              do:
                {:warning,
                 "batch key #{k.keyid} is not in root version #{version}'s batch role " <>
                   "(expected only while a new batch key is introduced)"}

        below ++ extra
    end
  end

  defp signing(version, root, now) do
    case Root.shape(root) do
      :legacy -> keys(version, root) ++ migration(root, now)
      :tiered -> tiered(root, now)
      :unknown -> [neither_shape(version)]
    end
  end

  defp candidate_signing(version, root, served, now) do
    case Root.shape(root) do
      :legacy -> keys(version, root)
      :tiered -> candidate_list(root, served, now)
      :unknown -> [neither_shape(version)]
    end
  end

  defp neither_shape(version),
    do:
      {:error,
       "root version #{version} has neither a batch nor an intermediate role: no batch is signed"}

  # Silent while only file keys sign and no list is stored: today's batches, unchanged.
  # A stored list's dates count from the first one on: it becomes the served list at the switch.
  defp migration(root, now) do
    signers = Signer.configured()
    stored = SigningKeys.newest()
    dates = stored_dates(stored, now)

    if signers == {:ok, []} and stored == :none,
      do: [],
      else: [{:warning, @migration} | dates ++ migration_keys(signers, stored, root)]
  end

  defp stored_dates({:ok, list}, now), do: list_dates(list, now)
  defp stored_dates(_stored, _now), do: []

  defp migration_keys({:error, why}, _stored, _root), do: [{:error, why}]
  defp migration_keys({:ok, []}, _stored, _root), do: []
  defp migration_keys({:ok, _}, :none, _root), do: [{:error, "no signing key list stored"}]

  defp migration_keys({:ok, _}, {:error, why}, _root),
    do: [{:error, "the stored signing key list is unusable: #{why}"}]

  defp migration_keys({:ok, signers}, {:ok, list}, root), do: inactive(signers, list, root)

  defp tiered(root, now), do: tiered_list(root, now) ++ list_fetch(now)

  # The signer's own refusal alerts once the list runs out; this says why no new one arrived.
  defp list_fetch(now) do
    last = SigningKeys.last_fetch_ok()

    cond do
      SigningKeys.url() == nil ->
        [{:warning, "PRECOMPILED_SIGNING_KEYS_URL is unset: no new signing key list is fetched"}]

      DateTime.diff(now, last || node_started()) <= 3600 ->
        []

      true ->
        [
          {:warning,
           "no signing key list fetch succeeded in the past hour (#{fetched_text(last)})"}
        ]
    end
  end

  defp fetched_text(nil), do: "none since this node started"
  defp fetched_text(at), do: "last at #{at |> DateTime.to_iso8601()}"

  defp node_started do
    {up_ms, _} = :erlang.statistics(:wall_clock)
    DateTime.add(DateTime.utc_now(), -up_ms, :millisecond)
  end

  defp tiered_list(root, now) do
    case {SigningKeys.newest_row(), SigningKeys.newest_verified(root)} do
      {nil, _} ->
        [{:error, "no signing key list stored"} | signers_configured()]

      {_row, {:ok, list}} ->
        list_dates(list, now) ++
          list_floor(list, root, "served root") ++ tiered_signers(list, root)

      {row, {:error, _}} ->
        [
          {:error,
           "signing key list version #{row.version} does not verify under the served root: " <>
             why_unverified(row, root)}
          | signers_configured()
        ]
    end
  end

  defp why_unverified(row, root) do
    case SigningKeys.verify(row.body, root) do
      {:error, why} -> why
      {:ok, _} -> "refused"
    end
  end

  defp list_dates(%{version: v, expires: expires}, now) do
    days = DateTime.diff(expires, now, :day)

    cond do
      DateTime.compare(expires, now) != :gt ->
        [{:error, "signing key list version #{v} expired at #{DateTime.to_iso8601(expires)}"}]

      days < @list_error_days ->
        [{:error, "signing key list version #{v} expires in #{days} days"}]

      days < @list_warn_days ->
        [{:warning, "signing key list version #{v} expires in #{days} days"}]

      true ->
        []
    end
  end

  # Clients refuse a list below the root's floor.
  defp list_floor(%{version: v}, root, whose) do
    min = Root.min_signing_keys_version(root)

    if v < min,
      do: [
        {:error,
         "signing key list version #{v} is below the #{whose}'s min_signing_keys_version #{min}"}
      ],
      else: []
  end

  defp signers_configured do
    case Signer.configured() do
      {:ok, []} -> [{:error, "no batch signer configured (PRECOMPILED_KMS_KEYS)"}]
      {:ok, _} -> []
      {:error, why} -> [{:error, why}]
    end
  end

  defp tiered_signers(list, root) do
    case Signer.configured() do
      {:ok, [_ | _] = signers} -> inactive(signers, list, root)
      _ -> signers_configured()
    end
  end

  defp inactive(signers, list, root) do
    usable = SigningKeys.usable_keys(list, root)

    for s <- signers,
        not Map.has_key?(usable, s.keyid),
        do:
          {:error,
           "signing key #{s.keyid} is not active in signing key list version #{list.version}"}
  end

  # The list clients get today must verify under the candidate, or every 1.0 client misses after the switch.
  defp candidate_list(root, served, now) do
    case counted_now(served) do
      {:ok, current} ->
        list_dates(current, now) ++ candidate_verified(current, root)

      {:error, why} ->
        [{:error, why}]
    end
  end

  defp candidate_verified(current, root) do
    case SigningKeys.verify(current.body, root) do
      {:ok, list} ->
        list_floor(list, root, "candidate") ++ candidate_signers(list, root)

      {:error, _} ->
        [
          {:error,
           "the stored signing key list does not verify under the candidate's intermediate role"}
        ]
    end
  end

  defp counted_now(served) do
    cond do
      SigningKeys.newest_row() == nil -> {:error, "no signing key list stored"}
      Root.shape(served) == :tiered -> SigningKeys.newest_verified(served)
      true -> with :none <- SigningKeys.newest(), do: {:error, "no signing key list stored"}
    end
  end

  defp candidate_signers(list, root) do
    case Signer.configured() do
      {:ok, [_ | _] = signers} ->
        usable = SigningKeys.usable_keys(list, root)

        for s <- signers,
            not Map.has_key?(usable, s.keyid),
            do: {:error, "signing key #{s.keyid} is not active under the candidate"}

      _ ->
        signers_configured()
    end
  end

  # Node-local records; a batch stored after one shows the signer recovered.
  defp node_rows(now) do
    newest = newest_batch(Batch)

    batch_age(newest, now, {3600, 6 * 3600}, "newest batch is") ++
      recent("last batch refusal", Signer.last_refusal(), newest, now) ++
      recent("last KMS error", Signer.Kms.last_error(), newest, now)
  end

  defp newest_batch(resource) do
    resource
    |> Ash.Query.select([:sequence, :issued_at])
    |> Ash.Query.sort(sequence: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(domain: Portal.Precompiled)
    |> List.first()
  end

  defp batch_age(newest, now, {warn, error}, label) do
    age = newest && DateTime.diff(now, newest.issued_at)

    cond do
      age == nil -> []
      age > error -> [{:error, "#{label} #{div(age, 3600)} hours old"}]
      age > warn -> [{:warning, "#{label} #{div(age, 60)} minutes old"}]
      true -> []
    end
  end

  # The beta stream's own root and hourly batches; no rows while it is off.
  defp beta_rows(now) do
    with true <- Beta.enabled?(),
         {:ok, version, _bytes, root} <- Roots.latest(:beta) do
      newest = newest_batch(BetaBatch)

      age =
        if newest,
          do: batch_age(newest, now, {2 * 3600, 6 * 3600}, "newest batch is"),
          else: [{:warning, "no batch yet"}]

      Enum.map(
        expiry(version, root, now) ++ SigningKeys.health(root, version) ++ age,
        &beta_row/1
      )
    else
      _ -> []
    end
  end

  defp beta_row({level, text}), do: {level, "beta: " <> text}

  defp recent(_what, nil, _newest, _now), do: []

  defp recent(what, {at, why}, newest, now), do: recent(what, {at, why, :error}, newest, now)

  defp recent(what, {at, why, level}, newest, now) do
    cond do
      DateTime.compare(at, DateTime.add(now, -3600)) == :lt -> []
      level == :warning -> [{:warning, line(what, at, why)}]
      newest && DateTime.compare(newest.issued_at, at) == :gt -> [{:warning, line(what, at, why)}]
      true -> [{:error, line(what, at, why)}]
    end
  end

  defp line(what, at, why),
    do: "#{what} at #{at |> DateTime.truncate(:second) |> DateTime.to_iso8601()}: #{why}"

  # Red while set at all: a stale date means the operator has yet to remove it.
  defp break_glass do
    case Application.get_env(:portal, Signer, [])[:break_glass] do
      date when is_binary(date) and date != "" ->
        [{:error, "break-glass signer in use (PRECOMPILED_BREAK_GLASS)"}]

      _ ->
        []
    end
  end

  defp instant(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp instant(_), do: nil
end
