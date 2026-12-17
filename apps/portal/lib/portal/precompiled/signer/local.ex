defmodule Portal.Precompiled.Signer.Local do
  @moduledoc """
  A signing key in a file on this host, for tests, local development, and
  one production case only: recovery after the KMS setup is lost, while
  `PRECOMPILED_BREAK_GLASS` names today's UTC date (checked before every
  signature; `Health` is red meanwhile). Without an `env` setting it acts as
  in `:prod`. Key file: `{"type": "ecdsa-p256-sha256" | "ed25519",
  "public": b64url, "private": b64url}`, mode 0600; the P-256 public key is
  the 91-byte DER SubjectPublicKeyInfo.
  """
  @behaviour Portal.Precompiled.Signer
  alias Portal.Precompiled.PublicKey

  @spki_header Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

  @doc "Whether break-glass signing is on: in `:prod`, with today's UTC date configured."
  @spec break_glass?() :: boolean()
  def break_glass?,
    do: env() == :prod and config(:break_glass) == Date.to_iso8601(Date.utc_today())

  @doc false
  @impl true
  @spec sign(term(), term()) ::
          {:ok, binary()} | {:error, :break_glass_not_today | :unreadable | :sign_failed}
  def sign(path, message) do
    cond do
      not allowed?() -> {:error, :break_glass_not_today}
      not is_binary(message) -> {:error, :sign_failed}
      true -> with {:ok, key} <- read(path), do: do_sign(key, message)
    end
  end

  @doc false
  # Whether sign/2 would sign now: outside :prod, or on the break-glass date.
  @spec allowed?() :: boolean()
  def allowed?, do: env() != :prod or break_glass?()

  # A raise here would put the private key into a stack frame's arguments, so nothing escapes.
  defp do_sign(%{type: type, private: p}, m) do
    case type do
      "ecdsa-p256-sha256" -> {:ok, :crypto.sign(:ecdsa, :sha256, m, [p, :secp256r1])}
      "ed25519" -> {:ok, :crypto.sign(:eddsa, :none, m, [p, :ed25519])}
    end
  rescue
    _ -> {:error, :sign_failed}
  catch
    _, _ -> {:error, :sign_failed}
  end

  @doc """
  Writes a new key of `type` to `path` (mode 0600) and returns only its
  keyid and base64url public key. Refuses a path that exists, a dangling
  link included. The file is written 0600 inside a fresh 0700 directory
  beside `path` and then hard-linked to `path`, so no other user can ever
  open it. For an operator over rpc: the private half never leaves the
  file, nor any error.
  """
  @spec generate_file!(Path.t(), :p256 | :ed25519) :: %{keyid: String.t(), public: String.t()}
  def generate_file!(path, type) when type in [:p256, :ed25519] do
    if match?({:ok, _}, File.lstat(path)), do: refuse_existing!(path)

    case write_new(path, type) do
      {:ok, shown} -> shown
      {:error, :exists} -> refuse_existing!(path)
      {:error, :failed} -> raise RuntimeError, "could not write a new key file at #{path}"
    end
  end

  defp refuse_existing!(path), do: raise(ArgumentError, "#{path} exists; refusing to overwrite")

  # sobelow_skip ["Traversal.FileModule"]
  # The path is the operator's rpc argument, not a request.
  defp write_new(path, type) do
    tmp_dir =
      Path.join(
        Path.dirname(path),
        ".#{Path.basename(path)}.#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"
      )

    case File.mkdir(tmp_dir) do
      :ok ->
        try do
          write_linked(tmp_dir, path, type)
        after
          File.rm_rf(tmp_dir)
        end

      _ ->
        {:error, :failed}
    end
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  # sobelow_skip ["Traversal.FileModule"]
  # Paths derive from the operator's rpc argument, not a request.
  defp write_linked(tmp_dir, path, type) do
    {type_name, public, private} = new_key(type)
    tmp = Path.join(tmp_dir, "key")

    json =
      JSON.encode!(%{"type" => type_name, "public" => b64(public), "private" => b64(private)})

    with :ok <- File.chmod(tmp_dir, 0o700),
         {:ok, file} <- File.open(tmp, [:write, :exclusive, :binary]),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- IO.binwrite(file, json),
         :ok <- File.close(file),
         :ok <- File.ln(tmp, path) do
      {:ok, %{keyid: PublicKey.keyid(public), public: b64(public)}}
    else
      {:error, :eexist} -> {:error, :exists}
      _ -> {:error, :failed}
    end
  end

  defp new_key(:p256) do
    {point, priv} = :crypto.generate_key(:ecdh, :secp256r1)
    {"ecdsa-p256-sha256", @spki_header <> point, priv}
  end

  defp new_key(:ed25519) do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    {"ed25519", pub, priv}
  end

  @doc false
  # Also Signer.configured/0's reader. Refuses a file whose private half does not give its public half.
  @spec read(String.t()) ::
          {:ok, %{type: String.t(), keyid: String.t(), public: binary(), private: binary()}}
          | {:error, :unreadable}
  # sobelow_skip ["Traversal.FileModule"]
  # The path comes from PRECOMPILED_LOCAL_SIGNING_KEY config, not a request.
  def read(path) when is_binary(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"type" => t, "public" => pub, "private" => priv}} <- JSON.decode(text),
         true <- is_binary(pub) and is_binary(priv),
         {:ok, public} <- Base.url_decode64(pub, padding: false),
         {:ok, private} <- Base.url_decode64(priv, padding: false),
         keyid = PublicKey.keyid(public),
         {:ok, _} <- PublicKey.from_entry(%{"type" => t, "public" => pub}, keyid),
         true <- gives?(t, private, public) do
      {:ok, %{type: t, keyid: keyid, public: public, private: private}}
    else
      _ -> {:error, :unreadable}
    end
  rescue
    _ -> {:error, :unreadable}
  catch
    _, _ -> {:error, :unreadable}
  end

  def read(_path), do: {:error, :unreadable}

  defp gives?("ecdsa-p256-sha256", private, <<@spki_header::binary, point::binary>>),
    do:
      byte_size(private) == 32 and
        match?({^point, _}, :crypto.generate_key(:ecdh, :secp256r1, private))

  defp gives?("ed25519", private, public),
    do:
      byte_size(private) == 32 and
        match?({^public, _}, :crypto.generate_key(:eddsa, :ed25519, private))

  defp gives?(_type, _private, _public), do: false

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)

  defp env, do: config(:env) || :prod

  defp config(key), do: Application.get_env(:portal, Portal.Precompiled.Signer, [])[key]
end
