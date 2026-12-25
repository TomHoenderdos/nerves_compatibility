defmodule Portal.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Owned by this process, which lives as long as the application: the
    # memo of Hex.pm release checksums `Portal.BuildCache.Promotion` checks.
    :ok = Portal.HexPm.create_release_checksum_table()
    # And the memo of package owners `Portal.NervesCache.warm_pairs/2` checks.
    :ok = Portal.HexPm.create_package_owners_table()
    # And the memo of pairs already warmed `Portal.NervesCache.recently_warmed/2` checks.
    :ok = Portal.NervesCache.create_warmed_table()
    # And the memos of unchanged precompiled manifests `Portal.Precompiled.Batches`
    # reuses, one per stream.
    :ok = Portal.Precompiled.Batches.create_memo_table()
    # And the last batch sequence this node signed per stream (`Portal.Precompiled.Signer`).
    :ok = Portal.Precompiled.Signer.create_node_table()
    # Raises at boot when the manifest format config is not 2 or 3.
    _ = Portal.Precompiled.Manifests.format()
    # Logs once at boot when NCC_PRECOMPILED_CONTENT_ORIGINS is invalid.
    _ = Portal.Precompiled.Content.origins()

    # Before the Oban child below starts, so no sweep job's completion can run
    # before this handler is in place to hear it.
    :ok = Portal.AdminEvents.SweepTelemetry.attach()

    children = children()

    # The remote builders' endpoint. It listens (mTLS) only with a CA and
    # `server: true`; `configure/0` installs its certificates first, or turns
    # the listener off, so a CA problem never stops the public site.
    _ = Portal.Builders.Listener.configure()

    # Through the Starter, which waits for the port while another release on
    # this host still holds it (a blue/green deploy; `ops/blue-green.sh`).
    children =
      children ++
        [
          {PortalWeb.BuilderEndpoint.Starter,
           child: PortalWeb.BuilderEndpoint, serving?: &Portal.Builders.Listener.serving?/0}
        ]

    # After the endpoint, so the warm-up never delays serving; the Repo and the
    # Cache it fills are both up by then.
    children =
      if Portal.Catalog.Warmup.enabled?(),
        do: children ++ [Portal.Catalog.Warmup],
        else: children

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Portal.Supervisor]

    with {:ok, pid} <- Supervisor.start_link(children, opts) do
      :ok = start_boot_egress_check()
      :ok = Portal.BuildCache.L2.log_state()
      {:ok, pid}
    end
  end

  # The children up to the public endpoint, in start order. Public so a test
  # can check the order (`Portal.OrphanRescue` before Oban).
  @doc false
  def children do
    [
      PortalWeb.Telemetry,
      {DNSCluster, query: Application.get_env(:portal, :dns_cluster_query) || :ignore},
      Portal.Repo,
      # Must precede the endpoint: it owns the ETS table the catalog reads from.
      Portal.Catalog.Cache,
      # Owns the ETS table of decoded per-package registry resources that
      # `Portal.NativeClosure` walks; see `Portal.HexDeps`.
      Portal.HexDeps,
      # Also precedes the endpoint: it owns the ETS table holding in-flight
      # WebAuthn challenges.
      PortalWeb.WebAuthnSession,
      # Owns the ETS table of L2 build cache counters and in-flight claims;
      # before Oban, whose build jobs write it.
      Portal.BuildCache.L2.Stats,
      # Before Oban, so no producer of this node exists yet: the short cron
      # jobs still `executing` under this node's name were orphaned by its
      # last shutdown, and would block their own schedule until Lifeline.
      Portal.OrphanRescue,
      # A build node also runs its own node queue (its ingests and its
      # sweep), its own Nerves cache warm queue and the shared system ABI
      # queue; see `Portal.NodeQueue`, `Portal.Workers.WarmNerves` and
      # `Portal.Workers.SystemAbiRun`. It drops `toolchain_big` when its slot
      # is no bigger than a toolchain one (`Portal.Toolchains.MemoryRouting`).
      {Oban,
       :portal
       |> Application.fetch_env!(Oban)
       |> Portal.NodeQueue.with_queue()
       |> Portal.Workers.WarmNerves.with_local_queue()
       |> Portal.Workers.SystemAbiRun.with_queue()
       |> Portal.Toolchains.MemoryRouting.with_checked_queue()},
      {Phoenix.PubSub, name: Portal.PubSub},
      # Owns the ETS table of builder rate-limit counters; precedes both
      # endpoints, whose requests count against it.
      Portal.Builders.RateLimit,
      # The public site's counterpart: owns the ETS table that
      # `PortalWeb.Plugs.RateLimit` counts in, so it too precedes the endpoint.
      Portal.RateLimiter,
      # Owns the ETS table of recent hex.pm search answers the scan form's
      # typeahead reads; see `PortalWeb.PageController`.
      Portal.HexSearchCache,
      # Takes this node off a build queue while a host check fails, and
      # collects what every node has paused for the admin Builders tab; after
      # Oban, whose notifier it listens to, and PubSub, which it tells. Not
      # started in Oban's testing mode.
      Portal.Builder.AutoPause,
      # Off-process work a LiveView starts and does not wait on, e.g. the
      # admin Queue page's bulk actions (`PortalWeb.Admin.QueueLive`): a
      # per-row hex.pm lookup must not run inside the LiveView itself, where
      # a slow or down hex.pm would freeze the page for everyone watching it.
      # Placed just before the endpoint, after what it depends on (PubSub,
      # Oban), so on shutdown its tasks stop before those dependencies do.
      {Task.Supervisor, name: Portal.TaskSupervisor},
      # The precompiled guides `/precompiled/docs` serves. After the task
      # supervisor, which renders each page in a process of its own. Only the
      # web host reads the newest release at boot, off the boot path; other
      # nodes on their first docs request, and test never.
      {Portal.PrecompiledDocs, Application.get_env(:portal, Portal.PrecompiledDocs, [])},
      # Start a worker by calling: Portal.Worker.start_link(arg)
      # {Portal.Worker, arg},
      # Start to serve requests, typically the last entry
      PortalWeb.Endpoint
    ]
  end

  # A build node whose egress filter is missing refuses every build
  # (`Portal.Builder.check_egress/0`); say so once at boot rather than only in
  # each refusal. Only where builds run: the web host has no build daemon.
  # Off the boot path, since at boot it waits up to a minute for a filter
  # and status helper that start after the portal
  # (`Portal.Builder.boot_egress_check/1`).
  defp start_boot_egress_check do
    oban = Application.fetch_env!(:portal, Oban)

    if Keyword.get(oban, :testing, :disabled) == :disabled and
         Portal.NodeQueue.build_node?(Keyword.get(oban, :queues)) do
      {:ok, _pid} = Task.start(&Portal.Builder.boot_egress_check/0)
    end

    :ok
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    PortalWeb.Endpoint.config_change(changed, removed)
    PortalWeb.BuilderEndpoint.config_change(changed, removed)
    :ok
  end
end
