defmodule PortalWeb.PrecompiledHomeController do
  @moduledoc """
  `/precompiled`: the page about the `precompiled` client. It says what the
  client does, how fast, where it works, and how to add it. One
  self-contained document (`PortalWeb.PrecompiledHomeHTML`): no layout, no
  script of its own, no session. It loads the site's Umami tag
  (`PortalWeb.Layouts.umami/1`) when one is configured, and only then does
  its policy allow that one origin.

  `/api/precompiled` itself, the root of the API and so the `/` of every
  content host in front of it (`docs/PRECOMPILED_CDN.md`), sends a browser
  here and answers anything else 404. The client never asks for that root,
  only for paths below it, which nothing here redirects.

  The package count, the Nerves systems and the toolchains are live. The hit
  rates and the timings are measurements, kept below and updated by hand
  after a new one.
  """

  use PortalWeb, :controller

  alias Portal.Catalog.Cache
  alias Portal.Precompiled.Batches
  alias PortalWeb.PrecompiledHTTP

  # Dependencies installed prebuilt (hits) of all dependencies, per group of
  # the client's test projects, measured with client 0.10.2.
  @measured %{client: "0.10.2", on: ~D[2026-11-29]}
  @hit_rates [
    %{name: "New Nerves app", detail: "rpi4", hits: 68, deps: 72},
    %{name: "Phoenix app", detail: "mix phx.new", hits: 103, deps: 114},
    %{name: "Real Nerves projects", detail: "15", hits: 1218, deps: 1383},
    %{name: "Library stacks", detail: "Ecto, HTTP, Livebook, Oban", hits: 96, deps: 113}
  ]

  # A clean `mix compile` (no `_build`) of a new Phoenix app with 38
  # dependencies, in seconds, the mean of two runs each.
  @timings_setup "mix compile · Apple M4 Pro · Elixir 1.20 / OTP 29"
  @timings [
    %{name: "Without precompiled", seconds: 27, slow: true},
    %{name: "First run, downloads", seconds: 7, slow: false},
    %{name: "Next runs, cached", seconds: 3.8, slow: false}
  ]

  # How long the slowest bar takes to grow; the others take their share.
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

  # `no-store` and `vary: accept` on both answers: a pull zone keys its cache
  # on the path alone, so a stored redirect would reach every client.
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

  # The values read from the database, shared by every view for a minute: the
  # newest batch's payload is over a megabyte of JSON to decode.
  defp live, do: %{packages: package_count(Batches.latest()), systems: systems()}

  @doc "Packages with format-2 builds in `batch`, or nil before the first batch."
  @spec package_count(Portal.Precompiled.Batch.t() | nil) :: non_neg_integer() | nil
  def package_count(nil), do: nil
  def package_count(batch), do: batch |> Batches.manifests_v2() |> map_size()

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
