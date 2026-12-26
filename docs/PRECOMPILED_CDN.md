# Serving precompiled files through a CDN

The precompiled API (`PRECOMPILED_API.md`) can be fronted by any pull CDN.
The CDN carries the content-addressed bytes (files and manifests by
SHA256); the portal keeps signing and serving the small trust documents.
Clients learn about the CDN only from the signed batch, and check every
byte they get from it against hashes the portal signed, so a CDN that
misbehaves causes a fallback to the portal, never a wrong install. The one
exception is a file whose local copy the portal evicted (object store level
`evict`, section 7): the portal answers it with a redirect back to the content
origin, so the CDN and the object store are then its only source.

The CDN never needs the signing key, a portal credential, or any other
secret: everything it serves is either public, content-addressed bytes a
client re-hashes itself, or short-lived signed metadata it is never asked
to produce, only to relay.

## 1. Create a pull zone

Any provider works (Bunny, Cloudflare, others). Placeholders used below:

- Portal API (origin): `https://portal.example/api/precompiled`
- CDN hostname: `https://cdn.example`

Set the pull zone's origin URL to the portal's API prefix, so that
`https://cdn.example/files/<sha256>` is fetched from
`https://portal.example/api/precompiled/files/<sha256>`. If the provider only
takes a host as origin, put the CDN under a matching path prefix instead
and configure the content origin with that path (for example
`https://cdn.example/api/precompiled`): a content origin may carry a path,
and clients append the same relative paths to it as to the source.

## 2. What to cache

Cache these, honoring the origin's headers
(`cache-control: public, max-age=31536000, immutable`, an `etag` of the
SHA256):

| Path under the origin | Notes |
| --- | --- |
| `/files/<sha256>` | precompiled files |
| `/manifests/by-sha/<sha256>.json` | manifests (`manifests` in the batch) |
| `/systems/by-sha/<sha256>.json` | systems tables (`systems` in the batch) |
| `/release-index/by-sha/<sha256>.json` | release index documents (`release_index` in the batch) |

Settings for these paths:

- Respect origin cache headers (or set the edge TTL to one year).
- Ignore or strip query strings: the URL path is the whole cache key.
- Do not cache error responses. The portal marks every 404 `no-store`; a
  file can be missing for a few minutes after a build and present after.
- Leave the bytes alone: no minification, image optimization, script
  injection or HTML rewriting. Transparent compression is fine; clients
  hash the decoded body.

## 3. What to bypass

Only the four content-addressed path families in section 2 belong on the
CDN. Everything else is fetched by clients only from the portal (the
source), never from a content origin. Do not cache any of it on the CDN;
blocking it there (a 404, or simply not proxying the path) is fine and is
the safer default — the CDN should allow-list the paths it caches rather
than cache by default and bypass a list:

- `/root.json`, `/batch.json`, `/batches/<n>.json`: signed metadata, short
  lived (`public, max-age=60, must-revalidate`, revalidated by `etag`). The
  portal deletes batches older than 7 days, except the newest, and
  `/batches/<n>.json` then answers `404`
- `/manifests/<package>.json`: changes with every batch (`private, max-age=60`)
- every other path under the origin (and anything outside `/api/precompiled`,
  such as the site, `/api/packages` and admin routes; the builder API runs on
  its own endpoint) — none of it is
  content-addressed, so none of it belongs on a pull zone built for this API

The one exception is the zone's own `/`, which a person may open. The
origin answers `/api/precompiled` (and `/api/precompiled/`) with a `302` to
the portal's `/precompiled` page when the request accepts `text/html`, and
`404` otherwise, both `no-store` and `vary: accept`. Let that path through
uncached: some providers block a zone's root path by default (Bunny's
"Block root path access"), and a visitor then sees the provider's error page
instead of the redirect. Clients never request it.

## 4. Turn it on

1. Check the zone: `curl -sI https://cdn.example/files/<a sha256 from any manifest>`
   answers `200` with the immutable `cache-control`, and the body's SHA256
   equals the name.
2. Set `NCC_PRECOMPILED_CONTENT_ORIGINS=https://cdn.example` in the portal's
   environment (comma-separate several; https only, no trailing slash, no
   query) and **restart the portal**: the setting is read once at boot
   (`Portal.Precompiled.Content.origins/0` reads `Application.get_env/2`, not
   the environment live), so a change takes effect only after a restart, not
   on its own. An invalid value is logged at boot and ignored as a whole;
   batches keep signing without it.
