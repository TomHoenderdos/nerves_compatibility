defmodule Portal.Catalog.Warmup do
  @moduledoc """
  Computes the expensive `Portal.Catalog.Cache` entries once at boot, so the
  first visitor after a deploy does not wait for them. The entries then go
  stale and refresh in the background as usual.

  Runs as a temporary `Task` child: boot does not wait for it, and a failure is
  logged and forgotten rather than restarted.

  Only on a node that serves the public site, told by its Oban queues: the web
  host runs `intake`, a build host does not. Every host has the endpoint up, so
  serving HTTP says nothing, and a build host reaches Postgres over a slow link
  where warming pages nobody requests is pure cost. A single node with the
  default queues runs `intake` and warms.
  """

  require Logger

  alias Portal.Catalog
  alias Portal.Catalog.Browse

  @doc false
  def child_spec(_opts) do
    %{
      id: __MODULE__,
      start: {Task, :start_link, [&warm/0]},
      restart: :temporary
    }
  end

  @doc "Whether this node should warm the cache at boot."
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts \\ []) do
    server? = Keyword.get_lazy(opts, :server?, &server?/0)
    queues = Keyword.get_lazy(opts, :queues, &queues/0)
    ttl_ms = Keyword.get_lazy(opts, :ttl_ms, &ttl_ms/0)

    # A zero TTL (the test environment) means nothing would be kept.
    server? and Keyword.has_key?(queues, :intake) and ttl_ms != 0
  end

  @doc """
  Computes each cached key in turn. One at a time, so the warm-up holds a single
  database connection rather than competing with the first real requests for
  the pool.

  `keys` is a list of `{label, fun}`; the default is the catalog's own.
  """
  def warm(keys \\ keys()) do
    Enum.each(keys, fn {label, fun} -> warm_one(label, fun) end)
  end

  @doc """
  The keys whose cold computation is the one a visitor would notice, with the
  arguments their pages pass: `DashboardLive` asks for `dashboard(5, 10)`,
  `IndexLive` (`/packages`) for `Portal.Catalog.Browse.verdict_buckets/0`
  (its chip counts at mount, and the verdict filter on every filtered page),
  `FailureClustersLive` for `failure_clusters(50)`, `StatsLive` for the
  status counts, `pass_rate_per_system/0` (its board cards) and
  `stats_json/0`, `/api/packages` for `latest_by_pkg_json/0` -- the slowest
  of them, a whole-catalog fold.
  """
  @spec keys() :: [{String.t(), (-> term())}]
  def keys do
    [
      {"dashboard", fn -> Catalog.dashboard(5, 10) end},
      {"browse_verdict_buckets", &Browse.verdict_buckets/0},
      {"package_status_counts", &Catalog.package_status_counts/0},
      {"failure_clusters", fn -> Catalog.failure_clusters(50) end},
      {"pass_rate_per_system", &Catalog.pass_rate_per_system/0},
      {"stats_json", &Catalog.stats_json/0},
      {"latest_by_pkg_json", &Catalog.latest_by_pkg_json/0}
    ]
  end

  # `Portal.Catalog.Cache` re-raises with `:erlang.raise/3`, so a failure may be
  # an exit or throw; each must cost one key, not the rest.
  defp warm_one(label, fun) do
    {micros, _} = :timer.tc(fun)
    Logger.info("catalog cache warmed #{label} in #{div(micros, 1000)}ms")
  rescue
    e -> Logger.warning("catalog cache warm-up of #{label} failed: #{Exception.message(e)}")
  catch
    kind, reason ->
      Logger.warning("catalog cache warm-up of #{label} failed: #{inspect({kind, reason})}")
  end

  defp server?, do: Phoenix.Endpoint.server?(:portal, PortalWeb.Endpoint)

  defp queues, do: :portal |> Application.get_env(Oban, []) |> Keyword.get(:queues, [])

  defp ttl_ms do
    :portal
    |> Application.get_env(Portal.Catalog.Cache, [])
    |> Keyword.get(:ttl_ms, 1)
  end
end
