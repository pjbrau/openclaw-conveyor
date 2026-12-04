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


def run(conclusions, rollup_state="SUCCESS"):
    nodes = [{"__typename": "CheckRun", "name": f"c{i}", "status": "COMPLETED", "conclusion": c}
             for i, c in enumerate(conclusions)]
    pr = {"number": 1, "title": "t", "url": "u", "headRefName": "b", "headRefOid": "a", "mergeStateStatus": "CLEAN",
          "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": rollup_state, "contexts": {"nodes": nodes}}}}]},
          "reviews": {"nodes": [{"author": {"login": "copilot-pull-request-reviewer"}}]},
          "reviewThreads": {"nodes": []}}
    payload = json.dumps({"data": {"repository": {"pullRequest": pr}}})
    with tempfile.TemporaryDirectory() as tmp:
        gh = Path(tmp, "gh")
        gh.write_text(f"#!{sys.executable}\nprint({payload!r})\n")
        gh.chmod(0o755)
        env = {**os.environ, "PATH": f"{tmp}:/usr/bin:/bin", "ROUTER_CONVEYOR_STATE_DIR": f"{tmp}/s"}
        r = subprocess.run(["bash", str(SCRIPT), "classify", "1"], env=env, capture_output=True, text=True, timeout=60)
        assert r.returncode == 0, r.stderr
        return json.loads(r.stdout)["state"]


class RouterMergeGateTest(unittest.TestCase):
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
