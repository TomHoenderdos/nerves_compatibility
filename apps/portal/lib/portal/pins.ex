defmodule Portal.Pins do
  @moduledoc """
  The operator's entry point to pinned builds: from a project's `mix.lock`, the
  pin set of every package in it (`Compatibility.Pins`), and a
  `Portal.Workers.PinnedBuild` for each whose closure is not served yet. It only
  lists unless given `dry_run: false`.

      Portal.Pins.from_lock("/path/to/mix.lock", toolchain: "1.20/29")
      Portal.Pins.from_lock(File.read!("mix.lock"), dry_run: false, cap: 20)

  The lock is read without being evaluated (`Portal.Pins.Lock`). Each public Hex
  entry's closure is walked along the lock's own edges, optional ones included,
  except optional edges into test or doc tools (`Compatibility.Pins.dev_only/0`).
  A set is refused as `member_missing`, `non_hex` (git, path or private),
  `tooling`, `unsatisfied` (what `override: true` leaves) or `invalid`. A `make`
  manager says nothing: erlang.mk packages such as cowboy are pure Erlang.

  A pure-BEAM set builds on the toolchain path (target `pure_elixir`). A set with
  a native marker or a `nerves*` package builds on the firmware path
  (`Portal.Pins.FirmwareBuild`), on the lock's one `nerves_system_*` at its exact
  release (`system:` picks one of several). Else it is refused as `no_system`,
  `ambiguous_system`, `unsupported_system`, `unbuildable_system` (judged by the
  release's own `nerves` requirement, never its major), `system_abi_unknown` or
  `system_otp` (not the firmware image's OTP major).

  In package order a set is skipped as `judged` (a non-`error` pinned row of its
  key at the current or an older `builder_version`: a bump never rebuilds an
  older verdict), `served` (a passing, unrevoked build with exactly these `deps`)
  or `queued_dup`. The rest must match the signed registry (`Portal.HexDeps`):
  every outer checksum the lock's, none retired as `security` or `invalid`. At
  most `cap:` (50) are queued, at priority 3: level with the speculative backlog
  so pinned builds run in queue order instead of starving, and behind owner and
  GitHub scan requests (0, 1).

  With `deterministic: true` and the `deterministic_builds_enabled` setting on, a
  set counts as `served` only when the rendered manifest lists a sibling of
  exactly its closure; otherwise it is queued as a sibling backfill. The attempt
  is recorded on the key's row in the same transaction, so a closure is queued
  for its sibling once whatever its rebuild does, and the rebuild replaces the
  row only with a pass whose sibling held. A closure with a revoked sibling is
  never queued again (`sibling_revoked`). Run it on the node that holds the
  artifact store, or every served closure looks sibling-less.

  Options: `target:`, `toolchain:`, `system:`, `system_release:` (the firmware
  path at another release of the lock's system), `cap:`, `deterministic:`,
  `hex:` (tests). A real feed of a lock with a Nerves system is stored
  (`Portal.Pins.Locks`) so `Portal.Workers.PinRefeed` feeds it again when the
  system releases.
  """

  require Ash.Query

  alias Compatibility.Pins, as: Set
  alias Portal.Pins.Lock
  alias Portal.Precompiled.ManifestEntry

  @default_cap 50
  # Level with the toolchain backlog, behind owner and GitHub scan requests (0, 1).
  @priority 3
  # A system release's OTP major must match: `Portal.Catalog.Ingestion` refuses another.
  @firmware_toolchain "1.20/29"
  @dev_only Set.dev_only()
  @incomplete ~w(available scheduled executing retryable suspended)

  @type set :: %{
          app: String.t(),
          package: String.t(),
          version: String.t(),
          pins: Set.t(),
          native: boolean()
        }

  @doc """
  Derives, dedupes and (with `dry_run: false`) queues the lock's pinned
  builds; see the moduledoc. `{:ok, report}`, with `queue` (queued, or that
  would be) and `skipped` (each `%{package, version, reason}`), or
  `{:error, reason}` for a lock that cannot be read, an unknown target or
  toolchain, a `cap:` that is not a non-negative integer, or a
  `deterministic:` that is not a boolean.
  """
  @spec from_lock(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def from_lock(lock, opts \\ []) when is_binary(lock) do
    hex = Keyword.get(opts, :hex, Portal.HexDeps)

    with {:ok, content} <- read(lock),
         {:ok, entries} <- Lock.parse(content),
         {:ok, target} <- target(Keyword.get(opts, :target, "host")),
         {:ok, toolchain, image} <- toolchain(Keyword.get(opts, :toolchain)),
         {:ok, cap} <- cap(Keyword.get(opts, :cap, @default_cap)),
         {:ok, deterministic} <- deterministic(Keyword.get(opts, :deterministic, false)),
         {:ok, own_system} <- system(entries, Keyword.get(opts, :system)),
         {:ok, entries, system} <-
           at_release(entries, own_system, Keyword.get(opts, :system_release), hex) do
      lines = Map.new(systems(entries), fn {name, _version} -> {name, nerves(entries[name])} end)

      {sets, refused} = derive(entries)

      ctx = %{
        pure: %{
          path: :toolchain,
          target: target,
          system_version: "",
          toolchain: toolchain,
          image: image
        },
        firmware: firmware(system, lines),
        cap: cap,
        deterministic: deterministic && Portal.Deterministic.enabled?()
      }

      report = decide(sets, refused, ctx, opts)
      unless report.dry_run, do: store(content, own_system, ctx.pure.toolchain, deterministic)
      {:ok, report}
    end
  end

  defp store(content, {name, version}, toolchain, deterministic) when is_binary(name) do
    Portal.Pins.Locks.store(content, %{
      system: name,
      release: version,
      toolchain: toolchain,
      deterministic: deterministic == true
    })
  end

  defp store(_content, _system, _toolchain, _deterministic), do: :ok

  # Only the system's release moves, with its own `nerves` requirement from the
  # signed registry; the sets stay the lock's.
  defp at_release(entries, system, nil, _hex), do: {:ok, entries, system}

  defp at_release(_entries, {:none, _reason}, _release, _hex),
    do: {:error, :system_release_needs_system}

  defp at_release(entries, {name, _version}, release, hex) when is_binary(release) do
    with {:ok, releases} <- hex.releases(name, []),
         %{deps: deps} <- Enum.find(releases, &(&1.version == release)) do
      requirement = Enum.find_value(deps, &(&1.package == "nerves" && &1.requirement))
      entry = entries[name]

      edges =
        [
          %{
            app: "nerves",
            hex: "nerves",
            requirement: requirement,
            optional: false,
            repo: "hexpm"
          }
        ] ++
          Enum.reject(entry.deps, &(&1.app == "nerves"))

      {:ok, Map.put(entries, name, %{entry | version: release, deps: edges}), {name, release}}
    else
      {:error, :hex_registry_unavailable} -> {:error, {:registry_unavailable, name}}
      _ -> {:error, {:unknown_system_release, name, release}}
    end
  end

  defp at_release(_entries, _system, release, _hex),
    do: {:error, {:invalid_system_release, release}}

  @doc "The firmware image's toolchain, which every firmware pinned build is keyed on."
  @spec firmware_toolchain() :: String.t()
  def firmware_toolchain do
    :portal
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:firmware_toolchain, @firmware_toolchain)
  end

  defp system(entries, nil) do
    case systems(entries) do
      [] -> {:ok, {:none, "no_system"}}
      [{name, version}] -> {:ok, {name, version}}
      many -> {:ok, {:none, "ambiguous_system: " <> Enum.map_join(many, ", ", &elem(&1, 0))}}
    end
  end

  defp system(entries, name) do
    case List.keyfind(systems(entries), name, 0) do
      {^name, version} -> {:ok, {name, version}}
      nil -> {:error, {:system_not_in_lock, name}}
    end
  end

  # `nerves_system_br` is the Buildroot base every system depends on, not a system.
  defp systems(entries) do
    for {app, %{source: :hex, repo: "hexpm", hex: hex, version: version}} <- entries,
        String.starts_with?(app, "nerves_system_"),
        hex == app and app != "nerves_system_br",
        do: {app, version}
  end

  defp nerves(%{deps: deps}) do
    case Enum.find(deps, &(&1.app == "nerves")) do
      %{requirement: requirement} -> requirement
      nil -> nil
    end
  end

  # A release's major says nothing about its Nerves line (trellis 0.6.x is Nerves 2);
  # its own `nerves` requirement does.
  defp firmware({:none, reason}, _lines), do: {:refused, reason, nil}

  defp firmware({name, version} = system, lines) do
    release = "#{name} #{version}"

    cond do
      name not in Portal.Workers.PinnedBuild.firmware_targets() ->
        {:refused, "unsupported_system: " <> name, system}

      not Compatibility.Nerves.buildable?(lines[name]) ->
        {:refused, "unbuildable_system: " <> release, system}

      true ->
        abi(system, release)
    end
  end

  defp abi({name, version} = system, release) do
    toolchain = firmware_toolchain()
    [_elixir, otp_major] = String.split(toolchain, "/")

    case abi_otp(name, version) do
      nil ->
        {:refused, "system_abi_unknown: " <> release, system}

      otp ->
        if hd(String.split(otp, ".")) == otp_major,
          do:
            {:ok, %{path: :firmware, target: name, system_version: version, toolchain: toolchain},
             system},
          else: {:refused, "system_otp: #{release} (OTP #{otp})", system}
    end
  end

  defp abi_otp(name, version) do
    Portal.Catalog.SystemAbi
    |> Ash.Query.filter(system_pkg == ^name and version == ^version)
    |> Ash.Query.select([:otp])
    |> Ash.read_one!(domain: Portal.Catalog)
    |> case do
      %{otp: otp} when is_binary(otp) -> otp
      _ -> nil
    end
  end

  # `length(queue) < cap` is always true against `nil` or a string, lifting the bound.
  defp cap(cap) when is_integer(cap) and cap >= 0, do: {:ok, cap}
  defp cap(cap), do: {:error, {:invalid_cap, cap}}

  defp deterministic(false), do: {:ok, nil}
  defp deterministic(true), do: {:ok, true}
  defp deterministic(value), do: {:error, {:invalid_deterministic, value}}

  # The operator's rpc call names a file on the host it runs on.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(lock) do
    if String.starts_with?(String.trim_leading(lock), "%{") do
      {:ok, lock}
    else
      case File.read(lock) do
        {:ok, content} -> {:ok, content}
        {:error, reason} -> {:error, {:unreadable, reason}}
      end
    end
  end

  defp target(target) when target in ["host", "pure_elixir"], do: {:ok, "pure_elixir"}
  defp target(target), do: {:error, {:unsupported_target, target}}

  defp toolchain(name) do
    images = Portal.Toolchains.images()

    case Enum.find(images, &(name == nil or &1.toolchain == name)) do
      %{toolchain: toolchain, image: image} -> {:ok, toolchain, image}
      nil -> {:error, {:unknown_toolchain, name}}
    end
  end

  @doc """
  Every package's set from a parsed lock (`Portal.Pins.Lock.parse/1`), as
  `{sets, refused}`, both in package order; `refused` holds
  `%{package, version, reason}`. Public for tests.
  """
  @spec derive(%{String.t() => map()}) :: {[set()], [map()]}
  def derive(entries) do
    entries
    |> Enum.sort_by(fn {app, _entry} -> app end)
    |> Enum.flat_map(fn {app, entry} -> candidate(app, entry, entries) end)
    |> Enum.split_with(&match?({:ok, _}, &1))
    |> then(fn {sets, refused} ->
      {Enum.map(sets, &elem(&1, 1)), Enum.map(refused, &elem(&1, 1))}
    end)
  end

  defp candidate(app, %{source: :hex, repo: "hexpm"} = entry, entries) do
    if Set.tooling?(app) or Set.tooling?(entry.hex) or
         Portal.Catalog.ToolingSkip.tooling?(entry.hex),
       do: [refused(entry.hex, entry.version, "tooling")],
       else: [set(app, entry, entries)]
  end

  defp candidate(app, entry, _entries), do: [refused(app, entry[:version], "non_hex")]

  defp refused(package, version, reason),
    do: {:refused, %{package: package, version: version, reason: reason}}

  defp set(app, entry, entries) do
    case walk([app], entries, MapSet.new([app])) do
      {:ok, members} ->
        members = MapSet.delete(members, app)
        deps = members |> Enum.sort() |> Enum.map(&pin(&1, entries[&1]))
        checksum = String.downcase(entry.checksum)

        pins = %{
          "hash" =>
            Set.hash(%{
              package: entry.hex,
              version: entry.version,
              package_checksum: checksum,
              deps: deps
            }),
          "package_checksum" => checksum,
          "deps" => deps
        }

        with_valid(entry, pins, native?([app | MapSet.to_list(members)], entries))

      {:refused, reason} ->
        refused(entry.hex, entry.version, reason)
    end
  end

  defp with_valid(entry, pins, native) do
    case Set.validate(entry.hex, entry.version, pins) do
      {:ok, pins} ->
        {:ok,
         %{app: entry.hex, package: entry.hex, version: entry.version, pins: pins, native: native}}

      {:error, {:invalid_pins, why}} ->
        refused(entry.hex, entry.version, "invalid: " <> inspect(why, limit: 5))
    end
  end

  defp pin(app, entry),
    do: %{
      "name" => app,
      "hex" => entry.hex,
      "version" => entry.version,
      "checksum" => String.downcase(entry.checksum)
    }

  defp walk([], _entries, seen), do: {:ok, seen}

  defp walk([app | rest], entries, seen) do
    Enum.reduce_while(entries[app].deps, {:ok, rest, seen}, fn dep, {:ok, queue, seen} ->
      case {edge(dep, entries[dep.app]), MapSet.member?(seen, dep.app)} do
        {:skip, _seen?} -> {:cont, {:ok, queue, seen}}
        {:follow, true} -> {:cont, {:ok, queue, seen}}
        {:follow, false} -> {:cont, {:ok, [dep.app | queue], MapSet.put(seen, dep.app)}}
        {{:refused, reason}, _seen?} -> {:halt, {:refused, reason}}
      end
    end)
    |> case do
      {:ok, queue, seen} -> walk(queue, entries, seen)
      refused -> refused
    end
  end

  defp edge(%{optional: true}, nil), do: :skip
  defp edge(dep, nil), do: {:refused, "member_missing: " <> dep.app}

  defp edge(%{optional: true, app: app}, _target) when app in @dev_only, do: :skip

  defp edge(dep, %{source: :hex, repo: "hexpm"} = target) do
    cond do
      Set.tooling?(dep.app) or Set.tooling?(target.hex) -> {:refused, "tooling: " <> dep.app}
      target.hex != dep.hex -> {:refused, "non_hex: " <> dep.app}
      not satisfies?(target.version, dep.requirement) -> {:refused, "unsatisfied: " <> dep.app}
      true -> :follow
    end
  end

  defp edge(dep, _target), do: {:refused, "non_hex: " <> dep.app}

  defp satisfies?(version, requirement) do
    case Version.parse_requirement(requirement) do
      {:ok, requirement} -> Version.match?(version, requirement)
      :error -> false
    end
  rescue
    _ -> false
  end

  defp native?(apps, entries) do
    markers = Portal.NativeClosure.markers()

    Enum.any?(apps, fn app ->
      entry = entries[app]

      app in markers or entry.hex in markers or String.starts_with?(entry.hex, "nerves")
    end)
  end

  defp decide(sets, refused, ctx, opts) do
    dry_run = Keyword.get(opts, :dry_run, true)
    hex = Keyword.get(opts, :hex, Portal.HexDeps)
    queue_for = Portal.Toolchains.MemoryRouting.router(Enum.map(sets, & &1.package))

    {queue, skipped} =
      Enum.reduce(sets, {[], []}, fn set, {queue, skipped} ->
        case verdict(set, ctx, hex, length(queue) < ctx.cap) do
          {:queue, path, need} -> {[{set, path, need} | queue], skipped}
          reason -> {queue, [skip(set, reason) | skipped]}
        end
      end)

    queue = Enum.reverse(queue)
    {queued, conflicts} = if dry_run, do: {queue, []}, else: insert(queue, queue_for)
    skipped = Enum.reverse(skipped) ++ conflicts ++ refused

    %{
      dry_run: dry_run,
      target: ctx.pure.target,
      toolchain: ctx.pure.toolchain,
      system: system_summary(ctx.firmware),
      queue: Enum.map(queued, &summary(&1, ctx.deterministic)),
      skipped: skipped,
      counts:
        skipped
        |> Enum.frequencies_by(&(&1.reason |> String.split(":") |> hd()))
        |> Map.put("queue", length(queued))
    }
    |> put_deterministic(queued, ctx.deterministic)
  end

  defp put_deterministic(report, _queued, nil), do: report

  defp put_deterministic(report, queued, held?) do
    report
    |> Map.put(:deterministic, held?)
    |> put_in([:counts, "no_sibling"], Enum.count(queued, &match?({_, _, :no_sibling}, &1)))
  end

  defp system_summary({:ok, _path, {name, version}}),
    do: %{name: name, version: version, refused: nil}

  defp system_summary({:refused, reason, system}) do
    {name, version} = system || {nil, nil}
    %{name: name, version: version, refused: reason}
  end

  defp verdict(%{native: true} = set, %{firmware: {:ok, path, _system}} = ctx, hex, room?),
    do: path_verdict(set, path, ctx.deterministic == true, hex, room?)

  defp verdict(%{native: true}, %{firmware: {:refused, reason, _system}}, _hex, _room?),
    do: reason

  defp verdict(set, ctx, hex, room?),
    do: path_verdict(set, ctx.pure, ctx.deterministic == true, hex, room?)

  defp path_verdict(set, path, siblings?, hex, room?) do
    case need(set, path, siblings?) do
      {:skip, reason} -> reason
      need -> queue_verdict(set, path, need, hex, room?)
    end
  end

  defp queue_verdict(set, path, need, hex, room?) do
    cond do
      queued?(set, path) -> "queued_dup"
      not room? -> "cap"
      true -> with(:queue <- registry(set, hex), do: {:queue, path, need})
    end
  end

  defp need(set, path, false) do
    cond do
      match?(%{verdict?: true}, pinned_row(set, path)) -> {:skip, "judged"}
      served?(set, path) -> {:skip, "served"}
      true -> :unserved
    end
  end

  defp need(set, path, true) do
    case pinned_row(set, path) do
      %{verdict?: true, bare?: true} -> sibling(set, path, "judged", false)
      %{verdict?: true} -> {:skip, "judged"}
      row -> if served?(set, path), do: served_sibling(set, path, row), else: :unserved
    end
  end

  # An `error` row that records a sibling attempt is that backfill's own row.
  defp served_sibling(set, path, row),
    do: sibling(set, path, "served", match?(%{attempted?: true}, row))

  defp sibling(set, path, served_as, attempted?) do
    cond do
      sibling_listed?(set, path) -> {:skip, served_as}
      attempted? -> {:skip, "judged"}
      sibling_revoked?(set) -> {:skip, "sibling_revoked"}
      true -> :no_sibling
    end
  end

  defp skip(set, reason), do: %{package: set.package, version: set.version, reason: reason}

  defp summary({set, path, need}, deterministic) do
    entry = %{
      package: set.package,
      version: set.version,
      target: path.target,
      system_version: path.system_version,
      pin_hash: set.pins["hash"],
      deps: length(set.pins["deps"])
    }

    if deterministic == nil, do: entry, else: Map.put(entry, :no_sibling, need == :no_sibling)
  end

  defp args(set, path) do
    %{
      "package" => set.package,
      "version" => set.version,
      "toolchain" => path.toolchain,
      "builder_version" => Portal.Toolchains.builder_version(),
      "target" => path.target,
      "pin_hash" => set.pins["hash"],
      "pins" => set.pins
    }
    |> put_path(path)
  end

  # The firmware build host uses its own worker image.
  defp put_path(args, %{path: :toolchain, image: image}), do: Map.put(args, "image", image)

  defp put_path(args, %{path: :firmware, system_version: version}),
    do: Map.put(args, "system_version", version)

  defp insert(queue, queue_for) do
    Enum.reduce(queue, {[], []}, fn {set, path, need} = item, {queued, conflicts} ->
      set
      |> args(path)
      |> put_backfill(need)
      |> Portal.Workers.PinnedBuild.new(priority: @priority, queue: queue(path, set, queue_for))
      |> insert_job(need)
      |> case do
        {:ok, %Oban.Job{conflict?: true}} -> {queued, [skip(set, "queued_dup") | conflicts]}
        {:ok, _job} -> {[item | queued], conflicts}
        {:error, error} -> {queued, [skip(set, "insert_failed: " <> inspect(error)) | conflicts]}
      end
    end)
    |> then(fn {queued, conflicts} -> {Enum.reverse(queued), Enum.reverse(conflicts)} end)
  end

  defp put_backfill(args, :no_sibling), do: Map.put(args, "sibling_backfill", true)
  defp put_backfill(args, _need), do: args

  # Job and attempt in one transaction, so the attempt holds whether the rebuild
  # ever ingests or not. A conflict marks nothing: the queued job is not this one.
  defp insert_job(changeset, :no_sibling) do
    Portal.Repo.transaction(fn ->
      case Oban.insert(changeset) do
        {:ok, %Oban.Job{conflict?: true} = job} -> job
        {:ok, job} -> mark_attempted(job)
        {:error, error} -> Portal.Repo.rollback(error)
      end
    end)
  end

  defp insert_job(changeset, _need), do: Oban.insert(changeset)

  # Under the key's lock, as every pinned row write. No row: the rebuild writes the attempt.
  defp mark_attempted(%Oban.Job{args: args} = job) do
    identity = Portal.Workers.PinnedBuild.identity(args)
    :ok = Portal.Catalog.Ingestion.lock_pinned_identity(identity)

    with %{id: package_id} <- package(args["package"]),
         {:error, error} <- Portal.Catalog.Ingestion.backfill_attempted(package_id, identity) do
      Portal.Repo.rollback(error)
    else
      _marked -> job
    end
  end

  defp package(name) do
    Portal.Catalog.Package
    |> Ash.Query.filter(name == ^name)
    |> Ash.Query.select([:id])
    |> Ash.read_one!(domain: Portal.Catalog)
  end

  defp queue(%{path: :firmware}, _set, _queue_for), do: :builds
  defp queue(%{path: :toolchain}, set, queue_for), do: queue_for.(set.package)

  # An older builder version's verdict is frozen by the bump and still counts; an
  # `error` is never a verdict. Read: current verdict, else older, else current error.
  @pinned_row_sql """
  SELECT pb.status <> 'error',
         pb.builder_version = $6
           AND pb.status = 'pass' AND pb.revoked_at IS NULL AND pb.unpublished_at IS NULL
           AND NOT pb.sibling_attempted
           AND NOT EXISTS (SELECT 1 FROM catalog_deterministic_builds d
                           WHERE d.pinned_build_id = pb.id),
         pb.builder_version = $6 AND pb.sibling_attempted
  FROM catalog_pinned_builds pb
  JOIN catalog_packages p ON p.id = pb.package_id
  WHERE p.name = $1 AND pb.version = $2 AND pb.pin_hash = $3 AND pb.target = $4
    AND pb.system_version = $7 AND pb.toolchain = $5
    AND (pb.builder_version = $6 OR (pb.builder_version < $6 AND pb.status <> 'error'))
    AND pb.config_variant = 'default'
  ORDER BY pb.status <> 'error' DESC, pb.builder_version DESC
  LIMIT 1
  """

  @served_sql """
  SELECT 1 FROM catalog_toolchain_builds t
  JOIN catalog_packages p ON p.id = t.package_id
  WHERE p.name = $1 AND t.version = $2 AND t.toolchain = $3
    AND t.status = 'pass' AND t.revoked_at IS NULL AND t.config_variant = 'default'
    AND t.variant IN #{Portal.Catalog.ToolchainBuild.variants_sql()}
    AND (t.deps_lock = $4::jsonb
         OR EXISTS (SELECT 1 FROM unnest(t.earlier_builds) AS e WHERE e->'deps_lock' = $4::jsonb))
  LIMIT 1
  """

  # Served only if built here or by an enrolled, publishing builder, as the manifest does.
  @served_target_sql """
  SELECT 1 FROM catalog_system_results s
  JOIN catalog_runs r ON r.id = s.run_id
  JOIN catalog_packages p ON p.id = r.package_id
  LEFT JOIN catalog_runs b ON b.id = s.carried_from_run_id
  CROSS JOIN LATERAL (
    SELECT CASE WHEN s.carried_from_run_id IS NULL THEN r.toolchain ELSE b.toolchain END AS tc,
           CASE WHEN s.carried_from_run_id IS NULL THEN r.builder_id ELSE b.builder_id END AS bid,
           coalesce(s.deps_lock,
                    CASE WHEN s.carried_from_run_id IS NULL THEN r.deps_lock ELSE b.deps_lock END)
             AS lock
  ) x
  WHERE p.name = $1 AND r.version_tested = $2 AND s.system_pkg = $3 AND s.system_version = $4
    AND s.status = 'pass' AND s.unpublished_at IS NULL AND r.revoked_at IS NULL
    AND (s.carried_from_run_id IS NULL OR b.revoked_at IS NULL)
    AND (x.bid IS NULL
         OR EXISTS (SELECT 1 FROM builders bb
                    WHERE bb.id = x.bid AND bb.publishing AND bb.status = 'enrolled'))
    AND split_part(x.tc->>'elixir', '.', 1) || '.' || split_part(x.tc->>'elixir', '.', 2) ||
          '/' || split_part(x.tc->>'erlang', '.', 1) = $6
    AND (x.lock = $5::jsonb
         OR EXISTS (SELECT 1 FROM unnest(coalesce(s.published_variants, '{}')) AS v
                    WHERE v->'deps_lock' = $5::jsonb))
  LIMIT 1
  """

  @sibling_revoked_sql """
  SELECT 1 FROM catalog_deterministic_builds d
  JOIN catalog_packages p ON p.id = d.package_id
  LEFT JOIN catalog_toolchain_builds t ON t.id = d.toolchain_build_id
  LEFT JOIN catalog_pinned_builds pb ON pb.id = d.pinned_build_id
  LEFT JOIN catalog_system_results s ON s.id = d.system_result_id
  LEFT JOIN catalog_runs r ON r.id = s.run_id
  WHERE p.name = $1 AND d.version = $2 AND d.revoked_at IS NOT NULL
    AND coalesce(t.deps_lock, pb.deps_lock, s.deps_lock, r.deps_lock) = $3::jsonb
  LIMIT 1
  """

  @queued_sql """
  SELECT 1 FROM oban_jobs
  WHERE worker = 'Portal.Workers.PinnedBuild' AND state::text = ANY($1::text[]) AND args @> $2::jsonb
  LIMIT 1
  """

  defp pinned_row(set, path) do
    params = [
      set.package,
      set.version,
      set.pins["hash"],
      path.target,
      path.toolchain,
      Portal.Toolchains.builder_version(),
      path.system_version
    ]

    case Portal.Repo.query!(@pinned_row_sql, params).rows do
      [] ->
        nil

      [[verdict?, bare?, attempted?]] ->
        %{verdict?: verdict?, bare?: bare?, attempted?: attempted?}
    end
  end

  defp served?(set, path) do
    lock = Set.to_lock(set.pins["deps"])

    Portal.Repo.query!(@served_sql, [set.package, set.version, path.toolchain, lock]).rows != [] or
      served_target?(set, path, lock)
  end

  defp served_target?(_set, %{path: :toolchain}, _lock), do: false

  defp served_target?(set, path, lock) do
    params = [set.package, set.version, path.target, path.system_version, lock, path.toolchain]
    Portal.Repo.query!(@served_target_sql, params).rows != []
  end

  # The manifest's own selection, so whatever keeps a sibling out of it keeps it out here.
  defp sibling_listed?(set, path) do
    lock = Set.to_lock(set.pins["deps"])

    case Portal.Catalog.precompiled_manifest(set.package) do
      %{"versions" => %{} = versions} ->
        (get_in(versions, [set.version, "builds"]) || [])
        |> Enum.filter(&(ManifestEntry.kind(&1) == :regular and ManifestEntry.sibling?(&1)))
        |> Enum.any?(&sibling_of?(&1, path, lock))

      _ ->
        false
    end
  end

  defp sibling_of?(%{"target" => target, "build" => %{} = build}, path, lock) do
    build["deps"] == lock and build["config_variant"] in [nil, "default"] and
      Portal.Toolchains.from_versions(build["elixir"], build["otp"]) == path.toolchain and
      at_target?(target, build, path)
  end

  defp sibling_of?(_entry, _path, _lock), do: false

  defp at_target?("pure_elixir", _build, _path), do: true

  defp at_target?(target, build, %{path: :firmware, target: target} = path),
    do: build["system_version"] == path.system_version

  defp at_target?(_target, _build, _path), do: false

  # A revoked sibling stays withdrawn: never rebuilt for its closure, on any path.
  defp sibling_revoked?(set) do
    params = [set.package, set.version, Set.to_lock(set.pins["deps"])]
    Portal.Repo.query!(@sibling_revoked_sql, params).rows != []
  end

  defp queued?(set, path) do
    keys = ["package", "version", "pin_hash", "target", "toolchain", "builder_version"]
    keys = if path.path == :firmware, do: ["system_version" | keys], else: keys
    key = set |> args(path) |> Map.take(keys)

    Portal.Repo.query!(@queued_sql, [@incomplete, key]).rows != []
  end

  @doc """
  The feed's registry check of a stored pinned set (`pins`, as a
  `Portal.Catalog.PinnedBuild` row holds it) of `package` `version`:
  `:queue` when the package's and every pin's outer checksum are the
  registry's and none is retired as `security` or `invalid`, else the
  reason. `hex` is a module with `releases/2`.
  """
  @spec registry_check(String.t(), String.t(), map(), module()) :: :queue | String.t()
  def registry_check(package, version, pins, hex),
    do: registry(%{package: package, version: version, pins: pins}, hex)

  defp registry(set, hex) do
    members =
      [{set.package, set.version, set.pins["package_checksum"]}] ++
        Enum.map(set.pins["deps"], &{&1["hex"], &1["version"], &1["checksum"]})

    Enum.find_value(members, :queue, fn {name, version, checksum} ->
      case hex.releases(name, []) do
        {:ok, releases} -> release(Enum.find(releases, &(&1.version == version)), name, checksum)
        {:error, :hex_registry_unavailable} -> "registry_unavailable: " <> name
        {:error, _reason} -> "unknown_release: " <> name
      end
    end)
  end

  defp release(nil, name, _checksum), do: "unknown_release: " <> name

  defp release(%{outer_checksum: checksum} = release, name, checksum) do
    if Map.get(release, :retired_reason) in ["security", "invalid"],
      do: "retired: " <> name,
      else: nil
  end

  defp release(_release, name, _checksum), do: "checksum: " <> name
end
