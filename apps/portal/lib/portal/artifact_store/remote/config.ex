defmodule Portal.ArtifactStore.Remote.Config do
  @moduledoc """
  The artifact store's object store tier: connection settings and level,
  from `config :portal, Portal.ArtifactStore.Remote` (which
  `config/runtime.exs` fills from the `NCC_ARTIFACT_S3*` env).

  Levels are ordered `off < upload < serve < evict`, each including the
  previous. No endpoint means no bucket operation on this node; `evict` alone
  needs none, so a node without keys can evict. An endpoint with a required
  value missing is an error, logged at boot and then treated as no endpoint.

  Once the web host has evicted, it lists and serves an evicted file only while
  `serving?/0` holds. Anything that makes it false (a lower level, no valid
  content origin, a missing endpoint or key) leaves every build with an evicted
  file out of the next batch. Before stepping down, set level `serve` and run
  `Portal.ArtifactStore.Remote.restore_missing/1` until it reports `failed: 0`
  and `stopped_by_budget: false`. `log_unserved_evictions/0` checks for this at
  boot.
  """

  import Portal.BuildCache.L2.Config, only: [parse_endpoint: 1, present: 1]

  alias Portal.ArtifactStore
  alias Portal.Repo

  require Logger

  # Nothing that names the store or opens it reaches a log through `inspect`.
  @derive {Inspect,
           except: [:endpoint, :bucket, :region, :access_key, :secret_key, :read_secret_key]}
  @enforce_keys [:endpoint, :bucket, :region, :access_key, :secret_key]
  defstruct [
    :endpoint,
    :bucket,
    :region,
    :access_key,
    :secret_key,
    read_secret_key: nil,
    max_rps: 100
  ]

  @type t :: %__MODULE__{
          endpoint: String.t(),
          bucket: String.t(),
          region: String.t(),
          access_key: String.t(),
          secret_key: String.t(),
          read_secret_key: String.t() | nil,
          max_rps: pos_integer()
        }

  @levels [:off, :upload, :serve, :evict]
  @evicted_sample 50
  @type level :: :off | :upload | :serve | :evict

  @spec config(keyword()) :: {:ok, t()} | :off | {:error, String.t()}
  def config(env \\ app_env()) do
    case present(env[:endpoint]) do
      nil -> :off
      endpoint -> build(endpoint, env)
    end
  end

  @spec level(keyword()) :: level()
  def level(env \\ app_env()), do: env[:level] || :off

  @spec parse_level(String.t() | nil) :: {:ok, level()} | :error
  def parse_level(nil), do: {:ok, :off}

  def parse_level(value) do
    case Enum.find(@levels, &(Atom.to_string(&1) == value)) do
      nil -> :error
      level -> {:ok, level}
    end
  end

  @spec uploading?() :: boolean()
  def uploading?, do: level() != :off and match?({:ok, _}, config())

  @spec serving?() :: boolean()
  def serving?, do: level() in [:serve, :evict] and uploading?() and content_origin?()

  @spec evicting?() :: boolean()
  def evicting?, do: level() == :evict

  @doc """
  Whether this node renders batches: it runs the `:maintenance` queue
  (`Portal.Workers.PrecompiledBatch`), as the web host does and builders do
  not. A queue setting it cannot read counts as true, the side that refuses
  eviction.
  """
  @spec renders_batches?() :: boolean()
  def renders_batches? do
    case :portal |> Application.get_env(Oban, []) |> Keyword.get(:queues) do
      queues when is_list(queues) ->
        if Keyword.keyword?(queues),
          do: maintenance?(Keyword.get(queues, :maintenance, 0)),
          else: true

      _ ->
        true
    end
  end

  defp maintenance?(limit) when is_integer(limit), do: limit > 0

  defp maintenance?(queue_opts) when is_list(queue_opts) do
    case Keyword.get(queue_opts, :limit) do
      limit when is_integer(limit) -> limit > 0
      _ -> true
    end
  end

  defp maintenance?(_unreadable), do: true

  @doc "The connection for GETs: signed with the read-only secret when one is set."
  @spec read_conn(t()) :: t()
  def read_conn(%__MODULE__{read_secret_key: nil} = cfg), do: cfg
  def read_conn(%__MODULE__{read_secret_key: key} = cfg), do: %{cfg | secret_key: key}

  @spec log_state() :: :ok
  def log_state do
    env = app_env()
    level = level(env)
    endpoint = if present(env[:endpoint]), do: "set", else: "unset"
    Logger.info("artifact remote: level=#{level} endpoint=#{endpoint}")

    with {:error, msg} <- config(env), do: Logger.error(msg)

    # A node with no endpoint (a keyless builder at `evict`) is not meant to serve.
    if endpoint == "set" and level in [:serve, :evict] and not serving?() do
      Logger.warning(
        "artifact remote: level=#{level} but this node does not serve from the object store " <>
          "(needs a complete endpoint and a valid content origin)"
      )
    end

    :ok
  end

  @doc """
  Logs an error when this node renders batches (`renders_batches?/0`), does
  not serve from the object store, and some of a sample of #{@evicted_sample}
  verified blobs have no local copy: the files of an earlier eviction, which
  every batch now leaves out. Run once at boot, off the boot path.

  The sample is the first verified rows the scan finds, under a 5 s statement
  timeout: with no verified row the scan reads the whole table, and the
  timeout bounds that. A failed check logs a warning.
  """
  @spec log_unserved_evictions() :: :ok
  def log_unserved_evictions do
    if renders_batches?() and not serving?() do
      case verified_sample() do
        {:ok, shas} ->
          report_unserved(Enum.reject(shas, &ArtifactStore.local?/1), length(shas))

        :error ->
          Logger.warning("artifact remote: could not check verified blobs for local copies")
      end
    end

    :ok
  end

  defp report_unserved([], _sampled), do: :ok

  defp report_unserved(missing, sampled) do
    Logger.error(
      "artifact remote: #{length(missing)} of #{sampled} sampled verified blobs have no local " <>
        "copy and this node does not serve from the object store: every batch leaves out the " <>
        "builds that name them. Serve again (level serve or evict with a content origin), or run " <>
        "Portal.ArtifactStore.Remote.restore_missing/1 until it reports failed: 0 and " <>
        "stopped_by_budget: false"
    )
  end

  defp verified_sample do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL statement_timeout = 5000", [])

      %{rows: rows} =
        Repo.query!(
          "SELECT sha256 FROM catalog_artifacts WHERE remote_verified_at IS NOT NULL LIMIT $1",
          [@evicted_sample]
        )

      List.flatten(rows)
    end)
  rescue
    _ -> :error
  end

  defp app_env, do: Application.get_env(:portal, Portal.ArtifactStore.Remote, [])

  # `parse/1`, not `origins/0`: that one logs an invalid setting on every call.
  defp content_origin? do
    match?(
      {:ok, [_ | _]},
      Portal.Precompiled.Content.parse(Application.get_env(:portal, :precompiled_content_origins))
    )
  end

  defp build(endpoint, env) do
    with {:ok, endpoint} <- checked_endpoint(endpoint),
         {:ok, bucket} <- required(env, :bucket, "NCC_ARTIFACT_S3_BUCKET"),
         {:ok, access_key} <- required(env, :access_key, "NCC_ARTIFACT_S3_ACCESS_KEY"),
         {:ok, secret_key} <- required(env, :secret_key, "NCC_ARTIFACT_S3_SECRET_KEY") do
      {:ok,
       %__MODULE__{
         endpoint: endpoint,
         bucket: bucket,
         region: present(env[:region]) || "us-east-1",
         access_key: access_key,
         secret_key: secret_key,
         read_secret_key: present(env[:read_secret_key]),
         max_rps: env[:max_rps] || 100
       }}
    end
  end

  defp required(env, key, var) do
    case present(env[key]) do
      nil -> {:error, "artifact remote: #{var} is required when the endpoint is set"}
      value -> {:ok, value}
    end
  end

  # The error never echoes the URL, which may hold credentials.
  defp checked_endpoint(url) do
    with :error <- parse_endpoint(url) do
      {:error,
       "artifact remote: the endpoint (NCC_ARTIFACT_S3_ENDPOINT) must be http(s)://host[:port] " <>
         "with no credentials, path, query or fragment"}
    end
  end
end
