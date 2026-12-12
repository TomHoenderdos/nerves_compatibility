defmodule Portal.Precompiled.Keys do
  @moduledoc """
  The portal's online Ed25519 batch keys: generation, the key file, and the
  keyid convention (hex SHA-256 of the 32 public key bytes). The paths come
  from `config :portal, :precompiled_signing, key_paths:`
  (`PRECOMPILED_SIGNING_KEY`: one path, or several separated by commas,
  which all sign every batch while a new batch key is introduced). None of
  them signs roots: the root keys are offline (`ops/precompiled-root.exs`).
  """

  @type t :: %{keyid: String.t(), public: binary(), private: binary()}

  @spec generate() :: t()
  def generate do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    %{keyid: keyid(public), public: public, private: private}
  end

  @spec keyid(binary()) :: String.t()
  def keyid(public) when byte_size(public) == 32,
    do: Base.encode16(:crypto.hash(:sha256, public), case: :lower)

  @doc "Lowercase hex SHA-256 of key bytes of any length (a P-256 key's 91-byte DER)."
  @spec keyid_of(binary()) :: String.t()
  def keyid_of(bytes) when is_binary(bytes),
    do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  @spec write!(Path.t(), t()) :: :ok
  # sobelow_skip ["Traversal.FileModule"]
  # Path and directory come from PRECOMPILED_SIGNING_KEY config, not a request.
  def write!(path, %{public: public, private: private}) do
    dir = Path.dirname(path)

    # Only a directory made here is narrowed to 0700; an existing one (an
    # operator's home, say) keeps its mode.
    unless File.dir?(dir) do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    json =
      JSON.encode!(%{"type" => "ed25519", "public" => b64(public), "private" => b64(private)})

    File.touch!(path)
    File.chmod!(path, 0o600)
    File.write!(path, json)
    :ok
  end

  @doc """
  The configured batch key paths: a list, or the raw `PRECOMPILED_SIGNING_KEY`
  value, which `config/runtime.exs` passes as it is because it runs before
  this module is loaded on every node (a builder agent's included).
  """
  @spec key_paths() :: [Path.t()]
  def key_paths do
    case Application.get_env(:portal, :precompiled_signing, [])[:key_paths] do
      paths when is_list(paths) -> paths
      value when is_binary(value) -> parse_paths(value)
      _ -> []
    end
  end

  @doc "`PRECOMPILED_SIGNING_KEY` as paths: split on commas, trimmed, blanks and repeats dropped."
  @spec parse_paths(String.t() | nil) :: [Path.t()]
  def parse_paths(nil), do: []

  def parse_paths(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc """
  A configured key path as it may appear in a log or on the admin page:
  quoted when it looks like a path, else `<hidden>`, since it may be key
  material pasted where a path belongs. Path-like: starts with `/`, `./`,
  `../` or `~/`; no whitespace, JSON, `private`, `=` or `+` (standard
  base64 padding and alphabet); no run of 32 or more base64url characters
  that mixes upper case, lower case and digits, as random key bytes do.
  """
  @spec shown_path(String.t()) :: String.t()
  def shown_path(path) do
    path_like? =
      String.starts_with?(path, ["/", "./", "../", "~/"]) and
        not String.contains?(path, ["{", "}", "\"", "private", "=", "+"]) and
        not Regex.match?(~r/\s/, path) and
        not Enum.any?(Regex.scan(~r/[A-Za-z0-9_-]{32,}/, path), fn [run] -> random?(run) end)

    if path_like?, do: inspect(path), else: "<hidden>"
  end

  defp random?(run),
    do: run =~ ~r/[A-Z]/ and run =~ ~r/[a-z]/ and run =~ ~r/[0-9]/

  @doc """
  Every configured key, in configured order. One unreadable key fails the
  whole load: signing with fewer keys than configured could leave out the
  one clients need.
  """
  @spec load_all() :: {:ok, [t()]} | {:error, :no_key | {:unreadable, Path.t()}}
  def load_all do
    case key_paths() do
      [] ->
        {:error, :no_key}

      paths ->
        with {:ok, keys} <- Enum.reduce_while(paths, {:ok, []}, &read_into/2) do
          {:ok, keys |> Enum.reverse() |> Enum.uniq_by(& &1.keyid)}
        end
    end
  end

  defp read_into(path, {:ok, acc}) do
    case read(path) do
      {:ok, key} -> {:cont, {:ok, [key | acc]}}
      {:error, :unreadable} -> {:halt, {:error, {:unreadable, path}}}
    end
  end

  @doc """
  Writes a new key to `path` and returns what may be shown of it: its keyid
  and base64url public key. Refuses a path that exists (a dangling link
  included). For an operator over rpc on the web host: the private half
  never leaves the file.
  """
  @spec generate_file!(Path.t()) :: %{keyid: String.t(), public: String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  # The path is the operator's rpc argument, not a request.
  def generate_file!(path) do
    if match?({:ok, _}, File.lstat(path)),
      do: raise(ArgumentError, "#{path} exists; refusing to overwrite")

    key = generate()
    write!(path, key)
    %{keyid: key.keyid, public: b64(key.public)}
  end

  @doc false
  # Also the Mix tasks' reader for a key file named on their command line.
  @spec read(Path.t()) :: {:ok, t()} | {:error, :unreadable}
  # sobelow_skip ["Traversal.FileModule"]
  # Path comes from PRECOMPILED_SIGNING_KEY config or the operator's command line, not a request.
  def read(path) do
    case File.read(path) do
      {:ok, body} -> parse(body)
      _ -> {:error, :unreadable}
    end
  end

  @doc """
  A key file's JSON text as a key. Refuses one whose private half does not
  give its public half: a mixed-up file never signs.
  """
  @spec parse(binary()) :: {:ok, t()} | {:error, :unreadable}
  def parse(text) when is_binary(text) do
    with {:ok, %{"type" => "ed25519", "public" => pub, "private" => priv}} <-
           JSON.decode(String.trim(text)),
         {:ok, public} <- Base.url_decode64(pub, padding: false),
         {:ok, private} <- Base.url_decode64(priv, padding: false),
         true <- byte_size(public) == 32 and byte_size(private) == 32,
         {^public, _} <- :crypto.generate_key(:eddsa, :ed25519, private) do
      {:ok, %{keyid: keyid(public), public: public, private: private}}
    else
      _ -> {:error, :unreadable}
    end
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)
end
