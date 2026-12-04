defmodule Portal.PrecompiledDocs do
  @moduledoc """
  The `precompiled` package's README, CHANGELOG and guides as
  `/precompiled/docs` serves them: those of the newest stable release,
  rendered once per version.

  One process owns them. It asks the Hex registry for the newest release at
  most once per check interval (10 minutes; `Portal.HexDeps` caches the
  registry for an hour), fetches and renders a new release once, and keeps
  the last good version when Hex or the release fails. With no version yet, a
  failed check is retried sooner: after 30 seconds, then 60, 120 and so on up
  to the interval, so a Hex outage at boot does not cost ten minutes of 503.
  Every next check is counted from the end of the one before, which can take
  minutes against an unreachable Hex.

  `current/1` reads the docs from the process's ETS table without a call.
  Only a caller with no version to serve yet waits for the process, at most
  15 seconds, so concurrent first requests share one fetch and one render.

  `Portal.PrecompiledDocs.Render` can raise, run for minutes and multiply its
  input on hostile Markdown, and whoever publishes the package controls the
  Markdown. So each page renders in its own process, under a heap cap and a
  deadline, and a page that raises, runs out, or renders to more than 2 MB is
  `:failed` while the others serve. Its URL then points at HexDocs. The next
  two checks of the same release render its failed pages again; after that a
  page stays failed until a new release, since a hostile page fails every
  time and each attempt can cost seconds and a 200 MB heap.

  Only the web host reads the release at boot (`fetch_at_boot?/1`); any other
  node reads it on its first request, if one ever comes.
  """

  use GenServer

  require Logger

  alias Portal.PrecompiledDocs.Render
  alias Portal.PrecompiledDocs.Source

  @nav [
    %{group: "Overview", slugs: ["readme"]},
    %{group: "Getting started", slugs: ~w(setup nerves device)},
    %{group: "Reference", slugs: ~w(configuration matching)},
    %{group: "Explanation", slugs: ["trust"]},
    %{group: "Troubleshooting", slugs: ~w(troubleshooting limitations)},
    %{group: "Changelog", slugs: ["changelog"]}
  ]

  @check_interval :timer.minutes(10)
  @retry_interval :timer.seconds(30)
  @page_retries 2
  @wait :timer.seconds(15)
  @render_timeout :timer.seconds(10)
  @max_html_bytes 2 * 1024 * 1024
  @max_heap_words div(200 * 1024 * 1024, :erlang.system_info(:wordsize))

  @typedoc "A rendered page, or `:failed` when it could not be rendered."
  @type page :: Render.page() | :failed
  @type docs :: %{version: String.t(), pages: %{String.t() => page()}}

  @doc """
  The guide groups and their order, as the package's `groups_for_extras`
  has them, with the README and the CHANGELOG in groups of their own.
  """
  @spec nav() :: [%{group: String.t(), slugs: [String.t()]}]
  def nav, do: @nav

  @doc """
  The docs of the newest release the process could read, or
  `{:error, :unavailable}` when it has none yet (or none runs as `name`).
  """
  @spec current(atom()) :: {:ok, docs()} | {:error, :unavailable}
  def current(name \\ __MODULE__) do
    case lookup(name) do
      {nil, _next_check, wait} ->
        await(name, wait)

      {docs, next_check, _wait} ->
        if now() >= next_check, do: GenServer.cast(name, :check)
        {:ok, docs}

      nil ->
        {:error, :unavailable}
    end
  end

  defp lookup(table) do
    case :ets.lookup(table, :docs) do
      [{:docs, docs, next_check, wait}] -> {docs, next_check, wait}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp await(server, wait) do
    GenServer.call(server, :current, wait)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Options: `:name`, `:source` (default: `config :portal,
  :precompiled_docs_source`, else `Portal.PrecompiledDocs.Source`),
  `:source_opts` (passed to its calls), `:fetch_at_boot` (default
  `fetch_at_boot?/1`), and in ms `:check_interval`, `:retry_interval` (the
  first retry while there is no version), `:wait` and `:render_timeout`, and
  `:max_html_bytes`.
  """
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @impl true
  def init(opts) do
    table =
      :ets.new(Keyword.fetch!(opts, :name), [:named_table, :protected, read_concurrency: true])

    state = %{
      table: table,
      source:
        Keyword.get_lazy(opts, :source, fn ->
          Application.get_env(:portal, :precompiled_docs_source, Source)
        end),
      source_opts: Keyword.get(opts, :source_opts, []),
      task_supervisor: Keyword.get(opts, :task_supervisor, Portal.TaskSupervisor),
      check_interval: Keyword.get(opts, :check_interval, @check_interval),
      retry_interval: Keyword.get(opts, :retry_interval, @retry_interval),
      backoff: Keyword.get(opts, :retry_interval, @retry_interval),
      wait: Keyword.get(opts, :wait, @wait),
      render_timeout: Keyword.get(opts, :render_timeout, @render_timeout),
      max_html_bytes: Keyword.get(opts, :max_html_bytes, @max_html_bytes),
      docs: nil,
      retried: %{},
      next_check: now()
    }

    publish(state)

    if Keyword.get_lazy(opts, :fetch_at_boot, &fetch_at_boot?/0),
      do: {:ok, state, {:continue, :check}},
      else: {:ok, state}
  end

  @doc """
  Whether this node reads the release at boot: only one that serves the
  public site. As for `Portal.Catalog.Warmup`, every host serves HTTP (the
  deploy health-checks each), and the web host is the one that runs the
  `intake` queue. `:server?` and `:queues` stand in for this node's.
  """
  @spec fetch_at_boot?(keyword()) :: boolean()
  def fetch_at_boot?(opts \\ []) do
    server? =
      Keyword.get_lazy(opts, :server?, fn ->
        Phoenix.Endpoint.server?(:portal, PortalWeb.Endpoint)
      end)

    queues =
      Keyword.get_lazy(opts, :queues, fn ->
        :portal |> Application.get_env(Oban, []) |> Keyword.get(:queues, [])
      end)

    server? and Keyword.has_key?(queues, :intake)
  end

  @impl true
  def handle_continue(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_cast(:check, state) do
    {:noreply, if(due?(state), do: check(state), else: state)}
  end

  # Only callers without docs get here. Those queued behind a check find it
  # done, so they share it.
  @impl true
  def handle_call(:current, _from, state) do
    state = if state.docs == nil and due?(state), do: check(state), else: state

    case state.docs do
      nil -> {:reply, {:error, :unavailable}, state}
      docs -> {:reply, {:ok, docs}, state}
    end
  end

  defp due?(state), do: now() >= state.next_check

  defp now, do: System.monotonic_time(:millisecond)

  defp publish(state) do
    :ets.insert(state.table, {:docs, state.docs, state.next_check, state.wait})
    state
  end

  # While it runs, readers see the next check an interval away and stop
  # asking for it. When it ends, the next one is counted from then, so the
  # callers that queued behind a slow check find it not yet due.
  defp check(state) do
    publish(%{state | next_check: now() + state.check_interval})
    {result, state} = refresh(state)
    publish(schedule(result, state))
  end

  defp schedule(:error, %{docs: nil} = state) do
    %{
      state
      | next_check: now() + min(state.backoff, state.check_interval),
        backoff: min(state.backoff * 2, state.check_interval)
    }
  end

  defp schedule(_result, state),
    do: %{state | next_check: now() + state.check_interval, backoff: state.retry_interval}

  defp refresh(state) do
    current = state.docs && state.docs.version

    case source(state, :latest_version, []) do
      {:ok, ^current} when current != nil ->
        {:ok, render_failed(state)}

      {:ok, version} ->
        case source(state, :fetch, [version]) do
          {:ok, files} ->
            pages = render(files, version, state)
            {:ok, %{state | docs: %{version: version, pages: pages}, retried: %{}}}

          error ->
            {:error, keep(state, "cannot fetch precompiled #{version}", error)}
        end

      error ->
        {:error, keep(state, "cannot read the newest precompiled release", error)}
    end
  end

  # The pages of the current release that failed and have retries left,
  # rendered again; the good ones are kept as they are.
  defp render_failed(%{docs: %{pages: pages}} = state) do
    failed = for {slug, :failed} <- pages, retries_left?(state, slug), do: slug

    if failed == [], do: state, else: render_again(state, failed)
  end

  defp retries_left?(state, slug), do: Map.get(state.retried, slug, 0) < @page_retries

  defp render_again(%{docs: %{version: version, pages: pages}} = state, failed) do
    case source(state, :fetch, [version]) do
      {:ok, files} ->
        pages = Map.merge(pages, render(Map.take(files, failed), version, state))

        retried =
          Map.merge(state.retried, Map.new(failed, &{&1, Map.get(state.retried, &1, 0) + 1}))

        %{state | docs: %{state.docs | pages: pages}, retried: retried}

      error ->
        keep(state, "cannot fetch precompiled #{version} to render its failed pages", error)
    end
  end

  defp keep(state, what, error) do
    version = if state.docs, do: state.docs.version, else: "none"

    Logger.warning(
      "precompiled docs: #{what}, serving #{version}: #{inspect(error, limit: 10, printable_limit: 200)}"
    )

    state
  end

  # A raise here would take the last good version down with the process.
  defp source(state, fun, args) do
    apply(state.source, fun, args ++ [state.source_opts])
  rescue
    error -> {:error, {:raised, error.__struct__}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp render(files, version, state) do
    github = Application.fetch_env!(:portal, :precompiled_client_url)

    for {slug, markdown} <- files, slug in Source.slugs(), into: %{} do
      {slug, render_page(markdown, slug, version, github, state)}
    end
  end

  # One page at a time, so a hostile release costs at most one heap cap.
  defp render_page(markdown, slug, version, github, state) do
    max_html_bytes = state.max_html_bytes

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        isolated_render(markdown, slug, version, github, max_html_bytes)
      end)

    result =
      case Task.yield(task, state.render_timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, reason} -> {:error, reason}
        nil -> {:error, :timeout}
      end

    case result do
      {:ok, page} ->
        page

      {:error, reason} ->
        Logger.warning(
          "precompiled #{version}: the #{slug} page could not be rendered (#{inspect(reason)}); it links to HexDocs"
        )

        :failed
    end
  end

  # Only the exception's name leaves the process: its message, and a crash
  # report's arguments, can quote the Markdown.
  defp isolated_render(markdown, slug, version, github, max_html_bytes) do
    Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
    page = Render.page(markdown, slug, version, github)
    bytes = page.html |> Phoenix.HTML.safe_to_string() |> byte_size()

    if bytes > max_html_bytes, do: {:error, {:too_large, bytes}}, else: {:ok, page}
  rescue
    error -> {:error, {:raised, error.__struct__}}
  catch
    kind, _value -> {:error, kind}
  end
end
