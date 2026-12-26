defmodule Portal.Precompiled.Batches do
  @moduledoc """
  Builds and signs batch indexes. A batch names every package that has
  precompiled files and the SHA-256 of its manifest bytes; the client uses a
  manifest only if the newest valid batch names its hash.

  ## Unchanged packages are not rendered again

  Rendering every package every batch took longer than the 15-minute schedule. So
  a batch remembers, per package, its row fingerprint
  (`Portal.Catalog.precompiled_fingerprints/0`, read before and after the renders
  and kept only when both agree), the manifest sha it stored, and the blobs it
  could not list (`Portal.ArtifactStore.present_set/1`). The next batch reuses the
  sha when the fingerprint is equal, none of those blobs has become present, and
  the stored manifest still hashes to its name. Equal inputs give equal bytes.
  The memo is in this node's memory only, so the first batch after a restart or
  deploy renders everything.

  The fingerprint covers every database input, the stream's manifest format
  (`Portal.Precompiled.Stream.format/1`), whether this node serves from the
  object store (`Portal.ArtifactStore.Remote.Config.serving?/0`, which decides
  whether a bucket-only blob is listed), while serving the count of cleared
  object store marks (`Portal.ArtifactStore.Remote.ledger_clears/0`: a clear can
  make a listed bucket-only blob unservable, and the memo re-checks only absent
  ones), a change count of the four settings
  that decide inclusion, and the withheld list by value. Other inputs (store path,
  code) change only with a restart. Change the withheld list through config and a
  restart, not `Application.put_env/3` over rpc: toggling it within a batch could
  leave a stale memo entry.

  ## Two streams

  The official stream and the beta stream (`Portal.Precompiled.Stream`) are
  built the same way, each into its own table, with its own memo and its own
  manifest format. The beta payload carries no `content`.

  ## Renders run in lanes

  Renders are CPU-bound, so they run through `Portal.Precompiled.Lanes`, four at
  once by default (`lanes:`, `NCC_PRECOMPILED_BATCH_LANES`). Memory grows with the
  manifest (near 0.9 GB for the largest), so a package the newest batch named at
  `heavy_bytes:` (1 MB) or more is heavy, and heavy packages render together only
  within `heavy_budget_bytes:` (24 MB). A package the newest batch did not name
  under the current manifest format (`ManifestRefs.current/1`) renders as the only
  heavy one. A lane starts beside running ones only while the service uses less
  than `memory_high_fraction:` (70%) of its cgroup's `memory.high`
  (`Portal.CgroupMemory`), so the batch holds back before the kernel throttles the
  node. Lanes share the node's database pool. Results do not depend on the lanes.

  ## Payload extras

  Content origins (`Portal.Precompiled.Content`), the systems table
  (`Portal.Precompiled.SystemAbi`, `systems`), the release index
  (`Portal.Catalog.ReleaseIndex.render_docs/0`, `release_index`) and
  `otp_compiler_floors` (`Portal.Precompiled.OtpFloors`) are rendered every batch.
  No manifest depends on them, so they are not in the fingerprint. Clients ignore
  keys they do not know.
  """
  require Ash.Query
  require Logger
  alias Portal.{ArtifactStore, Catalog, CgroupMemory}
  alias Portal.ArtifactStore.Remote
  alias Portal.ArtifactStore.Remote.Config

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

  # See "Renders run in lanes" in the moduledoc.
  @lanes 4
  @heavy_bytes 1_048_576
  @heavy_budget 24 * 1_048_576
  @memory_high_fraction 0.7

  # Clients refuse batches older than 24 hours anyway; a longer lifetime only
  # widens the replay window of an old, validly signed batch.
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

    # Fingerprints are read before and after rendering; a package is remembered only
    # when both agree, so no concurrent write leaves a memo entry for other bytes.
    names_task = Task.async(&Catalog.packages_with_precompiled_files/0)
    fingerprints = fingerprints(stream)
    names = names_task |> Task.await(:infinity) |> batchable()

    {reused, stale} =
      names
      |> Enum.map(&{&1, fingerprint(fingerprints, &1)})
      |> split_remembered(lanes, stream)

    rendered = render_packages(stale, lanes, stream)

    manifests = Enum.reduce(reused ++ rendered, %{}, &put_package/2)

    if rendered != [], do: remember(rendered, fingerprints(stream), stream)
    forget_all_but(names, stream)

    systems = systems_table()

    release_index = Portal.Catalog.ReleaseIndex.render_docs()

    issued = DateTime.utc_now()
    expires = DateTime.add(issued, @ttl_hours, :hour)
    # No lock: one unique cron job runs this, and `unique_sequence` turns a race
    # into an error. `BatchRetention` never deletes the newest row.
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

  # One process per lane, never per package, and none closes over the ~2 MB
  # fingerprint map: each process would copy it.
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
         true <- Enum.empty?(ArtifactStore.present_set(absent)),
         true <- sha == nil or reusable?(sha) do
      {:ok, sha}
    else
      _ -> :render
    end
  end

  # Refreshed like a stored manifest, so the GC keeps it until this batch names it.
  defp reusable?(sha), do: Manifests.intact?(sha) and ArtifactStore.reuse?(sha)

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

  defp render_package({name, fingerprint}, stream) do
    %{manifest: manifest, absent: absent} =
      Manifests.render_with_absent(name, Stream.format(stream))

    %{name: name, fingerprint: fingerprint, sha: store(name, manifest), absent: absent}
  end

  # A package with files but no manifest is expected (no build a client can match,
  # or a setting is off); the batch leaves it out.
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

  # Only shas named under the current format weigh (`ManifestRefs.current/1`): an
  # older format's far smaller manifests would let the biggest renders start together.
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
        do: {name, Manifests.decoded_size(sha)}
  end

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

  defp put_content(doc, stream) do
    origins = if Stream.content?(stream), do: Content.origins(), else: []
    if origins == [], do: doc, else: Map.put(doc, "content", origins)
  end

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

  # The stream's format and serving mode are part of the fingerprint, so a format switch, or
  # serving from the object store turning on or off, renders everything again. While
  # serving, so is the ledger's clear count: a cleared mark can unlist a listed file.
  defp fingerprints(stream) do
    serving = Config.serving?()
    clears = if serving, do: Remote.ledger_clears()
    {{Stream.format(stream), serving, clears}, Catalog.precompiled_fingerprints()}
  end

  defp fingerprint({format, fingerprints}, name) do
    case Map.get(fingerprints, name) do
      nil -> nil
      fingerprint -> {format, fingerprint}
    end
  end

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