3. The next batch (at most 15 minutes) carries
   `"content": ["https://cdn.example"]` in its signed payload. Check it:

   ```sh
   curl -s https://portal.example/api/precompiled/batch.json \
     | jq -r .payload | tr '_-' '/+' | base64 -d 2>/dev/null | jq .content
   ```

## 5. Why nothing here needs purging or eviction

A SHA256 path never changes meaning, so a newer batch never requires the CDN to
purge or evict a manifest or file blob:

- **Withdrawn manifests stay servable by sha for a while.** When a build is
  withdrawn, the next batch simply stops naming its manifest sha in
  `manifests`; the by-sha route keeps serving the old manifest until no batch
  has named it for 8 days, after which the portal may remove it. Its files may
  stop being served by the source (`files/<sha>` only serves published files),
  but a CDN copy can outlive that; purge them when a revoked builder's files
  must be pulled. This is safe because withdrawal is enforced client-side by
  the batch, not by the server refusing old bytes: a verified client only ever
  asks for a sha the *current* batch it checked names, so a sha no current
  batch names is simply never requested by a conforming client. A sha still
  named by an older (but still fresh, within its 24-hour freshness bound) batch
  legitimately stays fetchable, which is exactly the property that makes
  serving it safe to leave to the CDN's normal one-year cache instead of trying
  to invalidate it.
- **What the portal removes from its own store.** `Portal.ArtifactStore` (the
  file blob store) is collected nightly on every node
  (`Portal.Workers.ArtifactGc`), but only of blobs the origin already answers
  `404` for, and manifests no batch named recently: no
  `catalog_artifact_memberships` row (the gate of `/files/<sha256>`), no system
  table, no batch naming it as a manifest in the last 8 days (nor the newest
  batch of either stream), and unused for 2 days, longer than a batch's 24-hour
  freshness. Mostly these are the dependency blobs ingestion stores beside a
  package's own files. A manifest a batch named in the last 8 days is never one
  of them; a file is one only once the origin already refuses it, which a CDN
  copy can outlive (the bullet above). `Portal.Workers.Sweep`, the host's
  disk-reclaiming worker, does not touch the store either — Sweep only reclaims
  build scratch directories, the dependency build cache, the Hex cache and the
  Nerves cache, all of which are rebuildable working storage. A CDN or mirror
  in front of this API must never evict a `/files/<sha256>`,
  `*/manifests/by-sha/<sha256>.json` or `/systems/by-sha/<sha256>.json` object
  it has ever served: an older, still-fresh client's batch may still name it.
- **Local copies of files the object store holds.** At level `evict`
  (`NCC_ARTIFACT_S3=evict`, section 7) the same nightly run also removes the
  local copy of a file the object store holds a verified copy of, once no
  ingest or reuse has relied on it for 14 days (downloads do not count). The
  file stays servable: `/files/<sha256>` redirects to the content origin for
  it, and its ledger row stays. A builder evicts with
  no endpoint or key; the web host, which renders the batches, evicts only
  while it serves from the object store, and otherwise logs a warning and
  keeps every copy. Manifests are never in the object store, so they are never
  evicted. After eviction the web host must keep serving from the object
  store until the copies are back (section 7, "Leaving `serve` or `evict`").
- **Old batches and old manifests.** The portal keeps signed batches for 7 days
  (`Portal.Workers.BatchRetention`, the newest always kept). The by-sha routes
  do not read the batches: they serve a sha a batch named
  (`precompiled_manifest_refs`) for as long as its bytes are stored, which is at
  least 8 days after the last batch that named it, so for every batch
  inserted in the last 8 days. A retention backlog can list older batches.
  After that a recorded `manifest_sha256` may answer `404`, and the client
  falls back as it would without a content origin.
- **Purging is only for taking bytes off the CDN outright** — for example on
  a legal request — never for correctness. The cached paths (section 2) never
  need it in the ordinary course of operation.
- **A revoked builder's files and the object store.** With an object store
  (section 7), revoking a builder queues two cleanup passes
  (`Portal.Workers.ArtifactRemoteRevoke`, one at once and one an hour later).
  Each deletes from the store every file of the builder that no other
  published build serves, after it brings a copy back to the portal. The
  objects are gone from the store, but the CDN keeps the copies it cached:
  purge the CDN once a pass logs `failed=0`. Every pass tries all of the
  builder's unpublished files again, a failed restore or delete included, and
  a pass with a failure is retried (three attempts), so `failed=0` means none
  of them is left in the store.
