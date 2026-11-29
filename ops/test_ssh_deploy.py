"""Verify the detached deploy, jump-host configuration and credential cleanup with a fake ssh.

The fake ssh runs each command string the way a host's shell would, here, so the
start and poll commands the script sends are the ones under test. A fake deploy.sh
records how it was started and goes on only once a poll came, so a start that
waited for the deploy would never return.
"""

import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time
from types import SimpleNamespace
import unittest


SCRIPT = Path(__file__).with_name("ssh-deploy.sh")
SHA = "a" * 40

FAKE_SSH = r"""#!/usr/bin/env python3
import json, os, stat, sys
from pathlib import Path
args, flags, config = sys.argv[1:], [], None
while args and args[0].startswith("-"):
    flag = args.pop(0)
    flags.append(flag)
    if flag == "-F":
        config = Path(args.pop(0))
host, command = args[0], " ".join(args[1:])
with open(os.environ["SSH_TEST_CALLS"], "a") as calls:
    calls.write(json.dumps({
        "flags": flags, "host": host, "command": command, "config": config.read_text(),
        "key_modes": sorted(stat.S_IMODE(p.stat().st_mode) for p in config.parent.glob("*key")),
        "sid": os.getsid(0),
    }) + "\n")
status = int(os.environ["SSH_STATUS"])
if status:
    sys.exit(status)
if command.startswith("tail "):
    failures = Path(os.environ["SSH_TEST_FAILURES"])
    failed = int(failures.read_text()) if failures.exists() else 0
    if failed < int(os.environ["SSH_FAIL_POLLS"]):
        failures.write_text(str(failed + 1))
        sys.exit(255)
    hangs = Path(os.environ["SSH_TEST_FAILURES"] + ".hangs")
    hung = int(hangs.read_text()) if hangs.exists() else 0
    if hung < int(os.environ["SSH_HANG_POLLS"]):
        hangs.write_text(str(hung + 1))
        os.execvp("sleep", ["sleep", "30"])
    Path(os.environ["SSH_TEST_GO"]).touch()
# sshd hands the command a pipe; -n closes its other end at once.
channel, other_end = os.pipe()
os.close(other_end)
os.dup2(channel, 0)
os.execvp("bash", ["bash", "-c", command])
"""

FAKE_DEPLOY = r"""#!/usr/bin/env python3
import json, os, signal, stat, sys, time
from pathlib import Path
def stopped(*_):
    print("deploy: stopped", flush=True)
    sys.exit(143)
signal.signal(signal.SIGTERM, stopped)
root = Path(__file__).parent
null, stdin = os.stat(os.devnull), os.fstat(0)
(root / "deploy.json").write_text(json.dumps({
    "args": sys.argv[1:], "sid": os.getsid(0), "pgid": os.getpgid(0),
    "stdin_is_null": stat.S_ISCHR(stdin.st_mode) and stdin.st_rdev == null.st_rdev,
}))
print("deploy: draining", flush=True)
deadline = time.monotonic() + 10
while not (root / "go").exists():
    if time.monotonic() > deadline:
        print("deploy: no poll came", flush=True)
        sys.exit(99)
    time.sleep(0.05)
print("deploy: activated", end="" if os.environ.get("FAKE_DEPLOY_NO_NEWLINE") else "\n", flush=True)
if os.environ.get("FAKE_DEPLOY_HANG"):
    deadline = time.monotonic() + 30
    while not (root / "stop").exists() and time.monotonic() < deadline:
        time.sleep(0.05)
sys.exit(int(os.environ.get("FAKE_DEPLOY_STATUS", "0")))
"""

# Linux has all three; stock macOS has none.
FAKE_SETSID = r"""#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
if args[:1] == ["-f"]:
    args = args[1:]
    if os.fork():
        sys.exit(0)
os.setsid()
os.execvp(args[0], args)
"""

