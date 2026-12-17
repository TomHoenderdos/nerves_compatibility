"""The read-only drill check, against a fake curl that serves fixtures."""

import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("precompiled-drill.sh")
BASE = "https://portal.invalid/api/precompiled"

ROOT_A = "a" * 64
ROOT_B = "b" * 64
LEGACY_BATCH = "c" * 64
INTERMEDIATE = "d" * 64
SIGNER = "e" * 64
NEXT_SIGNER = "f" * 64
OLD_SIGNER = "1" * 64

FAKE_CURL = """#!/usr/bin/env python3
import os, sys
from pathlib import Path
args = sys.argv[1:]
with open(os.environ["DRILL_LOG"], "a") as log:
    log.write(" ".join(args) + "\\n")
out = args[args.index("-o") + 1]
url = args[-1]
name = url.rsplit("/", 2)
name = name[-2] + "/" + name[-1] if name[-2] == "keys" else name[-1]
fixture = Path(os.environ["DRILL_FIXTURES"]) / name.replace("/", "_")
if not fixture.exists():
    Path(out).write_bytes(b"")
    print("404", end="")
    sys.exit(0)
status, _, body = fixture.read_bytes().partition(b"\\n")
Path(out).write_bytes(body)
if status == b"000":
    print("curl: (7) fake transport error", file=sys.stderr)
    print("000", end="")
    sys.exit(7)
print(status.decode(), end="")
"""


def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def envelope(payload, signers, sig_len=71):
    return json.dumps({
        "payload": b64(json.dumps(payload).encode()),
        "signatures": [{"keyid": k, "sig": b64(bytes(sig_len))} for k in signers],
    })


def key(status=None, kind="ecdsa-p256-sha256"):
    entry = {"type": kind, "public": b64(bytes(91))}
    if status is not None:
        entry["status"] = status
    return entry


def legacy_root():
    return envelope({
        "version": 2,
        "issued": "2026-01-01T00:00:00Z",
        "expires": "2099-01-01T00:00:00Z",
        "keys": {k: key(kind="ed25519") for k in (ROOT_A, ROOT_B, LEGACY_BATCH)},
        "roles": {
            "root": {"keyids": [ROOT_A, ROOT_B], "threshold": 1},
            "batch": {"keyids": [LEGACY_BATCH], "threshold": 1},
        },
    }, [ROOT_A], 64)


def tiered_root(min_version=1):
    return envelope({
        "version": 3,
        "issued": "2026-01-01T00:00:00Z",
        "expires": "2099-01-01T00:00:00Z",
        "min_signing_keys_version": min_version,
        "keys": {ROOT_A: key(kind="ed25519"), ROOT_B: key(kind="ed25519"),
                 INTERMEDIATE: key()},
        "roles": {
            "root": {"keyids": [ROOT_A, ROOT_B], "threshold": 2},
            "intermediate": {"keyids": [INTERMEDIATE], "threshold": 1},
        },
    }, [ROOT_A, ROOT_B], 64)


def signing_list(keys, version=4, expires="2099-02-01T00:00:00Z"):
    return envelope({
        "version": version,
        "issued": "2030-06-01T03:00:00Z",
        "expires": expires,
        "keys": keys,
    }, [INTERMEDIATE])


def batch(signers, sequence=42, sig_len=71):
    return envelope({
        "version": 1,
        "sequence": sequence,
        "issued": "2030-06-13T10:00:00Z",
        "expires": "2030-06-14T10:00:00Z",
        "manifests": {},
    }, signers, sig_len)


