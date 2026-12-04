"""Pin the precompiled root gates in CI.

The committed root chain (apps/portal/priv/precompiled/roots) must verify on
every test run, which warns below 90 days of the newest root's expiry and
fails below 7, so main cannot deploy a portal whose root is about to die. A
scheduled daily run fails below 30 days, which emails the maintainer.
"""

from pathlib import Path
import unittest

WORKFLOWS = Path(__file__).resolve().parent.parent / ".github" / "workflows"
VERIFY = "elixir ops/precompiled-root.exs verify --dir apps/portal/priv/precompiled/roots --warn-days 90"


class PrecompiledRootGates(unittest.TestCase):
    def test_every_test_run_verifies_and_gates_at_seven_days(self):
        text = (WORKFLOWS / "deploy.yml").read_text()
        self.assertIn(VERIFY + " $gate", text)
        self.assertIn('gate="--fail-days 7"', text)
        self.assertIn('gate="--fail-days 0 --allow-expired"', text)
        self.assertIn("vars.PRECOMPILED_ROOT_EXPIRY_GATE", text)

    def test_a_daily_scheduled_run_fails_at_thirty_days(self):
        text = (WORKFLOWS / "precompiled-root.yml").read_text()
        self.assertIn("schedule:", text)
        self.assertIn(VERIFY + " --fail-days 30", text)
        self.assertNotIn("PRECOMPILED_ROOT_EXPIRY_GATE", text)
        self.assertNotIn("--allow-expired", text)


if __name__ == "__main__":
    unittest.main()
