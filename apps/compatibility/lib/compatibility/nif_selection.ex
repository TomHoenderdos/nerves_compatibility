defmodule Compatibility.NifSelection do
  @moduledoc """
  The one upstream archive a host-native build's NIF downloader selected
  (B1, exact-origin builds), shared by the worker that records it
  (`NccWorker.HostNative`), the portal that checks it at ingest and
  re-fetches its URL (`Portal.HostNative.OriginCheck`), and, copied, the
  client.

  A downloader picks the archive by name from what the compile read: the
  target triple (`:erlang.system_info(:system_architecture)` and the
  `TARGET_*` variables), the VM's NIF version, a variant, the package
  version. The name says what it picked:

    * rustler_precompiled: `lib<crate>-v<version>-nif-<nif>-<target>[--<variant>].so.tar.gz`;
    * elixir_make (its precompilers): `<app>-nif-<nif>-<target>-<version>.tar.gz`.

  `parse/1` reads a name back into `%{"downloader", "base", "version", "nif",
  "target", "variant"}` (Linux shared objects only: phase 1 builds glibc
  Linux triples). A selection (`of/2`) is
  `%{"downloader", "archive", "archive_sha256", "nif", "target", "variant",
  "url"}`: the archive every origin of the build names, what its name says,
  and the one `https` URL the downloader fetched it from (`url?/2`), which
  the portal fetches again to see that the archive is still the one the
  package's checksum file pins.

  `check/1` is the exact-origin rule a build passes before anything
  serves it by default: a well-formed selection whose fields its archive
  name makes, the archive and sum every origin names, and exactly one
  `system_info` compile input each for `system_architecture` and
  `nif_version` whose values are the build's own (`Compatibility.CompileInputs`),
  and an `env` item recorded unset for each `TARGET_*` variable the downloader
  overrides its target by (`target_variables/1`).
  """

  alias Compatibility.CompileInputs

  @sha ~r/\A[0-9a-f]{64}\z/
  @rustler ~r/\Alib(?<base>[A-Za-z0-9_.+-]+?)-v(?<version>[0-9][0-9A-Za-z.+-]*?)-nif-(?<nif>[0-9]+\.[0-9]+)-(?<target>[a-z0-9_]+(?:-[a-z0-9_.]+){1,3}?)(?:--(?<variant>[A-Za-z0-9_]+))?\.so\.tar\.gz\z/
  @elixir_make ~r/\A(?<base>[a-z][a-z0-9_]*)-nif-(?<nif>[0-9]+\.[0-9]+)-(?<target>[a-z0-9_]+(?:-[a-z0-9_.]+){1,3}?)-(?<version>[0-9][0-9A-Za-z.+-]*)\.tar\.gz\z/
  @max_name_bytes 255
  @max_url_bytes 2048
  @keys ["archive", "archive_sha256", "downloader", "nif", "target", "url", "variant"]

  @doc "What a downloader's archive name says it selected, or `:error`."
  @spec parse(term()) :: {:ok, %{String.t() => String.t() | nil}} | :error
  def parse(name) when is_binary(name) and byte_size(name) <= @max_name_bytes do
    cond do
      captures = Regex.named_captures(@rustler, name) ->
        {:ok, parsed("rustler_precompiled", captures)}

      captures = Regex.named_captures(@elixir_make, name) ->
        {:ok, parsed("elixir_make", Map.put(captures, "variant", ""))}

      true ->
        :error
    end
  end

  def parse(_name), do: :error

  defp parsed(downloader, captures) do
    %{
      "downloader" => downloader,
      "base" => captures["base"],
      "version" => captures["version"],
      "nif" => captures["nif"],
      "target" => captures["target"],
      "variant" => if(captures["variant"] == "", do: nil, else: captures["variant"])
    }
  end

  @doc """
  The selection of a build whose native files have `origins`
  (`Compatibility.NifOrigin.verify/3`), from the URLs its downloader fetched
  (`urls`, in any order, each counted once): `{:ok, selection}`, or
  `{:error, reason}` when the files come from no archive or more than one,
  the archive's name is no downloader's, or not exactly one plain `https`
  URL ends in it.
  """
  @spec of([map()], [term()]) :: {:ok, map()} | {:error, String.t()}
  def of(origins, urls) when is_list(origins) and is_list(urls) do
    archives = origins |> Enum.map(&{&1["archive"], &1["archive_sha256"]}) |> Enum.uniq()

    with {:ok, {archive, sum}} <- one_archive(archives),
         {:ok, parsed} <- parse_selected(archive),
         {:ok, url} <- one_url(urls, archive) do
      {:ok,
       %{
         "downloader" => parsed["downloader"],
         "archive" => archive,
         "archive_sha256" => sum,
         "nif" => parsed["nif"],
         "target" => parsed["target"],
         "variant" => parsed["variant"],
         "url" => url
       }}
    end
  end

  defp one_archive([]), do: {:error, "no downloaded archive to select"}

  defp one_archive([{archive, sum}]) when is_binary(archive) and is_binary(sum),
    do: {:ok, {archive, sum}}

  defp one_archive(archives) do
    names = archives |> Enum.map(&inspect(elem(&1, 0))) |> Enum.sort() |> Enum.join(", ")
    {:error, "native files from more than one archive: " <> names}
  end

  defp parse_selected(archive) do
    case parse(archive) do
      {:ok, parsed} -> {:ok, parsed}
      :error -> {:error, "archive name no downloader makes: " <> inspect(archive)}
    end
  end

  defp one_url(urls, archive) do
    case urls |> Enum.filter(&url?(&1, archive)) |> Enum.uniq() do
      [url] -> {:ok, url}
      [] -> {:error, "no download URL of the selected archive"}
      _ -> {:error, "more than one download URL of the selected archive"}
    end
  end

  @doc """
  Whether `url` is a plain `https` URL whose last path segment is `archive`:
  a DNS host name (no IP literal), port 443, no userinfo, query or
  fragment, printable, at most 2048 bytes. Only such a URL is recorded and
  fetched again: it carries no credential into a public manifest.
  """
  @spec url?(term(), term()) :: boolean()
  def url?(url, archive) when is_binary(url) and is_binary(archive) do
    with true <- byte_size(url) <= @max_url_bytes and String.printable?(url),
         false <- String.match?(url, ~r/[\s\\]/),
         %URI{scheme: "https", host: host, port: 443, userinfo: nil, query: nil, fragment: nil} =
           uri <- URI.parse(url),
         true <- host_name?(host),
         path when is_binary(path) <- uri.path do
      last = path |> String.split("/") |> List.last()
      URI.decode(last) == archive
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def url?(_url, _archive), do: false

  # A DNS name: dot-separated labels of letters, digits and hyphens, at
  # least one letter in the last; never an IPv4 or IPv6 literal.
  defp host_name?(host) when is_binary(host) and byte_size(host) in 1..253 do
    labels = String.split(host, ".")

    Enum.all?(labels, &Regex.match?(~r/\A[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/, &1)) and
      Regex.match?(~r/[A-Za-z]/, List.last(labels))
  end

  defp host_name?(_host), do: false

  @doc "Whether `selection` has exactly a selection's keys, each of its shape."
  @spec valid?(term()) :: boolean()
  def valid?(%{} = selection) do
    Enum.sort(Map.keys(selection)) == @keys and
      selection["downloader"] in ["rustler_precompiled", "elixir_make"] and
      is_binary(selection["archive_sha256"]) and Regex.match?(@sha, selection["archive_sha256"]) and
      is_binary(selection["nif"]) and is_binary(selection["target"]) and
      (is_nil(selection["variant"]) or is_binary(selection["variant"])) and
      url?(selection["url"], selection["archive"])
  end

  def valid?(_selection), do: false

  @doc """
  The exact-origin rule over a build map (`"selection"`, `"origins"`,
  `"compile_inputs"`, `"nif_version"`, `"system_architecture"`): `:ok`, or
  `{:error, reason}` naming the first part that fails.
  """
  @spec check(map()) :: :ok | {:error, String.t()}
  def check(build) do
    selection = build["selection"]

    with :ok <- present(selection),
         :ok <- if(valid?(selection), do: :ok, else: {:error, "records a malformed selection"}),
         :ok <- named(selection),
         :ok <- origins(selection, build["origins"]),
         {:ok, arch} <- read(build["compile_inputs"], "system_architecture"),
         {:ok, nif} <- read(build["compile_inputs"], "nif_version"),
         :ok <- own("nif_version", nif, build["nif_version"]),
         :ok <- own("system_architecture", arch, build["system_architecture"]) do
      targets(selection["downloader"], build["compile_inputs"])
    end
  end

  # F9: the variables the downloader overrides its target by, each read and
  # recorded unset on the builder (a host value of `:error`): a build whose
  # record lacks one could have missed a user who sets it.
  @unset :error |> :erlang.term_to_binary([:deterministic]) |> Base.url_encode64(padding: false)
  @targets %{
    "rustler_precompiled" => ~w(TARGET_ARCH TARGET_VENDOR TARGET_OS TARGET_ABI),
    "elixir_make" => ~w(TARGET_ARCH TARGET_OS TARGET_ABI)
  }

  @doc "The `TARGET_*` variables a downloader's exact record must hold unset."
  @spec target_variables(String.t()) :: [String.t()]
  def target_variables(downloader), do: Map.get(@targets, downloader, [])

  defp targets(downloader, inputs) do
    unset =
      for %{"kind" => "env", "name" => name, "value" => @unset, "set_by" => "host"} = item <-
            inputs,
          map_size(item) == 4,
          into: MapSet.new(),
          do: name

    case Enum.find(target_variables(downloader), &(not MapSet.member?(unset, &1))) do
      nil -> :ok
      name -> {:error, "records no unset #{name} read"}
    end
  end

  @doc "Whether `check/1` passes."
  @spec exact?(map()) :: boolean()
  def exact?(build), do: check(build) == :ok

  defp present(nil), do: {:error, "records no selection"}
  defp present(_selection), do: :ok

  defp named(selection) do
    case parse(selection["archive"]) do
      {:ok, parsed} ->
        if Map.take(parsed, ["downloader", "nif", "target", "variant"]) ==
             Map.take(selection, ["downloader", "nif", "target", "variant"]),
           do: :ok,
           else: {:error, "records a selection its archive name does not make"}

      :error ->
        {:error, "records a selection its archive name does not make"}
    end
  end

  # Every origin names the selected archive with its sum, and there is one.
  defp origins(selection, [_ | _] = origins) do
    if Enum.all?(origins, fn origin ->
         is_map(origin) and origin["archive"] == selection["archive"] and
           origin["archive_sha256"] == selection["archive_sha256"]
       end),
       do: :ok,
       else: {:error, "selects an archive its origins do not name"}
  end

  defp origins(_selection, _origins), do: {:error, "selects an archive its origins do not name"}

  defp read(inputs, key) when is_list(inputs) do
    case for(%{"kind" => "system_info", "key" => ^key, "value" => value} <- inputs, do: value) do
      [value] ->
        if CompileInputs.system_info_value?(value),
          do: {:ok, value},
          else: {:error, "records a malformed #{key} read"}

      [] ->
        {:error, "records no #{key} read"}

      _ ->
        {:error, "records #{key} twice"}
    end
  end

  defp read(_inputs, key), do: {:error, "records no #{key} read"}

  defp own(_key, value, value) when is_binary(value), do: :ok
  defp own(key, _read, _own), do: {:error, "records a #{key} read that is not its VM's"}
end
