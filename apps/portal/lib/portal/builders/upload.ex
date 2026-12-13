defmodule Portal.Builders.Upload do
  @moduledoc """
  Where a remote builder's bytes land before ingest: `<root>/<lease id>/files/`
  (content-addressed, verified on the way in) and `<root>/<lease id>/out/`
  (`result.json`, `logs/`, `runner.log`). `load_run/1` returns exactly what
  `Portal.Builder.load_run/1` returns, so `Portal.Workers.Ingest` runs the same
  ingestion for a remote build as for a local one.
  """
  require Logger

  alias Portal.{ArtifactStore, Repo}
  alias Portal.Builders.{Lease, Leases, ResultJson, TarStream}

  @sha ~r/\A[0-9a-f]{64}\z/
  @log_name ~r/\A[A-Za-z0-9_.\-]+\.log\z/
  @log_tail_bytes 1024 * 1024

  @spec root() :: Path.t()
  def root,
    do:
      :portal
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:root, Path.expand("~/.ncc-uploads"))

  @doc "`Leases.upload_caps/0` plus the size limits of the `complete` parts."
  @spec caps() :: map()
  def caps do
    config = Application.get_env(:portal, __MODULE__, [])

    Map.merge(Leases.upload_caps(), %{
      max_result_bytes: Keyword.get(config, :max_result_bytes, 8_388_608),
      max_logs_bytes: Keyword.get(config, :max_logs_bytes, 67_108_864),
      max_log_bytes: Keyword.get(config, :max_log_bytes, 16_777_216),
      max_logs_total_bytes: Keyword.get(config, :max_logs_total_bytes, 268_435_456),
      # The agent sends the last 1 MiB of its runner log; the portal reads
      # back only its tail (`@log_tail_bytes`), so anything much larger is
      # not a runner log.
      max_runner_log_bytes: Keyword.get(config, :max_runner_log_bytes, 2_097_152)
    })
  end

  @spec lease_dir(String.t()) :: Path.t()
  def lease_dir(lease_id), do: Path.join(root(), lease_name(lease_id))
  @spec files_dir(String.t()) :: Path.t()
  def files_dir(lease_id), do: Path.join(lease_dir(lease_id), "files")
  @spec out_dir(String.t()) :: Path.t()
  def out_dir(lease_id), do: Path.join(lease_dir(lease_id), "out")

  # A lease id is a uuid; anything else never becomes a path component.
  defp lease_name(lease_id) do
    {:ok, uuid} = Ecto.UUID.cast(lease_id)
    uuid
  end

  @doc """
  The shas of `shas` neither the store nor this lease's uploads already hold.
  A blob the store holds is refreshed (`ArtifactStore.reuse?/1`): the agent
  skips its upload, and the ingest that relies on it can come hours later.
  """
  @spec missing(String.t(), term()) :: {:ok, [String.t()]} | {:error, :too_many | :invalid_sha}
  def missing(lease_id, shas) when is_list(shas) do
    cond do
      length(shas) > caps().max_files ->
        {:error, :too_many}

      not Enum.all?(shas, &(is_binary(&1) and Regex.match?(@sha, &1))) ->
        {:error, :invalid_sha}

      true ->
        {:ok,
         shas
         |> Enum.uniq()
         |> Enum.reject(&(ArtifactStore.reuse?(&1) or local_file?(lease_id, &1)))}
    end
  end

  def missing(_lease_id, _shas), do: {:error, :invalid_sha}

  # Paths are the configured root, a uuid and a validated sha.
  # sobelow_skip ["Traversal.FileModule"]
  defp local_file?(lease_id, sha),
    do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(files_dir(lease_id), sha)))

  @doc """
  Receive one tar batch through `read_chunk` (`-> {:ok, bin} | {:more, bin} |
  :done | {:error, reason}`), verifying each entry's sha as it is written.
  An entry whose bytes do not hash to its name, or that is over
  `max_file_bytes`, is listed under `bad`; an entry whose name is not a sha,
  or any entry that is not a plain file, refuses the whole batch.

  The declared `content_length` is reserved against the lease's total in one
  guarded `UPDATE` before the body is read, so concurrent batches on one
  lease cannot overrun `max_total_bytes` together; once read, the
  reservation is corrected to the bytes actually received, refused batch or
  not, and also when the read raises or exits. A batch first sweeps the
  `.incoming-*` files a killed batch left behind.
  """
  @spec receive_batch(Lease.t(), (-> term()), keyword()) ::
          {:ok, %{stored: [String.t()], bad: [String.t()], bytes: non_neg_integer()}}
          | {:error, term()}
  def receive_batch(%Lease{} = lease, read_chunk, opts) do
    caps = caps()
    length = Keyword.fetch!(opts, :content_length)

    cond do
      length > caps.max_batch_bytes ->
        {:error, :batch_too_large}

      disk_full?() ->
        {:error, :insufficient_disk}

      true ->
        with :ok <- reserve(lease, length, caps.max_total_bytes),
             do: reserved_batch(lease, read_chunk, length, caps)
    end
  end

  # One batch at a time per lease on this node: the entry budget
  # (`max_files` minus what the dir holds) is read at the batch's start, so
  # two batches running at once could each spend the whole remainder. The
  # agent sends its batches one after the other anyway; a second connection
  # simply waits.
  # `:global`'s lock id is `{resource, requester}`: the lease is the
  # resource and this request process the requester, so only batches of the
  # same lease queue behind each other, and a request that dies mid-batch
  # releases the lock.
  defp one_batch_at_a_time(lease_id, fun) do
    :global.trans({{__MODULE__, :batch, lease_id}, self()}, fun, [node()], :infinity)
  end

  # The reservation is settled in `after`, from a count the reader keeps as
  # it goes: a body read that raises or exits (a dropped connection) still
  # hands back the bytes it never read, instead of holding them against the
  # lease's total for good.
  defp reserved_batch(lease, read_chunk, length, caps) do
    key = {__MODULE__, :received, make_ref()}
    Process.put(key, 0)

    counted = fn ->
      case read_chunk.() do
        {tag, chunk} = read when tag in [:ok, :more] and is_binary(chunk) ->
          Process.put(key, Process.get(key, 0) + byte_size(chunk))
          read

        other ->
          other
      end
    end

    try do
      {result, bytes} = stream_batch(lease, counted, length, caps)

      case result do
        {:ok, summary} -> {:ok, %{summary | bytes: bytes}}
        error -> error
      end
    after
      settle(lease, (Process.delete(key) || 0) - length)
    end
  end

  # These two statements guard on the attempt the way `Leases.add_bytes/2`
  # does; they could move into `Portal.Builders.Leases`.
  @reserve_sql """
  UPDATE builder_leases
  SET bytes_uploaded = bytes_uploaded + $3::bigint, updated_at = now()
  WHERE id = $1 AND builder_id = $2 AND run_id = $4
    AND state IN ('leased', 'uploading')
    AND bytes_uploaded + $3::bigint <= $5::bigint
  RETURNING bytes_uploaded
  """

  @settle_sql """
  UPDATE builder_leases
  SET bytes_uploaded = bytes_uploaded + $2::bigint, updated_at = now()
  WHERE id = $1 AND run_id = $3
  """

  defp reserve(%Lease{builder_id: builder_id, run_id: run_id}, _length, _max)
       when is_nil(builder_id) or is_nil(run_id),
       do: {:error, :not_held}

  defp reserve(%Lease{} = lease, length, max) do
    params = [
      Ecto.UUID.dump!(lease.id),
      Ecto.UUID.dump!(lease.builder_id),
      length,
      lease.run_id,
      max
    ]

    case Repo.query(@reserve_sql, params) do
      {:ok, %{num_rows: 1}} ->
        :ok

      {:ok, %{num_rows: 0}} ->
        if held?(lease), do: {:error, :total_exceeded}, else: {:error, :not_held}

      {:error, reason} ->
        db_failed(lease, reason)
    end
  end

  defp held?(%Lease{id: id, builder_id: builder_id, run_id: run_id}),
    do: match?({:ok, %Lease{run_id: ^run_id}}, Leases.held(id, builder_id))

  defp settle(lease, delta) do
    if delta != 0 do
      case Repo.query(@settle_sql, [Ecto.UUID.dump!(lease.id), delta, lease.run_id]) do
        {:ok, _} -> :ok
        {:error, reason} -> db_failed(lease, reason)
      end
    end

    Portal.AdminEvents.broadcast(:builders)
  end

  defp db_failed(lease, reason) do
    Logger.error("upload could not update lease #{lease.id}: #{inspect(reason)}")
    {:error, :update_failed}
  end

  defp stream_batch(lease, read_chunk, length, caps),
    do: one_batch_at_a_time(lease.id, fn -> do_stream_batch(lease, read_chunk, length, caps) end)

  # sobelow_skip ["Traversal.FileModule"]
  defp do_stream_batch(lease, read_chunk, length, caps) do
    dir = files_dir(lease.id)

    case File.mkdir_p(dir) do
      :ok ->
        sweep_stale_incoming(dir)
        # The `.incoming-*` files this batch opens, so a refusal removes its
        # own and never a concurrent batch's.
        own = {__MODULE__, :incoming, make_ref()}
        Process.put(own, [])
        # Entries this batch may still add before the lease's dir holds
        # `max_files`: `files/missing` bounds what the agent asks about, not
        # what it sends, and every entry is an inode and a sweep step here.
        budget = {__MODULE__, :budget, make_ref()}
        Process.put(budget, caps.max_files - stored_count(dir))
        state = TarStream.new(callbacks(dir, caps.max_file_bytes, own, budget))

        try do
          case pump(read_chunk, state, 0, length) do
            {:ok, state, bytes} -> {conclude(own, state), bytes}
            {:error, reason, state, open, bytes} -> {refuse(own, state, open, reason), bytes}
          end
        after
          Process.delete(own)
          Process.delete(budget)
        end

      {:error, reason} ->
        {{:error, io_error(reason)}, 0}
    end
  end

  defp conclude(own, state) do
    case TarStream.finish(state) do
      {:ok, results} ->
        stored = for {:stored, sha} <- results, do: sha
        bad = for {kind, sha, _} <- results, kind in [:bad, :skipped], do: sha
        {:ok, %{stored: stored, bad: Enum.uniq(bad), bytes: nil}}

      {:error, reason} ->
        refuse(own, state, nil, reason)
    end
  end

  # A refused batch keeps no partial file: the entry the reader had open
  # (`TarStream.pending/1`), the one a failed write names, and any other
  # `.incoming-*` this batch opened are removed.
  defp refuse(own, state, open, reason) do
    case TarStream.pending(state) do
      {_name, tmp, fd, _hash} -> close_open({fd, tmp})
      nil -> :ok
    end

    close_open(open)
    sweep_own(own)
    {:error, reason}
  end

  defp close_open(nil), do: :ok

  # `tmp` is an `.incoming-*` path `open_incoming/1` built.
  # sobelow_skip ["Traversal.FileModule"]
  defp close_open({fd, tmp}) do
    if fd, do: File.close(fd)
    File.rm(tmp)
    :ok
  end

  defp pump(read_chunk, state, bytes, length) do
    case read_chunk.() do
      {:more, chunk} ->
        with {:ok, state, bytes} <- feed(state, chunk, bytes, length),
             do: pump(read_chunk, state, bytes, length)

      {:ok, chunk} ->
        feed(state, chunk, bytes, length)

      :done ->
        {:ok, state, bytes}

      {:error, reason} ->
        {:error, reason, state, nil, bytes}
    end
  end

  # The callbacks `throw` to refuse the batch from inside `TarStream` (an
  # entry that is not a sha, a failed write); caught here with whatever file
  # the failure left open.
  # The free-space floor is measured before a batch; a 512 MiB batch can
  # cross it on its own, so it is measured again every 64 MiB read.
  @disk_check_every 67_108_864

  defp feed(state, chunk, bytes, length) do
    before = bytes
    bytes = bytes + byte_size(chunk)

    cond do
      bytes > length ->
        {:error, :batch_too_large, state, nil, bytes}

      div(before, @disk_check_every) != div(bytes, @disk_check_every) and disk_full?() ->
        {:error, :insufficient_disk, state, nil, bytes}

      true ->
        try do
          case TarStream.feed(state, chunk) do
            {:ok, state} -> {:ok, state, bytes}
            {:error, reason} -> {:error, reason, state, nil, bytes}
          end
        catch
          {:upload_abort, reason, open} -> {:error, reason, state, open, bytes}
        end
    end
  end

  defp abort(reason, open), do: throw({:upload_abort, reason, open})

  defp io_error(:enospc), do: :insufficient_disk
  defp io_error(reason), do: {:io, reason}

  # sobelow_skip ["Traversal.FileModule"]
  defp open_incoming(dir, own \\ nil) do
    rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    tmp = Path.join(dir, ".incoming-#{rand}")
    if own, do: Process.put(own, [tmp | Process.get(own, [])])

    case File.open(tmp, [:write, :binary, :raw, :exclusive]) do
      {:ok, fd} -> {fd, tmp}
      {:error, reason} -> abort(io_error(reason), nil)
    end
  end

  defp write_chunk(fd, tmp, data) do
    case :file.write(fd, data) do
      :ok -> :ok
      {:error, reason} -> abort(io_error(reason), {fd, tmp})
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp publish(fd, tmp, dest) do
    with :ok <- File.close(fd),
         :ok <- File.chmod(tmp, 0o644),
         :ok <- File.rename(tmp, dest) do
      :ok
    else
      {:error, reason} -> abort(io_error(reason), {nil, tmp})
    end
  end

  defp callbacks(dir, max_file_bytes, own, budget) do
    %{
      start: fn name, size ->
        cond do
          not Regex.match?(@sha, name) ->
            abort({:unsupported_entry, name}, nil)

          size > max_file_bytes ->
            {:skip, :too_large}

          Process.get(budget, 0) < 1 ->
            abort(:too_many_files, nil)

          true ->
            Process.put(budget, Process.get(budget, 0) - 1)
            {fd, tmp} = open_incoming(dir, own)
            {:ok, {name, tmp, fd, :crypto.hash_init(:sha256)}}
        end
      end,
      data: fn {name, tmp, fd, hash}, data ->
        write_chunk(fd, tmp, data)
        {name, tmp, fd, :crypto.hash_update(hash, data)}
      end,
      finish: fn {name, tmp, fd, hash} ->
        actual = hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

        if actual == name do
          publish(fd, tmp, Path.join(dir, name))
          {:stored, name}
        else
          close_open({fd, tmp})
          {:bad, name, :checksum_mismatch}
        end
      end
    }
  end

  # How many entries the lease's dir already holds, `.incoming-*` included:
  # one `ls`, bounded by `max_files` itself once the cap holds.
  # sobelow_skip ["Traversal.FileModule"]
  defp stored_count(dir) do
    case File.ls(dir) do
      {:ok, names} -> length(names)
      {:error, _} -> 0
    end
  end

  # Every path is one `open_incoming/2` built; a published one is already
  # renamed away and its `rm` a no-op.
  # sobelow_skip ["Traversal.FileModule"]
  defp sweep_own(own), do: own |> Process.get([]) |> Enum.each(&File.rm/1)

  # A batch killed mid-entry (the request process gone with its connection)
  # leaves its `.incoming-*` behind, which no refusal swept. Each batch
  # starts by removing those not written to for two minutes, twice the
  # files controller's 60 s `read_timeout`: a concurrent batch on the same
  # lease writes its open entry as its bytes arrive and is cut off after a
  # read timeout, so only a dead one goes that long untouched.
  @stale_incoming_seconds 120

  # sobelow_skip ["Traversal.FileModule"]
  defp sweep_stale_incoming(dir) do
    cutoff = System.os_time(:second) - @stale_incoming_seconds

    dir
    |> Path.join(".incoming-*")
    |> Path.wildcard(match_dot: true)
    |> Enum.each(fn path ->
      case File.lstat(path, time: :posix) do
        {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime < cutoff -> File.rm(path)
        _ -> :ok
      end
    end)
  end

  # Like `Portal.Builder`'s free-space check: an unknown answer does not refuse.
  defp disk_full? do
    case Portal.Builder.free_bytes(root()) do
      nil -> false
      free -> free < Portal.Builder.min_free_bytes()
    end
  end

  @doc """
  Write `result.json`, the per-system logs and the runner log for ingest,
  returning the decoded `result.json`. The logs directory starts empty on
  every call, so an attempt never inherits a previous attempt's logs.
  """
  @spec write_outputs(String.t(), map()) ::
          {:ok, map()}
          | {:error,
             :result_too_large
             | :result_unparsable
             | :logs_too_large
             | :logs_invalid
             | :insufficient_disk
             | {:io, term()}}
  # sobelow_skip ["Traversal.FileModule"]
  def write_outputs(lease_id, %{result: %Plug.Upload{} = result} = parts) do
    caps = caps()
    out = out_dir(lease_id)
    logs_dir = Path.join(out, "logs")
    _ = File.rm(Path.join(out, "result.json"))
    _ = File.rm_rf(logs_dir)

    with :ok <- free_space(),
         :ok <- mkdir(logs_dir),
         {:ok, bytes, decoded} <- read_result(result.path, caps.max_result_bytes),
         :ok <- write_logs(Map.get(parts, :logs), logs_dir, caps),
         :ok <- write_runner_log(Map.get(parts, :runner_log), Path.join(out, "runner.log"), caps) do
      # result.json last: `load_run/1` only sees a run whose parts all landed.
      case File.write(Path.join(out, "result.json"), bytes) do
        :ok -> {:ok, decoded}
        {:error, reason} -> {:error, io_error(reason)}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, io_error(reason)}
    end
  end

  # `path` is the Plug.Upload temp file Plug.Parsers wrote. `Portal.Builders.ResultJson`
  # enforces `max_bytes` (statted and then bounded on the read itself, so the
  # temp file growing between the two can't bypass it) and refuses JSON
  # nested past its depth bound; either refusal, like an unreadable or
  # non-object body, lands on the existing `:result_unparsable`/`:result_too_large`
  # outcomes the caller already handles.
  defp read_result(path, max_bytes) do
    case ResultJson.read(path, max_bytes) do
      {:ok, bytes, %{} = decoded} -> {:ok, bytes, decoded}
      {:ok, _bytes, _not_an_object} -> {:error, :result_unparsable}
      {:error, :too_large} -> {:error, :result_too_large}
      {:error, _reason} -> {:error, :result_unparsable}
    end
  end

  defp decode(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :result_unparsable}
    end
  end

  defp size_ok(path, max, error) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= max -> :ok
      {:ok, _} -> {:error, error}
      {:error, _} -> {:error, :result_unparsable}
    end
  end

  defp write_logs(nil, _dir, _caps), do: :ok

  # `logs.tar.gz` is never handed to `:erl_tar`: it is inflated chunk by
  # chunk into `TarStream`, which takes plain file entries only, and each
  # entry is written to a fresh `.incoming-*` file and renamed to its
  # (validated, not yet present) name. Sizes are capped on the inflated
  # bytes, per entry and in total, so a small archive cannot inflate past
  # them. Any refusal removes everything written.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_logs(%Plug.Upload{path: path}, dir, caps) do
    with :ok <- size_ok(path, caps.max_logs_bytes, :logs_too_large) do
      case inflate_logs(path, dir, caps) do
        :ok ->
          :ok

        {:error, reason} ->
          _ = File.rm_rf(dir)
          {:error, reason}
      end
    end
  end

  # `path` is the Plug.Upload temp file Plug.Parsers wrote.
  # sobelow_skip ["Traversal.FileModule"]
  defp inflate_logs(path, dir, caps) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
      state = TarStream.new(log_callbacks(dir, caps.max_log_bytes))
      max = caps.max_logs_total_bytes

      path
      |> File.stream!(65_536)
      |> Enum.reduce_while({:ok, state, 0}, fn chunk, {:ok, state, n} ->
        case inflate(z, chunk, state, n, max) do
          {:ok, state, n} -> {if(TarStream.done?(state), do: :halt, else: :cont), {:ok, state, n}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, state, _n} -> finish_logs(state)
        {:error, reason} -> {:error, reason}
      end
    catch
      {:upload_abort, reason, open} ->
        close_open(open)
        {:error, log_error(reason)}

      :error, _ ->
        {:error, :logs_invalid}
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, input, state, n, max) do
    case :zlib.safeInflate(z, input) do
      {status, out} when status in [:continue, :finished] ->
        bin = IO.iodata_to_binary(out)
        feed_logs(z, status, bin, state, n + byte_size(bin), max)

      _ ->
        {:error, :logs_invalid}
    end
  end

  defp feed_logs(_z, _status, _bin, state, n, max) when n > max,
    do: abandon(state, :logs_too_large)

  defp feed_logs(z, status, bin, state, n, max) do
    case TarStream.feed(state, bin) do
      {:ok, state} ->
        if status == :continue and bin != "" and not TarStream.done?(state),
          do: inflate(z, [], state, n, max),
          else: {:ok, state, n}

      {:error, _} ->
        abandon(state, :logs_invalid)
    end
  end

  defp finish_logs(state) do
    case TarStream.finish(state) do
      {:ok, _names} -> :ok
      {:error, _} -> abandon(state, :logs_invalid)
    end
  end

  defp abandon(state, reason) do
    case TarStream.pending(state) do
      {_name, tmp, fd} -> close_open({fd, tmp})
      nil -> :ok
    end

    {:error, reason}
  end

  defp log_error({:unsupported_entry, _}), do: :logs_invalid
  defp log_error(reason), do: reason

  # sobelow_skip ["Traversal.FileModule"]
  defp log_callbacks(dir, max_log_bytes) do
    %{
      start: fn name, size ->
        cond do
          not Regex.match?(@log_name, name) -> abort(:logs_invalid, nil)
          size > max_log_bytes -> abort(:logs_too_large, nil)
          File.lstat(Path.join(dir, name)) != {:error, :enoent} -> abort(:logs_invalid, nil)
          true -> open_log(dir, name)
        end
      end,
      data: fn {name, tmp, fd}, data ->
        write_chunk(fd, tmp, data)
        {name, tmp, fd}
      end,
      finish: fn {name, tmp, fd} ->
        publish(fd, tmp, Path.join(dir, name))
        name
      end
    }
  end

  defp open_log(dir, name) do
    {fd, tmp} = open_incoming(dir)
    {:ok, {name, tmp, fd}}
  end

  defp free_space, do: if(disk_full?(), do: {:error, :insufficient_disk}, else: :ok)

  defp write_runner_log(nil, _path, _caps), do: :ok

  # sobelow_skip ["Traversal.FileModule"]
  defp write_runner_log(%Plug.Upload{path: src}, dest, caps) do
    with :ok <- size_ok(src, caps.max_runner_log_bytes, :runner_log_too_large) do
      case File.cp(src, dest) do
        :ok -> :ok
        {:error, _} -> {:error, :logs_invalid}
      end
    end
  end

  # What a failing attempt may leave on its request as `error_log`: the
  # heartbeat tail's size (`Portal.Builders.Leases`), not the 1 MiB
  # `load_run/1` reads for a run's own log.
  @error_log_bytes 4096

  @doc """
  The last 4 KiB of a runner log part a failing `complete` carried, for the
  request's `error_log`; `nil` when the part is missing, oversized or not a
  regular file.
  """
  @spec read_log_tail(Path.t()) :: String.t() | nil
  # `path` is the Plug.Upload temp file Plug.Parsers wrote.
  # sobelow_skip ["Traversal.FileModule"]
  def read_log_tail(path) do
    max = caps().max_runner_log_bytes

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= max ->
        case read_tail(path, @error_log_bytes) do
          "" -> nil
          tail -> tail |> drop_continuation_bytes() |> String.replace_invalid("")
        end

      _ ->
        nil
    end
  end

  defp drop_continuation_bytes(<<0b10::2, _::6, rest::binary>>),
    do: drop_continuation_bytes(rest)

  defp drop_continuation_bytes(bin), do: bin

  @doc """
  Whether `result` is a result.json for the build `lease` names: same
  package name and version. The complete endpoint refuses one that is not,
  `load_run/1` refuses it again before ingest, and `Portal.Workers.Ingest`
  hands the lease's identity (`lease_identity/1`) to
  `Portal.Catalog.Ingestion`, which checks it once more.
  """
  @spec result_for_lease?(map(), Lease.t()) :: boolean()
  def result_for_lease?(%{} = result, %Lease{package: package, version: version}) do
    get_in(result, ["package", "name"]) == package and
      get_in(result, ["package", "version"]) == version
  end

  def result_for_lease?(_result, _lease), do: false

  @doc """
  The package and version the lease `lease_id` was handed out to build, the
  identity its upload is ingested under; nil when there is no such lease.
  """
  @spec lease_identity(term()) :: %{package: String.t(), version: String.t()} | nil
  def lease_identity(lease_id) do
    case lease(lease_id) do
      {:ok, %Lease{package: package, version: version}} -> %{package: package, version: version}
      {:error, :lease_not_found} -> nil
    end
  end

  @doc """
  The uploaded run in `Portal.Builder.load_run/1`'s shape. The result.json
  must name the lease's package and version (`result_for_lease?/2`), or the
  upload is `{:error, {:identity_mismatch, lease, result}}`, each side a map
  of `:package` and `:version`, and never ingested.
  """
  @spec load_run(String.t()) ::
          {:ok, Portal.Builder.build_result()}
          | {:error,
             :missing_result_json
             | :lease_not_found
             | {:identity_mismatch, Portal.Catalog.Ingestion.identity(),
                Portal.Catalog.Ingestion.identity()}}
  # sobelow_skip ["Traversal.FileModule"]
  def load_run(lease_id) do
    out = out_dir(lease_id)
    path = Path.join(out, "result.json")

    with {:ok, %Lease{} = lease} <- lease(lease_id),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, result} <- decode(bytes),
         :ok <- check_result(result, lease) do
      {:ok,
       %{
         exit_code: 0,
         result: result,
         files_dir: files_dir(lease_id),
         output_dir: out,
         log: read_tail(Path.join(out, "runner.log"))
       }}
    else
      {:error, {:identity_mismatch, _, _}} = mismatch -> mismatch
      {:error, :lease_not_found} -> {:error, :lease_not_found}
      _ -> {:error, :missing_result_json}
    end
  end

  defp check_result(result, %Lease{} = lease) do
    if result_for_lease?(result, lease) do
      :ok
    else
      package =
        case result do
          %{"package" => %{} = package} -> package
          _ -> %{}
        end

      {:error,
       {:identity_mismatch, %{package: lease.package, version: lease.version},
        %{package: package["name"], version: package["version"]}}}
    end
  end

  defp lease(lease_id) do
    with {:ok, id} <- Ecto.UUID.cast(lease_id),
         {:ok, %Lease{} = lease} <- Ash.get(Lease, id, domain: Portal.Builders) do
      {:ok, lease}
    else
      _ -> {:error, :lease_not_found}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_tail(path, bytes \\ @log_tail_bytes) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         {:ok, fd} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        case :file.pread(fd, max(size - bytes, 0), min(size, bytes)) do
          {:ok, content} -> content
          _ -> ""
        end
      after
        :file.close(fd)
      end
    else
      _ -> ""
    end
  end

  @doc "Remove everything the lease uploaded."
  @spec cleanup(String.t()) :: :ok
  # sobelow_skip ["Traversal.FileModule"]
  def cleanup(lease_id) do
    _ = File.rm_rf(lease_dir(lease_id))
    :ok
  end
end
