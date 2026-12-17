# The signing key list job

`keylist.exs` signs the precompiled signing key list: the document that names
the keys allowed to sign batches (`GET /api/precompiled/keys/signing.json`, and
`keys/signing.json` in every bundle). It runs as a Cloud Run job in the project
that holds the intermediate key, weekly from Cloud Scheduler and on demand
(`gcloud run jobs execute <job>`) after a policy change. It never runs on a
portal host, and the portal cannot write either of its buckets.

One run:

1. Reads its access token from the metadata server (no exported credential).
2. Reads the policy object and the newest published list,
   `signing/latest.json` (and its generation), and verifies that list under the
   public keys of the policy's `intermediate` and `previous_intermediate` key
   versions, read from Cloud KMS, and of `previous_intermediate_public`. A list
   that does not verify stops the job (exit 2). A pinned key that verified it is
   logged.
3. Reads each active key's public key from Cloud KMS. Every KMS key, intermediate
   and signing, must be `EC_SIGN_P256_SHA256` at the policy's protection level.
   Each `intermediate` keyid must be in `root_keyids`. A revoked key is not read
   from KMS: its entry is copied from the verified newest list.
4. Refuses when a key the newest list marks `revoked` is `active` again, a key
   the newest list has is missing from the policy, no key is `active`, a key is
   an intermediate key or named by the root (`root_keyids`), a key is listed
   twice, or there are more than 32 keys.
5. Looks for a list a run left when it stopped between its two writes: with
   `latest.json` at `n`, at `signing/<target>.json`, `target` being the version
   this run writes (`n + 1`, or `min_version` in a recovery run; then any object
   at `n + 1` is the exit-2 alert). It is the job's own only when it is signed by
   exactly the `intermediate` keys (no pinned, previous or other key), has
   version `target`, lasts at most 35 days and was issued no earlier than the
   newest list; anything else is the exit-2 alert, naming the object.
   - The key set this policy builds, and not expired: it is promoted to
     `latest.json` and the run goes on from it.
   - Stale (expired, or the policy changed since, as after an emergency
     revocation): it is skipped with a warning and never published; the run
     writes the version above it, and the new list may not undo anything it
     holds (no key it revoked active again, no key it has dropped).

   One step at most.
6. Builds the next list: `version` = the larger of newest + 1 and
   `min_version`, `issued` = now, `expires` = now + `validity_days`, keys sorted
   by keyid. No KMS resource name appears in it.
7. Has each `intermediate` key version sign `SHA-256("precompiled-signing-keys\n" || payload)`
   with `asymmetricSign`, checks `name`, `verifiedDigestCrc32c` and
   `signatureCrc32c` in each reply, and verifies each signature locally.
8. Writes `signing/<version>.json` only if no such object exists, then
   `signing/latest.json` with `Cache-Control: no-store`, only over the
   generation it read in step 2 (a change in between is refused). It prints
   the version, keyids and statuses.

It prints keyids, versions and statuses; never a token.

## Policy

The policy object (default name `signing-keys.json`) is written by the owner
only. Unknown fields are refused.

```json
{"intermediate": ["projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/intermediate/cryptoKeyVersions/1"],
 "previous_intermediate": [],
 "keys": [{"kms": "projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/batch/cryptoKeyVersions/2", "status": "active"},
          {"keyid": "<64 hex keyid of a revoked key>", "status": "revoked"}],
 "root_keyids": ["<every keyid the newest committed root names>"],
 "validity_days": 30}
```

| Field | Meaning |
| --- | --- |
| `intermediate` | the key versions that sign the new list (one signature each; two during a rotation). Each keyid must be in `root_keyids` |
| `previous_intermediate` | key versions whose signature on the newest published list is still accepted during a rotation; they do not sign |
| `previous_intermediate_public` | public keys (a PEM `SubjectPublicKeyInfo`, P-256 or Ed25519, or a key entry `{"type", "public"}` as in a root) of intermediate keys KMS no longer serves: a disabled compromised key, or the offline key that signed a break-glass list. They only verify the newest published list, never sign, never become signing keys. Remove them once the job has written a list |
| `keys` | every signing key: an active one as `{"kms": <key version>, "status": "active"}`, a revoked one as `{"keyid": <64 hex>, "status": "revoked"}` (copied from the newest list, so a disabled or destroyed version does not stop the job). A key is never active again once revoked (use a new key version) |
| `root_keyids` | every keyid the newest committed root names, 64 lowercase hex, copied at each root change |
| `validity_days` | 7 to 30. Below 7 is a usage error (exit 64): the portal signs no batch in a list's last 24 h, so a short list stops signing early, and a weekly run needs a list that outlives the next run |
| `min_version` | the next list's version is at least this (default 0). Set it to the recovery root's `min_signing_keys_version` after a compromised intermediate key. At most 2^53 - 1 and at most 10,000,000 above the newest list's version (else exit 64): a version clients adopt can never be lowered |
| `allow_first_list` | `true` only for the very first list, when no `signing/latest.json` exists. Remove it after; the job warns while it is set |
| `protection_level` | `HSM` (the default; leave it out in production) or `SOFTWARE` for a staging chain, which the job also needs `KEYLIST_ALLOW_SOFTWARE=1` for |

