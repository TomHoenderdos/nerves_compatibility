defmodule Portal.Precompiled.ManifestRef do
  @moduledoc """
  A manifest sha some signed batch named, with the `format` of the document
  it names (`Portal.Precompiled.Manifests.format/0`). The by-sha manifest
  route serves a stored blob only when it is here under the current format:
  the artifact store holds file blobs too, which only the files route serves,
  behind its publication gate, and rows of another format name documents of a
  shape the portal does not write now (the format is config). Both streams
  write here; a row names no stream. Written by
  `Portal.Precompiled.ManifestRefs.record/2` in the transaction that inserts
  the batch (of either stream) naming it. Rows are never deleted; the only column
  a later batch updates is `last_named_at`, at most once per six hours. The blob
  is kept while a batch named it in the last 8 days, or the newest batch of a
  stream names it; after that `Portal.ArtifactStore.Gc` may remove it.
  """
  use Ash.Resource, domain: Portal.Precompiled, data_layer: AshPostgres.DataLayer

  postgres do
    table("precompiled_manifest_refs")
    repo(Portal.Repo)
    migration_defaults(last_named_at: ~S|fragment("(now() AT TIME ZONE 'utc')")|)
  end

  actions do
    defaults([:read])
  end

  attributes do
    attribute(:sha256, :string, primary_key?: true, allow_nil?: false, public?: true)
    attribute(:format, :integer, primary_key?: true, allow_nil?: false, public?: true)
    attribute(:first_sequence, :integer, allow_nil?: false, public?: true)
    create_timestamp(:inserted_at)

    attribute(:last_named_at, :utc_datetime_usec, allow_nil?: false, public?: true)
  end
end
