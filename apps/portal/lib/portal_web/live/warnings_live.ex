defmodule PortalWeb.WarningsLive do
  use PortalWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :page_title, "Warnings")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.site flash={@flash} active={:warnings} current_user={@current_user}>
      <div class="n-wrap n-section--tight">
        <div class="n-page">
          <div class="n-page__head">
            <span class="n-eyebrow">Warnings</span>
            <h1 class="n-h2">Warnings</h1>
            <p class="n-lede">Compiler and dialyzer warnings across packages, coming soon.</p>
          </div>
        </div>
      </div>
    </Layouts.site>
    """
  end
end