class DrillTest(unittest.TestCase):
    def run_drill(self, *args, root=None, signing=None, batch_doc=None):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            fixtures = work / "fixtures"
            fixtures.mkdir()
            for name, doc in (("root.json", root), ("keys_signing.json", signing),
                              ("batch.json", batch_doc)):
                if doc is None:
                    continue
                status, body = doc if isinstance(doc, tuple) else ("200", doc)
                (fixtures / name).write_bytes(status.encode() + b"\n" + body.encode())
            bin_dir = work / "bin"
            bin_dir.mkdir()
            curl = bin_dir / "curl"
            curl.write_text(FAKE_CURL)
            curl.chmod(0o755)
            log = work / "curl.log"
            log.write_text("")
            env = {
                **os.environ,
                "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                "DRILL_FIXTURES": str(fixtures),
                "DRILL_LOG": str(log),
            }
            result = subprocess.run(
                ["bash", str(SCRIPT), *args], env=env, cwd=work,
                capture_output=True, text=True, timeout=60, check=False,
            )
            calls = log.read_text().splitlines()
            leftovers = sorted(p.name for p in work.iterdir())
        return result, calls, leftovers

    def test_usage(self):
        for args in ([], [BASE, BASE], ["ftp://portal.invalid/api"], ["portal.invalid"],
                     [BASE + "/x y"], [BASE + "/$(id)"], [BASE + "'"]):
            result, calls, _ = self.run_drill(*args)
            self.assertEqual(result.returncode, 64, args)
            self.assertIn("usage:", result.stderr)
            self.assertEqual(calls, [], args)

    def test_plain_http_only_on_loopback(self):
        for url in ("http://portal.invalid/api/precompiled", "http://10.0.0.1/api",
                    "http://127.0.0.1.invalid/api", "http://localhost.invalid:80/api"):
            result, calls, _ = self.run_drill(url)
            self.assertEqual(result.returncode, 64, url)
            self.assertIn("plain http", result.stderr, url)
            self.assertEqual(calls, [], url)
        for url in ("http://127.0.0.1:8765", "http://localhost:4001/api/precompiled", "http://[::1]:8765"):
            result, calls, _ = self.run_drill(url, root=legacy_root(), signing=("503", "{}"),
                                              batch_doc=batch([LEGACY_BATCH], sig_len=64))
            self.assertEqual(result.returncode, 0, url + result.stderr)
            self.assertEqual(len(calls), 3, url)

    def test_curl_ignores_the_users_curlrc_and_reports_transport_errors(self):
        result, calls, _ = self.run_drill(BASE, root=("000", ""), signing=("503", "{}"),
                                          batch_doc=batch([LEGACY_BATCH]))
        for call in calls:
            self.assertEqual(call.split()[0], "-q")
        self.assertEqual(result.returncode, 1)
        self.assertIn("root: unavailable (HTTP 000)", result.stdout)
        self.assertIn("fake transport error", result.stderr)

    def test_legacy_root_no_list_batch_by_the_batch_role(self):
        result, calls, leftovers = self.run_drill(
            BASE + "/", root=legacy_root(), signing=("503", "{}"),
            batch_doc=batch([LEGACY_BATCH], sig_len=64))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        out = result.stdout
        self.assertIn("root version 2 (legacy shape)", out)
        self.assertIn(f"root role batch threshold 1: {LEGACY_BATCH}", out)
        self.assertIn("signing key list: unavailable (HTTP 503)", out)
        self.assertIn("batch sequence 42 issued 2030-06-13T10:00:00Z expires 2030-06-14T10:00:00Z", out)
        self.assertIn(f"batch signer {LEGACY_BATCH} (64-byte signature): the root's batch role", out)
        self.assertIn("ok:", out)
        self.assertEqual([c.split()[-1] for c in calls],
                         [f"{BASE}/root.json", f"{BASE}/keys/signing.json", f"{BASE}/batch.json"])
        for call in calls:
            self.assertIn("--proto =https,http", call)
            self.assertIn("--max-filesize", call)
            self.assertNotIn("-L", call.split())
        self.assertEqual(leftovers, ["bin", "curl.log", "fixtures"])

    def test_migration_mode_both_signers_accepted(self):
        result, _, _ = self.run_drill(
            BASE, root=legacy_root(), signing=signing_list({SIGNER: key("active")}, version=1),
            batch_doc=batch([LEGACY_BATCH, SIGNER]))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("signing key list version 1 issued 2030-06-01T03:00:00Z", result.stdout)
        self.assertIn(f"list key {SIGNER} active ecdsa-p256-sha256", result.stdout)
        self.assertIn(f"batch signer {SIGNER} (71-byte signature): active in signing key list version 1",
                      result.stdout)

    def test_tiered_root_batch_by_an_active_key(self):
        keys = {OLD_SIGNER: key("revoked"), SIGNER: key("active"), NEXT_SIGNER: key("active")}
        result, _, _ = self.run_drill(
            BASE, root=tiered_root(), signing=signing_list(keys), batch_doc=batch([SIGNER, NEXT_SIGNER]))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        out = result.stdout
        self.assertIn("root version 3 (tiered shape)", out)
        self.assertIn("root min_signing_keys_version 1", out)
        self.assertIn(f"root role intermediate threshold 1: {INTERMEDIATE}", out)
        self.assertIn(f"list key {OLD_SIGNER} revoked", out)
        self.assertIn(f"list signer {INTERMEDIATE}", out)
        self.assertIn(f"batch signer {NEXT_SIGNER} (71-byte signature): active in signing key list version 4", out)

    def test_tiered_root_refusals(self):
        cases = {
            "revoked signer": (signing_list({SIGNER: key("revoked")}), [SIGNER], "revoked"),
            "unknown status": (signing_list({SIGNER: key("retiring")}), [SIGNER], "retiring"),
            "not listed": (signing_list({SIGNER: key("active")}), [NEXT_SIGNER], "not in the list"),
            "named by the root": (signing_list({ROOT_A: key("active")}), [ROOT_A], "named by the root"),
            "unknown type": (signing_list({SIGNER: key("active", "rsa")}), [SIGNER], "type"),
            "expired list": (signing_list({SIGNER: key("active")}, expires="2020-01-01T00:00:00Z"),
                             [SIGNER], "expired"),
            "below the floor": (signing_list({SIGNER: key("active")}, version=0), [SIGNER],
                                "below the root's min_signing_keys_version"),
            "no list": (("503", "{}"), [SIGNER], "no signing key list"),
            "batch role key under a tiered root": (signing_list({SIGNER: key("active")}),
                                                   [LEGACY_BATCH], "not in the list"),
        }
        for name, (signing, signers, why) in cases.items():
            result, _, _ = self.run_drill(BASE, root=tiered_root(), signing=signing,
                                          batch_doc=batch(signers))
            self.assertEqual(result.returncode, 1, name)
            self.assertIn("NOT ACCEPTED", result.stdout, name)
            self.assertIn(why, result.stdout, name)
            self.assertIn("FAIL:", result.stdout, name)

    def test_one_bad_signer_fails_the_batch(self):
        result, _, _ = self.run_drill(
            BASE, root=tiered_root(), signing=signing_list({SIGNER: key("active")}),
            batch_doc=batch([SIGNER, OLD_SIGNER]))
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"batch signer {SIGNER} (71-byte signature): active", result.stdout)
        self.assertIn(f"batch signer {OLD_SIGNER} (71-byte signature): NOT ACCEPTED", result.stdout)

    def test_no_batch_or_no_root_fails(self):
        for kwargs in ({"root": legacy_root(), "signing": ("503", "{}"), "batch_doc": ("503", "{}")},
                       {"root": ("404", ""), "signing": ("503", "{}"), "batch_doc": batch([LEGACY_BATCH])},
                       {"root": legacy_root(), "signing": ("503", "{}"), "batch_doc": batch([])}):
            result, _, _ = self.run_drill(BASE, **kwargs)
            self.assertEqual(result.returncode, 1, kwargs)
            self.assertIn("FAIL:", result.stdout)

    def test_a_root_of_neither_shape_accepts_no_batch_role_signer(self):
        payload = json.loads(base64.urlsafe_b64decode(
            json.loads(tiered_root())["payload"] + "=="))
        payload["keys"][LEGACY_BATCH] = key(kind="ed25519")
        payload["roles"]["batch"] = {"keyids": [LEGACY_BATCH], "threshold": 1}
        result, _, _ = self.run_drill(
            BASE, root=envelope(payload, [ROOT_A]), signing=signing_list({SIGNER: key("active")}),
            batch_doc=batch([LEGACY_BATCH]))
        self.assertEqual(result.returncode, 1)
        self.assertIn("(unknown shape)", result.stdout)
        self.assertIn(f"batch signer {LEGACY_BATCH} (71-byte signature): NOT ACCEPTED", result.stdout)

    def test_more_than_16_signature_entries_fail(self):
        result, _, _ = self.run_drill(
            BASE, root=tiered_root(), signing=signing_list({SIGNER: key("active")}),
            batch_doc=batch([SIGNER] * 17))
        self.assertEqual(result.returncode, 1)
        self.assertIn("more than 16 signature entries", result.stdout)

    def test_hostile_content_is_data(self):
        marker = "pwned-by-drill"
        evil = f"$(touch {marker})\x1b[31m;`touch {marker}`"
        hostile_batch = json.dumps({
            "payload": b64(json.dumps({"sequence": evil, "issued": evil, "expires": [evil]}).encode()),
            "signatures": [{"keyid": evil, "sig": evil}, "not an entry", {"keyid": 7}],
        })
        hostile_list = signing_list({evil: key(evil), SIGNER: {"status": ["x"]}})
        for doc in (hostile_batch, "not json", "[]", json.dumps({"payload": "!!", "signatures": []}),
                    "[" * 100_000):
            with self.subTest(doc=doc[:20]):
                result, _, leftovers = self.run_drill(BASE, root=tiered_root(), signing=hostile_list,
                                                      batch_doc=doc)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
                self.assertNotIn("\x1b", result.stdout)
                self.assertNotIn(marker, leftovers)
                self.assertFalse(Path(marker).exists())
                self.assertIn("FAIL:", result.stdout)
        self.assertIn("(malformed keyid)", self.run_drill(
            BASE, root=tiered_root(), signing=hostile_list, batch_doc=hostile_batch)[0].stdout)


if __name__ == "__main__":
    unittest.main()
