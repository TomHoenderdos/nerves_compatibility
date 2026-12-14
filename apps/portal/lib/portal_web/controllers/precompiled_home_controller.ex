defmodule PortalWeb.PrecompiledHomeController do
  @moduledoc """
  `/precompiled`: the page about the `precompiled` client. One self-contained
  document (`PortalWeb.PrecompiledHomeHTML`): no layout, no script of its own,
  no session. Its policy allows the Umami origin only when Umami is configured.

  `/api/precompiled`, the `/` of every content host in front of the API
  (`docs/PRECOMPILED_CDN.md`), sends a browser here and answers anything else
  404. The client only asks for paths below it.

  Package, system and toolchain counts are live; hit rates and timings are
  measurements, updated by hand.
  """

  use PortalWeb, :controller

  alias Portal.Catalog.Cache
  alias Portal.Precompiled.Batches
  alias PortalWeb.PrecompiledHTTP

  @measured %{client: "0.10.2", on: ~D[2026-11-29]}
  @hit_rates [
    %{name: "New Nerves app", detail: "rpi4", hits: 68, deps: 72},
    %{name: "Phoenix app", detail: "mix phx.new", hits: 103, deps: 114},
    %{name: "Real Nerves projects", detail: "15", hits: 1218, deps: 1383},
    %{name: "Library stacks", detail: "Ecto, HTTP, Livebook, Oban", hits: 96, deps: 113}
  ]

  @timings_setup "mix compile · Apple M4 Pro · Elixir 1.20 / OTP 29"
  @timings [
    %{name: "Without precompiled", seconds: 27, slow: true},
    %{name: "First run, downloads", seconds: 7, slow: false},
    %{name: "Next runs, cached", seconds: 3.8, slow: false}
  ]

  @race_ms 4000

  def index(conn, _params) do
    %{packages: packages, systems: systems} = Cache.fetch({__MODULE__, :live}, &live/0)

    conn
    |> allow_analytics()
    |> put_resp_header("cache-control", "public, max-age=300")
    |> render(:index,
      packages: packages,
      systems: systems,
      toolchains: toolchains(),
      hit_rates: Enum.map(@hit_rates, &put_percent/1),
      hit_total: hit_total(),
      timings: timings(),
      timings_setup: @timings_setup
    )
  end

  @doc """
  The `:precompiled_home` pipeline's policy loads nothing. The Umami tag
  needs its script from the analytics origin and its page views sent back
  there with `fetch`, so a configured site id adds that origin to both. The
  docs pages (`PortalWeb.PrecompiledDocsController`) call it too, so all of
  them have one policy.
  """
  @spec allow_analytics(Plug.Conn.t()) :: Plug.Conn.t()
  def allow_analytics(conn) do
    case {Application.get_env(:portal, :umami_website_id),
          get_resp_header(conn, "content-security-policy")} do
      {nil, _} ->
        conn

      {_id, [policy]} ->
        host = PortalWeb.Layouts.umami_script_host()

        put_resp_header(
          conn,
          "content-security-policy",
          policy <> "; script-src #{host}; connect-src #{host}"
        )
    end
  end

  # A pull zone keys on the path alone, so a stored redirect would reach every client.
  def api_root(conn, _params) do
    conn =
      conn
      |> put_resp_header("cache-control", PrecompiledHTTP.cache_control(:no_store))
      |> put_resp_header("vary", "accept")

    if browser?(conn) do
      redirect(conn, external: url(~p"/precompiled"))
    else
      send_resp(conn, 404, "")
    end
  end

  defp browser?(conn) do
    conn |> get_req_header("accept") |> Enum.any?(&String.contains?(&1, "text/html"))
  end

  # Cached a minute: the newest batch is over a megabyte of JSON to decode.
  defp live, do: %{packages: package_count(Batches.latest()), systems: systems()}

  @doc "Packages `batch` names a manifest for, or nil before the first batch."
  @spec package_count(Portal.Precompiled.Batch.t() | nil) :: non_neg_integer() | nil
  def package_count(nil), do: nil
  def package_count(batch), do: batch |> Batches.manifests() |> map_size()

  defp systems do
    Portal.Catalog.SystemAbi
    |> Ash.read!(domain: Portal.Catalog)
    |> Enum.map(&String.replace_prefix(&1.system_pkg, "nerves_system_", ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp toolchains do
    for %{toolchain: toolchain} <- Portal.Toolchains.images() do
      [elixir, otp] = String.split(toolchain, "/")
      "Elixir #{elixir} · OTP #{otp}"
    end
  end

  defp hit_total do
    hits = @hit_rates |> Enum.map(& &1.hits) |> Enum.sum()
    deps = @hit_rates |> Enum.map(& &1.deps) |> Enum.sum()

    Map.merge(@measured, put_percent(%{hits: hits, deps: deps}))
  end

  defp put_percent(%{hits: hits, deps: deps} = rate),
    do: Map.put(rate, :percent, hits / deps * 100)

  defp timings do
    slowest = @timings |> Enum.map(& &1.seconds) |> Enum.max()

    for timing <- @timings do
      Map.merge(timing, %{
        width: timing.seconds / slowest * 100,
        duration_ms: round(@race_ms * timing.seconds / slowest)
      })
    end
  end
end
