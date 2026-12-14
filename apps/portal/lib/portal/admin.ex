defmodule Portal.Admin do
  @moduledoc """
  Operations an admin runs from `/admin`, kept out of the controllers so they
  can be tested without a connection.

  Callers must already have passed `PortalWeb.Plugs.RequireAdmin`; nothing here
  re-checks it, so never call it from a route that is not admin-gated.

  Queue position lives on the waiting `Oban.Job`, not on the `ScanRequest`.
  This module reads the job row directly instead of mirroring it, so there is
  no second copy to drift.
  """

  import Ecto.Query, only: [from: 2]

  require Ash.Query
  require Logger

  alias Portal.Repo
  alias Portal.ScanRequests
  alias Portal.ScanRequests.ScanRequest
  alias Portal.Workers.UpdateCheck

  @build_workers ~w(Portal.Workers.Build Portal.Workers.RemoteBuild)
  @update_check_worker "Portal.Workers.UpdateCheck"

  # Oban never reads an `executing` job's priority again, so changing it would
  # be a false success.
  @adjustable_states ~w(available scheduled retryable)

  # Oban's range. 0 runs first.
  @min_priority 0
  @max_priority 9

  # Permissive on purpose: hex.pm decides whether a package exists. This only
  # stops a stray paste from becoming a request row and an HTTP call.
  @package_name ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/

  @typedoc "A package name as typed into the admin form."
  @type package_name :: String.t()

  @doc """
  Queue a scan for `package_name` on behalf of `admin_user`.

  Skips the approval step that an anonymous submission goes through -- an admin
  submitting the form *is* the approval -- and enters the queue at priority 0.

  With `force: true` the build runs even when a result already exists for the
  version that is current. Without it, `Portal.Workers.Build` deduplicates on
  (package, version, image digest) and a package that is already up to date
  produces a job that does nothing, which from the admin page looks identical
  to a package that was queued and built instantly.

  Returns `{:error, {:already_open, request}}` rather than quietly folding into
  an existing request, so the page can say which one and what state it is in.
  """
  @spec queue_package(package_name(), struct(), keyword()) ::
          {:ok, ScanRequest.t()} | {:error, term()}
  def queue_package(package_name, admin_user, opts \\ []) do
    name = package_name |> to_string() |> String.trim()
    force = Keyword.get(opts, :force, false)

    cond do
      name == "" ->
        {:error, :blank_package_name}

      not Regex.match?(@package_name, name) ->
        {:error, :invalid_package_name}

      true ->
        case {force, ScanRequests.open_request_for_package(name)} do
          # With `force`, the admin wants another build anyway.
          {false, %ScanRequest{status: status} = request} when status in [:accepted, :queued] ->
            {:error, {:already_open, request}}

          _ ->
            ScanRequests.create_once(%{
              package_name: name,
              source: :admin_manual,
              status: :queued,
              subject: "requested_by:#{admin_user.username}",
              verification_provider: "admin",
              force: force
            })
        end
    end
  end

  @doc """
  Move the build job for `scan_request_id` one step up or down the queue.

  One step, not a jump to the front: the queue holds hundreds of jobs at a
  handful of distinct priorities, so a single step is already the difference
  between "next" and "after everything else at this level".

  Returns `{:ok, new_priority}`, or `{:error, :already_at_limit}` at either end.
  """
  @spec reprioritise(String.t(), :up | :down) :: {:ok, non_neg_integer()} | {:error, term()}
  def reprioritise(scan_request_id, direction) when direction in [:up, :down] do
    # Lower number runs sooner, so "up" is priority - 1.
    delta = if direction == :up, do: -1, else: 1

    case build_job(scan_request_id) do
      nil ->
        {:error, :no_job}

      %Oban.Job{state: state} when state not in @adjustable_states ->
        {:error, {:not_adjustable, state}}

      %Oban.Job{id: id, priority: priority} ->
        wanted = priority + delta

        if wanted < @min_priority or wanted > @max_priority do
          {:error, :already_at_limit}
        else
          {1, _} =
            Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [priority: wanted])

          {:ok, wanted}
        end
    end
  end

  @typedoc "What a bulk action did: how many requests it changed, and why each other one refused."
  @type bulk_result :: %{ok: non_neg_integer(), failed: [{String.t(), term()}]}

  @doc """
  Bulk forms of the per-request admin actions, called by the Queue page's
  Cinder bulk bar with a query for the selected rows and `actor:` in `opts`.
  Each request goes through the same single-request function, so every one
  still gets its own build job and progress broadcast; a request that refuses
  does not stop the rest.
  """
  @spec bulk_approve(Ash.Query.t(), keyword()) :: {:ok, bulk_result()}
  def bulk_approve(query, opts),
    do: each_request(query, &ScanRequests.approve_anonymous_request(&1.id, opts[:actor]))

  @doc "See `bulk_approve/2`."
  @spec bulk_reject(Ash.Query.t(), keyword()) :: {:ok, bulk_result()}
  def bulk_reject(query, opts),
    do: each_request(query, &ScanRequests.reject_anonymous_request(&1.id, opts[:actor]))

  @doc "See `bulk_approve/2`."
  @spec bulk_move_up(Ash.Query.t(), keyword()) :: {:ok, bulk_result()}
  def bulk_move_up(query, _opts), do: each_request(query, &reprioritise(&1.id, :up))

  @doc "See `bulk_approve/2`."
  @spec bulk_move_down(Ash.Query.t(), keyword()) :: {:ok, bulk_result()}
  def bulk_move_down(query, _opts), do: each_request(query, &reprioritise(&1.id, :down))

  # Oldest first, as the page lists them, so a bulk action equals the same
  # clicks row by row. Only `id` is selected, so `error_log` is not loaded.
  # A row that raises, exits or throws counts as `{id, :error}`: otherwise it
  # would kill the task running the batch and lose the other rows' results.
  defp each_request(query, fun) do
    query
    |> Ash.Query.select([:id])
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.read!(domain: ScanRequests)
    |> Enum.reduce(%{ok: 0, failed: []}, fn request, acc ->
      case call_one(fun, request) do
        {:ok, _} -> %{acc | ok: acc.ok + 1}
        {:error, reason} -> %{acc | failed: [{request.id, reason} | acc.failed]}
      end
    end)
    |> then(&{:ok, %{&1 | failed: Enum.reverse(&1.failed)}})
  end

  defp call_one(fun, request) do
    fun.(request)
  rescue
    e ->
      log_row_failure(request.id, :error, e, __STACKTRACE__)
      {:error, :error}
  catch
    kind, reason ->
      log_row_failure(request.id, kind, reason, __STACKTRACE__)
      {:error, :error}
  end

  defp log_row_failure(request_id, kind, reason, stacktrace) do
    Logger.error(
      "Bulk action failed for request #{request_id}: " <>
        Exception.format(kind, reason, stacktrace)
    )
  end

  @doc """
  Queue position for each of `scan_request_ids`, as a map keyed by request id.

  One query for the whole page rather than one per row. A request with no
  waiting job is simply absent from the map -- it has been built, cancelled, or
  is running right now, and none of those has a position.
  """
  @spec queue_positions([String.t()]) :: %{optional(String.t()) => map()}
  def queue_positions([]), do: %{}

  def queue_positions(scan_request_ids) do
    from(j in Oban.Job,
      where: j.worker in @build_workers,
      where: fragment("? ->> 'scan_request_id' = ANY(?)", j.args, ^scan_request_ids),
      order_by: [asc: j.id],
      select: %{
        request_id: fragment("? ->> 'scan_request_id'", j.args),
        priority: j.priority,
        state: j.state,
        attempt: j.attempt
      }
    )
    |> Repo.all()
    # Ascending id, so the newest job per request (a rebuild's) wins.
    |> Enum.reduce(%{}, fn row, acc ->
      Map.put(acc, row.request_id, Map.put(row, :adjustable?, row.state in @adjustable_states))
    end)
  end

  @doc """
  What the admin page shows about the hex.pm update check: whether the schedule
  is on, the numbers from the last run that produced any, and
  whether another run is already waiting.
  """
  @spec update_check_status() :: map()
  def update_check_status do
    %{
      enabled?: UpdateCheck.enabled?(),
      last_run: last_update_check_run(),
      pending?: update_check_pending?()
    }
  end

  @doc """
  Give the account `username` a fresh temporary password, on behalf of `actor`,
  and return it so the admin can pass it on. The user must choose a new one at
  their next login. Second factors are left alone: a reset never bypasses them.

  Refuses the actor's own account, which settings already covers.
  """
  @spec reset_password(String.t(), Portal.Accounts.User.t()) ::
          {:ok, Portal.Accounts.User.t(), String.t()}
          | {:error, :blank_username | :unknown_user | :own_password | term()}
  def reset_password(username, actor) do
    with {:ok, user} <- existing_user(username),
         :ok <- not_self(user, actor),
         {:ok, updated, temp} <- Portal.Accounts.set_temporary_password(user) do
      Logger.warning("Temporary password set for #{updated.username} by #{actor.username}")
      # Sessions are already signed out; this makes open LiveViews reconnect now.
      Portal.Accounts.disconnect_live_sockets(updated.id)
      {:ok, updated, temp}
    end
  end

  defp existing_user(username) do
    case username |> to_string() |> String.trim() do
      "" ->
        {:error, :blank_username}

      name ->
        case Portal.Accounts.get_user_by_username(name) do
          {:ok, nil} -> {:error, :unknown_user}
          other -> other
        end
    end
  end

  defp not_self(%{id: id}, %{id: id}), do: {:error, :own_password}
  defp not_self(_user, _actor), do: :ok

  @doc """
  Every admin, with whether they hold a passkey. An admin without one cannot
  open `/admin` yet (`PortalWeb.Plugs.RequireAdmin`), so the card says so.
  """
  @spec list_admins() :: [
          %{
            id: String.t(),
            username: String.t(),
            hex_username: String.t() | nil,
            passkey?: boolean()
          }
        ]
  def list_admins do
    Portal.Accounts.User
    |> Ash.Query.filter(is_admin == true)
    |> Ash.Query.sort(username: :asc)
    |> Ash.read!(domain: Portal.Accounts)
    |> Enum.map(fn user ->
      %{
        id: user.id,
        username: user.username,
        hex_username: user.hex_username,
        passkey?: Portal.Accounts.Mfa.admin_satisfied?(user)
      }
    end)
  end

  @doc "How many admins there are: `length(list_admins())` in one query."
  @spec admin_count() :: non_neg_integer()
  def admin_count do
    Portal.Accounts.User
    |> Ash.Query.filter(is_admin == true)
    |> Ash.count!(domain: Portal.Accounts)
  end

  @doc """
  Make the existing account `username` an admin, on behalf of `actor`.

  Never creates an account: someone who should become an admin registers
  first. Granting to an existing admin is a no-op success.
  """
  @spec grant_admin(String.t(), Portal.Accounts.User.t()) ::
          {:ok, Portal.Accounts.User.t()} | {:error, :blank_username | :unknown_user | term()}
  def grant_admin(username, actor) do
    case username |> to_string() |> String.trim() do
      "" ->
        {:error, :blank_username}

      name ->
        case Portal.Accounts.get_user_by_username(name) do
          {:ok, nil} -> {:error, :unknown_user}
          {:ok, user} -> set_admin_flag(user, true, actor)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Take admin away from the user with `user_id`, on behalf of `actor`.

  Refuses to revoke the actor themself and to revoke the last admin, either
  of which could leave `/admin` with nobody able to open it.

  Signs the revoked user out of every session too
  (`Portal.Accounts.revoke_sessions/1`).

  The checks and the write run in one transaction holding a row lock on every
  admin. Without it, two admins revoking each other at the same moment would
  both count two admins and both succeed, leaving none. Inside the lock the
  actor is re-read too: an actor demoted a moment ago cannot revoke anyone.
  """
  @spec revoke_admin(String.t(), Portal.Accounts.User.t()) ::
          {:ok, Portal.Accounts.User.t()}
          | {:error, :self | :last_admin | :not_admin | :actor_not_admin | :unknown_user | term()}
  def revoke_admin(user_id, actor) do
    Repo.transaction(fn ->
      admin_ids =
        from(u in "portal_users",
          where: u.is_admin == true,
          lock: "FOR UPDATE",
          select: type(u.id, Ecto.UUID)
        )
        |> Repo.all()

      with {:ok, %Portal.Accounts.User{} = user} <- fetch_user(user_id),
           :ok <- revocable(user, actor, admin_ids),
           {:ok, demoted} <- set_admin_flag(user, false, actor),
           # A revoke removes an admin in a hurry, so every session ends too.
           # In the transaction, so a demotion never commits without it.
           {:ok, revoked} <- Portal.Accounts.revoke_sessions(demoted) do
        revoked
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> tap(&disconnect_after_commit/1)
  end

  # After the commit: a reconnect that read the row before it would still
  # find an admin and be let back in.
  defp disconnect_after_commit({:ok, %Portal.Accounts.User{id: id}}),
    do: Portal.Accounts.disconnect_live_sockets(id)

  defp disconnect_after_commit(_refused), do: :ok

  defp fetch_user(user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, id} ->
        case Ash.get(Portal.Accounts.User, id, domain: Portal.Accounts) do
          {:ok, user} -> {:ok, user}
          {:error, _} -> {:error, :unknown_user}
        end

      :error ->
        {:error, :unknown_user}
    end
  end

  defp revocable(%{id: id}, %{id: id}, _admin_ids), do: {:error, :self}

  defp revocable(user, actor, admin_ids) do
    cond do
      actor.id not in admin_ids -> {:error, :actor_not_admin}
      user.id not in admin_ids -> {:error, :not_admin}
      length(admin_ids) <= 1 -> {:error, :last_admin}
      true -> :ok
    end
  end

  defp set_admin_flag(user, is_admin, actor) do
    result =
      user
      |> Ash.Changeset.for_update(:set_admin, %{is_admin: is_admin})
      |> Ash.update(domain: Portal.Accounts)

    with {:ok, updated} <- result do
      verb = if is_admin, do: "granted to", else: "revoked from"
      Logger.warning("Admin #{verb} #{updated.username} by #{actor.username}")
      {:ok, updated}
    end
  end

  @doc """
  Save the argus card of `/admin`. `params` are the `argus[...]` form fields:
  an unticked checkbox sends nothing, so a missing `analyses` is an empty
  selection and is refused rather than stored.
  """
  @spec update_argus_settings(map()) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, :invalid_argus_settings}
  def update_argus_settings(params) do
    attrs = %{
      argus_enabled: params["enabled"] == "true",
      argus_analyses: params["analyses"] || [],
      argus_scope: params["scope"],
      argus_min_severity: params["min_severity"],
      argus_timeout_seconds: params["timeout_seconds"]
    }

    case Portal.Settings.save(attrs) do
      {:ok, setting} -> {:ok, setting}
      {:error, _} -> {:error, :invalid_argus_settings}
    end
  end

  @doc """
  Mint a one-time enrolment token for a builder called `name`, on behalf of
  `actor`. The token itself is returned once and never stored.
  """
  @spec create_builder_token(String.t(), Portal.Accounts.User.t()) ::
          {:ok, %{token: String.t(), record: Portal.Builders.EnrolmentToken.t()}}
          | {:error, :invalid_name | :no_ca | term()}
  def create_builder_token(name, actor) do
    name = name |> to_string() |> String.trim()

    with {:ok, result} <- Portal.Builders.create_token(name, actor.username) do
      Logger.warning("Builder enrolment token for #{name} minted by #{actor.username}")
      {:ok, result}
    end
  end

  @doc """
  Revoke the builder `builder_id`, on behalf of `actor`: see
  `Portal.Builders.revoke/1` for what that undoes.
  """
  @spec revoke_builder(String.t(), Portal.Accounts.User.t()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def revoke_builder(builder_id, actor) do
    with {:ok, builder} <- Portal.Builders.get_builder(builder_id),
         {:ok, result} <- Portal.Builders.revoke(builder) do
      Logger.warning(
        "Builder #{builder.name} revoked by #{actor.username}: " <>
          "#{result.runs_revoked} runs revoked, #{length(result.packages)} packages rebuilt locally"
      )

      Portal.AdminEvents.broadcast(:builders)
      {:ok, result}
    end
  end

  @doc "Let the builder `builder_id` publish its runs, or stop it, on behalf of `actor`."
  @spec set_builder_publishing(String.t(), boolean(), Portal.Accounts.User.t()) ::
          {:ok, Portal.Builders.Builder.t()} | {:error, :not_found | term()}
  def set_builder_publishing(builder_id, publishing, actor) when is_boolean(publishing) do
    with {:ok, builder} <- Portal.Builders.get_builder(builder_id),
         {:ok, builder} <- Portal.Builders.set_publishing(builder, publishing) do
      verb = if publishing, do: "enabled", else: "disabled"
      Logger.warning("Publishing #{verb} for builder #{builder.name} by #{actor.username}")
      Portal.AdminEvents.broadcast(:builders)
      {:ok, builder}
    end
  end

  @doc "Put the `:failed` lease `lease_id` back in the remote queue with a fresh attempt budget."
  @spec requeue_lease(String.t()) ::
          {:ok, Portal.Builders.Lease.t()}
          | {:error, :not_found | :not_failed | :requeued_locally | term()}
  def requeue_lease(lease_id) do
    with {:ok, lease} <- fetch_lease(lease_id),
         {:ok, lease} <- Portal.Builders.Leases.requeue(lease) do
      Portal.AdminEvents.broadcast(:builders)
      {:ok, lease}
    end
  end

  @doc """
  Build the `:failed` lease `lease_id`'s package and version on this host
  instead, on behalf of `actor`: a forced `Portal.Workers.Build` pinned local
  (`meta.pin_local`, so routing never sends it back to a remote builder), at
  priority 3. The lease stays `:failed`, with `error: "requeued locally"`,
  and is handed over only once.
  """
  @spec requeue_lease_locally(String.t(), Portal.Accounts.User.t()) ::
          {:ok, Oban.Job.t()} | {:error, :not_found | :not_failed | term()}
  def requeue_lease_locally(lease_id, actor) do
    with {:ok, lease} <- fetch_lease(lease_id),
         {:ok, job} <- Portal.Builders.Leases.requeue_locally(lease, priority: 3, force: true) do
      Logger.warning(
        "Lease #{lease.id} (#{lease.package} #{lease.version}) requeued locally " <>
          "by #{actor.username}"
      )

      # A reaped attempt may have uploaded files; nothing will read them now.
      Portal.Builders.Upload.cleanup(lease.id)
      {:ok, job}
    end
  end

  defp fetch_lease(lease_id) do
    with {:ok, id} <- Ecto.UUID.cast(lease_id),
         {:ok, lease} <- Ash.get(Portal.Builders.Lease, id, domain: Portal.Builders) do
      {:ok, lease}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Save the remote routing card of `/admin/builders`. `params` are the
  `remote[...]` form fields: `remote_mode` one of `auto`, `on`, `off`, and
  `remote_backlog_threshold` a whole number of jobs, zero or more.
  """
  @spec update_remote_settings(map()) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, :invalid_remote_settings}
  def update_remote_settings(params) when is_map(params) do
    with {:ok, mode} <- remote_mode(params["remote_mode"]),
         {:ok, threshold} <- backlog_threshold(params["remote_backlog_threshold"]),
         {:ok, setting} <-
           Portal.Settings.save(%{remote_mode: mode, remote_backlog_threshold: threshold}) do
      Portal.AdminEvents.broadcast(:builders)
      {:ok, setting}
    else
      _ -> {:error, :invalid_remote_settings}
    end
  end

  def update_remote_settings(_params), do: {:error, :invalid_remote_settings}

  @doc """
  Turns world builds (`Compatibility.Worlds`) on or off: the
  `world_variants_enabled` setting the toolchain backlog proposes them under
  (`Portal.Toolchains.world_variants/0`). Turn it on only once every node
  that runs portal code, the toolchain builders included, has a release that
  knows the world variants. Off stops new world builds; the rows already
  made stay served (see `docs/WORLD_BUILDS.md`).
  """
  @spec set_world_variants_enabled(boolean(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, term()}
  def set_world_variants_enabled(enabled, actor) when is_boolean(enabled) do
    with {:ok, setting} <- Portal.Settings.save(%{world_variants_enabled: enabled}) do
      Logger.warning(
        "World builds turned #{if enabled, do: "on", else: "off"} by #{actor.username}"
      )

      {:ok, setting}
    end
  end

  @doc """
  Turns the firmware world build (`NccWorker.WorldTargets`) on or off: the
  `firmware_world_enabled` setting under which a firmware build asks the
  worker for it. Turn it on only once the web host ingests world variants
  and every firmware builder runs an image that builds them. Off stops new
  world builds; the variants already stored stay served.
  """
  @spec set_firmware_world_enabled(boolean(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, term()}
  def set_firmware_world_enabled(enabled, actor) when is_boolean(enabled) do
    with {:ok, setting} <- Portal.Settings.save(%{firmware_world_enabled: enabled}) do
      Logger.warning(
        "Firmware world builds turned #{if enabled, do: "on", else: "off"} by #{actor.username}"
      )

      {:ok, setting}
    end
  end

  @doc """
  Turns host-native builds (`Portal.HostNative`, board #85) on or off: the
  `host_native_enabled` setting under which they are queued, listed in the
  manifests (`target: "host_native"`) and their files served. Off stops all
  three at once; the rows already stored stay, unserved.
  """
  @spec set_host_native_enabled(boolean(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, term()}
  def set_host_native_enabled(enabled, actor) when is_boolean(enabled) do
    with {:ok, setting} <- Portal.Settings.save(%{host_native_enabled: enabled}) do
      Logger.warning(
        "Host-native builds turned #{if enabled, do: "on", else: "off"} by #{actor.username}"
      )

      {:ok, setting}
    end
  end

  @doc """
  Turns deterministic siblings (`Portal.Deterministic`) on or off: the
  `deterministic_builds_enabled` setting under which toolchain runs are asked
  for them, they are listed in the manifests (with
  `build.erl_compiler_options`) and their files served. Off stops all three at once; the rows already stored stay,
  unserved.
  """
  @spec set_deterministic_builds_enabled(boolean(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, term()}
  def set_deterministic_builds_enabled(enabled, actor) when is_boolean(enabled) do
    with {:ok, setting} <- Portal.Settings.save(%{deterministic_builds_enabled: enabled}) do
      Logger.warning(
        "Deterministic builds turned #{if enabled, do: "on", else: "off"} by #{actor.username}"
      )

      {:ok, setting}
    end
  end

  @doc """
  Turns foreign priv builds (Kino.JS writers, foreign priv spec 4) on or
  off: the `foreign_priv_enabled` setting under which toolchain jobs ask
  the judge for its foreign priv rule (`Portal.Builder.judge_input/1`), and
  foreign builds and kino's own are listed in the manifests as foreign
  entries and their archives served. Off withdraws every one at the next
  batch; the rows already stored stay, unserved.
  """
  @spec set_foreign_priv_enabled(boolean(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, term()}
  def set_foreign_priv_enabled(enabled, actor) when is_boolean(enabled) do
    with {:ok, setting} <- Portal.Settings.save(%{foreign_priv_enabled: enabled}) do
      Logger.warning(
        "Foreign priv builds turned #{if enabled, do: "on", else: "off"} by #{actor.username}"
      )

      {:ok, setting}
    end
  end

  @doc """
  Turns relocation in toolchain builds on or off: the
  `relocate_builds_enabled` setting under which toolchain jobs ask the
  judge to relocate a build that bakes its paths
  (`Portal.Builder.judge_input/1`). It serves nothing by itself.
  """
  @spec set_relocate_builds_enabled(boolean(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, term()}
  def set_relocate_builds_enabled(enabled, actor) when is_boolean(enabled) do
    with {:ok, setting} <- Portal.Settings.save(%{relocate_builds_enabled: enabled}) do
      Logger.warning(
        "Relocation in builds turned #{if enabled, do: "on", else: "off"} by #{actor.username}"
      )

      {:ok, setting}
    end
  end

  @doc """
  Turns relocated builds (`Portal.Precompiled.Relocated`) on or off: the
  `relocated_enabled` setting under which they are listed in the manifests
  as relocated entries (with their `relocation`) and their files served. Off withdraws every one at the
  next batch; the rows already stored stay, unserved.
  """
  @spec set_relocated_enabled(boolean(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, term()}
  def set_relocated_enabled(enabled, actor) when is_boolean(enabled) do
    with {:ok, setting} <- Portal.Settings.save(%{relocated_enabled: enabled}) do
      Logger.warning(
        "Relocated builds turned #{if enabled, do: "on", else: "off"} by #{actor.username}"
      )

      {:ok, setting}
    end
  end

  @doc """
  Sets `rebuild_per_sweep`: how many builds a `builder_version` bump froze
  each toolchain sweep queues for a rebuild, at priority 9
  (`Portal.Workers.ToolchainSweep`). A whole number from 0 (off) to 1000,
  as an integer or the form's text.
  """
  @spec set_rebuild_per_sweep(integer() | String.t(), %{username: String.t()}) ::
          {:ok, Portal.Settings.Setting.t()} | {:error, :invalid_rebuild_per_sweep | term()}
  def set_rebuild_per_sweep(value, actor) do
    with {:ok, n} <- rebuild_per_sweep(value),
         {:ok, setting} <- Portal.Settings.save(%{rebuild_per_sweep: n}) do
      Logger.warning("Rebuilds per toolchain sweep set to #{n} by #{actor.username}")
      {:ok, setting}
    end
  end

  defp rebuild_per_sweep(n) when is_integer(n) and n in 0..1000, do: {:ok, n}

  defp rebuild_per_sweep(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} -> rebuild_per_sweep(n)
      _ -> {:error, :invalid_rebuild_per_sweep}
    end
  end

  defp rebuild_per_sweep(_value), do: {:error, :invalid_rebuild_per_sweep}

  defp remote_mode(mode) when mode in ~w(auto on off), do: {:ok, String.to_existing_atom(mode)}
  defp remote_mode(_mode), do: :error

  defp backlog_threshold(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp backlog_threshold(_value), do: :error

  @doc """
  Ask for an update check now.

  Marked `manual` so the run happens even while the schedule is switched off --
  see `Portal.Workers.UpdateCheck.perform/1`. With `dry_run: true` it reports
  what it would have queued and queues nothing, which is the safe way to find
  out how far behind the catalogue is.

  `{:error, :already_queued}` means Oban deduplicated against a run that has not
  started yet; the answer is to wait for it, not to ask again.
  """
  @spec request_update_check(keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def request_update_check(opts \\ []) do
    args = %{manual: true}
    args = if Keyword.get(opts, :dry_run, false), do: Map.put(args, :dry_run, true), else: args

    case args |> UpdateCheck.new() |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} -> {:error, :already_queued}
      {:ok, job} -> {:ok, job}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_job(scan_request_id) do
    from(j in Oban.Job,
      where: j.worker in @build_workers,
      where: fragment("? ->> 'scan_request_id' = ?", j.args, ^scan_request_id),
      order_by: [desc: j.id],
      limit: 1
    )
    |> Repo.one()
  end

  # A run skipped because the check is off records no numbers; ignore it.
  defp last_update_check_run do
    from(j in Oban.Job,
      where: j.worker == @update_check_worker,
      where: fragment("? ->> 'seen' IS NOT NULL", j.meta),
      order_by: [desc: j.id],
      limit: 1
    )
    |> Repo.one()
  end

  defp update_check_pending? do
    from(j in Oban.Job,
      where: j.worker == @update_check_worker,
      where: j.state in ~w(available scheduled executing retryable),
      limit: 1
    )
    |> Repo.exists?()
  end
end
