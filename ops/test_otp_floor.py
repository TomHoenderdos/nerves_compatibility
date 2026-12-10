"""Hold every OTP we build or ship with to the 2026-12-09 security floor.

The OTP security release of 2026-12-09 fixed, among others, an ssl denial
of service that reaches a TLS server asking for client certificates (the
mTLS builder endpoint), an x86-64 JIT binary-match bug, and a compiler bug
whose faulty code stays in every module an affected compiler built until it
is recompiled. Fixed in OTP 27.3.4.21, 28.5.0.10 and 29.2.

The portal release (ops/build-release.sh's BUILDER) and the ncc_agent
release (deploy.yml's agent-release job) ship their own ERTS and are
compiled where they are built, so both pin an OTP at or above the floor of
its major. So do the toolchain images (the Makefile's TOOLCHAIN_IMAGES),
whose compiler builds what the portal publishes. Stdlib only, like the rest
of ops/.
"""

from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent

# The fixed patch of each OTP major: the same table the portal signs into
# the batch as `otp_compiler_floors` (Portal.Precompiled.OtpFloors).
FLOORS = {"27": "27.3.4.21", "28": "28.5.0.10", "29": "29.2"}


def parts(version):
    return [int(p) for p in version.split(".")]


def relation(a, b):
    """How version `a` relates to `b` in OTP's version tree (OTP's
    `versions:compare/2`, as the portal's `OtpFloors.relation/2` and the
    client's `OtpFloor.relation/2` read it): "same", "ancestor",
    "descendant" or "undefined" (another branch)."""
    if not all(re.fullmatch(r"\d{1,6}(\.\d{1,6}){0,7}", v) for v in (a, b)):
        return "undefined"
    pa, pb = parts(a), parts(b)
    an, bn = len(pa) <= 3, len(pb) <= 3
    pa, pb = pa + [0] * (3 - len(pa)), pb + [0] * (3 - len(pb))
    i = 0
    while True:
        if i == len(pa) and i == len(pb):
            return "same"
        if i == len(pa):
            return "ancestor"
        if i == len(pb):
            return "descendant"
        if pa[i] < pb[i]:
            return "ancestor" if an or i == len(pa) - 1 else "undefined"
        if pa[i] > pb[i]:
            return "descendant" if bn or i == len(pb) - 1 else "undefined"
        i += 1


def at_floor(version):
    """Whether `version` (`28.5.0.10`) is its major's floor or a descendant of
    it in OTP's version tree: a release on another branch (28.5.1, 28.6
    against 28.5.0.10) is not known to hold the fix."""
    floor = FLOORS.get(version.split(".")[0])
    return floor is not None and relation(version, floor) in ("same", "descendant")


# The compiler application of each fixed release.
COMPILERS = {"27": "8.6.1.9", "28": "9.0.6.5", "29": "10.0.9"}

# The Elixir the releases compile from source, and the commit its tag names
# (builds.hex.pm builds/elixir/builds.txt).
RELEASE_ELIXIR = ("v1.20.5", "4a28692668bef879029291b7ff329a84a1f933bb")

DIGEST = r"@sha256:[0-9a-f]{64}"


def hexpm_otp(image):
    """The OTP of a `hexpm/erlang:<otp>-<os>@sha256:<digest>` reference."""
    match = re.fullmatch(r"hexpm/erlang:([0-9.]+)-[a-z0-9.-]+" + DIGEST, image)
    if not match:
        raise AssertionError(f"not a digest-pinned hexpm/erlang image: {image}")
    return match.group(1)


def agent_job():
    workflow = (ROOT / ".github" / "workflows" / "deploy.yml").read_text()
    return workflow.split("\n  agent-release:\n", 1)[1].split("\n  publish:\n", 1)[0]


