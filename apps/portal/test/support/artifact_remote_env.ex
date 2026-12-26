defmodule Portal.Test.ArtifactRemoteEnv do
  @moduledoc """
  The artifact store's object store level and content origins for one test,
  restored when it exits, and the ledger column the uploader would set. The
  settings are application env: callers are `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Portal.Test.FakeS3

  @keys [Portal.ArtifactStore.Remote, :precompiled_content_origins]

  @doc """
  Points the store at a fresh `Portal.Test.FakeS3` at `level`, with `origins`
  as the content origins setting (`nil` unsets it). Returns the stub.
  """
  @spec put(atom(), String.t() | nil) :: FakeS3.s()
  def put(level, origins \\ "https://cdn.example") do
    saved = for key <- @keys, do: {key, Application.fetch_env(:portal, key)}

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:portal, key, value)
        {key, :error} -> Application.delete_env(:portal, key)
      end)
    end)

    {:ok, s} = FakeS3.start()
    Application.put_env(:portal, Portal.ArtifactStore.Remote, FakeS3.artifact_env(s, level))

    if origins,
      do: Application.put_env(:portal, :precompiled_content_origins, origins),
      else: Application.delete_env(:portal, :precompiled_content_origins)

    s
  end

  @doc "Puts `bytes` in the stub as the object of `sha`, by default their own."
  @spec put_blob(FakeS3.s(), binary(), String.t() | nil) :: String.t()
  def put_blob(s, bytes, sha \\ nil) do
    sha = sha || Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    FakeS3.put_object(s, "files/" <> sha, bytes)
    sha
  end

  @doc "Sets `remote_verified_at` on the row of `sha`, as a verified upload does."
  @spec mark_verified(String.t()) :: :ok
  def mark_verified(sha) do
    %{num_rows: 1} =
      Portal.Repo.query!(
        "UPDATE catalog_artifacts SET remote_verified_at = now() WHERE sha256 = $1",
        [sha]
      )

    :ok
  end
end
