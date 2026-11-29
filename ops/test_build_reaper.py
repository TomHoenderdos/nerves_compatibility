"""Check the root build reaper against a fake cgroup tree and systemd."""

from pathlib import Path
import re
import subprocess
import tempfile
import unittest


HELPER = Path(__file__).with_name("build-reaper.sh")
SRC = Path(__file__).resolve().parent.parent
OLD, YOUNG, OTHER = "a" * 64, "b" * 64, "c" * 64
# Either side of the default limit: 2 h 6 min and 2 h 4 min.
PAST, WITHIN = "d" * 64, "e" * 64
NOW = 1_800_000_000
# systemctl stands in for systemd: unix stamps, as `--timestamp=unix`
# prints them. reaper_now is the real `date +%s` unless NOW_OVERRIDE.
HARNESS = r'''
set -uo pipefail
source "$HELPER"
reaper_cgroup_root=$ROOT
systemctl() {
  if [[ $* == "show -P LoadState ncc-builds.slice" ]]; then
    echo "${LOAD_STATE-loaded}"
    return 0
  fi
  echo "systemctl $*" >> "$EVENTS"
  case $* in
    *"docker-$OLD.scope") echo "@$(( NOW - 3 * 3600 ))" ;;
    *"docker-$YOUNG.scope") echo "@$(( NOW - 3600 ))" ;;
    *"docker-$OTHER.scope") echo "" ;;
    *"docker-$PAST.scope") echo "@$(( NOW - 7560 ))" ;;
    *"docker-$WITHIN.scope") echo "@$(( NOW - 7440 ))" ;;
  esac
}
date() { echo "$NOW"; }
reaper_main
'''


