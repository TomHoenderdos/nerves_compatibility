defmodule Portal.ScanRequests do
  @moduledoc """
  Ash domain for package scan request state.
  """

  use Ash.Domain
  import Ash.Expr
  import Ecto.Query, only: [dynamic: 2, from: 2]
  require Ash.Query

  resources do
    resource(Portal.ScanRequests.ScanRequest)
  end

  alias Portal.AdminEvents
  alias Portal.ScanRequests.ScanRequest
  alias Portal.Builders.Routing
  alias Portal.Workers.Progress

  @admin_page_size 50

  @doc "A bounded page of anonymous requests awaiting review, with the total count."
  def pending_anonymous_page(page \\ 1) do
    ScanRequest
    |> Ash.Query.filter(expr(source == :anonymous_manual and status == :pending))
    |> admin_page(page)
  end

  @doc """
  The newest `limit` requests that ended in `error`, each with the lines of its
  runner excerpt that say why (`Portal.ScanRequests.FailureSummary`). A failed
  request leaves the queue, so without this the admin page has no way back to
  its log.
  """
  def recent_failures(limit \\ 10) do
    ScanRequest
    |> Ash.Query.filter(expr(status == :error))
    |> Ash.Query.sort(updated_at: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.read!(domain: __MODULE__)
    |> Enum.map(fn request ->
      %{
        id: request.id,
        package_name: request.package_name,
        version: request.version,
        error_reason: request.error_reason,
        failed_at: request.updated_at,
        summary: Portal.ScanRequests.FailureSummary.from_log(request.error_log)
      }
    end)
  end

  @doc "A bounded page of accepted or queued requests, oldest first, with the total count."
  def queue_page(page \\ 1) do
    ScanRequest
    |> Ash.Query.filter(expr(status in [:accepted, :queued]))
    |> admin_page(page)
  end

  defp admin_page(query, requested_page) do
    total = Ash.count!(query, domain: __MODULE__)
    total_pages = Kernel.max(1, div(total + @admin_page_size - 1, @admin_page_size))
    page = requested_page |> page_number() |> Kernel.min(total_pages)
    offset = (page - 1) * @admin_page_size

    entries =
      query
      |> Ash.Query.select([:id, :package_name, :source, :status, :subject, :inserted_at])
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)
      |> Ash.Query.limit(@admin_page_size)
      |> Ash.Query.offset(offset)
      |> Ash.read!(domain: __MODULE__)

    %{entries: entries, total: total, page: page, total_pages: total_pages, offset: offset}
  end

  defp page_number(page) when is_integer(page) and page > 0, do: page

  defp page_number(page) when is_binary(page) do
    case Integer.parse(page) do
      {number, ""} when number > 0 -> number
      _ -> 1
    end
  end

  defp page_number(_page), do: 1

  @doc """
  The build a package's page should show, from its newest request worth
  showing, or nil:

      %{request_id:, state:, summary:, error_log:, error_reason:, version:}

  `state` is `:review` (an anonymous request nobody has approved yet),
  `:queued`, `:building` or `:failed`. Rejected requests never show -- the
  package is not one we build -- and neither do built ones, whose result is the
  page itself.

  A failure only shows if it happened after the package's latest run. An older
  one is superseded by results the page already has; a newer one is a rebuild
  that broke, which the page must not hide behind the last good result.

  Over existing results an `accepted` or `queued` request only shows while a
  build job for it is alive. A row stranded without one never moves, and would
  otherwise sit above the results as a build forever about to start. A package
  with no results still shows it: there the request is all the page has.
  """
  @spec package_progress(String.t()) :: map() | nil
  def package_progress(package_name) when is_binary(package_name) do
    failed_since = latest_run_at(package_name)

    failed =
      if failed_since,
        do:
          dynamic(
            [r],
            r.status == "error" and r.updated_at > type(^failed_since, :utc_datetime_usec)
          ),
        else: dynamic([r], r.status == "error")

    shown = dynamic([r], r.status in ["pending", "accepted", "queued"] or ^failed)

    from(r in "portal_scan_requests",
      where: r.package_name == ^package_name,
      where: ^shown,
      order_by: [desc: r.inserted_at, desc: r.id],
      limit: 1,
      select: %{
        id: type(r.id, Ecto.UUID),
        status: r.status,
        version: r.version,
        error_reason: r.error_reason,
        error_log: r.error_log
      }
    )
    |> Portal.Repo.one()
    |> progress(not is_nil(failed_since))
  end

  defp progress(nil, _results?), do: nil

  defp progress(request, results?) do
    case progress_state(request, results?) do
      nil ->
        nil

      state ->
        %{
          request_id: request.id,
          state: state,
          summary: Portal.ScanRequests.FailureSummary.from_log(request.error_log),
          error_log: request.error_log,
          error_reason: request.error_reason,
          version: request.version
        }
    end
  end

  defp progress_state(%{status: "pending"}, _results?), do: :review
  defp progress_state(%{status: "error"}, _results?), do: :failed
  defp progress_state(%{id: id}, results?), do: open_state(id, results?)

  # Run rows are timestamped by ingestion, the moment their results became what
  # the page shows; `finished_at` is the worker's clock and can lag that.
  defp latest_run_at(package_name) do
    from(r in "catalog_runs",
      join: p in "catalog_packages",
      on: p.id == r.package_id,
      where: p.name == ^package_name,
      select: type(max(r.inserted_at), :utc_datetime_usec)
    )
    |> Portal.Repo.one()
  end

  @dead_job_states ["discarded", "cancelled"]

  defp open_state(request_id, results?) do
    case Portal.Admin.queue_positions([request_id]) do
      %{^request_id => %{state: "executing"}} -> :building
      %{^request_id => %{state: state}} when state not in @dead_job_states -> :queued
      _no_live_job when results? -> nil
      _no_live_job -> :queued
    end
  end

  def create_once(attrs) when is_map(attrs) do
    package_name = Map.fetch!(attrs, :package_name)
    requested_status = Map.get(attrs, :status, :accepted)

    # Not attributes of the request -- they are instructions to the build job,
    # so they are stripped here rather than handed to a changeset that would
    # reject them. See `Portal.Workers.Build` for what each one does, and
    # `Portal.BulkRebuild` for the only caller that sets scope and sweep id.
    {build_opts, attrs} = Map.split(attrs, [:force, :scope, :systems, :sweep_id, :pin_local])

    request_result =
      case open_request_for_package(package_name) do
        nil ->
          create_request(attrs)

        %ScanRequest{status: :pending} = request when requested_status in [:accepted, :queued] ->
          replace_open_request(request, attrs)

        %ScanRequest{} = request ->
          {:ok, request}
      end

    request_result
    |> maybe_enqueue_accepted(requested_status, build_opts)
    |> announce_queue_change()
  end

  def open_request_for_package(package_name) when is_binary(package_name) do
    ScanRequest
    |> Ash.Query.filter(
      expr(package_name == ^package_name and status in [:pending, :accepted, :queued])
    )
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read!(domain: __MODULE__)
    |> List.first()
  end

  def approve_anonymous_request(id, admin_user) do
    with {:ok, request} <- get_request(id),
         :ok <- ensure_pending_anonymous(request),
         {:ok, request} <- update_review(request, :accepted, nil) do
      request
      |> enqueue_build(:anonymous_manual, admin_user: admin_user)
      |> announce_review(request.id)
    end
  end

  def reject_anonymous_request(id, admin_user) do
    with {:ok, request} <- get_request(id),
         :ok <- ensure_pending_anonymous(request) do
      request
      |> update_review(:rejected, "Rejected by #{admin_user.username}")
      |> announce_review(request.id)
    end
  end

  # A package page showing "Waiting for review" follows `request:<id>`, the
  # same topic the build pipeline reports on, so a review is announced there
  # too. Approval of a name hex.pm turns out not to know closes the request
  # (see `enqueue_build/3`), which the page hears as a rejection.
  # The admin queue is announced at the write itself (`update_review/3`
  # below, or `set_status/3`'s write inside `enqueue_build/3`), not here --
  # `enqueue_build/3`'s hex lookup can fail in ways this function does not
  # pattern-match below, and an admin's accept must still be announced even
  # when it gets no further than `update_review/3`.
  defp announce_review({:ok, %ScanRequest{status: status}} = result, id)
       when status in [:queued, :rejected] do
    Progress.broadcast(id, status, %{})
    result
  end

  defp announce_review({:error, reason} = result, id)
       when reason in [:unknown_package, :unknown_package_version] do
    Progress.broadcast(id, :rejected, %{})
    result
  end

  defp announce_review(result, _id), do: result

  # A new row and a status change both move at least one card on the admin
  # queue page, so both announce it there. Only a successful write does:
  # an `{:error, _}` here means nothing was moved.
  defp announce_queue_change({:ok, _request} = result) do
    AdminEvents.broadcast(:queue)
    result
  end

  defp announce_queue_change(result), do: result

  # This used to read every row and filter in Elixir. It is called from
  # `RequestRedirectController.show/2` on a public route, and up to four times
  # per build from `Progress.mark/3` — against a table that
  # grows one row per Hex release discovered across the catalog, and whose rows
  # now carry up to 16 KB of `error_log` each.
  #
  # The id comes straight off `/requests/:id`, so it is not necessarily a UUID.
  # Ash turns an uncastable filter value into an `InvalidFilterValue` error and,
  # inside a transaction, into a rollback throw, where the old full scan simply
  # found nothing — so the shape is checked before the query is built.
  def get_request(id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {:ok, %ScanRequest{} = request} <-
           ScanRequest
           |> Ash.Query.filter(expr(id == ^uuid))
           |> Ash.read_one(domain: __MODULE__) do
      {:ok, request}
    else
      :error -> {:error, :not_found}
      {:ok, nil} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  def get_request(_id), do: {:error, :not_found}

  @doc """
  Update a request's lifecycle status (and optionally error_reason / error_log / run_id).
  Used by the Build worker to mark requests built/rejected/error.
  """
  def set_status(request_or_id, status, opts \\ [])

  def set_status(%ScanRequest{} = request, status, opts) do
    request
    |> Ash.Changeset.for_update(:set_status, %{
      status: status,
      error_reason: Keyword.get(opts, :error_reason),
      error_log: Keyword.get(opts, :error_log),
      run_id: Keyword.get(opts, :run_id)
    })
    |> Ash.update(domain: __MODULE__)
    |> announce_queue_change()
  end

  def set_status(id, status, opts) when is_binary(id) do
    with {:ok, request} <- get_request(id) do
      set_status(request, status, opts)
    end
  end

  defp create_request(attrs) do
    ScanRequest
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(domain: __MODULE__)
  end

  defp replace_open_request(request, attrs) do
    request
    |> Ash.Changeset.for_update(:replace_open_request, %{
      source: Map.fetch!(attrs, :source),
      status: Map.get(attrs, :status, :accepted),
      user_id: Map.get(attrs, :user_id),
      subject: Map.get(attrs, :subject),
      verification_provider: Map.get(attrs, :verification_provider),
      error_reason: Map.get(attrs, :error_reason)
    })
    |> Ash.update(domain: __MODULE__)
  end

  defp ensure_pending_anonymous(%ScanRequest{source: :anonymous_manual, status: :pending}),
    do: :ok

  defp ensure_pending_anonymous(_request), do: {:error, :not_pending_anonymous}

  defp update_review(request, status, error_reason) do
    request
    |> Ash.Changeset.for_update(:review, %{
      status: status,
      error_reason: error_reason
    })
    |> Ash.update(domain: __MODULE__)
    |> announce_queue_change()
  end

  defp maybe_enqueue_accepted({:ok, %ScanRequest{} = request}, requested_status, build)
       when requested_status in [:accepted, :queued] do
    enqueue_build(request, request.source, build: build)
  end

  defp maybe_enqueue_accepted(result, _requested_status, _build), do: result

  # Options:
  #
  #   * `:admin_user` - stamps the request as approved by that admin.
  #   * `:build` - a map of `:force`/`:scope`/`:systems`/`:sweep_id`/`:pin_local` instructions
  #     for the build job. See `insert_build_job/4`.
  defp enqueue_build(%ScanRequest{} = request, source, opts) do
    admin_user = Keyword.get(opts, :admin_user)
    build = Keyword.get(opts, :build, %{})

    case version_resolver().latest_version(request.package_name) do
      {:ok, version} ->
        with {:ok, _job} <- insert_build_job(request, version, source, build),
             {:ok, request} <- set_status(request, :queued) do
          maybe_mark_admin_approval(request, admin_user)
        end

      {:error, reason} when reason in [:unknown_package, :unknown_package_version] ->
        # The row is committed before we ever ask hex whether the package
        # exists, and `open_request_for_package/1` matches only open statuses.
        # Leaving it `:accepted` stranded it there for good: the caller's
        # `{:cancel, reason}` tidied up the job but not the row, and every later
        # request for the same name short-circuited to the dead one and was
        # never scanned. Close it out here instead.
        _ = set_status(request, :rejected, error_reason: "package not found on hex.pm")
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_build_job(request, version, source, build) do
    # `force` is omitted rather than set to `false` so that an ordinary request
    # remains deduplicated against a forced job for the same request. The
    # request id is also a uniqueness key: another request's job cannot deliver
    # this request's completion notification.
    args =
      %{package: request.package_name, version: version, scan_request_id: request.id}
      |> put_if(:force, build[:force] == true, true)
      |> put_if(:scope, build[:scope] in ["targets", "argus_only"], build[:scope])
      |> put_if(:systems, build[:scope] == "targets", build[:systems])

    # Only a sweep names its jobs; an ordinary request's job carries no meta.
    # `pin_local` (a builder revocation's rebuild) keeps the job off remote
    # builders; routing reads it from `meta`.
    meta =
      if(build[:sweep_id], do: %{sweep_id: build[:sweep_id]}, else: %{})
      |> Map.merge(if build[:pin_local], do: %{pin_local: true}, else: %{})

    args
    |> Routing.build_job(priority: priority(source), meta: meta)
    |> Oban.insert()
  end

  defp put_if(map, _key, false, _value), do: map
  defp put_if(map, key, true, value), do: Map.put(map, key, value)

  # An admin asking for a package by hand is the highest-signal request the
  # system gets -- somebody with the whole queue in front of them decided this
  # one matters -- so it goes to the front alongside a verified package owner.
  defp priority(:admin_manual), do: 0
  defp priority(:hex_owner), do: 0
  defp priority(:github_repo), do: 1
  defp priority(:anonymous_turnstile), do: 3
  defp priority(:anonymous_manual), do: 3
  # A new release of a package we already track is real, dated work: the site is
  # showing a result that went stale the moment it was published. It sits below
  # every human request and above bulk seeding.
  #
  # The gap between this and `:catalog_seed` is the whole point. Oban's priority
  # floor is 9, so if both sat there they would tie and fall back to insertion
  # order -- and a seed of every untracked package inserts tens of thousands of
  # rows ahead of any release published afterwards. At ~260 builds a day that is
  # a months-long wait for work that is supposed to be timely, and it would make
  # "are we keeping up with new releases?" unanswerable by construction.
  defp priority(:update_check), do: 7
  # A sweep of the whole upstream catalogue must never delay a real request, so
  # it takes the lowest priority Oban offers.
  defp priority(:backfill), do: 9
  # Seeding packages we have never tested is the least urgent work there is:
  # nothing on the site is wrong while it waits.
  defp priority(:catalog_seed), do: 9
  defp priority(_source), do: 6

  defp version_resolver do
    Application.get_env(:portal, :package_version_resolver, Portal.HexPm)
  end

  defp maybe_mark_admin_approval(request, nil), do: {:ok, request}

  defp maybe_mark_admin_approval(request, admin_user) do
    request
    |> Ash.Changeset.for_update(:replace_open_request, %{
      source: :anonymous_manual,
      status: :queued,
      user_id: request.user_id,
      subject: "approved_by:#{admin_user.username}",
      verification_provider: "manual_admin_review",
      error_reason: nil
    })
    |> Ash.update(domain: __MODULE__)
    |> announce_queue_change()
  end
end
