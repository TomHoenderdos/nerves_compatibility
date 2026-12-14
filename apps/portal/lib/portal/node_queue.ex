defmodule Portal.NodeQueue do
  @moduledoc """
  This node's own Oban queue, `node_<slug>`, for work that must run on the node
  whose disk it touches:

    * `Portal.Workers.Ingest` of a local build: builds hand their result over
      through the run's scratch dir on this node. On a shared queue another host
      could take the ingest and find no `result.json`.
    * `Portal.Workers.Sweep`, queued hourly by this node itself
      (`Portal.Oban.NodeSweep`), so every builder's disk gets swept.

  Every build node runs its node queue, as wide as the `node` entry of
  `OBAN_QUEUES` (default 2). A node that runs no builds (the web host) has none.
  A sweep is unique per queue, so it takes at most one slot.

  `Portal.Workers.WarmNerves` has its own per-node queue with limit 1: Oban without
  Pro has no per-worker limit, and parallel warms would all write the one Nerves
  cache and hold ingest slots for minutes.

  An `ingest:N` entry in `OBAN_QUEUES`, from before the node queue, is read
  as `node:N` and logged at boot: no node runs a shared ingest queue.
  """

  require Logger

  @default_limit 2

  @doc "This node's own queue."
  @spec name(node()) :: String.t()
  def name(node \\ node()), do: "node_" <> slug(node)

  @doc "`node`'s name as it appears in its per-node queue names."
  @spec slug(node()) :: String.t()
  def slug(node),
    do: node |> Atom.to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_")

  @doc "Whether a node with these Oban `queues` runs builds."
  @spec build_node?(keyword() | false | nil) :: boolean()
  def build_node?(queues) when is_list(queues), do: Keyword.get(queues, :builds, 0) > 0
  def build_node?(_queues), do: false

  @doc """
  How wide the node queue runs, given this node's configured Oban `queues`:
  its `node` entry, else a legacy `ingest` one, else #{@default_limit}; nil
  when the node runs no builds.
  """
  @spec limit(keyword() | false | nil) :: pos_integer() | keyword() | nil
  def limit(queues) do
    if build_node?(queues),
      do: Keyword.get_lazy(queues, :node, fn -> Keyword.get(queues, :ingest, @default_limit) end),
      else: nil
  end

  @doc """
  `oban_config` with its `node` and legacy `ingest` entries replaced by
  `node`'s own queue, `limit/1` wide, when the node runs builds. Oban wants
  queue names as keyword keys, so this makes one atom per node, from the
  node's own name.
  """
  @spec with_queue(keyword(), node()) :: keyword()
  def with_queue(oban_config, node \\ node()) do
    case Keyword.get(oban_config, :queues) do
      queues when is_list(queues) ->
        limit = limit(queues)
        log_legacy_ingest(queues, limit, node)
        rest = Keyword.drop(queues, [:node, :ingest])
        Keyword.replace!(oban_config, :queues, rest ++ node_queues(rest, limit, node))

      _off ->
        oban_config
    end
  end

  defp node_queues(_queues, nil, _node), do: []

  # Atoms come from the boot node name, never a request: one per host, once at boot.
  # sobelow_skip ["DOS.StringToAtom"]
  defp node_queues(queues, limit, node) do
    warn_if_unnamed(node)

    queue = String.to_atom(name(node))
    if Keyword.has_key?(queues, queue), do: [], else: [{queue, limit}]
  end

  defp log_legacy_ingest(queues, limit, node) do
    with {:ok, width} <- Keyword.fetch(queues, :ingest) do
      gone =
        "OBAN_QUEUES names ingest:#{inspect(width)}; no node runs a shared ingest queue any more"

      cond do
        limit == nil ->
          Logger.warning("#{gone}, and this node runs no builds, so it is ignored. Remove it.")

        Keyword.has_key?(queues, :node) ->
          Logger.warning("#{gone}, and node:#{inspect(limit)} sizes #{name(node)}. Remove it.")

        true ->
          Logger.warning(
            "#{gone}, so it is read as node:#{inspect(width)} and sizes #{name(node)}. " <>
              "Rename it to node:#{inspect(width)}."
          )
      end
    end
  end

  # Several unnamed build hosts would share one `nonode@nohost` queue: the
  # cross-host ingest this module exists to prevent.
  defp warn_if_unnamed(:nonode@nohost) do
    Logger.warning(
      "this node runs builds without a node name; its queue " <>
        "#{name(:nonode@nohost)} is only node-local while it is the only build host"
    )
  end

  defp warn_if_unnamed(_node), do: :ok
end