- **What the portal removes from the object store.** A nightly job
  (`Portal.Workers.ArtifactBucketGc`, the local collector's `NCC_ARTIFACT_GC`
  settings) deletes the stored files that no membership or system table names
  and whose rows have not changed for the minimum age. It clears the ledger
  mark first, so no batch lists a file whose only copy is going away; the CDN
  may still hold a copy of such a file, which the origin already refuses.

## 6. Turn it off

If the web host ever ran at object store level `evict` (section 7), first
bring its files back: follow "Leaving `serve` or `evict`" in section 7 before
anything below. Without content origins the portal stops serving from the
object store, and every build with an evicted file drops out of the next batch.

Unset `NCC_PRECOMPILED_CONTENT_ORIGINS` and restart. The next batch has no
`content`, and each client stops using the CDN at its next run, when it
fetches that batch. Keep the zone serving for 24 hours afterwards: a client
that cannot reach the portal may keep using a cached batch for up to a day.

## 7. Files from an object store

The portal may hold a file only in an S3-compatible object store. It then has
no bytes to give the CDN, so the CDN needs an origin override for `/files/*`
only, pointing at the store's `files/` prefix. Everything else keeps the
portal as its origin.

On a node that holds the store keys, the portal's own jobs that need the bytes
of such a file download it into a temporary file, check its SHA256 and remove
the file afterwards. A node without the keys treats the file as missing.

At the edge, for `/files/*`:

- Set these response headers, which the portal sets when it serves a file
  itself: `content-type: application/octet-stream`,
  `x-content-type-options: nosniff`, `content-disposition: attachment`,
  `content-security-policy: default-src 'none'; sandbox` and
  `cache-control: public, max-age=31536000, immutable`.
- Set the edge TTL to one year.
- Never cache a 404 or a 5xx.
- Do not use a permanent-cache feature.

**The override must be live before `NCC_ARTIFACT_S3=serve`.** The portal then
answers a file it no longer holds with a `302` to the first content origin. A
CDN that still pulls `/files/*` from the portal gets that redirect back and
loops: CDN, portal, `302`, CDN. Try the override on a test path first, then
apply it to `/files/*`.

If the CDN offers a fallback origin for the object store, it may point at the
portal. This is safe for a file not yet in the store: the portal has not
verified it, so it serves its local copy or answers `404`.

It is not safe for a verified file whose local copy was evicted and which the
store cannot deliver (the object is lost, or a store error triggers the
fallback). That request bounces between the CDN and the portal until the
client's redirect limit stops it. The client gets an error, never wrong bytes,
because it checks the SHA256. The verify report
(`Portal.Workers.ArtifactRemoteVerify`) checks a sample of the verified files
and clears the ledger mark of one whose object is missing or wrong. The next
batch then renders every package again and leaves out each build with a file
that has neither a local copy nor a mark. Neither the object store nor the
portal can give such a file back: copy it into the web host's store from a
node that still holds it (the uploader then sends it to the object store
again), or rebuild the package.

### Leaving `serve` or `evict`

Once the web host has evicted, it lists and serves an evicted file only
while it serves from the object store
(`Portal.ArtifactStore.Remote.Config.serving?/0`). Each of these stops that at
the next restart: a level below `serve`, unset or invalid
`NCC_PRECOMPILED_CONTENT_ORIGINS`, or a missing endpoint, bucket or key. The
next batch then leaves out every build with an evicted file, and the portal
answers `404` for those files to the clients of older, still-fresh batches
that fall back to it. Step down in this order:

1. Set `NCC_ARTIFACT_S3=serve` on the web host and restart, so nothing more
   is evicted.
2. Run `Portal.ArtifactStore.Remote.restore_missing/1` on the web host.
   Repeat it until it reports `failed: 0`, `stopped_by_budget: false` and
   `stopped_by_store: false`: every verified file then has its local copy
   again.
3. Only then lower the level, unset the content origins, or change the keys.

At boot, a node that renders batches but does not serve from the object store
samples the verified files and logs an error when some of them have no local
copy.
