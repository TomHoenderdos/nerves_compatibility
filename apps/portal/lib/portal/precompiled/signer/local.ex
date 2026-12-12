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
  @spec sign(String.t(), binary()) ::
          {:ok, binary()} | {:error, :break_glass_not_today | :unreadable}
  def sign(path, message) when is_binary(message) do
    if env() == :prod and not break_glass?() do
      {:error, :break_glass_not_today}
    else
      with {:ok, key} <- read(path), do: {:ok, do_sign(key, message)}
    end
  end

  defp do_sign(%{type: "ecdsa-p256-sha256", private: p}, m),
    do: :crypto.sign(:ecdsa, :sha256, m, [p, :secp256r1])

  defp do_sign(%{type: "ed25519", private: p}, m),
    do: :crypto.sign(:eddsa, :none, m, [p, :ed25519])

  @doc """
  Writes a new key of `type` to `path` (mode 0600) and returns only its
  keyid and base64url public key. Refuses a path that exists, a dangling
  link included. For an operator over rpc: the private half never leaves
  the file.
  """
  @spec generate_file!(Path.t(), :p256 | :ed25519) :: %{keyid: String.t(), public: String.t()}
  # sobelow_skip ["Traversal.FileModule"]
  # The path is the operator's rpc argument, not a request.
  def generate_file!(path, type) when type in [:p256, :ed25519] do
    if match?({:ok, _}, File.lstat(path)),
      do: raise(ArgumentError, "#{path} exists; refusing to overwrite")

    {type_name, public, private} =
      case type do
        :p256 ->
          {point, priv} = :crypto.generate_key(:ecdh, :secp256r1)
          {"ecdsa-p256-sha256", @spki_header <> point, priv}

        :ed25519 ->
          {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
          {"ed25519", pub, priv}
      end

    json =
      JSON.encode!(%{"type" => type_name, "public" => b64(public), "private" => b64(private)})

    # :exclusive is O_EXCL: a file or link created since the check is never written through.
    file = File.open!(path, [:write, :exclusive, :binary])

    try do
      File.chmod!(path, 0o600)
      IO.binwrite(file, json)
    after
      File.close(file)
    end

    %{keyid: PublicKey.keyid(public), public: b64(public)}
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
  end

  def read(_path), do: {:error, :unreadable}

  defp gives?("ecdsa-p256-sha256", private, <<@spki_header::binary, point::binary>>),
    do: match?({^point, _}, :crypto.generate_key(:ecdh, :secp256r1, private))

  defp gives?("ed25519", private, public),
    do:
      byte_size(private) == 32 and
        match?({^public, _}, :crypto.generate_key(:eddsa, :ed25519, private))

  defp gives?(_type, _private, _public), do: false

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)

  defp env, do: config(:env) || :prod

  defp config(key), do: Application.get_env(:portal, Portal.Precompiled.Signer, [])[key]
end
