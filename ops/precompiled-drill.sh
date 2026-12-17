#!/usr/bin/env bash
# Read-only check of the precompiled trust chain a portal serves, for drills
# and migrations: fetches root.json, keys/signing.json and batch.json and
# prints the root version and roles, the signing key list's version and each
# key's status, and the batch's sequence, times and signers.
#
#   ops/precompiled-drill.sh https://<host>/api/precompiled
#
# A batch signer is accepted when the served list marks it active (a known
# key type, not named by the root, list unexpired and at least the root's
# min_signing_keys_version) or, under a legacy root (batch role, no
# intermediate role), when the root's batch role names it. Exit 1 when a
# signer is not accepted, or root or batch is missing; 64 on usage.
# Signatures are NOT verified here: ops/precompiled-batch-archive.exs does.
# Takes no credentials and ignores ~/.curlrc; plain http only to loopback (a
# local mirror). Fetched bytes are only parsed as JSON, never run.
set -euo pipefail

usage() {
  echo "usage: ops/precompiled-drill.sh <API base URL, e.g. https://<host>/api/precompiled>" >&2
  exit 64
}

[ "$#" -eq 1 ] || usage
base="${1%/}"
url_shape='^https?://([A-Za-z0-9.:_-]+|\[[0-9A-Fa-f:]+\](:[0-9]+)?)(/[A-Za-z0-9._~/-]*)?$'
[[ $base =~ $url_shape ]] || usage
# Plain http only to this machine (a local mirror); anything else could be spoofed in transit.
loopback='^http://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/|$)'
if [[ $base == http://* && ! $base =~ $loopback ]]; then
  echo "plain http is refused except on loopback; use https" >&2
  usage
fi

command -v curl >/dev/null || { echo "curl is required" >&2; exit 64; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 64; }

dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT

# NAME PATH MAX_BYTES: body to $dir/NAME, HTTP status to $dir/NAME.status ("000" on a transport error).
fetch() {
  local status
  # -q first: no ~/.curlrc (redirects, netrc or headers from local config).
  status=$(curl -q -sS --proto '=https,http' --max-time 30 --max-filesize "$3" \
    -o "$dir/$1" -w '%{http_code}' "$base/$2" 2>"$dir/$1.err") || status=000
  printf '%s' "$status" >"$dir/$1.status"
  if [ "$status" = 000 ]; then
    echo "$2: $(LC_ALL=C tr -cd '[:print:]\n' <"$dir/$1.err" | head -c 300)" >&2
  fi
  [ -e "$dir/$1" ] || : >"$dir/$1"
}

fetch root root.json 1048576
fetch list keys/signing.json 65536
fetch batch batch.json 16777216

python3 -I - "$dir" <<'PY'
import base64, binascii, json, re, sys
from datetime import datetime, timezone
from pathlib import Path

d = Path(sys.argv[1])
caps = {"root": 1048576, "list": 65536, "batch": 16777216}
hex64 = re.compile(r"[0-9a-f]{64}")
problems = []


def text(v, n=40):
    s = v if isinstance(v, str) else json.dumps(v) if isinstance(v, (int, float)) else "?"
    s = "".join(c if " " <= c <= "~" else "?" for c in s)
    return s[:n]


def kid(k):
    return k if isinstance(k, str) and hex64.fullmatch(k) else "(malformed keyid)"


def when(v):
    try:
        t = datetime.fromisoformat(v.replace("Z", "+00:00"))
        return t if t.tzinfo else None
    except Exception:
        return None


def b64(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def load(name):
    status = (d / f"{name}.status").read_text().strip()
    if status != "200":
        return None, f"HTTP {text(status, 3)}"
    body = (d / name).read_bytes()
    if len(body) > caps[name]:
        return None, "too large"
    try:
        env = json.loads(body)
        if not (isinstance(env, dict) and isinstance(env.get("payload"), str)
                and isinstance(env.get("signatures"), list)):
            return None, "not an envelope"
        payload = json.loads(b64(env["payload"]))
        if not isinstance(payload, dict):
            return None, "payload is not an object"
        return (payload, env["signatures"]), None
    except (ValueError, binascii.Error, RecursionError, UnicodeDecodeError):
        return None, "not an envelope"


def keyids(role):
    ids = role.get("keyids") if isinstance(role, dict) else None
    return [k for k in ids if isinstance(k, str)] if isinstance(ids, list) else []


def signers(sigs):
    out = []
    for s in sigs[:16]:
        if isinstance(s, dict):
            sig = s.get("sig")
            try:
                n = len(b64(sig)) if isinstance(sig, str) else None
            except (ValueError, binascii.Error):
                n = None
            out.append((kid(s.get("keyid")), n))
        else:
            out.append(("(malformed entry)", None))
    return out


now = datetime.now(timezone.utc)

# Root
root, why = load("root")
roles, named, floor, shape = {}, set(), 0, "unknown"
if root is None:
    print(f"root: unavailable ({why})")
    problems.append("no root")
else:
    r = root[0]
    roles = r.get("roles") if isinstance(r.get("roles"), dict) else {}
    if "intermediate" in roles and "batch" not in roles:
        shape = "tiered"
    elif "batch" in roles and "intermediate" not in roles:
        shape = "legacy"
    fl = r.get("min_signing_keys_version", 0)
    floor = fl if isinstance(fl, int) and not isinstance(fl, bool) and fl >= 0 else None
    print(f"root version {text(r.get('version'))} ({shape} shape) "
          f"issued {text(r.get('issued'))} expires {text(r.get('expires'))}")
    if shape == "tiered":
        print(f"root min_signing_keys_version {text(fl)}")
    for name in sorted(roles)[:8]:
        role = roles[name]
        named.update(keyids(role))
        t = role.get("threshold") if isinstance(role, dict) else None
        print(f"root role {text(name, 20)} threshold {text(t)}: "
              + " ".join(kid(k) for k in keyids(role)[:32]))
    if shape == "unknown":
        problems.append("the root has neither shape")

# Signing key list
lst, why = load("list")
active, list_version, list_why = {}, None, None
if lst is None:
    print(f"signing key list: unavailable ({why})")
    list_why = "no signing key list served"
else:
    p, sigs = lst
    list_version = p.get("version")
    expires = when(p.get("expires")) if isinstance(p.get("expires"), str) else None
    print(f"signing key list version {text(list_version)} issued {text(p.get('issued'))} "
          f"expires {text(p.get('expires'))}")
    keys = p.get("keys") if isinstance(p.get("keys"), dict) else {}
    if not isinstance(list_version, int) or isinstance(list_version, bool):
        list_why = "the list has no integer version"
    elif expires is None:
        list_why = "the list has no readable expiry"
    elif expires <= now:
        list_why = "the list has expired"
    elif floor is not None and list_version < floor:
        list_why = "the list is below the root's min_signing_keys_version"
    for k in sorted(keys)[:32]:
        e = keys[k] if isinstance(keys[k], dict) else {}
        print(f"list key {kid(k)} {text(e.get('status', '(no status)'), 20)} {text(e.get('type'), 20)}")
        if kid(k) == k:
            active[k] = e
    for k, _ in signers(sigs):
        print(f"list signer {k}")
    if list_why:
        print(f"signing key list not usable: {list_why}")


def verdict(k):
    if shape == "legacy" and k in keyids(roles.get("batch")):
        return True, "the root's batch role (legacy, unprefixed)"
    if list_why:
        return False, list_why
    e = active.get(k)
    if e is None:
        return False, f"not in the list (version {text(list_version)})"
    if e.get("status") != "active":
        return False, f"{text(e.get('status', 'no status'), 20)} in signing key list version {text(list_version)}"
    if e.get("type") not in ("ed25519", "ecdsa-p256-sha256"):
        return False, "unknown key type"
    if k in named:
        return False, "named by the root, never a signing key"
    return True, f"active in signing key list version {text(list_version)}"


# Batch
batch, why = load("batch")
if batch is None:
    print(f"batch: unavailable ({why})")
    problems.append("no batch")
else:
    p, sigs = batch
    print(f"batch sequence {text(p.get('sequence'))} issued {text(p.get('issued'))} "
          f"expires {text(p.get('expires'))}")
    if len(sigs) > 16:
        problems.append(f"{len(sigs)} batch signatures: more than 16 signature entries")
    if not sigs:
        problems.append("the batch has no signature")
    for k, n in signers(sigs):
        ok, reason = verdict(k)
        size = f"{n}-byte signature" if n is not None else "malformed signature"
        print(f"batch signer {k} ({size}): " + (reason if ok else f"NOT ACCEPTED: {reason}"))
        if not ok:
            problems.append(f"batch signer {k} not accepted")

if problems:
    for why in problems:
        print(f"FAIL: {why}")
    sys.exit(1)
print("ok: every batch signer accepted (signatures not verified here; use ops/precompiled-batch-archive.exs)")
PY
