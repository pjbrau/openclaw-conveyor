#!/usr/bin/env python3
"""router-conveyor.sh classify: merge_ready needs a check that succeeded.

Run: python3 -m unittest scripts/tests/test_router_merge_gate.py
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "router-conveyor.sh"


def call(command, conclusions, rollup_state="SUCCESS"):
    """Run one router-conveyor.sh command against a fake gh; return (result, gh argv log)."""
    nodes = [{"__typename": "CheckRun", "name": f"c{i}", "status": "COMPLETED", "conclusion": c}
             for i, c in enumerate(conclusions)]
    pr = {"number": 1, "title": "t", "url": "u", "headRefName": "test/b", "headRefOid": "a", "mergeStateStatus": "CLEAN",
          "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": rollup_state, "contexts": {"nodes": nodes}}}}]},
          "reviews": {"nodes": [{"author": {"login": "copilot-pull-request-reviewer"}}]},
          "reviewThreads": {"nodes": []}}
    payload = json.dumps({"data": {"repository": {"pullRequest": pr}}})
    with tempfile.TemporaryDirectory() as tmp:
        gh, log = Path(tmp, "gh"), Path(tmp, "gh.log")
        gh.write_text(f"#!{sys.executable}\nimport sys\n"
                      "args = sys.argv[1:3] if sys.argv[1] == 'api' else sys.argv[1:]\n"
                      f"open({str(log)!r}, 'a').write(' '.join(args) + '\\n')\n"
                      f"print({payload!r})\n")
        gh.chmod(0o755)
        env = {**os.environ, "PATH": f"{tmp}:/usr/bin:/bin", "ROUTER_CONVEYOR_STATE_DIR": f"{tmp}/s"}
        r = subprocess.run(["bash", str(SCRIPT), command, "1"], env=env, capture_output=True, text=True, timeout=60)
        return r, log.read_text().splitlines()


def run(conclusions, rollup_state="SUCCESS"):
    r, _ = call("classify", conclusions, rollup_state)
    assert r.returncode == 0, r.stderr
    return json.loads(r.stdout)["state"]


class RouterMergeGateTest(unittest.TestCase):
    def test_merge_refuses_a_cancelled_check(self):
        r, calls = call("merge", ["CANCELLED"], "FAILURE")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("ci_failed", r.stderr)
        self.assertFalse([c for c in calls if c.startswith("pr merge")], calls)

    def test_merge_pins_the_checked_head(self):
        r, calls = call("merge", ["SUCCESS"])
        self.assertEqual(r.returncode, 0, r.stderr)
        merges = [c for c in calls if c.startswith("pr merge")]
        self.assertEqual(len(merges), 1, calls)
        self.assertIn("--match-head-commit a", merges[0])

    def test_success_merges(self):
        self.assertEqual(run(["SUCCESS", "SKIPPED"]), "merge_ready")

    def test_only_skipped_or_neutral_does_not(self):
        self.assertEqual(run(["SKIPPED", "NEUTRAL"]), "ci_unproven")

    def test_no_contexts_does_not(self):
        self.assertEqual(run([]), "ci_unproven")

    def test_failing_rollup_beyond_the_page_fails(self):
        self.assertEqual(run(["SUCCESS"], "FAILURE"), "ci_failed")

    def test_pending_rollup_waits(self):
        self.assertEqual(run(["SUCCESS"], "PENDING"), "ci_pending")


if __name__ == "__main__":
    unittest.main()
