defmodule Portal.Precompiled.Roots do
  @moduledoc """
  The chain of signed root documents this portal serves, committed to the
  repository as `priv/precompiled/roots/{N}.json` (N = 1, 2, ... without a
  gap), each the envelope exactly as the offline ceremony signed it
  (`ops/precompiled-root.exs`). `root.json` is the highest N. Root
  documents are public, and the portal never writes one: a new root arrives
  in a commit.

  `config :portal, Portal.Precompiled.Roots, dir:` points tests and local
  development at another directory. Production never sets it:
  `config/runtime.exs` reads `PRECOMPILED_ROOTS_DIR` outside `:prod` only.
  """

  @name ~r/\A([1-9][0-9]{0,5})\.json\z/
  @max_bytes 65_536

  @type stream :: Portal.Precompiled.Stream.t()

  @spec dir() :: Path.t()
  def dir do
    case Application.get_env(:portal, __MODULE__, [])[:dir] do
      dir when is_binary(dir) -> dir
      _ -> Application.app_dir(:portal, "priv/precompiled/roots")
    end
  end

  @doc "Where the next root waits: only the beta stream reads it, never the official chain."
  @spec next_dir() :: Path.t()
  def next_dir do
    case Application.get_env(:portal, __MODULE__, [])[:next_dir] do
      dir when is_binary(dir) -> dir
      _ -> Application.app_dir(:portal, "priv/precompiled/roots_next")
    end
  end

  @doc """
  Every root, ascending: `{version, envelope bytes, decoded payload}`. An
  error names what is wrong: no root, a gap, or a file that is not a root
  envelope of the version its name says. Signatures are not checked here:
  the directory ships with the release, and CI folds it
  (`ops/precompiled-root.exs verify`).
  """
  @spec all(stream()) :: {:ok, [{pos_integer(), binary(), map()}]} | {:error, String.t()}
  def all(stream \\ :official)

  def all(:official) do
    with {:ok, versions} <- versions(dir()) do
      read_all(Enum.map(versions, &{&1, dir()}))
    end
  end

  # The beta chain is the official one plus roots_next/, which may be empty or missing.
  def all(:beta) do
    with {:ok, official} <- versions(dir()),
         {:ok, next} <- next_versions(),
         [] <- Enum.filter(next, &(&1 in official)) do
      read_all(Enum.map(official, &{&1, dir()}) ++ Enum.map(next, &{&1, next_dir()}))
    else
      [dup | _] -> {:error, "root #{dup} is in both #{dir()} and #{next_dir()}"}
      {:error, _} = error -> error
    end
  end

  defp read_all(entries) do
    entries = Enum.sort(entries)

    with :ok <- contiguous(Enum.map(entries, &elem(&1, 0))),
         {:ok, list} <- Enum.reduce_while(entries, {:ok, []}, &read_into/2) do
      {:ok, Enum.reverse(list)}
    end
  end

  defp read_into({v, from}, {:ok, acc}) do
    case read(v, from) do
      {:ok, bytes, root} -> {:cont, {:ok, [{v, bytes, root} | acc]}}
      {:error, why} -> {:halt, {:error, why}}
    end
  end

  @doc "The served root: the highest version, its envelope bytes and decoded payload."
  @spec latest(stream()) :: {:ok, pos_integer(), binary(), map()} | {:error, String.t()}
  def latest(stream \\ :official) do
    with {:ok, all} <- all(stream) do
      {v, bytes, root} = List.last(all)
      {:ok, v, bytes, root}
    end
  end

  @doc "The envelope bytes of root `version`; `:error` when there is none or the chain is broken."
  @spec get(term(), stream()) :: {:ok, binary()} | :error
  def get(version, stream \\ :official)

  def get(version, stream) when is_integer(version) and version > 0 do
    with {:ok, all} <- all(stream),
         {^version, bytes, _root} <- List.keyfind(all, version, 0) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  def get(_version, _stream), do: :error

  # sobelow_skip ["Traversal.FileModule"]
  # The directory is this application's priv dir, or test and dev config; never a request.
  defp versions(from) do
    case File.ls(from) do
      {:ok, names} -> numbered(names, from)
      {:error, reason} -> {:error, "cannot list #{from}: #{:file.format_error(reason)}"}
    end
  end

  defp numbered(names, from) do
    case numbers(names) do
      [] -> {:error, "no root in #{from}"}
      vs -> {:ok, vs}
    end
  end

  defp numbers(names),
    do:
      for(name <- names, [_, n] <- [Regex.run(@name, name)], do: String.to_integer(n))
      |> Enum.sort()

  # sobelow_skip ["Traversal.FileModule"]
  # The directory is this application's priv dir, or test and dev config; never a request.
  defp next_versions do
    case File.ls(next_dir()) do
      {:ok, names} -> {:ok, numbers(names)}
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, "cannot list #{next_dir()}: #{:file.format_error(reason)}"}
    end
  end

  defp contiguous(vs) do
    if vs == Enum.to_list(1..length(vs)),
      do: :ok,
      else: {:error, "root versions are not 1..#{length(vs)} without a gap: #{inspect(vs)}"}
  end

  # sobelow_skip ["Traversal.FileModule"]
  # `version` is an integer from the listing above, joined to a configured dir.
  defp read(version, from) do
    path = Path.join(from, "#{version}.json")

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, %{"payload" => p}} when is_binary(p) <- JSON.decode(bytes),
         {:ok, payload} <- Base.url_decode64(p, padding: false),
         {:ok, %{"version" => ^version} = root} <- JSON.decode(payload) do
      {:ok, bytes, root}
    else
      _ -> {:error, "#{version}.json is not a root envelope of version #{version}"}
    end
  end
end
