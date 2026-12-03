defmodule PortalWeb.BuildProgress do
  @moduledoc """
  Where a package's newest build stands: the stage list while it is on its way,
  and why it failed when it did. Fed by `Portal.ScanRequests.package_progress/1`
  and rendered on the package page, which is the only place a build is shown.
  """
  use Phoenix.Component

  @stages [
    {:queued, "Queued", "Accepted and scheduled on the builds queue."},
    {:building, "Building firmware", "Compiling per Nerves system in the build container."},
    {:ingesting, "Ingest results", "Persist runs and archive precompiled artifacts."}
  ]

  @stage_order Enum.map(@stages, &elem(&1, 0))

  @doc "Whether `state` is one of the stages a build passes through."
  def staged?(state), do: state in @stage_order

  @doc "The later of two stages, so a live update never moves the list backwards."
  def later_stage(a, b) do
    if Enum.find_index(@stage_order, &(&1 == b)) > Enum.find_index(@stage_order, &(&1 == a)),
      do: b,
      else: a
  end

  attr :progress, :map, required: true

  attr :first_build?, :boolean,
    default: true,
    doc: "false when the package already has results this build would replace"

  def build_progress(assigns) do
    ~H"""
    <div class="n-bp">
      <div class="n-bp__head">
        <span id="request-status" class={["n-pill", status_pill_class(@progress.state)]}>
          {label(@progress.state)}
        </span>
        <span :if={@progress.version} class="n-bp__version">
          {@progress.version}
        </span>
      </div>
      <p class="n-bp__desc">{explanation(@progress.state, @first_build?)}</p>

      <%!-- A request waiting for review has not been scheduled, so it has no
      stages yet; a failed one replaces the list with the reason it stopped. --%>
      <ol :if={staged?(@progress.state)} id="build-stages" class="n-bp__stages">
        <li
          :for={{key, label, desc} <- stages()}
          id={"build-stage-#{key}"}
          data-state={stage_state(key, @progress.state)}
          class={["n-bp__stage", "n-bp__stage--#{stage_state(key, @progress.state)}"]}
        >
          <span class="n-bp__stage-icon">
            <span :if={stage_state(key, @progress.state) == :done} aria-hidden="true">✓</span>
            <span
              :if={stage_state(key, @progress.state) == :active}
              class="n-bp__stage-dot"
              aria-hidden="true"
            ></span>
          </span>
          <div>
            <div class="n-bp__stage-title">{label}</div>
            <div class="n-bp__stage-desc">{desc}</div>
          </div>
        </li>
      </ol>

      <%!-- A failure can arrive with a reason and no log (a crash before the
      runner wrote one), so each part shows on its own. --%>
      <div
        :if={@progress.state == :failed and (@progress.error_reason || @progress.error_log)}
        id="request-failure"
        class="n-bp__failure"
      >
        <div :if={@progress.error_reason} id="request-error-reason" class="n-bp__reason">
          build failed: {@progress.error_reason}
        </div>
        <div :if={@progress.summary} id="request-failure-summary" class="n-bp__summary">
          <div class="n-bp__summary-label">Why it failed</div>
          <pre class="n-bp__summary-pre">{@progress.summary}</pre>
        </div>
        <%!-- The cause of a failure is at the end of the log, so the scroller is
        reversed: a column-reverse flex box starts scrolled to its bottom. --%>
        <div :if={@progress.error_log} id="request-error-log" class="n-bp__log">
          <div data-starts-at-end class="n-bp__log-scroll">
            <pre class="n-bp__log-pre">{@progress.error_log}</pre>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp stages, do: @stages

  defp stage_state(key, current) do
    position = Enum.find_index(@stage_order, &(&1 == key))
    current_position = Enum.find_index(@stage_order, &(&1 == current))

    cond do
      position < current_position -> :done
      position == current_position -> :active
      true -> :pending
    end
  end

  defp label(:review), do: "Waiting for review"
  defp label(:queued), do: "Queued"
  defp label(:building), do: "Building"
  defp label(:ingesting), do: "Ingesting results"
  defp label(:failed), do: "Build failed"

  defp status_pill_class(:failed), do: "n-pill--fail"
  defp status_pill_class(_), do: "n-pill--unknown"

  defp explanation(:review, _first_build?),
    do: "Requests made without verifying ownership are read by an admin before they are built."

  defp explanation(:queued, true),
    do: "It is in the build queue. Its results appear here once the first build finishes."

  defp explanation(:queued, false),
    do: "A new build is in the queue. Its results replace these when it finishes."

  defp explanation(state, true) when state in [:building, :ingesting],
    do: "Its firmware is being built right now. Results appear here when it finishes."

  defp explanation(state, false) when state in [:building, :ingesting],
    do: "A new build is running. Its results replace these when it finishes."

  defp explanation(:failed, true),
    do: "The first build did not produce a result, so there is nothing to show yet."

  defp explanation(:failed, false),
    do:
      "The newest build did not produce a result. The results below are from the last one that did."
end
