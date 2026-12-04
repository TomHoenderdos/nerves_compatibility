defmodule Portal.Precompiled.RootCosign do
  @moduledoc """
  One step of the move from the single online key to offline root keys, run
  by an operator over rpc on the host that holds the online root key: that
  key's signature over the next root's payload, so the new root chains from
  the root every released client ships. Returns only `{"keyid", "sig"}` as
  JSON; the private key never leaves its file.

  It signs only when the payload file's sha256 is the one the operator
  passes (computed where the payload was drafted and reviewed), the payload
  is the served root's next version with an `issued` time at most 300 s
  ahead and a lifetime of at most 400 days, a loaded key is in the served
  root's `root` role, and the payload names that key nowhere: after this
  signature the key has no role in any root that follows.

  Delete this module once that key is destroyed.
  """
  alias Portal.Precompiled.{Keys, Root, Roots}

  @cap_seconds 400 * 86_400
  @skew_seconds 300
  @max_bytes 65_536

  @spec sign_file(Path.t(), String.t(), DateTime.t()) :: {:ok, String.t()} | {:error, String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  # The path is the operator's rpc argument, not a request.
  def sign_file(path, expected_sha256, now \\ DateTime.utc_now()) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <- File.lstat(path),
         {:ok, payload} <- File.read(path),
         :ok <- digest(payload, expected_sha256),
         {:ok, %{} = next} <- JSON.decode(payload),
         {:ok, served_version, _bytes, served} <- Roots.latest(),
         :ok <- next_version(next, served_version),
         :ok <- dates(next, now),
         {:ok, key} <- root_key(served, served_version),
         :ok <- not_named(next, key) do
      sig = :crypto.sign(:eddsa, :none, payload, [key.private, :ed25519])

      {:ok,
       JSON.encode!(%{"keyid" => key.keyid, "sig" => Base.url_encode64(sig, padding: false)})}
    else
      {:error, why} when is_binary(why) ->
        {:error, why}

      {:ok, %File.Stat{}} ->
        {:error, "#{path} is not a regular file of at most #{@max_bytes} bytes"}

      _ ->
        {:error, "#{path} is unreadable or not a root payload"}
    end
  end

  defp digest(payload, expected) do
    sha = Base.encode16(:crypto.hash(:sha256, payload), case: :lower)

    if sha == expected,
      do: :ok,
      else: {:error, "the payload's sha256 is #{sha}, not the reviewed #{expected}"}
  end

  defp next_version(%{"version" => v}, served) when v == served + 1, do: :ok

  defp next_version(next, served),
    do: {:error, "the payload is version #{inspect(next["version"])}, not #{served + 1}"}

  defp dates(next, now) do
    with {:ok, issued, _} <- DateTime.from_iso8601(to_string(next["issued"])),
         {:ok, expires, _} <- DateTime.from_iso8601(to_string(next["expires"])) do
      cond do
        DateTime.diff(issued, now) > @skew_seconds ->
          {:error, "the payload is issued in the future"}

        DateTime.diff(expires, issued) > @cap_seconds ->
          {:error, "the payload lives more than 400 days"}

        DateTime.diff(expires, issued) <= 0 ->
          {:error, "the payload expires before it is issued"}

        true ->
          :ok
      end
    else
      _ -> {:error, "the payload has no readable issued and expires times"}
    end
  end

  defp root_key(served, version) do
    with {:ok, keys} <- Keys.load_all(),
         {:ok, {named, _t}} <- Root.role_keys(served, "root"),
         %{} = key <- Enum.find(keys, &(Map.get(named, &1.keyid) == &1.public)) do
      {:ok, key}
    else
      _ -> {:error, "no loaded key is in root version #{version}'s root role"}
    end
  end

  # A role can count a key only through `keys` (`Root.role_keys/2`), so a
  # payload whose `keys` lacks this keyid gives it no role.
  defp not_named(next, key) do
    if is_map(next["keys"]) and Map.has_key?(next["keys"], key.keyid),
      do: {:error, "the payload names #{key.keyid}: the key signing it must have no role in it"},
      else: :ok
  end
end
