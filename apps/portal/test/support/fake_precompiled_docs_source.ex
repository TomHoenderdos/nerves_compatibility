defmodule Portal.Test.FakePrecompiledDocsSource do
  @moduledoc """
  Stands in for `Portal.PrecompiledDocs.Source` (`config :portal,
  :precompiled_docs_source`), so no test asks Hex.

  A store started with `source_opts: [agent: agent]` reads its answers from
  `agent` (`start_link/1`) and counts the calls there. Without an agent, as
  for the application's own store in test, Hex is unreachable.
  """

  @defaults %{
    latest: {:ok, "0.10.6"},
    files: {:ok, %{}},
    delay: 0,
    latest_delay: 0,
    calls: %{latest_version: 0, fetch: 0},
    fetched: []
  }

  @doc """
  An agent holding the answers: `:latest` (`latest_version/1`'s, or `:raise`),
  `:files` (`fetch/2`'s for any version), and the ms `fetch/2` (`:delay`) and
  `latest_version/1` (`:latest_delay`) sleep before answering.
  """
  def start_link(answers \\ []) do
    Agent.start_link(fn -> Map.merge(@defaults, Map.new(answers)) end)
  end

  def set(agent, answers), do: Agent.update(agent, &Map.merge(&1, Map.new(answers)))

  def calls(agent), do: Agent.get(agent, & &1.calls)

  @doc "The versions fetched, oldest first."
  def fetched(agent), do: Agent.get(agent, &Enum.reverse(&1.fetched))

  def latest_version(opts \\ []) do
    case opts[:agent] do
      nil ->
        {:error, :unreachable}

      agent ->
        delay = Agent.get(agent, & &1.latest_delay)
        if delay > 0, do: Process.sleep(delay)

        case answer(agent, :latest_version, & &1.latest) do
          :raise -> raise "registry exploded"
          answer -> answer
        end
    end
  end

  def fetch(version, opts \\ []) do
    case opts[:agent] do
      nil ->
        {:error, :unreachable}

      agent ->
        Agent.update(agent, &%{&1 | fetched: [version | &1.fetched]})
        delay = Agent.get(agent, & &1.delay)
        if delay > 0, do: Process.sleep(delay)
        answer(agent, :fetch, & &1.files)
    end
  end

  defp answer(agent, call, get) do
    Agent.get_and_update(agent, fn state ->
      {get.(state), update_in(state, [:calls, call], &(&1 + 1))}
    end)
  end
end