Owner note: a revoked key never leaves the list (that is what keeps a
revocation from being lost), so every revocation uses one of the 32 places for
good. Plan new signing key versions with that in mind.

### Recovery

- **A compromised intermediate key.** Disable its version at once and pause
  the scheduler. Close the path the attacker used before you make a new key:
  read the project's audit and admin logs for how the old key was used,
  remove this job's grants on the old key, point the job at a reviewed image
  by digest, and check the IAM (a new service account if the cause is
  unknown). Then create the new intermediate key as a **new key** with a
  fresh grant to the job, never a new version under the grant the attacker
  may hold. Sign a recovery root that names only the new key and raises
  `min_signing_keys_version` above anything the old key could have signed.
  Then:
  1. Restore `signing/latest.json` from object versioning to the last list the
     archive verified as honest (the job must never build on a list the old key
     signed after the compromise).
  2. Move aside every numbered list above that one (see below); a recovery run
     never promotes and stops at the first it finds.
  3. Set `intermediate` to the new key's version, `previous_intermediate_public`
     to the old key's public key (KMS no longer serves it), `min_version` to the
     root's floor, and `root_keyids` to the recovery root's keyids. Run the job,
     then resume the scheduler.
- **After a break-glass list** (signed offline by the offline intermediate key,
  with a local signing key): with a new KMS setup, set `intermediate` to the new
  version, `previous_intermediate_public` to the offline key's entry, list the
  break-glass signing key and every earlier key as revoked by keyid and the new
  KMS signing key as active, and run the job.

## Env

| Name | |
| --- | --- |
| `KEYLIST_POLICY_BUCKET` | bucket of the policy object (required) |
| `KEYLIST_LISTS_BUCKET` | bucket the lists are written to, publicly readable (required) |
| `KEYLIST_POLICY_OBJECT` | policy object name, default `signing-keys.json` |
| `KEYLIST_ALLOW_SOFTWARE=1` | a staging job only: lets the policy name SOFTWARE keys; the job warns on every run |
| `KEYLIST_METADATA_URL`, `KEYLIST_STORAGE_URL`, `KEYLIST_KMS_URL` | tests only: accepted only as `http://127.0.0.1:<port>` |
| `KEYLIST_LIB=1` | loads the module without running it (the portal's test) |

## Exit codes

| Code | |
| --- | --- |
| 0 | a list was written |
| 1 | refused (one line on stderr, `refused: ...`); nothing was written, or `signing/<version>.json` was written and `latest.json` was not (the next run promotes it, or skips it if stale and writes the version above it, in a normal or a recovery run alike) |
| 2 | alert, investigate before anything else: the newest published list does not verify under the policy's intermediate keys, or a numbered list above it is not one this job's stopped run would have left (`signing/<n>.json exists and cannot be promoted: ...`) |
| 64 | usage: missing or malformed env, arguments given, or a SOFTWARE policy without `KEYLIST_ALLOW_SOFTWARE=1` |

Never delete an honest numbered list. A numbered list the job refuses to
promote is not the job's own: copy it to a quarantine name outside `signing/`,
delete it (object versioning keeps it too), and investigate before the next
run.

## Deploy (owner)

1. Pick an Elixir base image whose OTP is at or above the compiler floor of
   its series (27.3.4.21, 28.5.0.10, 29.2) and note its digest.
2. Build from a tagged commit and push to the job's Artifact Registry
   repository:

   ```sh
   docker build --build-arg ELIXIR_IMAGE=<name>@sha256:<digest> \
     -t <region>-docker.pkg.dev/<project>/<repo>/keylist:<tag> ops/precompiled-keylist
   docker push <region>-docker.pkg.dev/<project>/<repo>/keylist:<tag>
   ```

3. Turn on object versioning on the lists bucket, so a replaced
   `latest.json`, or anything else, can be recovered (a lifecycle rule may
   delete noncurrent versions after some months).
4. Point the job at the pushed image by digest (`image@sha256:...`), never by
   tag, with `KEYLIST_POLICY_BUCKET` and `KEYLIST_LISTS_BUCKET` set and the
   job's own service account. That account needs, and only needs:
   - read on the policy object;
   - read and `storage.objects.create` on the lists bucket;
   - `storage.objects.delete` (needed to replace an object) only under an IAM
     condition that limits it to `latest.json`:
     `resource.name == "projects/_/buckets/<lists-bucket>/objects/signing/latest.json"`,
     so the account cannot replace a numbered list;
   - `signer` and `publicKeyViewer` on the intermediate key,
     `publicKeyViewer` on the batch key.
5. Run it once with `gcloud run jobs execute <job> --wait` and check the
   portal fetches the new list.

The tests are `apps/portal/test/ops/precompiled_keylist_test.exs`, against an
in-process fake of the metadata server, Cloud KMS and Cloud Storage.
