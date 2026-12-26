defmodule Portal.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # ETS memo tables owned by this process, which lives as long as the app.
    :ok = Portal.HexPm.create_release_checksum_table()
    :ok = Portal.HexPm.create_package_owners_table()
    :ok = Portal.NervesCache.create_warmed_table()
    # The precompiled manifest memo and signed batch sequence are kept per stream.
    :ok = Portal.Precompiled.Batches.create_memo_table()
    :ok = Portal.Precompiled.Signer.create_node_table()
    # Fail or warn at boot on bad config, not at the first request.
    _ = Portal.Precompiled.Manifests.format()
    _ = Portal.Precompiled.Content.origins()

    # Before Oban starts, so no sweep completion is missed.
    :ok = Portal.AdminEvents.SweepTelemetry.attach()

    children = children()

    # Turns the mTLS listener off on a CA problem, so it never stops the public site.
    _ = Portal.Builders.Listener.configure()

    # The Starter waits for the port while the other blue/green release holds it.
    children =
      children ++
        [
          {PortalWeb.BuilderEndpoint.Starter,
           child: PortalWeb.BuilderEndpoint, serving?: &Portal.Builders.Listener.serving?/0}
        ]

    # After the endpoint, so the warm-up never delays serving.
    children =
      if Portal.Catalog.Warmup.enabled?(),
        do: children ++ [Portal.Catalog.Warmup],
        else: children

    opts = [strategy: :one_for_one, name: Portal.Supervisor]

    with {:ok, pid} <- Supervisor.start_link(children, opts) do
      :ok = start_boot_egress_check()
      :ok = Portal.BuildCache.L2.log_state()
      :ok = Portal.ArtifactStore.Remote.Config.log_state()
      :ok = start_boot_eviction_check()
      {:ok, pid}
    end
  end

  # Public so a test can check the start order.
  @doc false
  def children do
    [
      PortalWeb.Telemetry,
      {DNSCluster, query: Application.get_env(:portal, :dns_cluster_query) || :ignore},
      Portal.Repo,
      # ETS owners below precede Oban and the endpoint, which read them.
      Portal.Catalog.Cache,
      Portal.HexDeps,
      PortalWeb.WebAuthnSession,
      Portal.BuildCache.L2.Stats,
      # Before Oban: jobs still `executing` under this node's name were
      # orphaned by its last shutdown and would block their schedule until Lifeline.
      Portal.OrphanRescue,
      {Oban,
       :portal
       |> Application.fetch_env!(Oban)
       |> Portal.NodeQueue.with_queue()
       |> Portal.Workers.WarmNerves.with_local_queue()
       |> Portal.Workers.SystemAbiRun.with_queue()
       |> Portal.Toolchains.MemoryRouting.with_checked_queue()},
      {Phoenix.PubSub, name: Portal.PubSub},
      # Rate-limit tables precede both endpoints, whose requests count against them.
      Portal.Builders.RateLimit,
      Portal.RateLimiter,
      Portal.HexSearchCache,
      # After Oban, whose notifier it listens to, and PubSub, which it tells.
      Portal.Builder.AutoPause,
      # Work a LiveView must not block on (a slow hex.pm would freeze it). After
      # PubSub and Oban, so its tasks stop before them on shutdown.
      {Task.Supervisor, name: Portal.TaskSupervisor},
      # After the task supervisor, which renders each page.
      {Portal.PrecompiledDocs, Application.get_env(:portal, Portal.PrecompiledDocs, [])},
      PortalWeb.Endpoint
    ]
  end

  # Says once at boot that a missing egress filter refuses every build. Off the
  # boot path: it waits up to a minute for services that start after the portal.
  defp start_boot_egress_check do
    oban = Application.fetch_env!(:portal, Oban)

    if Keyword.get(oban, :testing, :disabled) == :disabled and
         Portal.NodeQueue.build_node?(Keyword.get(oban, :queues)) do
      {:ok, _pid} = Task.start(&Portal.Builder.boot_egress_check/0)
    end

    :ok
  end

  # Says once at boot that evicted files are left out of the batches. Off the
  # boot path: it reads the artifact table.
  defp start_boot_eviction_check do
    if Keyword.get(Application.fetch_env!(:portal, Oban), :testing, :disabled) == :disabled do
      {:ok, _pid} = Task.start(&Portal.ArtifactStore.Remote.Config.log_unserved_evictions/0)
    end

    :ok
  end

  @impl true
  def config_change(changed, _new, removed) do
    PortalWeb.Endpoint.config_change(changed, removed)
    PortalWeb.BuilderEndpoint.config_change(changed, removed)
    :ok
  end
end
