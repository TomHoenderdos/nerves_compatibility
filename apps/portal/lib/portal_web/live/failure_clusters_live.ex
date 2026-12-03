defmodule PortalWeb.FailureClustersLive do
  @moduledoc """
  `/failure_clusters`: failing builds grouped by likely root cause
  (`Portal.Catalog.failure_clusters/1`). One card per cluster: its title,
  counts and hint, the packages it hits as tags, and a sample log in the
  `--night` panel (`.n-log`, `site.css`).

  The sample is the tail of one log, so its lines carry no numbers and only
  its first error line is marked (`PortalWeb.SiteComponents.log_hit?/2`),
  as on the package page's excerpt.
  """
  use PortalWeb, :live_view

  import PortalWeb.SiteComponents, only: [failures_switch: 1, log_hit?: 2, log_hit_pattern: 0]

  alias Portal.Catalog
  alias PortalWeb.PrecompiledHomeHTML

  @impl true
  def mount(_params, _session, socket) do
    pattern = log_hit_pattern()

    clusters =
      50
      |> Catalog.failure_clusters()
      |> Enum.with_index(1)
      |> Enum.map(fn {cluster, rank} ->
        Map.merge(cluster, %{
          rank: rank,
          package_names: package_names(cluster.entries),
          sample_lines: sample_lines(cluster.sample_log, pattern)
        })
      end)

    {:ok,
     socket
     |> assign(:page_title, "Failure clusters")
     |> assign(
       :page_description,
       "Nerves build failures grouped by root cause, each with a sample log and a " <>
         "hint for what actually fixes it."
     )
     |> assign(:clusters, clusters)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:clusters} current_user={@current_user}>
      <div class="n-wrap n-section--tight">
        <div class="n-page">
          <div class="n-page__head">
            <span class="n-eyebrow">Failures</span>
            <h1 class="n-h2">Failure clusters</h1>
            <p class="n-lede">
              Failing builds grouped by likely root cause. A failure does not prove a
              package is unusable: a fix may be one config change away.
            </p>
            <.failures_switch active={:clusters} />
          </div>

          <p :if={@clusters == []} class="n-card n-page__empty">
            No failure clusters: every build passes.
          </p>

          <div :if={@clusters != []} class="n-clusters">
            <article :for={c <- @clusters} id={"cluster-#{c.rank}"} class="n-card n-cluster">
              <div class="n-cluster__head">
                <h2 class="n-cluster__title">{c.title}</h2>
                <span class="n-cluster__count">
                  {count(c.systems, "failure")} · {count(c.packages, "package")}
                </span>
              </div>
              <p class="n-cluster__hint">{c.hint}</p>

              <details :if={c.package_names != []} class="n-cluster__pkgs">
                <summary>Show {count(length(c.package_names), "affected package")}</summary>
                <ul class="n-cluster__tags">
                  <li :for={name <- c.package_names}>
                    <a class="n-tag" href={~p"/packages/#{name}"}>{name}</a>
                  </li>
                </ul>
              </details>

              <div :if={c.sample_lines != []} class="n-log">
                <div class="n-log__head">
                  <span>Representative log</span>
                  <span>last {count(length(c.sample_lines), "line")}</span>
                </div>
                <pre class="n-log__body"><code><span :for={{text, hit} <- c.sample_lines} class="n-log__ln" data-hit={hit}>{text}</span></code></pre>
              </div>
            </article>
          </div>
        </div>
      </div>
    </Layouts.site>
    """
  end

  # One tag per package however many of its boards are in the cluster.
  defp package_names(entries) do
    entries |> Enum.map(& &1.package) |> Enum.uniq() |> Enum.sort()
  end

  # `{text, marked?}` per line, the first error line marked. A trailing
  # newline is not a line.
  defp sample_lines(nil, _pattern), do: []

  defp sample_lines(log, pattern) do
    lines = log |> String.trim_trailing("\n") |> String.split("\n")
    first = Enum.find_index(lines, &log_hit?(&1, pattern))

    lines
    |> Enum.with_index()
    |> Enum.map(fn {text, index} -> {text, index == first} end)
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{PrecompiledHomeHTML.delimit(n)} #{noun}s"
end
