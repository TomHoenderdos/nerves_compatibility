defmodule Portal.BuildCache.L2.Client do
  @moduledoc """
  The few S3 calls the L2 build cache and the artifact store's object store
  tier need, over `Req` with its own SigV4 step, against a path-style
  endpoint (`<endpoint>/<bucket>/<object>`). No retries and no redirects:
  every caller bounds its own time and would rather fail fast. Errors come
  back as terms for the caller to log; nothing here logs.

  `head/3`, `get/4`, `put/5` and `delete/3` take `slow_down: true`, which
  turns a 503 into `{:error, {:slow_down, ms}}`, `ms` being its `Retry-After`
  (1 s when missing or unreadable, at most 60 s).
  """

  @connect_timeout 10_000
  # A send that blocks this long (a store that stopped reading) fails and
  # closes the socket rather than holding the caller.
  @send_timeout 30_000
  @default_timeout_ms 120_000
  @max_pages 50
  @count_max_pages 10_000
  @chunk_bytes 1_048_576
  @max_slow_down_s 60

  @typedoc "Where and as whom to connect; either tier's `Config` struct fits."
  @type conn :: %{
          required(:endpoint) => String.t(),
          required(:bucket) => String.t(),
          required(:region) => String.t(),
          required(:access_key) => String.t(),
          required(:secret_key) => String.t(),
          optional(atom()) => term()
        }

  @spec head(conn(), String.t(), keyword()) ::
          {:ok, %{size: non_neg_integer() | nil, sha256: String.t() | nil}} | {:error, term()}
  def head(cfg, object, opts \\ []) do
    case once_more_if_closed(fn ->
           Req.head(req(cfg, receive_timeout: 30_000), url: object_url(cfg, object))
         end) do
      {:ok, %Req.Response{status: 200} = resp} ->
        {:ok,
         %{size: int_header(resp, "content-length"), sha256: header(resp, "x-amz-meta-sha256")}}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{} = resp} ->
        status_error(resp, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Streams the object into `path`, hashing it; the file is gone on every error."
  @spec get(conn(), String.t(), Path.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get(cfg, object, path, opts) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    case bounded(fn -> do_get(cfg, object, path, opts) end, timeout) do
      {:error, :timeout} = error -> remove(path, error)
      {:error, {:exit, _}} = error -> remove(path, error)
      result -> result
    end
  end

  # A task killed at `timeout`: Req's receive timeout measures inactivity, not
  # total time, and nothing else bounds a send.
  defp bounded(fun, timeout) do
    task =
      Task.async(fn ->
        try do
          fun.()
        catch
          kind, reason -> {:error, caught(kind, reason)}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:exit, reason}}
      nil -> {:error, :timeout}
    end
  end

  @doc false
  @spec caught(:error | :exit | :throw, term()) :: term()
  def caught(:error, reason),
    do: {:exception, Exception.message(Exception.normalize(:error, reason, []))}

  def caught(kind, reason), do: {kind, reason}

  # `path` is a host-built staging name under the slug.
  # sobelow_skip ["Traversal.FileModule"]
  defp do_get(cfg, object, path, opts) do
    max_bytes = Keyword.get(opts, :max_bytes)

    with {:ok, io} <- File.open(path, [:write, :binary, :raw]) do
      try do
        # A stale connection fails before any byte reaches the collector,
        # so the file is still empty when the request is sent again.
        result =
          once_more_if_closed(fn ->
            Req.get(req(cfg, receive_timeout: 60_000, into: collector(io, max_bytes)),
              url: object_url(cfg, object)
            )
          end)

        finish_get(result, path, opts)
      catch
        kind, reason -> remove(path, {:error, caught(kind, reason)})
      after
        File.close(io)
      end
    end
  end

  defp collector(io, max_bytes) do
    fn {:data, chunk}, {req, resp} ->
      acc =
        Req.Response.get_private(resp, :l2, %{
          bytes: 0,
          hash: :crypto.hash_init(:sha256),
          too_large: false
        })

      bytes = acc.bytes + byte_size(chunk)

      cond do
        resp.status != 200 ->
          {:cont, {req, resp}}

        max_bytes && bytes > max_bytes ->
          {:halt,
           {req, Req.Response.put_private(resp, :l2, %{acc | bytes: bytes, too_large: true})}}

        true ->
          :ok = IO.binwrite(io, chunk)
          acc = %{acc | bytes: bytes, hash: :crypto.hash_update(acc.hash, chunk)}
          {:cont, {req, Req.Response.put_private(resp, :l2, acc)}}
      end
    end
  end

  defp finish_get({:ok, %Req.Response{status: 200} = resp}, path, _opts) do
    case Req.Response.get_private(resp, :l2) do
      %{too_large: true} ->
        remove(path, {:error, :too_large})

      %{bytes: bytes, hash: hash} ->
        {:ok,
         %{
           bytes: bytes,
           sha256_computed: Base.encode16(:crypto.hash_final(hash), case: :lower),
           sha256_header: header(resp, "x-amz-meta-sha256")
         }}

      nil ->
        # An empty 200 body never reached the collector.
        remove(path, {:error, :empty})
    end
  end

  defp finish_get({:ok, %Req.Response{status: 404}}, path, _opts),
    do: remove(path, {:error, :not_found})

  defp finish_get({:ok, %Req.Response{} = resp}, path, opts),
    do: remove(path, status_error(resp, opts))

  defp finish_get({:error, reason}, path, _opts), do: remove(path, {:error, reason})

  # `path` is the staging name `get/4` was given.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove(path, result) do
    # Only a regular file: never a device, directory or symlink the caller named.
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> _ = File.rm(path)
      _ -> :ok
    end

    result
  end

  @doc """
  Uploads `path` with its SHA-256 (lowercase hex) in `x-amz-meta-sha256`.
  Bounded in total time by `opts[:timeout_ms]` (default 120 s), send phase
  included: `{:error, :timeout}` past it.

    * `:content_type` - default `"application/gzip"`.
    * `:checksum` - also send `x-amz-checksum-sha256`, so the store refuses
      bytes that do not hash to `sha256`.
    * `:stream_over` - a file larger than this many bytes is streamed with an
      unsigned payload; by default every file is read into memory and signed.
  """
  @spec put(conn(), String.t(), Path.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def put(cfg, object, path, sha256, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    bounded(fn -> do_put(cfg, object, path, sha256, timeout, opts) end, timeout)
  end

  defp do_put(cfg, object, path, sha256, timeout, opts) do
    with {:ok, body, length_headers} <- body(path, Keyword.get(opts, :stream_over)) do
      headers =
        [
          {"content-type", Keyword.get(opts, :content_type, "application/gzip")},
          {"x-amz-meta-sha256", sha256}
        ] ++ checksum_headers(sha256, Keyword.get(opts, :checksum, false)) ++ length_headers

      fn -> send_put(cfg, object, body, headers, timeout) end
      |> once_more_if_closed()
      |> put_result(opts)
    end
  end

  # `path` is a host-built name: a packed tarball or a stored blob.
  # sobelow_skip ["Traversal.FileModule"]
  defp body(path, nil) do
    with {:ok, body} <- File.read(path), do: {:ok, body, []}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp body(path, stream_over) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} when size > stream_over ->
        {:ok, File.stream!(path, @chunk_bytes), [{"content-length", Integer.to_string(size)}]}

      {:ok, _} ->
        body(path, nil)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp checksum_headers(_sha256, false), do: []

  defp checksum_headers(sha256, true) do
    [{"x-amz-checksum-sha256", sha256 |> Base.decode16!(case: :lower) |> Base.encode64()}]
  end

  defp send_put(cfg, object, body, headers, timeout) do
    Req.put(req(cfg, receive_timeout: timeout),
      url: object_url(cfg, object),
      body: body,
      headers: headers
    )
  end

  defp put_result({:ok, %Req.Response{status: status}}, _opts) when status in 200..299, do: :ok
  defp put_result({:ok, %Req.Response{} = resp}, opts), do: status_error(resp, opts)
  defp put_result({:error, reason}, _opts), do: {:error, reason}

  @doc """
  Deletes `object`: `:ok` on any 2xx and on a 404 (already gone), `{:error,
  reason}` otherwise. Bounded in total time by `opts[:timeout_ms]` (default
  30 s): `{:error, :timeout}` past it.
  """
  @spec delete(conn(), String.t(), keyword()) :: :ok | {:error, term()}
  def delete(cfg, object, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, 30_000)

    bounded(
      fn ->
        fn -> Req.delete(req(cfg, receive_timeout: timeout), url: object_url(cfg, object)) end
        |> once_more_if_closed()
        |> delete_result(opts)
      end,
      timeout
    )
  end

  defp delete_result({:ok, %Req.Response{status: status}}, _opts) when status in 200..299,
    do: :ok

  defp delete_result({:ok, %Req.Response{status: 404}}, _opts), do: :ok
  defp delete_result({:ok, %Req.Response{} = resp}, opts), do: status_error(resp, opts)
  defp delete_result({:error, reason}, _opts), do: {:error, reason}

  @doc """
  Lists the objects under `prefix`, `opts[:max_keys]` (1000) per page and at
  most `opts[:max_pages]` (#{@max_pages}) pages; past that the listing ends
  there, short (`list_all/3` says when).
  """
  @spec list(conn(), String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list(cfg, prefix, opts \\ []) do
    with {:ok, objects, _truncated?} <- list_all(cfg, prefix, opts), do: {:ok, objects}
  end

  @doc "As `list/3`, and whether the page cap ended the listing with more to come."
  @spec list_all(conn(), String.t(), keyword()) ::
          {:ok, [map()], boolean()} | {:error, term()}
  def list_all(cfg, prefix, opts \\ []) do
    max_pages = Keyword.get(opts, :max_pages, @max_pages)
    collect = fn objects, acc -> Enum.reverse(objects, acc) end

    with {:ok, acc, truncated?} <- walk(cfg, prefix, opts, max_pages, [], collect),
         do: {:ok, Enum.reverse(acc), truncated?}
  end

  @doc """
  Totals the objects under `prefix` without keeping their keys, over at most
  `opts[:max_pages]` (#{@count_max_pages}) pages of `opts[:max_keys]` (1000);
  the boolean is true when that cap left objects uncounted.
  """
  @spec count(conn(), String.t(), keyword()) ::
          {:ok, %{objects: non_neg_integer(), bytes: non_neg_integer()}, boolean()}
          | {:error, term()}
  def count(cfg, prefix, opts) do
    max_pages = Keyword.get(opts, :max_pages, @count_max_pages)

    add = fn objects, totals ->
      Enum.reduce(objects, totals, fn %{size: size}, t ->
        %{objects: t.objects + 1, bytes: t.bytes + size}
      end)
    end

    walk(cfg, prefix, opts, max_pages, %{objects: 0, bytes: 0}, add)
  end

  # Folds `fun` over the listing's pages, `acc` carried across them.
  defp walk(cfg, prefix, opts, max_pages, acc, fun) do
    max_keys = Keyword.get(opts, :max_keys, 1000)
    walk_pages(cfg, prefix, max_keys, nil, acc, fun, {0, max_pages})
  end

  # Reached only with a continuation token in hand: the cap cut the listing.
  defp walk_pages(_cfg, _prefix, _max, _token, acc, _fun, {limit, limit}), do: {:ok, acc, true}

  defp walk_pages(cfg, prefix, max, token, acc, fun, {page, limit}) do
    case list_page(cfg, prefix, token, max_keys: max) do
      {:ok, objects, next} ->
        acc = fun.(objects, acc)

        if next,
          do: walk_pages(cfg, prefix, max, next, acc, fun, {page + 1, limit}),
          else: {:ok, acc, false}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  One page of the objects under `prefix`, after the continuation `token` (nil
  for the first), `opts[:max_keys]` (1000) at most, and the token of the next
  page, nil at the end.
  """
  @spec list_page(conn(), String.t(), String.t() | nil, keyword()) ::
          {:ok, [map()], String.t() | nil} | {:error, term()}
  def list_page(cfg, prefix, token, opts \\ []) do
    max = Keyword.get(opts, :max_keys, 1000)

    params =
      [{"list-type", "2"}, {"prefix", prefix}, {"max-keys", Integer.to_string(max)}] ++
        if(token, do: [{"continuation-token", token}], else: [])

    case once_more_if_closed(fn ->
           Req.get(req(cfg, receive_timeout: 30_000, decode_body: false),
             url: "/" <> cfg.bucket,
             params: params
           )
         end) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        {objects, next} = parse_listing(body)
        {:ok, objects, next}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A fixed extraction rather than an XML parser: ListObjectsV2 is flat, the
  # keys are our own hex names, and anything unparseable is dropped.
  defp parse_listing(body) when is_binary(body) do
    objects =
      ~r{<Contents>(.*?)</Contents>}s
      |> Regex.scan(body)
      |> Enum.flat_map(fn [_, block] ->
        with key when is_binary(key) <- text(block, "Key"),
             {size, ""} <- Integer.parse(text(block, "Size") || ""),
             {:ok, dt, _} <- DateTime.from_iso8601(text(block, "LastModified") || "") do
          [%{key: key, size: size, last_modified: dt}]
        else
          _ -> []
        end
      end)

    next = if text(body, "IsTruncated") == "true", do: text(body, "NextContinuationToken")
    {objects, next}
  end

  defp parse_listing(_), do: {[], nil}

  defp text(xml, tag) do
    case Regex.run(~r{<#{tag}>(.*?)</#{tag}>}s, xml) do
      [_, value] -> value
      nil -> nil
    end
  end

  defp req(cfg, opts) do
    Req.new(
      [
        base_url: cfg.endpoint,
        retry: false,
        redirect: false,
        connect_options: [
          timeout: @connect_timeout,
          transport_opts: [send_timeout: @send_timeout, send_timeout_close: true]
        ],
        aws_sigv4: [
          access_key_id: cfg.access_key,
          secret_access_key: cfg.secret_key,
          service: :s3,
          region: cfg.region
        ]
      ] ++ opts
    )
  end

  # One retry, only on a kept-alive connection the server had closed; every
  # request here is idempotent. Not Req's `retry:`: it signs the request a
  # second time, and S3 answers 403.
  defp once_more_if_closed(fun) do
    case fun.() do
      {:error, %Req.TransportError{reason: :closed}} -> fun.()
      other -> other
    end
  end

  defp status_error(%Req.Response{status: status} = resp, opts) do
    if status == 503 and Keyword.get(opts, :slow_down, false),
      do: {:error, {:slow_down, retry_after_ms(resp)}},
      else: {:error, {:status, status}}
  end

  defp retry_after_ms(resp) do
    with value when is_binary(value) <- header(resp, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(value) do
      min(seconds, @max_slow_down_s) * 1000
    else
      _ -> 1000
    end
  end

  defp object_url(cfg, object), do: "/" <> cfg.bucket <> "/" <> object

  defp header(resp, name), do: resp |> Req.Response.get_header(name) |> List.first()

  defp int_header(resp, name) do
    with v when is_binary(v) <- header(resp, name),
         {n, _} <- Integer.parse(v) do
      n
    else
      _ -> nil
    end
  end
end
