defmodule PortalWeb.ObanResolver do
  @moduledoc """
  Oban Web access at `/admin/oban`: everything except scaling a queue.

  Oban Web shows Pro-only queue controls for any engine but
  `Oban.Engines.Basic`, and `Portal.Oban.OwnedAckEngine` cannot apply them (the
  dashboard raises). Local limits are each node's runtime config;
  `bin/portal rpc "Oban.scale_queue(...)"` still changes one live.
  """

  @behaviour Oban.Web.Resolver

  @impl true
  def resolve_access(_user) do
    [
      cancel_jobs: true,
      cancel_workflows: true,
      delete_crons: true,
      delete_jobs: true,
      insert_crons: true,
      insert_jobs: true,
      pause_crons: true,
      pause_queues: true,
      retry_jobs: true,
      retry_workflows: true,
      scale_queues: false,
      stop_queues: true,
      update_crons: true,
      update_jobs: true
    ]
  end
end
