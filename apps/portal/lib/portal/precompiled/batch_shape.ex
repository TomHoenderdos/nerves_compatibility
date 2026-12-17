defmodule Portal.Precompiled.BatchShape do
  @moduledoc """
  The batch payload shape the signer accepts before it asks for a
  signature: at most 8 MiB (the client's cap); a JSON object with
  `version` 1, an integer `sequence` of at least 1, ISO-8601 `issued` and
  `expires`, and `manifests` a map of Hex package name to 64 lowercase hex.
  Optional: `content` (https origins, `Portal.Precompiled.Content.origin?/1`),
  `systems` (64 hex), `release_index` (format 1: shards of two hex digits
  and modules, each naming 64 hex) and `otp_compiler_floors` (a map with
  string keys). A `manifests_v2` key is refused; any other key passes, as
  the client ignores keys it does not know.

  Stricter than the client where the client ignores a malformed optional
  field: a portal that renders one has a bug, and signing it would hide it.
  Each error names its field.
  """
  alias Portal.Precompiled.Content

  @max_bytes 8_388_608
  @name ~r/\A[a-z][a-z0-9_]*\z/
  @sha ~r/\A[0-9a-f]{64}\z/
  @shard ~r/\A[0-9a-f]{2}\z/

  @doc "Whether `name` may key `manifests`: a lowercase Hex name, as the client requires."
  @spec package_name?(term()) :: boolean()
  def package_name?(name), do: is_binary(name) and name =~ @name

  @spec check(term()) :: {:ok, map()} | {:error, String.t()}
  def check(payload) when is_binary(payload) and byte_size(payload) > @max_bytes,
    do: {:error, "batch payload over 8 MiB"}

  def check(payload) when is_binary(payload) do
    case JSON.decode(payload) do
      {:ok, %{} = doc} -> fields(doc)
      _ -> {:error, "batch payload: not a JSON object"}
    end
  end

  def check(_payload), do: {:error, "batch payload: not a binary"}

  defp fields(doc) do
    checks = [
      {"manifests_v2", not Map.has_key?(doc, "manifests_v2")},
      {"version", doc["version"] === 1},
      {"sequence", is_integer(doc["sequence"]) and doc["sequence"] >= 1},
      {"issued", instant?(doc["issued"])},
      {"expires", instant?(doc["expires"])},
      {"manifests", manifests?(doc["manifests"])},
      {"content", optional(doc, "content", &content?/1)},
      {"systems", optional(doc, "systems", &sha?/1)},
      {"release_index", optional(doc, "release_index", &release_index?/1)},
      {"otp_compiler_floors", optional(doc, "otp_compiler_floors", &floors?/1)}
    ]

    case Enum.find(checks, &(elem(&1, 1) != true)) do
      nil -> {:ok, doc}
      {field, _} -> {:error, "batch payload: #{field}"}
    end
  end

  defp optional(doc, key, fun), do: not Map.has_key?(doc, key) or fun.(doc[key])

  defp instant?(s) when is_binary(s), do: match?({:ok, _, _}, DateTime.from_iso8601(s))
  defp instant?(_), do: false

  defp sha?(s), do: is_binary(s) and s =~ @sha

  defp manifests?(m) when is_map(m),
    do: Enum.all?(m, fn {k, v} -> package_name?(k) and sha?(v) end)

  defp manifests?(_), do: false

  defp content?(list) when is_list(list),
    do: Enum.all?(list, &(is_binary(&1) and Content.origin?(&1)))

  defp content?(_), do: false

  defp release_index?(%{"format" => 1, "shards" => shards, "modules" => modules})
       when is_map(shards) and is_map(modules) do
    Enum.all?(shards, fn {k, v} -> is_binary(k) and k =~ @shard and sha?(v) end) and
      Enum.all?(modules, fn {k, v} -> is_binary(k) and sha?(v) end)
  end

  defp release_index?(_), do: false

  defp floors?(m) when is_map(m), do: Enum.all?(Map.keys(m), &is_binary/1)
  defp floors?(_), do: false
end
