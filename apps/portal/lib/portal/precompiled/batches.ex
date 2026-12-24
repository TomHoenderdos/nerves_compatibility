defmodule Portal.Precompiled.Batches do
  @moduledoc """
  Builds and signs batch indexes. A batch names every package that has
  precompiled files and the SHA-256 of its manifest bytes; the client uses a
  manifest only if the newest valid batch names its hash.

  ## Unchanged packages are not rendered again

  Rendering a package reads its runs, results, memberships and toolchain
  builds and checks each of its blobs on disk. Done for every package in every
  batch, that took ~15 minutes on production (3,935 packages, ~240 ms each)
  against a 15-minute schedule, so every other cron slot found the previous
  job still running and was skipped.

  A batch now remembers, per package, the fingerprint of its rows
  (`Portal.Catalog.precompiled_fingerprints/0`, read before and after the
  renders, and remembered only when the two agree), the manifest shas it stored,
  and the package's blobs this host lacked. The next batch reuses those shas
  when the fingerprint is equal, none of those blobs has arrived since, and
  each stored manifest still hashes to its name; anything else renders the
  package again. Equal inputs give equal bytes, so a reused sha names exactly
  what a render would store now. The memo lives in this node's memory only, so
  the first batch after a restart renders everything, as every batch used to.
  A deploy is such a restart: blue/green starts the new release on the other
  colour with an empty memo.

  The fingerprint covers every database input of a manifest, the stream's
  manifest format (`Portal.Precompiled.Stream.format/1`, so a switch renders every
  package again at the next batch, even without a restart), the four
  settings that decide one included (`host_native_enabled`,
  `deterministic_builds_enabled`, `foreign_priv_enabled` and
  `relocated_enabled`, through a count of their changes, so one turned on
  and off again within a batch still reads as a change). A
  manifest's other inputs are application config: the withheld list
  (`Portal.Precompiled.Withheld`, in the fingerprint by value), the artifact
  store's path and the code itself. They change only with a restart, which
  empties the memo. An operator who changes the withheld list on a running
  node (`Application.put_env/3` over rpc) and back within one batch could
  leave a manifest rendered under the other list remembered, so change it
  through the release's config and restart instead.

  ## Two streams

  The official stream and the beta stream (`Portal.Precompiled.Stream`) are
  built the same way, each into its own table, with its own memo and its own
  manifest format. The beta payload carries no `content`.

  ## Renders run in lanes

  A full render rendered 14,350 packages on production in 1,000 to 2,300
  seconds, one at a time, and every deploy needs one. A render is mostly CPU
  in this node, so the packages to render go through `Portal.Precompiled.Lanes`,
  four at once by default (`config :portal, Portal.Precompiled.Batches,
  lanes:`, `NCC_PRECOMPILED_BATCH_LANES`). A render's memory grows with its
  manifest (the largest, near 50 MB of manifest, peaked near 0.9 GB), so a
  package whose manifest the newest batch named at 1 MB or more
  (`heavy_bytes:`) is heavy, weighing those bytes, and heavy packages render
  at once only while they weigh 24 MB or less together
  (`heavy_budget_bytes:`); a heavier one, or one the newest batch did not
  name under the current manifest format (`ManifestRefs.current/1`), renders
  as the only heavy one. A lane also starts beside running ones only while
  the service uses less than 70% of its cgroup's `memory.high`
  (`memory_high_fraction:`, `Portal.CgroupMemory`), so the batch holds back
  before the kernel throttles the whole node. The lanes share the node's
  database pool, holding a connection only while a query runs, so they open
  no connection to Postgres. Results do not depend on the lanes: each package's
  manifest is its own render, and the batch maps them by name.

  Content origins (`Portal.Precompiled.Content`) are read for every batch and
  go into the payload only; no manifest depends on them, so they are not part
  of the fingerprint and a change takes effect at the next batch without
  invalidating the memo. The systems table (`Portal.Precompiled.SystemAbi`)
  is the same: rendered for every batch, named in the payload as `systems`,
  and stored in the transaction that inserts the batch. So is the release
  index (S10 round 5, `Portal.Catalog.ReleaseIndex.render_docs/0`): named
  as `release_index`, its read set in 256 shards and one definer set per
  probed module, each a document served by its sha.

  Every payload also carries `otp_compiler_floors`
  (`Portal.Precompiled.OtpFloors`): per OTP major, the lowest OTP whose
  compiler a build may come from. A client that does not know the key
  ignores it (the 1.0 client reads only the keys it knows).
  """
  require Ash.Query
  require Logger
  alias Portal.{ArtifactStore, Catalog, CgroupMemory}

  alias Portal.Precompiled.{
    Batch,
    BatchShape,
    Beta,
    BetaBatch,
    Content,
    Lanes,
    ManifestRefs,
    Manifests,
    OtpFloors,
    Roots,
    Signer,
    Stream,
    SystemAbi
  }

  # Each stream's memo (`Stream.memo/1`) holds
  # `{name, fingerprint, sha | nil, absent_shas}` per package.

  # Packages rendered at once; the manifest bytes (as the newest batch named
  # them) from which a package renders as heavy; and the most
  # manifest bytes of heavy packages rendered at once, unless one alone weighs
  # more. See the moduledoc.
  @lanes 4
  @heavy_bytes 1_048_576
  @heavy_budget 24 * 1_048_576
  @memory_high_fraction 0.7

  # A batch is signed every 15 minutes; clients refuse one older than 24 hours
  # anyway (freshness bound), so a longer lifetime only widens the window in
  # which an old, validly signed batch can be replayed.
  @ttl_hours 24

  @doc """
  Renders, signs (`Portal.Precompiled.Signer.sign_batch/3`) and stores the
  next batch of `stream`. A node the signer would refuse (`Signer.ready?/1`)
  says so before any render. Nothing is stored unless the signer accepts and
  checks the signed batch; the last good batch keeps serving meanwhile. The
  beta stream signs nothing while it is off (`Portal.Precompiled.Beta`).
  """
  @spec build_and_sign(Stream.t()) ::
          {:ok, Batch.t() | BetaBatch.t()}
          | {:error,
             :no_signer
             | :no_served_root
             | :kms_unavailable
             | :beta_off
             | {:refused, String.t()}
             | term()}
  def build_and_sign(stream \\ :official) do
    with :ok <- on(stream),
         :ok <- served_root(stream),
         :ok <- Signer.ready?(stream) do
      do_build(stream)
    end
  end

  defp on(:official), do: :ok
  defp on(:beta), do: if(Beta.enabled?(), do: :ok, else: {:error, :beta_off})

  defp served_root(stream) do
    case Roots.latest(stream) do
      {:ok, _version, _bytes, _root} ->
        :ok

      {:error, why} ->
        Logger.error("Precompiled #{label(stream)}batch not signed: no served root (#{why})")
        {:error, :no_served_root}
    end
  end

  defp label(:official), do: ""
  defp label(:beta), do: "beta "

  @doc """
  Creates the ETS tables, one per stream, that remember each package's
  manifest between batches (see the moduledoc). Called once from
  `Portal.Application.start/2`, whose process owns them for the life of the
  application.
  """
  @spec create_memo_table() :: :ok
  def create_memo_table do
    for stream <- [:official, :beta],
        do: _ = :ets.new(Stream.memo(stream), [:named_table, :public, :set])

    :ok
  end

  defp do_build(stream) do
    started = System.monotonic_time(:millisecond)
    lanes = lanes()

    # Read before any manifest and again after the last one: a package is
    # remembered only when both reads agree, so no write that landed while it
    # was rendered, even one undone again by the second read, can leave a
    # memo entry vouching for bytes its fingerprint does not describe. The
    # package list is read beside the first read, also before any manifest.
    names_task = Task.async(&Catalog.packages_with_precompiled_files/0)
    fingerprints = fingerprints(stream)
    names = names_task |> Task.await(:infinity) |> batchable()

    {reused, stale} =
      names
      |> Enum.map(&{&1, fingerprint(fingerprints, &1)})
      |> split_remembered(lanes, stream)

    rendered = render_packages(stale, lanes, stream)

    manifests = Enum.reduce(reused ++ rendered, %{}, &put_package/2)

    # Nothing rendered, nothing to remember: skip the second full read.
    if rendered != [], do: remember(rendered, fingerprints(stream), stream)
    forget_all_but(names, stream)

    # Rendered once per batch; no manifest depends on it, so a new system
    # release changes this sha and the batch's, and no manifest's.
    systems = systems_table()

    # S10 round 5: the release index's read set and probed modules' definer
    # sets, rendered for every batch from one read of the index, so a
    # client decides each declared probe item against the batch it trusts.
    release_index = Portal.Catalog.ReleaseIndex.render_docs()

    issued = DateTime.utc_now()
    expires = DateTime.add(issued, @ttl_hours, :hour)
    # No locking: this runs from one Oban cron job with a uniqueness
    # constraint, so concurrent calls do not occur in production,
    # and `unique_sequence` turns any race into an error, not duplicate data.
    # `Portal.Workers.BatchRetention` never deletes the newest row, so the
    # sequence read here never goes back while old batches are deleted.
    previous = latest(stream)
    sequence = if previous, do: previous.sequence + 1, else: 1

    payload =
      %{
        "version" => 1,
        "sequence" => sequence,
        "issued" => DateTime.to_iso8601(issued),
        "expires" => DateTime.to_iso8601(expires),
        "manifests" => manifests,
        "otp_compiler_floors" => OtpFloors.floors()
      }
      |> put_content(stream)
      |> put_systems(systems)
      |> put_release_index(release_index)
      |> JSON.encode!()

    # One transaction: once a client can see the batch, every sha it names is
    # servable by sha, and a batch whose insert fails leaves no refs behind.
    result =
      with {:ok, signed} <- Signer.sign_batch(payload, previous, stream: stream) do
        changeset =
          Ash.Changeset.for_create(Stream.resource(stream), :create, %{
            sequence: sequence,
            issued_at: issued,
            expires_at: expires,
            payload: payload,
            signatures: signed.envelope["signatures"],
            signed_digest: signed.digest,
            signer_refs: signed.signer_refs,
            manifest_count: map_size(manifests)
          })

        Portal.Repo.transaction(fn ->
          store(
            signed,
            sequence,
            manifests,
            Stream.format(stream),
            systems,
            release_index,
            changeset
          )
        end)
      end

    with {:ok, _batch} <- result do
      Logger.info(
        "Precompiled #{label(stream)}batch #{sequence}: rendered #{length(stale)} of #{length(names)} " <>
          "packages in #{lanes} lanes, #{System.monotonic_time(:millisecond) - started} ms"
      )
    end

    result
  end

  # Hex allows names the client refuses (`addressBook`); naming one would fail
  # `BatchShape` and stop every batch, so such packages are never in one.
  defp batchable(names) do
    {kept, skipped} = Enum.split_with(names, &BatchShape.package_name?/1)

    if skipped != [] do
      shown = skipped |> Enum.sort() |> Enum.take(10) |> Enum.join(", ")
      more = if length(skipped) > 10, do: ", ...", else: ""

      Logger.warning(
        "#{length(skipped)} packages left out of the batch: names not lowercase Hex names " <>
          "(#{shown}#{more})"
      )
    end

    kept
  end

  # Inside the batch's transaction: rolls it back on the first failure.
  # The signer's confirm comes first: it takes the signing key list's lock.
  defp store(signed, sequence, manifests, format, systems, release_index, changeset) do
    with :ok <- Signer.confirm(signed),
         :ok <- ManifestRefs.record(sequence, manifests, format),
         :ok <- store_systems(systems),
         :ok <- store_release_index(release_index),
         {:ok, batch} <- Ash.create(changeset, domain: Portal.Precompiled) do
      batch
    else
      {:error, error} -> Portal.Repo.rollback(error)
    end
  end

  # Each `{name, fingerprint}` as `{name, sha}` when the memo vouches for its
  # manifest, else as it is, to be rendered. Each remembered
  # manifest is read back and hashed, so the checks run in `lanes` processes,
  # each handed one share of the packages: a process gets a copy of what its
  # function closes over, made one after another by the process that starts
  # it, so no function here closes over the fingerprint map (~2 MB on
  # production), and no process is started per package.
  defp split_remembered([], _lanes, _stream), do: {[], []}

  defp split_remembered(items, lanes, stream) do
    memo = Stream.memo(stream)

    items
    |> Enum.chunk_every(ceil(length(items) / lanes))
    |> Task.async_stream(&check_remembered(&1, memo), ordered: false, timeout: :infinity)
    |> Enum.reduce({[], []}, fn {:ok, {reused, stale}}, {all_reused, all_stale} ->
      {reused ++ all_reused, stale ++ all_stale}
    end)
  end

  defp check_remembered(items, memo) do
    Enum.reduce(items, {[], []}, fn {name, fingerprint} = item, {reused, stale} ->
      case remembered(name, fingerprint, memo) do
        {:ok, sha} -> {[{name, sha} | reused], stale}
        :render -> {reused, [item | stale]}
      end
    end)
  end

  defp remembered(_name, nil, _memo), do: :render

  defp remembered(name, fingerprint, memo) do
    with [{^name, ^fingerprint, sha, absent}] <- :ets.lookup(memo, name),
         false <- Enum.any?(absent, &ArtifactStore.present?/1),
         true <- sha == nil or reusable?(sha) do
      {:ok, sha}
    else
      _ -> :render
    end
  end

  # Refreshed like a stored manifest, so the GC keeps it until this batch names it.
  defp reusable?(sha), do: Manifests.intact?(sha) and ArtifactStore.reuse?(sha)

  # Renders and stores each package in `Portal.Precompiled.Lanes`, by the
  # size the newest batch named its manifest at: a render's memory grows
  # with its manifest, so the heavy ones running at once are bounded by the
  # sum of those sizes.
  # Each item is `{name, fingerprint}`, so a lane is handed its own package's
  # fingerprint only (see `split_remembered/3`).
  defp render_packages([], _lanes, _stream), do: []

  defp render_packages(items, lanes, stream) do
    sizes = items |> Enum.map(&elem(&1, 0)) |> last_sizes(stream)
    {heavy, light} = Lanes.split(items, &Map.get(sizes, elem(&1, 0)), heavy_bytes())

    fraction = memory_high_fraction()

    heavy
    |> Lanes.map(light, &render_package(&1, stream), lanes, heavy_budget(),
      admit: fn -> CgroupMemory.room?(fraction) end
    )
    |> Enum.map(&elem(&1, 1))
  end

  # One package's manifest from one catalog load. A manifest that fails to
  # store is worth a warning (`store/2`); a failed store is not remembered,
  # so the next batch renders and stores the package again.
  defp render_package({name, fingerprint}, stream) do
    %{manifest: manifest, absent: absent} =
      Manifests.render_with_absent(name, Stream.format(stream))

    %{name: name, fingerprint: fingerprint, sha: store(name, manifest), absent: absent}
  end

  # A package with stored files can still have no manifest, which is expected,
  # not news: every build it has lacks what a client matches on (a run from
  # before its package checksum or compile_env was recorded), or it is kino
  # (`Portal.Precompiled.ForeignPriv.target?/1`) while the
  # `foreign_priv_enabled` setting is off (phase 0b). The batch leaves it out.
  defp put_package({_name, nil}, acc), do: acc
  defp put_package({name, sha}, acc), do: Map.put(acc, name, sha)
  defp put_package(%{sha: sha}, acc) when sha in [nil, :error], do: acc
  defp put_package(%{name: name, sha: sha}, acc), do: Map.put(acc, name, sha)

  defp store(_name, :none), do: nil

  defp store(name, {:ok, bytes}) do
    case Manifests.store(bytes) do
      {:ok, sha} ->
        sha

      reason ->
        Logger.warning("Dropping #{name} from precompiled batch: #{inspect(reason)}")
        :error
    end
  end

  # The bytes of each of `names`' manifests in the newest batch. A package
  # that batch did not name, or whose manifest is not in the store, has no
  # size, and so renders as heavy.
  #
  # Only a sha some batch named under the current format weighs
  # (`ManifestRefs.current/1`): the newest batch can be one an older release
  # signed, whose `manifests` named documents of a retired shape, far smaller
  # than what the render builds now. Weighed by those, the biggest renders
  # would start together; unknown, each renders as the only heavy one.
  defp last_sizes(names, stream) do
    case latest(stream) do
      nil -> %{}
      %{payload: payload} -> sizes_named(JSON.decode!(payload), names, Stream.format(stream))
    end
  end

  defp sizes_named(doc, names, format) do
    manifests = doc["manifests"] || %{}
    named = for name <- names, sha = manifests[name], is_binary(sha), do: {name, sha}
    current = named |> Enum.map(&elem(&1, 1)) |> ManifestRefs.current(format)

    for {name, sha} <- named,
        MapSet.member?(current, sha),
        into: %{},
        do: {name, blob_size(sha)}
  end

  defp blob_size(sha) do
    with true <- ArtifactStore.valid_sha256?(sha),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(ArtifactStore.blob_path(sha)) do
      size
    else
      _ -> nil
    end
  end

  # How many packages render at once, `config :portal, Portal.Precompiled.Batches,
  # lanes:` (`NCC_PRECOMPILED_BATCH_LANES`), from how many manifest bytes a
  # package renders as heavy (`heavy_bytes:`), and how many manifest bytes of
  # heavy packages render at once (`heavy_budget_bytes:`). Anything but a
  # positive integer, or a string of one, keeps the default.
  defp lanes, do: positive(:lanes, @lanes)
  defp heavy_bytes, do: positive(:heavy_bytes, @heavy_bytes)
  defp heavy_budget, do: positive(:heavy_budget_bytes, @heavy_budget)

  # The share of this service's `memory.high` below which another lane may
  # start (`memory_high_fraction:`, `NCC_PRECOMPILED_BATCH_MEMORY_FRACTION`).
  # Anything but a number in (0, 1], or a string of one, keeps the default.
  defp memory_high_fraction do
    case Application.get_env(:portal, __MODULE__, [])[:memory_high_fraction] do
      f when is_number(f) and f > 0 and f <= 1 ->
        f

      text when is_binary(text) ->
        case Float.parse(String.trim(text)) do
          {f, ""} when f > 0 and f <= 1 -> f
          _ -> @memory_high_fraction
        end

      _ ->
        @memory_high_fraction
    end
  end

  defp positive(key, default) do
    case Application.get_env(:portal, __MODULE__, [])[key] do
      n when is_integer(n) and n > 0 ->
        n

      text when is_binary(text) ->
        case Integer.parse(String.trim(text)) do
          {n, ""} when n > 0 -> n
          _ -> default
        end

      _ ->
        default
    end
  end

  # Additive: a client that does not know `content` ignores it, and without
  # origins the payload is byte-for-byte what it was before the field existed.
  defp put_content(doc, stream) do
    origins = if Stream.content?(stream), do: Content.origins(), else: []
    if origins == [], do: doc, else: Map.put(doc, "content", origins)
  end

  # The systems table (`Portal.Precompiled.SystemAbi`) as `{sha, body}`, or
  # nil while it has no rows. Additive like `content`: a client that does not
  # know `systems` ignores it, and without rows the payload is what it was.
  defp systems_table do
    case SystemAbi.table() do
      table when map_size(table) == 0 -> nil
      table -> SystemAbi.render(table)
    end
  end

  defp put_systems(doc, nil), do: doc
  defp put_systems(doc, {sha, _body}), do: Map.put(doc, "systems", sha)

  defp store_systems(nil), do: :ok
  defp store_systems({sha, body}), do: SystemAbi.store(sha, body)

  defp put_release_index(doc, nil), do: doc
  defp put_release_index(doc, {object, _docs}), do: Map.put(doc, "release_index", object)

  defp store_release_index(nil), do: :ok
  defp store_release_index({_object, docs}), do: Portal.Catalog.ReleaseIndex.store_docs(docs)

  # The package fingerprints (`Catalog.precompiled_fingerprints/0`) with the
  # stream's manifest format (`Stream.format/1`): a manifest is rendered in the
  # format of its batch, so a remembered one is reused only in that format,
  # and a switch renders every package again at the next batch.
  defp fingerprints(stream), do: {Stream.format(stream), Catalog.precompiled_fingerprints()}

  defp fingerprint({format, fingerprints}, name) do
    case Map.get(fingerprints, name) do
      nil -> nil
      fingerprint -> {format, fingerprint}
    end
  end

  # Packages whose fingerprint changed during the batch are left for the next
  # one to render again, and so is a package whose manifest failed to store.
  defp remember(rendered, fingerprints_after, stream) do
    memo = Stream.memo(stream)

    for %{name: name, fingerprint: fingerprint, sha: sha, absent: absent} <- rendered,
        fingerprint != nil,
        sha != :error,
        fingerprint(fingerprints_after, name) == fingerprint do
      true = :ets.insert(memo, {name, fingerprint, sha, absent})
    end

    :ok
  end

  # A package that has nothing to publish any more leaves the memo.
  defp forget_all_but(names, stream) do
    keep = MapSet.new(names)
    memo = Stream.memo(stream)

    memo
    |> :ets.select([{{:"$1", :_, :_, :_}, [], [:"$1"]}])
    |> Enum.reject(&MapSet.member?(keep, &1))
    |> Enum.each(&:ets.delete(memo, &1))
  end

  @spec latest(Stream.t()) :: Batch.t() | BetaBatch.t() | nil
  def latest(stream \\ :official) do
    stream
    |> Stream.resource()
    |> Ash.Query.sort(sequence: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(domain: Portal.Precompiled)
    |> List.first()
  end

  @spec get(integer(), Stream.t()) :: Batch.t() | BetaBatch.t() | nil
  def get(sequence, stream \\ :official) do
    stream
    |> Stream.resource()
    |> Ash.Query.filter(sequence == ^sequence)
    |> Ash.read_one!(domain: Portal.Precompiled)
  end

  @spec envelope(Batch.t() | BetaBatch.t()) :: binary()
  def envelope(%struct{payload: payload, signatures: signatures})
      when struct in [Batch, BetaBatch] do
    JSON.encode!(%{
      "payload" => Base.url_encode64(payload, padding: false),
      "signatures" => signatures
    })
  end

  @doc "The manifest sha of each package a batch names."
  @spec manifests(Batch.t() | BetaBatch.t()) :: %{String.t() => String.t()}
  def manifests(%struct{payload: payload}) when struct in [Batch, BetaBatch],
    do: JSON.decode!(payload)["manifests"]
end
