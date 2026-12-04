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

  @spec dir() :: Path.t()
  def dir do
    case Application.get_env(:portal, __MODULE__, [])[:dir] do
      dir when is_binary(dir) -> dir
      _ -> Application.app_dir(:portal, "priv/precompiled/roots")
    end
  end

  @doc """
  Every root, ascending: `{version, envelope bytes, decoded payload}`. An
  error names what is wrong: no root, a gap, or a file that is not a root
  envelope of the version its name says. Signatures are not checked here:
  the directory ships with the release, and CI folds it
  (`ops/precompiled-root.exs verify`).
  """
  @spec all() :: {:ok, [{pos_integer(), binary(), map()}]} | {:error, String.t()}
  def all do
    with {:ok, versions} <- versions(),
         :ok <- contiguous(versions) do
      versions
      |> Enum.reduce_while({:ok, []}, fn v, {:ok, acc} ->
        case read(v) do
          {:ok, bytes, root} -> {:cont, {:ok, [{v, bytes, root} | acc]}}
          {:error, why} -> {:halt, {:error, why}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end
  end

  @doc "The served root: the highest version, its envelope bytes and decoded payload."
  @spec latest() :: {:ok, pos_integer(), binary(), map()} | {:error, String.t()}
  def latest do
    with {:ok, all} <- all() do
      {v, bytes, root} = List.last(all)
      {:ok, v, bytes, root}
    end
  end

  @doc "The envelope bytes of root `version`; `:error` when there is none or the chain is broken."
  @spec get(term()) :: {:ok, binary()} | :error
  def get(version) when is_integer(version) and version > 0 do
    with {:ok, all} <- all(),
         {^version, bytes, _root} <- List.keyfind(all, version, 0) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  def get(_version), do: :error

  # sobelow_skip ["Traversal.FileModule"]
  # The directory is this application's priv dir, or test and dev config; never a request.
  defp versions do
    case File.ls(dir()) do
      {:ok, names} ->
        case for(name <- names, [_, n] <- [Regex.run(@name, name)], do: String.to_integer(n)) do
          [] -> {:error, "no root in #{dir()}"}
          vs -> {:ok, Enum.sort(vs)}
        end

      {:error, reason} ->
        {:error, "cannot list #{dir()}: #{:file.format_error(reason)}"}
    end
  end

  defp contiguous(vs) do
    if vs == Enum.to_list(1..length(vs)),
      do: :ok,
      else: {:error, "root versions are not 1..#{length(vs)} without a gap: #{inspect(vs)}"}
  end

  # sobelow_skip ["Traversal.FileModule"]
  # `version` is an integer from the listing above, joined to the configured dir.
  defp read(version) do
    path = Path.join(dir(), "#{version}.json")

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