class OtpFloorTest(unittest.TestCase):
    def test_the_floor_check_itself(self):
        self.assertTrue(at_floor("28.5.0.10"))
        self.assertTrue(at_floor("28.5.0.11"))
        self.assertTrue(at_floor("29.2"))
        self.assertTrue(at_floor("29.2.1"))
        self.assertTrue(at_floor("29.3"))
        self.assertTrue(at_floor("27.3.4.21"))
        # OTP's version tree (review L-a): a release on another branch is not
        # known to hold the fix, so a pin to one fails.
        self.assertFalse(at_floor("28.6"))
        self.assertFalse(at_floor("28.5.1"))
        self.assertFalse(at_floor("27.3.5"))
        self.assertFalse(at_floor("27.4"))
        self.assertFalse(at_floor("28.5.0.9"))
        self.assertFalse(at_floor("29.1.3"))
        self.assertFalse(at_floor("27.3.4.20"))
        self.assertFalse(at_floor("26.2.5"))

    def test_the_portal_release_builder_is_at_the_floor(self):
        script = (ROOT / "ops" / "build-release.sh").read_text()
        builders = re.findall(r"(?m)^BUILDER=(\S+)$", script)
        self.assertEqual(len(builders), 1, builders)
        otp = hexpm_otp(builders[0])
        self.assertTrue(at_floor(otp), f"build-release.sh builds on OTP {otp}")
        # A release links against the builder's glibc: both hosts are Ubuntu 24.04.
        self.assertIn("-ubuntu-noble-", builders[0])

    def test_the_agent_release_pins_an_otp_at_the_floor(self):
        job = agent_job()
        otp = re.search(r'otp-version: "([0-9.]+)"', job).group(1)
        self.assertTrue(at_floor(otp), f"agent-release builds on OTP {otp}")
        # A loose "28" resolves to whatever is newest on the runner's day.
        self.assertRegex(job, r"(?m)^\s+version-type: strict$")

    def test_the_agent_and_the_portal_release_share_one_otp(self):
        script = (ROOT / "ops" / "build-release.sh").read_text()
        builder = re.search(r"(?m)^BUILDER=(\S+)$", script).group(1)
        job = agent_job()
        self.assertEqual(re.search(r'otp-version: "([0-9.]+)"', job).group(1), hexpm_otp(builder))

    # A prebuilt Elixir (setup-beam's, hexpm/elixir's) carries modules a
    # pre-fix compiler built: both releases compile Elixir from source on the
    # fixed OTP, and check every beam's compiler before they ship.
    def test_both_releases_compile_elixir_on_the_fixed_otp_and_check_it(self):
        tag, commit = RELEASE_ELIXIR
        script = (ROOT / "ops" / "build-release.sh").read_text()
        job = agent_job()
        otp = hexpm_otp(re.search(r"(?m)^BUILDER=(\S+)$", script).group(1))
        compiler = COMPILERS[otp.split(".")[0]]
        for name, text in (("build-release.sh", script), ("agent-release", job)):
            self.assertRegex(text, rf"ELIXIR_TAG(=|: ){re.escape(tag)}\n", name)
            self.assertRegex(text, rf"ELIXIR_COMMIT(=|: ){commit}\n", name)
            self.assertRegex(text, rf"MIN_COMPILER(=|: ){re.escape(compiler)}\n", name)
            self.assertIn('build-elixir.sh "$ELIXIR_TAG" "$ELIXIR_COMMIT" ', text, name)
            self.assertRegex(text, r'check-release-compiler\.exs _build/prod/rel/\w+ "\$MIN_COMPILER"', name)
        self.assertNotRegex(job, r"(?m)^\s+elixir-version:", "setup-beam would install a prebuilt Elixir")

    @unittest.skipUnless(shutil.which("elixirc") and shutil.which("elixir"), "needs Elixir")
    def test_the_compiler_check_fails_below_its_floor(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ebin = root / "rel" / "lib" / "elixir-0" / "ebin"
            ebin.mkdir(parents=True)
            (root / "enum.ex").write_text("defmodule Enum do\n  def x, do: 1\nend\n")
            subprocess.run(["elixirc", "--ignore-module-conflict", "-o", str(ebin), str(root / "enum.ex")],
                           check=True, capture_output=True, timeout=120)
            here = subprocess.run(
                ["erl", "-noshell", "-eval",
                 'application:load(compiler), {ok, V} = application:get_key(compiler, vsn), '
                 'io:format("~s", [V]), halt().'],
                check=True, capture_output=True, text=True, timeout=60).stdout
            check = ROOT / "ops" / "check-release-compiler.exs"

            def run(floor):
                return subprocess.run(["elixir", str(check), str(root / "rel"), floor],
                                      capture_output=True, text=True, timeout=120)

            self.assertEqual(run(here).returncode, 0, run(here).stderr)

            # Re-review L-b: only the floor's own series, in OTP's version
            # tree. A compiler of a later series (10.0.x against a 9.0.6.5
            # floor) or on another branch (9.0.7 against 9.0.6.5) is not
            # known to hold the fix.
            major = int(here.split(".")[0])
            for floor in (f"{major - 1}.0", here.rsplit(".", 1)[0] + ".0.1"
                          if here.count(".") >= 2 else f"{major}.0.0.1"):
                other = run(floor)
                self.assertEqual(other.returncode, 1, f"{here} against {floor}")
                self.assertIn("not known to hold", other.stderr)

            failed = run(here + ".1")
            self.assertEqual(failed.returncode, 1)
            self.assertIn("not known to hold", failed.stderr)

            # A stripped beam has no compiler record: unknown fails.
            beam = str(next(ebin.glob("*.beam")))
            subprocess.run(["erl", "-noshell", "-eval",
                            f'{{ok, _}} = beam_lib:strip("{beam}"), halt().'],
                           check=True, capture_output=True, timeout=60)
            stripped = run(here)
            self.assertEqual(stripped.returncode, 1)
            self.assertIn("compiler unknown", stripped.stderr)

    # Re-review L-d: a change of the Elixir/OTP pair (an OTP-only bump
    # included) leaves no beam an older compiler built in _build/prod.
    def test_a_new_toolchain_wipes_the_release_build_dir(self):
        stamp_script = ROOT / "ops" / "release-stamp.sh"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            elixir = root / "elixir"
            elixir.mkdir()
            (elixir / ".ncc-built").write_text("v1.20.5 abc 28.5.0.10\n")
            build = root / "_build" / "prod"

            def run(action):
                return subprocess.run(["bash", str(stamp_script), action, str(elixir), str(build)],
                                      capture_output=True, text=True, timeout=10)

            # A build dir from before the stamp existed is wiped.
            (build / "lib" / "x").mkdir(parents=True)
            self.assertEqual(run("check").returncode, 0)
            self.assertFalse(build.exists())

            # Recorded after a release, it is kept while the pair holds.
            (build / "lib" / "x").mkdir(parents=True)
            self.assertEqual(run("record").returncode, 0)
            self.assertEqual(run("check").returncode, 0)
            self.assertTrue((build / "lib" / "x").exists())

            # An OTP-only bump changes the stamp: wiped.
            (elixir / ".ncc-built").write_text("v1.20.5 abc 28.5.0.11\n")
            self.assertEqual(run("check").returncode, 0)
            self.assertFalse(build.exists())

            # No Elixir stamp at all is an error, never a silent keep.
            (elixir / ".ncc-built").unlink()
            self.assertNotEqual(run("check").returncode, 0)

        script = (ROOT / "ops" / "build-release.sh").read_text()
        self.assertIn('bash ops/release-stamp.sh check "$ELIXIR_HOME" _build/prod', script)
        self.assertIn('bash ops/release-stamp.sh record "$ELIXIR_HOME" _build/prod', script)

    # The integration run can use images of its own, so a run on a build
    # host never retags the images that host's production builds use.
    def test_the_integration_run_takes_its_own_image_names(self):
        out = subprocess.run(
            ["make", "-n", "test-integration", "WORKER_IMAGE=ncc-worker:it", "TOOLCHAIN_SUFFIX=-it"],
            cwd=ROOT, check=True, capture_output=True, text=True, timeout=10).stdout
        self.assertIn("NCC_DOCKER_IMAGE=ncc-worker:it NCC_IT_TOOLCHAIN_SUFFIX=-it mix test", out)
        self.assertIn("check_images.sh ncc-worker:it ncc-worker:elixir-1.20-otp-29-it "
                      "ncc-worker:elixir-1.19-otp-28-it", out)
        tests = ROOT / "apps" / "portal" / "test" / "portal" / "workers"
        for name in ("toolchain_integration_test.exs", "toolchain_rule2_integration_test.exs",
                     "toolchain_config_variants_integration_test.exs"):
            self.assertIn('System.get_env("NCC_IT_TOOLCHAIN_SUFFIX", "")', (tests / name).read_text(), name)

    def test_both_releases_keep_the_compiler_record(self):
        mix = (ROOT / "mix.exs").read_text()
        self.assertEqual(mix.count('strip_beams: [keep: ["CInf"]]'), 2)

    def test_every_toolchain_image_is_at_the_floor(self):
        out = subprocess.run(["make", "-s", "toolchain-pairs"], cwd=ROOT, check=True,
                             capture_output=True, text=True, timeout=10).stdout.split()
        self.assertTrue(out)
        for entry in out:
            tag, base, *elixir = entry.split("=")
            match = re.fullmatch(r"ncc-worker:elixir-(\d+\.\d+)-otp-(\d+)", tag)
            self.assertTrue(match, tag)
            minor, major = match.groups()
            base_otp = re.fullmatch(r"hexpm/erlang:([0-9.]+)-debian-bookworm-\d+-slim" + DIGEST, base)
            self.assertTrue(base_otp, f"{tag}: not a pinned hexpm/erlang bookworm slim base: {base}")
            otp = base_otp.group(1)
            self.assertTrue(at_floor(otp), f"{tag} builds on OTP {otp}")
            self.assertEqual(otp.split(".")[0], major, tag)
            # The Elixir build matches the tag's minor and the base's major.
            self.assertEqual(len(elixir), 1, f"{tag} names no Elixir build")
            build = re.fullmatch(r"v(\d+\.\d+)\.\d+-otp-(\d+)", elixir[0])
            self.assertTrue(build, elixir[0])
            self.assertEqual(build.groups(), (minor, major), tag)
            # And the Dockerfile pins its commit.
            dockerfile = (ROOT / "apps" / "ncc_worker" / "Dockerfile.toolchain").read_text()
            self.assertRegex(dockerfile, rf"\n\s+{re.escape(elixir[0])}\) commit=[0-9a-f]{{40}} ;;")


if __name__ == "__main__":
    unittest.main()