FAKE_FLOCK = r"""#!/usr/bin/env python3
import fcntl, sys
args, mode = sys.argv[1:], fcntl.LOCK_EX
if args[:1] == ["-n"]:
    args, mode = args[1:], mode | fcntl.LOCK_NB
try:
    fcntl.flock(int(args[0]), mode)
except BlockingIOError:
    sys.exit(1)
"""

FAKE_TIMEOUT = r"""#!/usr/bin/env python3
import subprocess, sys
args, grace = sys.argv[1:], 1.0
if args[0] == "-k":
    grace, args = float(args[1]), args[2:]
child = subprocess.Popen(args[1:])
try:
    sys.exit(child.wait(timeout=float(args[0])))
except subprocess.TimeoutExpired:
    child.terminate()
    try:
        child.wait(timeout=grace)
    except subprocess.TimeoutExpired:
        child.kill()
    sys.exit(124)
"""


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)


class SshDeploymentTest(unittest.TestCase):
    def run_ssh(self, role, hold_lock=False, during=None, prepare=None, **overrides):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            if prepare:
                prepare(root)
            runner = root / "runner"
            runner.mkdir()
            fakes = root / "bin"
            fakes.mkdir()
            executable(fakes / "ssh", FAKE_SSH)
            for name, text in (("setsid", FAKE_SETSID), ("flock", FAKE_FLOCK),
                               ("timeout", FAKE_TIMEOUT)):
                if shutil.which(name) is None:
                    executable(fakes / name, text)
            executable(root / "deploy.sh", FAKE_DEPLOY)
            calls = root / "calls"
            env = {
                **os.environ,
                "PATH": f"{fakes}{os.pathsep}{os.environ['PATH']}",
                "SSH_TEST_CALLS": str(calls), "SSH_TEST_FAILURES": str(root / "failures"),
                "SSH_TEST_GO": str(root / "go"), "SSH_STATUS": "0", "SSH_FAIL_POLLS": "0",
                "SSH_HANG_POLLS": "0",
                "RUNNER_TEMP": str(runner), "GITHUB_SHA": SHA,
                "DEPLOY_HOST": "portal.example.test", "BUILDER_HOST": "builder.example.test",
                "DEPLOY_SSH_KEY": "synthetic-portal-key",
                "BUILDER_DEPLOY_SSH_KEY": "synthetic-builder-key",
                "DEPLOY_KNOWN_HOSTS": "synthetic-known-hosts",
                "NCC_REMOTE_DEPLOY": str(root / "deploy.sh"),
                "NCC_DEPLOY_LOG_DIR": str(root / "logs"), "NCC_DEPLOY_LOCK": str(root / "deploy.lock"),
                "NCC_DEPLOY_POLL_SECONDS": "0",
                **overrides,
            }
            with open(root / "deploy.lock", "w") as lock:
                if hold_lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                script = subprocess.Popen(["bash", str(SCRIPT), role], env=env, text=True,
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                try:
                    if during:
                        during(root)
                    stdout, stderr = script.communicate(timeout=30)
                finally:
                    if script.poll() is None:
                        script.kill()
                        script.communicate()
                result = SimpleNamespace(returncode=script.returncode, stdout=stdout, stderr=stderr)
            self.finish_deploy(root)
            self.assertEqual(list(runner.iterdir()), [], "temporary credentials leaked")
            deploy = root / "deploy.json"
            logs = root / "logs"
            return SimpleNamespace(
                result=result,
                logs=sorted(str(p.relative_to(logs)) for p in logs.rglob("*") if p.is_file()),
                calls=[json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else [],
                deploy=json.loads(deploy.read_text()) if deploy.exists() else None,
            )

    # Lets a deploy the script left running end before its directory goes.
    def finish_deploy(self, root):
        (root / "go").touch()
        (root / "stop").touch()
        for log in (root / "logs").glob(f"*-{SHA}-*.log"):
            deadline = time.monotonic() + 15
            while "DEPLOY_EXIT=" not in log.read_text() and time.monotonic() < deadline:
                time.sleep(0.05)

    def polls(self, run):
        return [call for call in run.calls if call["command"].startswith("tail ")]

    def starts(self, run):
        return [call for call in run.calls if "setsid -f nohup" in call["command"]]

    def test_the_deploy_runs_detached_and_its_exit_code_is_the_jobs(self):
        run = self.run_ssh("builder", FAKE_DEPLOY_STATUS="7")
        self.assertEqual(run.result.returncode, 7, run.result.stderr)
        self.assertIn("deploy.sh exited 7", run.result.stderr)
        self.assertEqual(run.deploy["args"], [SHA, "builder"])
        self.assertTrue(run.deploy["stdin_is_null"])
        [start] = self.starts(run)
        self.assertNotEqual(run.deploy["sid"], start["sid"], "the deploy shares the ssh session")
        out = run.result.stdout
        self.assertLess(out.index("deploy: draining\n"), out.index("deploy: activated\n"))
        self.assertNotIn("no poll came", out)
        self.assertNotIn("DEPLOY_EXIT", out)
        # The pid the log names leads the deploy's process group.
        self.assertIn(f"\nDEPLOY_PID={run.deploy['sid']}\n", out)
        self.assertEqual(run.deploy["pgid"], run.deploy["sid"])

    # The way to stop a detached deploy: TERM its process group. The deploy's
    # own handler runs, and the shell around it still reports the exit.
    def test_a_deploy_stopped_by_its_process_group_reports_its_exit(self):
        def stop(root):
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                text = "".join(log.read_text() for log in (root / "logs").glob("*.log"))
                found = re.search(r"^DEPLOY_PID=(\d+)$", text, re.M)
                if found and "deploy: activated" in text:
                    os.killpg(int(found.group(1)), signal.SIGTERM)
                    return
                time.sleep(0.05)
            self.fail("the deploy never named its pid")

        run = self.run_ssh("builder", during=stop, FAKE_DEPLOY_HANG="1")
        self.assertEqual(run.result.returncode, 143, run.result.stderr)
        self.assertIn("deploy: stopped\n", run.result.stdout)
        self.assertIn("deploy.sh exited 143", run.result.stderr)

    # Appended to that last line, the exit would never match, and the job
    # would wait out the deploy's whole bound.
    def test_last_output_without_a_newline_still_ends_the_wait(self):
        run = self.run_ssh("portal", FAKE_DEPLOY_NO_NEWLINE="1", FAKE_DEPLOY_STATUS="3",
                           NCC_DEPLOY_WAIT_SECONDS="5")
        self.assertEqual(run.result.returncode, 3, run.result.stderr)
        self.assertIn("deploy: activated\n", run.result.stdout)
        self.assertNotIn("DEPLOY_EXIT", run.result.stdout)

    def test_builder_calls_jump_with_keepalives_and_strict_verification(self):
        run = self.run_ssh("builder")
        self.assertEqual(run.result.returncode, 0, run.result.stderr)
        self.assertEqual(run.calls[0]["command"], "true")
        self.assertGreater(len(run.calls), 2)
        for call in run.calls:
            self.assertEqual(call["host"], "builder")
            self.assertIn("-n", call["flags"])
            for line in ("ProxyJump portal", "StrictHostKeyChecking yes", "ServerAliveInterval 15",
                         "ServerAliveCountMax 4", "ConnectTimeout 60"):
                self.assertIn(line, call["config"])
            self.assertEqual(call["key_modes"], [0o600, 0o600])

    def test_portal_runs_the_configured_remote_script_detached(self):
        run = self.run_ssh("portal")
        self.assertEqual(run.result.returncode, 0, run.result.stderr)
        self.assertEqual(run.deploy["args"], [SHA])
        self.assertEqual(len(self.starts(run)), 1)
        for call in run.calls:
            self.assertEqual(call["host"], "portal")
            self.assertNotIn("ProxyJump", call["config"])
            self.assertIn("ConnectTimeout 15", call["config"])
            self.assertIn("ServerAliveInterval 15", call["config"])
            self.assertEqual(call["key_modes"], [0o600])

    def test_a_failed_start_cleans_up(self):
        run = self.run_ssh("portal", SSH_STATUS="255")
        self.assertEqual(run.result.returncode, 255)
        self.assertEqual(len(run.calls), 1)
        self.assertIsNone(run.deploy)

    def test_a_poll_that_fails_once_is_retried(self):
        run = self.run_ssh("portal", SSH_FAIL_POLLS="1")
        self.assertEqual(run.result.returncode, 0, run.result.stderr)
        self.assertIn("failed (1 of 5); retrying", run.result.stderr)
        self.assertGreaterEqual(len(self.polls(run)), 2)
        self.assertEqual(len(self.starts(run)), 1)
        self.assertIn("deploy: activated\n", run.result.stdout)

    # A live connection whose `tail` never returns: keepalives do not end
    # it, the call's own bound does, and it counts as a failed poll.
    def test_a_poll_that_hangs_is_cut_off_and_retried(self):
        started = time.monotonic()
        run = self.run_ssh("portal", SSH_HANG_POLLS="1", NCC_DEPLOY_SSH_SECONDS="1")
        self.assertEqual(run.result.returncode, 0, run.result.stderr)
        self.assertIn("failed (1 of 5); retrying", run.result.stderr)
        self.assertIn("deploy: activated\n", run.result.stdout)
        self.assertLess(time.monotonic() - started, 15)

    # However long a call may take, a hung poll ends by the deadline.
    def test_hung_polls_never_outlive_the_deadline(self):
        started = time.monotonic()
        run = self.run_ssh("portal", SSH_HANG_POLLS="99", NCC_DEPLOY_WAIT_SECONDS="2")
        self.assertEqual(run.result.returncode, 124, run.result.stderr)
        self.assertIn("no DEPLOY_EXIT from the portal host within 2s", run.result.stderr)
        self.assertLess(time.monotonic() - started, 10)

    def test_polls_that_keep_failing_give_up_and_leave_the_deploy_running(self):
        run = self.run_ssh("portal", SSH_FAIL_POLLS="99")
        self.assertEqual(run.result.returncode, 255)
        self.assertIn("lost contact with the portal host", run.result.stderr)
        self.assertEqual(len(self.polls(run)), 5)
        self.assertEqual(len(self.starts(run)), 1)

    def test_a_deploy_that_never_writes_its_exit_times_out(self):
        run = self.run_ssh("portal", FAKE_DEPLOY_HANG="1",
                           NCC_DEPLOY_WAIT_SECONDS="2", NCC_DEPLOY_POLL_SECONDS="1")
        self.assertEqual(run.result.returncode, 124)
        self.assertIn("no DEPLOY_EXIT from the portal host within 2s", run.result.stderr)
        self.assertIn("deploy: activated\n", run.result.stdout)

    def test_a_deploy_holding_the_lock_keeps_ci_out(self):
        run = self.run_ssh("builder", hold_lock=True)
        self.assertEqual(run.result.returncode, 1)
        self.assertIn("another deployment is running", run.result.stdout)
        self.assertIsNone(run.deploy)

    # Only this script's own old logs go: never another file in the
    # directory, nor anything below it, however old.
    def test_only_old_deploy_logs_are_cleaned_up(self):
        old = time.time() - 40 * 86400
        names = ("portal-old.log", "builder-old.log", "other.log", "sub/portal-deep.log",
                 "portal-recent.log")

        def prepare(root):
            for name in names:
                path = root / "logs" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("x\n")
                if "recent" not in name:
                    os.utime(path, (old, old))

        run = self.run_ssh("portal", prepare=prepare)
        self.assertEqual(run.result.returncode, 0, run.result.stderr)
        self.assertEqual([name for name in run.logs if SHA not in name],
                         ["other.log", "portal-recent.log", "sub/portal-deep.log"])

    # A lock that cannot even be opened (a read-only /run) is not another
    # deployment, and the log says which it was.
    def test_a_lock_that_cannot_be_opened_says_so(self):
        run = self.run_ssh("builder", NCC_DEPLOY_LOCK="/nonexistent-ncc-test/deploy.lock")
        self.assertEqual(run.result.returncode, 1)
        self.assertIn("cannot open the deploy lock /nonexistent-ncc-test/deploy.lock", run.result.stdout)
        self.assertNotIn("another deployment is running", run.result.stdout)
        self.assertIsNone(run.deploy)

    # No path in the repository to fall back to: without the secret, nothing runs.
    def test_a_missing_or_odd_remote_script_never_reaches_ssh(self):
        for value in ("", "deploy.sh", "/srv/../etc/deploy.sh", "/srv/x;reboot"):
            with self.subTest(value=value):
                run = self.run_ssh("portal", NCC_REMOTE_DEPLOY=value)
                self.assertNotEqual(run.result.returncode, 0)
                self.assertIn("NCC_REMOTE_DEPLOY", run.result.stderr)
                self.assertEqual(run.calls, [])

    # Too close to the worst case of the job's steps, the cap would end a
    # deploy that never finishes before the script could say why. Recomputed
    # from the scripts' own bounds, as deploy.yml's comment lists them; only
    # job setup (60 s) and a round of gh calls (45 s) are allowances.
    def test_the_deploy_job_cap_leaves_30_minutes_over_every_step(self):
        def number(pattern, text):
            return [int(n) for n in re.search(pattern, text).groups()]

        ops = SCRIPT.parent
        workflow = (ops.parent / ".github" / "workflows" / "deploy.yml").read_text()
        job = workflow[workflow.index("\n  deploy:\n"):]
        [cap] = number(r"timeout-minutes: (\d+)", job)
        script = SCRIPT.read_text()
        [builder_wait, portal_wait] = [int(n) for n in re.findall(r"NCC_DEPLOY_WAIT_SECONDS:-(\d+)", script)]
        [ssh] = number(r"NCC_DEPLOY_SSH_SECONDS:-(\d+)", script)
        [grace] = number(r"timeout -k (\d+)", script)
        [poll] = number(r"NCC_DEPLOY_POLL_SECONDS:-(\d+)", script)
        [attempts] = number(r"attempt >= (\d+)", script)
        [step] = number(r"sleep \$\(\(attempt \* (\d+)\)\)", script)
        checks = (ops / "wait-for-checks.sh").read_text()
        images = (ops / "wait-for-images.sh").read_text()
        [max_time] = number(r"--max-time (\d+)", job)
        [retries, delay] = number(r"--retry (\d+) --retry-delay (\d+)", job)

        call = ssh + grace
        last_poll = poll + 1 + grace
        probe = attempts * call + sum(i * step for i in range(1, attempts))
        steps = [
            60,
            sum(number(r"SECONDS \+ (\d+)", checks)) + sum(number(r"sleep (\d+)", checks)) + 45,
            call + portal_wait + last_poll,
            (retries + 1) * max_time + retries * delay,
            sum(number(r"NCC_IMAGES_WAIT_SECONDS:-(\d+)", images)) + sum(number(r"sleep (\d+)", images)) + 45,
            probe + call + builder_wait + last_poll,
        ]
        self.assertEqual(steps, [60, 1260, 3431, 205, 1260, 13231], "update deploy.yml's comment")
        self.assertLessEqual(cap, 360, "the hosted runner's maximum")
        self.assertGreaterEqual(cap * 60 - sum(steps), 30 * 60)

    def test_invalid_commit_host_or_wait_never_reaches_ssh(self):
        for overrides in ({"GITHUB_SHA": "main"}, {"BUILDER_HOST": "host\nProxyCommand unsafe"},
                          {"NCC_DEPLOY_WAIT_SECONDS": "4h"}, {"NCC_DEPLOY_LOG_DIR": "/var/log/x y"}):
            with self.subTest(overrides=overrides):
                run = self.run_ssh("builder", **overrides)
                self.assertNotEqual(run.result.returncode, 0)
                self.assertEqual(run.calls, [])


if __name__ == "__main__":
    unittest.main()
