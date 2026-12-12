defmodule Portal.Precompiled.Health do
  @moduledoc """
  Whether the trust chain this portal serves works: the served root's
  expiry (a warning below 90 days, an error below 30), and whether the
  loaded batch keys meet its batch role (an error below the threshold, a
  warning for a loaded key the role does not name, which is expected only
  while a new batch key is introduced). Under a tiered root, a warning per
  stored signing key list that is refused or that its intermediate keys do
  not sign (`Portal.Precompiled.SigningKeys.health/2`). The admin Overview
  shows it.

  `candidate/2` runs the same checks on a root not yet committed, the next
  version: it must follow the served root, carry `issued`, live at most 400
  days, not lower `min_signing_keys_version`, and accept the loaded keys. Run it over rpc on the web host before
  a new root is published.
  """
  alias Portal.Precompiled.{Keys, Root, Roots, SigningKeys}

  @warn_days 90
  @error_days 30
  @cap_seconds 400 * 86_400
  @skew_seconds 300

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
          expiry(version, root, now) ++ keys(version, root) ++ SigningKeys.health(root, version)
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
          expiry(version, root, now) ++ keys(version, root) ++ SigningKeys.health(root, version)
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

  defp instant(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp instant(_), do: nil
end
