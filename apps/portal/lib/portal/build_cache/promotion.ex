defmodule Portal.BuildCache.Promotion do
  @moduledoc """
  Moves the build cache candidates a finished build reported into the shared
  build cache. It is the only writer that takes a build's own report;
  `Portal.BuildCache.L2.prefetch/3` only copies in entries a host already
  promoted here.

  A build runs untrusted package code, so it sees `/build-cache` read-only
  (`Portal.Builder`). It writes its candidates to `/out/build-cache/<key>` and
  lists them in `result.json` under `cache.candidates`; after the container
  exits, this module decides what to keep. Everything in a candidate is hostile.

  At most one candidate per `result["systems"]` entry plus one is considered.
  The rest are ignored and logged as a count, so a build cannot fill the disk.

  ## Checks, in order, per candidate

    1. `dep` is the package under test and the first field of `dep_lock` its
       version. Anything else is skipped, not counted.
    2. `target` is `"host"`, `"any"` or the mix target of a system in
       `result["systems"]`; `elixir` and `otp` equal the run's
       `toolchain.elixir` and `toolchain.erlang`. No toolchain refuses all.
    3. The key is recomputed with `Compatibility.BuildCacheKey.key/1`, the dep
       forced to the package. Every input must be a single-line string and
       `closure` a list of `%{"name", "lock"}` string maps.
    4. The reported key equals the recomputed one, so a build cannot claim
       another package's slot. Only the recomputed key builds paths from here
       on. Mismatches are logged once per call, as a count with one example.
    5. The lock's outer checksum equals the one Hex.pm publishes for the
       release. Hex being unreachable promotes nothing and refuses nothing.
       Hex is asked at most once per call.
    6. `out/`, `out/build-cache` and the candidate are real directories
       (`File.lstat/1`), the candidate on `out/`'s device. That is advisory: a
       concurrent build can swap a path below `out/` for a symlink right after.
       So `cp -a` copies the candidate in a throwaway worker-image container
       (`copy_args/4`: no network, read-only root, no capabilities, `out/`
       read-only at `/src`, a fresh `<dest>.tmp.<hex>` staging dir at `/dst`).
       A host `cp` would follow a swapped link; in the container no host
       directory exists. Only `out/` is a bind source, because docker resolves
       it on the host, and only the host writes its scratch dir. A non-zero
       exit, a 60 s timeout or a raise promotes nothing. From here on only the
       staging copy is read; the slug is read-only in every build, so no build
       can reach it. The container name `ncc-promote-<hex>` makes a concurrent
       `Portal.Workers.Sweep` skip once; that is accepted.
    7. The copy holds only directories, regular files with a link count of 1,
       and Mix's links (below). It is walked with `File.lstat/1` only and listed
       with `:file.list_dir_all/1`, because `File.ls/1` drops non-UTF-8 names;
       such a name refuses the candidate. A hardlink inside the tree is refused.
    8. Setuid, setgid, sticky and group/other write are stripped (owner
       read/write, and search on directories, added), then the copy is renamed
       into place. An existing entry is never replaced. Any refusal or error
       removes the copy; `Portal.Workers.Sweep` prunes stale staging names
       (`Portal.BuildCache.Staging`). The new entry is offered to
       `Portal.BuildCache.L2`, best effort, under one deadline per call
       (`l2_upload_budget_ms/0`); a timeout or a failing store ends uploads for
       the call. If anything was promoted, `Portal.BuildCache.L2.maybe_evict/1`
       may start a background eviction; nothing waits for it.

  ## Symlinks

  Mix's own links are allowed: only at the top level of the tree, only named
  `priv` or `include`, and only pointing at
  `../../../../deps[_<target>]/<package>/<same name>`. Every other link refuses
  the candidate.

  ## Failure

  A refusal, a Hex outage or a filesystem error promotes nothing and never
  fails the build: the cache is an optimisation. `promote/6` returns counts.
  """

  require Logger

  alias Compatibility.BuildCacheKey
  alias Compatibility.Builder.Argv
  alias Compatibility.BuildCache.Tree
  alias Portal.BuildCache.{L2, Staging}

  @l2_upload_budget_ms 120_000

  @doc """
  The wall-clock budget for the L2 uploads of one `promote/6` call. Exposed
  so the Oban config test can keep `Lifeline`'s `rescue_after` above a
  build's whole worst case.
  """
  @spec l2_upload_budget_ms() :: pos_integer()
  def l2_upload_budget_ms, do: @l2_upload_budget_ms

  @type counts :: %{
          promoted: non_neg_integer(),
          refused: non_neg_integer(),
          ignored: non_neg_integer()
        }

  @string_fields ~w(elixir otp target dep_lock)

  @doc """
  Promote the candidates in `result` from `out_dir` into `cache_dir`.

  `out_dir` is the run's `out/`, `cache_dir` the per-image slug directory
  under the build cache root, or `nil` when the cache is off.
  `opts[:release_checksum]` is the Hex lookup; without it the
  `config :portal, Portal.BuildCache.Promotion, release_checksum: fun` value
  is used, then `Portal.HexPm.release_checksum/2`. `opts[:image]` is the
  worker image the build ran (`Portal.Builder.worker_image_ref/1`), which
  the copy runs in; without it nothing is promoted. `opts[:copy]` (or the same
  `config` key) replaces that container copy with
  `fn source, staging -> :ok | {:error, term}`, and
  `opts[:staging_suffix]` pins the staging name's random suffix: seams for
  tests. `opts[:l2]` is the L2 upload called after a successful promotion
  (`Portal.BuildCache.L2.upload/5`, called as `fun.(dir, slug, key, package,
  timeout_ms: remaining)`), or `false`. `opts[:l2_evict]` is the 0-arity
  eviction request made once after those uploads when anything was promoted
  (default `Portal.BuildCache.L2.maybe_evict/0`); it is never made when
  `opts[:l2]` is `false`.
  """
  @spec promote(map(), Path.t(), Path.t() | nil, String.t(), String.t(), keyword()) :: counts()
  def promote(result, out_dir, cache_dir, package, version, opts \\ [])

  def promote(_result, _out_dir, nil, _package, _version, _opts), do: zero()

  def promote(
        %{"cache" => %{"candidates" => [_ | _] = candidates}} = result,
        out_dir,
        cache_dir,
        package,
        version,
        opts
      )
      when is_binary(out_dir) and is_binary(cache_dir) and is_binary(package) and
             is_binary(version) do
    lookup = Keyword.get_lazy(opts, :release_checksum, &default_lookup/0)
    systems = systems(result)
    limit = map_size(systems) + 1
    {kept, extra} = Enum.split(candidates, limit)

    ctx = %{
      out: out_dir,
      cache: cache_dir,
      package: package,
      version: version,
      lookup: lookup,
      targets: built_targets(systems),
      toolchain: toolchain(result),
      copy: Keyword.get_lazy(opts, :copy, fn -> default_copy(opts[:image]) end),
      l2: Keyword.get(opts, :l2, &L2.upload/5),
      l2_evict: Keyword.get(opts, :l2_evict, &L2.maybe_evict/0),
      staging_suffix:
        case opts[:staging_suffix] do
          nil -> nil
          suffix -> fn -> suffix end
        end
    }

    acc = %{
      counts: zero(),
      hex: :unasked,
      l2: %{
        deadline: System.monotonic_time(:millisecond) + @l2_upload_budget_ms,
        stopped?: false,
        logged?: false
      }
    }

    %{counts: counts} =
      Enum.reduce(kept, acc, fn candidate, acc ->
        {outcome, hex} = consider(candidate, acc.hex, ctx)
        {outcome, l2} = offer_to_l2(outcome, acc.l2, ctx)
        %{acc | counts: count(acc.counts, outcome), hex: hex, l2: l2}
      end)

    request_eviction(counts, ctx)
    log_ignored(length(extra), limit, ctx)
    log_mismatches(counts, ctx)

    counts
    |> Map.take([:promoted, :refused])
    |> Map.put(:ignored, length(extra))
  end

  def promote(_result, _out_dir, _cache_dir, _package, _version, _opts), do: zero()

  defp zero, do: %{promoted: 0, refused: 0, ignored: 0}

  defp count(counts, :promoted), do: Map.update!(counts, :promoted, &(&1 + 1))
  defp count(counts, :refused), do: Map.update!(counts, :refused, &(&1 + 1))
  defp count(counts, :skipped), do: counts

  defp count(counts, {:mismatch, reported, key}) do
    counts
    |> count(:refused)
    |> Map.update(:mismatched, 1, &(&1 + 1))
    |> Map.put_new(:mismatch_example, {reported, key})
  end

  defp log_ignored(0, _limit, _ctx), do: :ok

  defp log_ignored(n, limit, ctx) do
    Logger.warning(
      "Ignored #{n} build cache candidate(s) over the limit of #{limit} " <>
        "for #{ctx.package} #{ctx.version}"
    )
  end

  defp log_mismatches(%{mismatched: n, mismatch_example: {reported, key}}, ctx) do
    Logger.warning(
      "Refused #{n} build cache candidate(s) for #{ctx.package} #{ctx.version} whose " <>
        "reported key is not the recomputed one; e.g. reported #{show(reported)} " <>
        "but its inputs hash to #{key}"
    )
  end

  defp log_mismatches(_counts, _ctx), do: :ok

  # Every container-chosen string reaches the log through here (see `Tree.show/1`).
  defp show(term), do: Tree.show(term)

  @doc false
  defdelegate name_string(name), to: Tree

  # Keyed by system name: `nerves_system_<target>`, `"host"` or `"pure_elixir"`.
  defp systems(%{"systems" => systems}) when is_map(systems), do: systems
  defp systems(_result), do: %{}

  # Mirrors `NccWorker.Systems` (target = name without `nerves_system_`);
  # the portal does not depend on ncc_worker.
  defp built_targets(systems) do
    systems
    |> Map.keys()
    |> Enum.flat_map(fn
      "nerves_system_" <> target when target != "" -> [target]
      _other -> []
    end)
    |> Enum.concat(["host", "any"])
    |> MapSet.new()
  end

  # The worker fills these and its cache key from the same calls, so they
  # compare as strings.
  defp toolchain(%{"toolchain" => %{"elixir" => elixir, "erlang" => otp}})
       when is_binary(elixir) and is_binary(otp),
       do: {elixir, otp}

  defp toolchain(_result), do: nil

  defp default_copy(image) do
    :portal
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:copy, {:container, image})
  end

  defp default_lookup do
    :portal
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:release_checksum, &Portal.HexPm.release_checksum/2)
  end

  defp consider(c, hex, ctx) do
    cond do
      not own?(c, ctx) -> {:skipped, hex}
      not built?(c, ctx) -> {:refused, hex}
      not same_toolchain?(c, ctx) -> {:refused, hex}
      true -> check_key(c, hex, ctx)
    end
  end

  # Step 2.
  defp built?(c, ctx) do
    MapSet.member?(ctx.targets, c["target"]) ||
      refuse_log(c, ctx, "names target #{show(c["target"])}, which the run did not build")
  end

  defp same_toolchain?(c, ctx) do
    {c["elixir"], c["otp"]} == ctx.toolchain ||
      refuse_log(
        c,
        ctx,
        "was built by Elixir #{show(c["elixir"])} OTP #{show(c["otp"])}, " <>
          "not the run's toolchain"
      )
  end

  defp refuse_log(_c, ctx, why) do
    Logger.warning("Build cache candidate for #{ctx.package} #{ctx.version} #{why}; refused")
    false
  end

  # Step 1.
  defp own?(%{"dep" => dep, "dep_lock" => lock}, %{package: package, version: version})
       when is_binary(lock) do
    dep == package and hd(String.split(lock, " ")) == version
  end

  defp own?(_c, _ctx), do: false

  # Steps 3 and 4.
  defp check_key(c, hex, ctx) do
    reported = c["key"]

    case recompute(c, ctx.package) do
      {:ok, ^reported = key} ->
        check_checksum(c, key, hex, ctx)

      {:ok, key} ->
        {{:mismatch, reported, key}, hex}

      :error ->
        Logger.warning(
          "Build cache candidate for #{ctx.package} #{ctx.version} has malformed inputs; refused"
        )

        {:refused, hex}
    end
  end

  defp recompute(c, package) do
    with true <- Enum.all?(@string_fields, &is_binary(c[&1])),
         {:ok, closure} <- closure(c["closure"]) do
      BuildCacheKey.key(%{
        elixir: c["elixir"],
        otp: c["otp"],
        target: c["target"],
        dep: package,
        dep_lock: c["dep_lock"],
        closure: closure
      })
    else
      _ -> :error
    end
  end

  # `BuildCacheKey.key/1` would raise on any other shape.
  defp closure(entries) when is_list(entries) do
    if Enum.all?(entries, &closure_entry?/1),
      do: {:ok, Enum.map(entries, &{&1["name"], &1["lock"]})},
      else: :error
  end

  defp closure(_entries), do: :error

  defp closure_entry?(%{"name" => name, "lock" => lock}), do: is_binary(name) and is_binary(lock)
  defp closure_entry?(_entry), do: false

  # Step 5.
  defp check_checksum(c, key, hex, ctx) do
    case String.split(c["dep_lock"], " ") do
      [_version, _inner, outer] when outer != "" ->
        hex = ask_hex(hex, ctx)

        case hex do
          {:ok, ^outer} ->
            {check_tree_and_move(c, key, ctx), hex}

          {:ok, _other} ->
            Logger.warning(
              "Build cache candidate for #{ctx.package} #{ctx.version} carries an outer " <>
                "checksum Hex.pm does not publish for the release; refused"
            )

            {:refused, hex}

          other ->
            Logger.info(
              "Build cache candidate for #{ctx.package} #{ctx.version} not promoted: " <>
                "Hex.pm checksum lookup returned #{inspect(other)}"
            )

            {:skipped, hex}
        end

      _ ->
        Logger.warning(
          "Build cache candidate for #{ctx.package} #{ctx.version} has no outer checksum; refused"
        )

        {:refused, hex}
    end
  end

  defp ask_hex(:unasked, ctx), do: ctx.lookup.(ctx.package, ctx.version)
  defp ask_hex(answer, _ctx), do: answer

  # Steps 6 to 8.
  defp check_tree_and_move(c, key, ctx) do
    case check_source(key, ctx) do
      :ok ->
        copy_check_move(c, key, ctx)

      {:error, reason} ->
        refuse_tree(key, ctx, reason)
    end
  end

  defp refuse_tree(key, ctx, reason) do
    Logger.warning(
      "Build cache candidate #{key} for #{ctx.package} #{ctx.version} refused: #{reason}"
    )

    :refused
  end

  # `out` is operator config + run id; `key` is the host-computed 64-hex key.
  # sobelow_skip ["Traversal.FileModule"]
  defp check_source(key, ctx) do
    parent = Path.join(ctx.out, "build-cache")
    source = Path.join(parent, key)

    with {:ok, %File.Stat{type: :directory} = out} <- lstat(ctx.out),
         {:ok, %File.Stat{type: :directory}} <- lstat(parent),
         {:ok, %File.Stat{type: :directory} = src} <- lstat(source),
         true <- same_device?(out, src) || {:error, "not on the output directory's device"} do
      :ok
    else
      {:ok, %File.Stat{type: type}} -> {:error, "not a directory (#{type})"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "cannot stat: #{inspect(reason)}"}
    end
  end

  defp same_device?(a, b),
    do: a.major_device == b.major_device and a.minor_device == b.minor_device

  # Slug dir from operator config, host-computed key, host-random suffix.
  # sobelow_skip ["Traversal.FileModule"]
  defp copy_check_move(c, key, ctx) do
    dest = Path.join(ctx.cache, key)

    case lstat(dest) do
      {:ok, _exists} ->
        :skipped

      {:error, _} ->
        staging =
          case ctx.staging_suffix do
            nil -> Staging.name(dest)
            suffix -> dest <> ".tmp." <> suffix.()
          end

        # Only a staging dir this call created is ever removed: `:eexist`
        # means another promotion of the same key holds that name.
        with :ok <- File.mkdir_p(ctx.cache),
             :ok <- make_staging(staging) do
          promote_staged(c, key, staging, dest, ctx)
        else
          error -> not_promoted(key, ctx, error)
        end
    end
  end

  # `staging` was created by this call, so every way out removes it.
  # sobelow_skip ["Traversal.FileModule"]
  defp promote_staged(c, key, staging, dest, ctx) do
    case copy_and_check(key, staging, ctx) do
      :ok ->
        finish(c, key, staging, dest, ctx)

      {:refused, reason} ->
        _ = File.rm_rf(staging)
        refuse_tree(key, ctx, reason)

      error ->
        _ = File.rm_rf(staging)
        not_promoted(key, ctx, error)
    end
  end

  @doc false
  # `staging` is built from the slug dir, the host key and a host-random suffix.
  # sobelow_skip ["Traversal.FileModule"]
  @spec make_staging(Path.t()) :: :ok | {:error, File.posix()}
  def make_staging(staging), do: File.mkdir(staging)

  defp copy_and_check(key, staging, ctx) do
    with :ok <- copy(key, staging, ctx) do
      case Tree.check(staging, package: ctx.package) do
        :ok -> :ok
        {:error, reason} -> {:refused, reason}
      end
    end
  end

  defp copy(key, staging, %{copy: fun} = ctx) when is_function(fun, 2),
    do: fun.(Path.join([ctx.out, "build-cache", key]), staging)

  defp copy(_key, _staging, %{copy: {:container, nil}}), do: {:error, :no_image}

  defp copy(key, staging, %{copy: {:container, image}} = ctx),
    do: container_copy(ctx.out, staging, key, image)

  # sobelow_skip ["Traversal.FileModule"]
  defp finish(c, key, staging, dest, ctx) do
    with :ok <- Tree.strip_modes(staging),
         :ok <- File.rename(staging, dest) do
      Logger.info(
        "Promoted build cache entry #{key} for #{ctx.package} #{ctx.version} " <>
          "(#{show(c["target"])})"
      )

      {:promoted, dest, key}
    else
      error ->
        _ = File.rm_rf(staging)
        not_promoted(key, ctx, error)
    end
  end

  # The entry is already promoted locally; a failed upload must not change
  # that. Uploads delay Ingest, hence one deadline per call.
  defp offer_to_l2({:promoted, dest, key}, l2, ctx) do
    {:promoted, upload_to_l2(dest, key, l2, ctx)}
  end

  defp offer_to_l2(outcome, l2, _ctx), do: {outcome, l2}

  defp upload_to_l2(_dest, _key, l2, %{l2: false}), do: l2

  defp upload_to_l2(dest, key, l2, %{l2: fun} = ctx) when is_function(fun, 5) do
    remaining = l2.deadline - System.monotonic_time(:millisecond)

    if l2.stopped? or remaining <= 0 do
      skip_upload(l2, key, ctx)
    else
      result =
        try do
          fun.(dest, Path.basename(ctx.cache), key, ctx.package, timeout_ms: remaining)
        rescue
          e ->
            Logger.warning("Build cache L2 upload of #{key} raised: #{Exception.message(e)}")
            {:error, {:exception, Exception.message(e)}}
        catch
          kind, reason ->
            Logger.warning("Build cache L2 upload of #{key} failed: #{show({kind, reason})}")
            {:error, {kind, reason}}
        end

      %{l2 | stopped?: upload_stops?(result)}
    end
  end

  # Whatever the eviction request does, the promotion's counts stand.
  defp request_eviction(%{promoted: n}, %{l2: fun, l2_evict: evict})
       when n > 0 and is_function(fun, 5) and is_function(evict, 0) do
    _ = evict.()
    :ok
  rescue
    e -> Logger.warning("Build cache L2 eviction request raised: #{Exception.message(e)}")
  catch
    kind, reason ->
      Logger.warning("Build cache L2 eviction request failed: #{show({kind, reason})}")
  end

  defp request_eviction(_counts, _ctx), do: :ok

  defp skip_upload(%{logged?: true} = l2, _key, _ctx), do: l2

  defp skip_upload(l2, key, ctx) do
    why = if l2.stopped?, do: "the store is failing", else: "the upload budget is spent"

    Logger.info(
      "Build cache L2 uploads for #{ctx.package} #{ctx.version} stopped at #{key}: #{why}; " <>
        "the remaining entries are promoted locally only"
    )

    %{l2 | logged?: true}
  end

  @doc false
  # A timeout, crash, transport error or 5xx: do not ask the store again this call.
  @spec upload_stops?(term()) :: boolean()
  def upload_stops?({:error, reason}), do: stopping_reason?(reason)
  def upload_stops?(_result), do: false

  defp stopping_reason?(:timeout), do: true
  defp stopping_reason?({kind, _}) when kind in [:exit, :exception, :throw], do: true
  defp stopping_reason?({:status, status}) when is_integer(status) and status >= 500, do: true
  defp stopping_reason?(%Req.TransportError{}), do: true
  defp stopping_reason?(%Mint.TransportError{}), do: true
  defp stopping_reason?(_reason), do: false

  defp not_promoted(key, ctx, error) do
    Logger.warning(
      "Could not promote build cache entry #{key} for #{ctx.package} " <>
        "#{ctx.version}: #{show(error)}"
    )

    :skipped
  end

  @copy_timeout_ms 60_000

  @doc false
  # The bind source is `out/`, never the candidate: docker resolves it on the
  # host and would follow a swapped link (moduledoc, step 6).
  @spec copy_args(Path.t(), Path.t(), String.t(), String.t(), String.t()) :: [String.t()]
  def copy_args(out_dir, staging, key, image, name \\ copy_container_name()) do
    [
      "run",
      "--rm",
      "--pull=never",
      "--name",
      name,
      "--network",
      "none",
      "--read-only",
      "--cap-drop=ALL",
      "--security-opt=no-new-privileges",
      "--pids-limit",
      "64",
      Argv.runtime_flag(),
      # The build daemon's authorization policy refuses a container without
      # a memory limit; `cp` needs little.
      "--memory",
      "256m",
      "--user",
      Portal.Builder.run_as_user(),
      "--mount",
      "type=bind,source=#{out_dir},target=/src,readonly",
      "--mount",
      "type=bind,source=#{staging},target=/dst",
      "--entrypoint",
      "cp",
      image,
      "-a",
      "/src/build-cache/#{key}/.",
      "/dst"
    ]
  end

  defp copy_container_name,
    do: "ncc-promote-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  # Fails closed: the caller removes the staging dir on any error.
  defp container_copy(out_dir, staging, key, image) do
    name = copy_container_name()
    args = copy_args(out_dir, staging, key, image, name)

    case docker(args) do
      {:ok, _out, 0} ->
        :ok

      {:ok, out, status} ->
        {:error, {:copy_container, status, String.slice(out, 0, 500)}}

      {:error, :timeout} ->
        # A `docker kill` of a wedged gVisor sandbox can hang, so the
        # container is stopped off this process.
        Portal.Builder.Stop.start(name)
        {:error, {:copy_container, :timeout}}

      {:error, reason} ->
        {:error, {:copy_container, reason}}
    end
  end

  # Every argument is host-built and passed as a list, no shell.
  defp docker(args) do
    case System.find_executable("docker") do
      nil -> {:error, :docker_not_found}
      exe -> Portal.Builder.Cmd.run(exe, args, @copy_timeout_ms)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp lstat(path), do: File.lstat(path)
end
