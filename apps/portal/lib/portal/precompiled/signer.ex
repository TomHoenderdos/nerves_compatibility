defmodule Portal.Precompiled.Signer do
  @moduledoc """
  Signs batches. Two backends: `Signer.Kms` (Cloud KMS, production) and
  `Signer.Local` (a key file: tests, development, break-glass). A backend
  signs the whole message it is given; the caller adds the prefix.

  Config (`config :portal, Portal.Precompiled.Signer`): `kms_keys`
  (`PRECOMPILED_KMS_KEYS`), `credential_path`, `local_key_path`,
  `break_glass`, `env`, and for `Signer.Kms` `kms_url`, `token_url`,
  `backoff_ms`, `timeout_ms`, which default when absent.
  """
  alias Portal.Precompiled.Signer.{Kms, Local}

  @doc "Signature bytes over the whole `message`: DER for P-256, 64 bytes for Ed25519."
  @callback sign(ref :: term(), message :: binary()) :: {:ok, binary()} | {:error, term()}

  @type signer :: %{backend: module(), ref: term(), keyid: String.t(), name: String.t()}

  @doc """
  The configured signers: the KMS key versions of `kms_keys` in order, then
  the local key when one is configured and `Signer.Local` would sign now
  (outside `:prod`, or on the break-glass date). `name` is what a batch stores as
  its signer: the KMS key version name, or `"local:<keyid>"`.
  """
  @spec configured() :: {:ok, [signer()]} | {:error, String.t()}
  def configured do
    with {:ok, kms} <- Kms.parse_keys(config(:kms_keys)),
         {:ok, local} <- local() do
      {:ok,
       for({name, keyid} <- kms, do: %{backend: Kms, ref: name, keyid: keyid, name: name}) ++
         local}
    end
  end

  # In :prod past the break-glass date the local key is left out, so a deleted key file never blocks KMS.
  defp local do
    path = config(:local_key_path)

    if is_binary(path) and path != "" and Local.allowed?(),
      do: local_signer(path, Local.read(path)),
      else: {:ok, []}
  end

  defp local_signer(path, {:ok, k}),
    do: {:ok, [%{backend: Local, ref: path, keyid: k.keyid, name: "local:" <> k.keyid}]}

  defp local_signer(_path, {:error, _}),
    do: {:error, "PRECOMPILED_LOCAL_SIGNING_KEY is unreadable"}

  @doc """
  The local key path to configure: in `:prod` only while `date` is today's
  UTC date, else nil. `config/runtime.exs` inlines this rule rather than
  calling into the portal; this function and its test state it.
  """
  @spec local_key_path_for(atom(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def local_key_path_for(:prod, path, date) when is_binary(path),
    do: if(date == Date.to_iso8601(Date.utc_today()), do: path)

  def local_key_path_for(:prod, _path, _date), do: nil
  def local_key_path_for(_env, path, _date), do: path

  defp config(key), do: Application.get_env(:portal, __MODULE__, [])[key]
end