class BuildReaperTest(unittest.TestCase):
    def reap(self, scopes, **env):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for scope in scopes:
                (root / scope).mkdir(parents=True)
                (root / scope / "cgroup.kill").write_text("")
            events = root / "events"
            result = subprocess.run(
                ["bash", "-c", HARNESS],
                env={"PATH": "/usr/bin:/bin", "HELPER": str(HELPER), "ROOT": str(root),
                     "EVENTS": str(events), "OLD": OLD, "YOUNG": YOUNG, "OTHER": OTHER,
                     "PAST": PAST, "WITHIN": WITHIN, "NOW": str(NOW), **env},
                capture_output=True, text=True, timeout=10,
            )
            self.killed = sorted(
                str(path.parent.relative_to(root)) for path in root.rglob("cgroup.kill")
                if path.read_text() == "1\n")
            self.asked = events.read_text().splitlines() if events.exists() else []
            return result

    def test_kills_only_build_scopes_past_the_ceiling(self):
        scopes = [f"ncc.slice/ncc-builds.slice/docker-{OLD}.scope",
                  f"ncc.slice/ncc-builds.slice/docker-{YOUNG}.scope"]
        result = self.reap(scopes)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.killed, [scopes[0]])
        self.assertIn(OLD[:12], result.stdout)
        self.assertIn("scanned 2 build container scopes in 1 slice(s), killed 1", result.stdout)
        # Wall clock against wall clock: the unix form of the start stamp.
        self.assertIn(f"systemctl show -P ActiveEnterTimestamp --timestamp=unix docker-{OLD}.scope",
                      self.asked)

    def test_a_slice_at_the_cgroup_root_is_found_too(self):
        result = self.reap([f"ncc-builds.slice/docker-{OLD}.scope"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.killed, [f"ncc-builds.slice/docker-{OLD}.scope"])

    # The system dockerd's containers are docker-<id>.scope as well.
    def test_never_touches_a_scope_outside_the_build_slice(self):
        scopes = ["ncc.slice/ncc-builds.slice",
                  f"system.slice/docker-{OLD}.scope",
                  f"ncc.slice/other.slice/docker-{OLD}.scope",
                  f"ncc.slice/ncc-builds.slice/inner/docker-{OLD}.scope",
                  "ncc.slice/ncc-builds.slice/docker-1234.scope",
                  f"ncc.slice/ncc-builds.slice/buildkit-{OLD}.scope"]
        result = self.reap(scopes)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.killed, [])
        self.assertEqual(self.asked, [])

    def test_a_scope_systemd_cannot_date_is_left_alone(self):
        result = self.reap([f"ncc.slice/ncc-builds.slice/docker-{OTHER}.scope"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.killed, [])
        self.assertIn("skipping", result.stderr)

    def test_the_age_limit_is_configurable_but_not_below_an_hour(self):
        scopes = [f"ncc.slice/ncc-builds.slice/docker-{YOUNG}.scope"]
        self.reap(scopes, NCC_REAPER_MAX_AGE_SECONDS="3600")
        self.assertEqual(self.killed, [])
        for bad in ("60", "2h", "-1"):
            result = self.reap(scopes, NCC_REAPER_MAX_AGE_SECONDS=bad)
            self.assertNotEqual(result.returncode, 0, bad)
            self.assertEqual(self.killed, [], bad)

    def test_an_empty_build_slice_succeeds_and_says_so(self):
        result = self.reap(["ncc.slice/ncc-builds.slice"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(),
                         "scanned 0 build container scopes in 1 slice(s), killed 0")

    # A host without the slice (docker-ncc's cgroup parent unset, or another
    # layout) would otherwise pass every run while protecting nothing.
    # systemd creates the slice's cgroup with its first scope, so an idle
    # builder after boot has a declared slice and no cgroup for it.
    def test_a_declared_slice_with_no_cgroup_yet_is_idle(self):
        result = self.reap([f"system.slice/docker-{OLD}.scope"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(),
                         "scanned 0 build container scopes: ncc-builds.slice not active")
        self.assertEqual(self.killed, [])

    # A host whose systemd does not know the slice would otherwise pass
    # every run while protecting nothing.
    def test_an_undeclared_slice_fails_loudly(self):
        for state in ("not-found", "masked", ""):
            result = self.reap([f"system.slice/docker-{OLD}.scope"], LOAD_STATE=state)
            self.assertEqual(result.returncode, 3, state)
            self.assertIn("not a loaded systemd unit", result.stderr)
            self.assertEqual(self.killed, [], state)

    def test_a_systemd_without_unix_timestamps_kills_nothing(self):
        scopes = [f"ncc.slice/ncc-builds.slice/docker-{OLD}.scope"]
        harness = HARNESS.replace('echo "@$(( NOW - 3 * 3600 ))"',
                                  'echo "Tue 2026-11-04 21:53:17 CET"')
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / scopes[0]).mkdir(parents=True)
            (root / scopes[0] / "cgroup.kill").write_text("")
            result = subprocess.run(
                ["bash", "-c", harness],
                env={"PATH": "/usr/bin:/bin", "HELPER": str(HELPER), "ROOT": str(root),
                     "EVENTS": str(root / "events"), "OLD": OLD, "YOUNG": YOUNG,
                     "OTHER": OTHER, "NOW": str(NOW)},
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual((root / scopes[0] / "cgroup.kill").read_text(), "")
        self.assertIn("skipping", result.stderr)

    # A wedged container dies a few minutes after its job gave up on it,
    # not half an hour later.
    def test_by_default_a_scope_dies_five_minutes_past_the_wall_clock(self):
        scopes = [f"ncc.slice/ncc-builds.slice/docker-{PAST}.scope",
                  f"ncc.slice/ncc-builds.slice/docker-{WITHIN}.scope"]
        result = self.reap(scopes)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.killed, [scopes[0]])

    # The default is past Portal.Builder's wall clock plus the longest
    # Portal.Builder.Stop takes to give up on a container (its docker
    # deadlines), so the reaper only ends a container that no job waits for
    # and that docker could not kill. One timer interval later the container
    # is dead: a few minutes after its job, and before
    # Portal.Builder.Stop.overdue_limit_ms/0 reports it as one the reaper missed.
    def test_the_default_limit_sits_between_the_portals_stop_and_its_overdue_report(self):
        text = HELPER.read_text()
        default = int(text.split("NCC_REAPER_MAX_AGE_SECONDS:-", 1)[1].split("}", 1)[0])
        interval = int(text.split("OnUnitActiveSec=", 1)[1].split("min", 1)[0]) * 60
        builder = (SRC / "apps/portal/lib/portal/builder.ex").read_text()
        wall = int(builder.split("@total_timeout_ms :timer.hours(", 1)[1].split(")", 1)[0]) * 3600
        stop = (SRC / "apps/portal/lib/portal/builder/stop.ex").read_text()

        def stop_ms(key):
            return int(re.search(rf"\b{key}: ([0-9_]+)", stop).group(1).replace("_", ""))

        # ps, kill, the wait, and the wait's last ps and poll.
        give_up = (2 * stop_ms("cmd_timeout_ms") + stop_ms("kill_timeout_ms")
                   + stop_ms("wait_ms") + stop_ms("poll_ms")) // 1000
        grace = int(stop.split("@overdue_grace_ms :timer.minutes(", 1)[1].split(")", 1)[0]) * 60
        self.assertGreater(default, wall + give_up)
        self.assertLessEqual(default + interval - wall, 10 * 60)
        self.assertLess(default + interval, wall + grace)

if __name__ == "__main__":
    unittest.main()
