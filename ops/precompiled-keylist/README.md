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
   `signing/latest.json`, and verifies that list under the public keys of the
   policy's `intermediate` and `previous_intermediate` key versions, read from
   Cloud KMS. A list that does not verify stops the job (exit 2).
3. Reads each policy key's public key from Cloud KMS. Every key, intermediate
   and signing, must be `EC_SIGN_P256_SHA256` at the policy's protection level.
4. Refuses when a key the newest list marks `revoked` is `active` again, a key
   the newest list has is missing from the policy, no key is `active`, a key is
   named by the root (`root_keyids`) or is an intermediate key, a key is listed
   twice, or there are more than 32 keys.
5. Builds the next list: `version` = newest + 1, `issued` = now,
   `expires` = now + `validity_days`, keys sorted by keyid. No KMS resource
   name appears in it.
6. Has each `intermediate` key version sign `SHA-256("precompiled-signing-keys\n" || payload)`
   with `asymmetricSign`, checks `name`, `verifiedDigestCrc32c` and
   `signatureCrc32c` in each reply, and verifies each signature locally.
7. Writes `signing/<version>.json` only if no such object exists, then
   `signing/latest.json`, and prints the version, keyids and statuses.

It prints keyids, versions and statuses; never a token.

## Policy

The policy object (default name `signing-keys.json`) is written by the owner
only. Unknown fields are refused.

```json
{"intermediate": ["projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/intermediate/cryptoKeyVersions/1"],
 "previous_intermediate": [],
 "keys": [{"kms": "projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/batch/cryptoKeyVersions/1", "status": "active"}],
 "root_keyids": ["<every keyid the newest committed root names>"],
 "validity_days": 30}
```

| Field | Meaning |
| --- | --- |
| `intermediate` | the key versions that sign the new list (one signature each; two during a rotation) |
| `previous_intermediate` | key versions whose signature on the newest published list is still accepted during a rotation; they do not sign |
| `keys` | every signing key, `active` or `revoked`. A revoked key stays listed; a key is never active again once revoked (use a new key version) |
| `root_keyids` | every keyid the newest committed root names, copied at each root change |
| `validity_days` | 1 to 30 |
| `allow_first_list` | `true` only for the very first list, when no `signing/latest.json` exists. Remove it after; the job warns while it is set |
| `protection_level` | `HSM` (the default; leave it out in production) or `SOFTWARE` for a staging chain |

## Env

| Name | |
| --- | --- |
| `KEYLIST_POLICY_BUCKET` | bucket of the policy object (required) |
| `KEYLIST_LISTS_BUCKET` | bucket the lists are written to, publicly readable (required) |
| `KEYLIST_POLICY_OBJECT` | policy object name, default `signing-keys.json` |
| `KEYLIST_METADATA_URL`, `KEYLIST_STORAGE_URL`, `KEYLIST_KMS_URL` | tests only: accepted only as `http://127.0.0.1:<port>` |
| `KEYLIST_LIB=1` | loads the module without running it (the portal's test) |

## Exit codes

| Code | |
| --- | --- |
| 0 | a list was written |
| 1 | refused (one line on stderr, `refused: ...`); nothing was written, or `signing/<version>.json` was written and `latest.json` was not |
| 2 | the newest published list does not verify under the policy's intermediate keys: alert, investigate before anything else |
| 64 | usage: missing or malformed env, or arguments given |

`refused: signing/<v>.json exists` after a run that stopped between its two
writes: check that `signing/<v>.json` verifies under the intermediate key, copy
it to `signing/latest.json`, then run the job again. Never delete a numbered
list.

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

3. Point the job at the pushed image by digest (`image@sha256:...`), never by
   tag, with `KEYLIST_POLICY_BUCKET` and `KEYLIST_LISTS_BUCKET` set and the
   job's own service account. That account needs, and only needs: read on the
   policy object, read, create and replace (`storage.objects.create` and
   `storage.objects.delete`) on the lists bucket, `signer` and
   `publicKeyViewer` on the intermediate key, `publicKeyViewer` on the batch
   key.
4. Run it once with `gcloud run jobs execute <job> --wait` and check the
   portal fetches the new list.

The tests are `apps/portal/test/ops/precompiled_keylist_test.exs`, against an
in-process fake of the metadata server, Cloud KMS and Cloud Storage.
