#!/usr/bin/env python3
"""The conveyor scripts against a fake gh/go and a local bare remote.

Run: python3 -m unittest discover -s scripts/tests
"""
import json
import sys
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from harness import World  # noqa: E402


class Case(unittest.TestCase):
    def setUp(self):
        self.w = World()
        self.addCleanup(self.w.close)


class CallersDirectoryTest(Case):
    """A script run from some other repository must leave it alone."""

    def setUp(self):
        super().setUp()
        self.other = self.w.root / "other"
        self.other_remote = self.w.root / "remote" / "someone" / "other.git"
        self.w.new_repo(self.other_remote, self.other)
        self.w.git(self.other, "checkout", "-q", "-b", "my-work")
        self.w.commit(self.other, "mine", "mine.txt")
        self.w.git(self.other, "push", "-q", "-u", "origin", "my-work")
        (self.other / "mine.txt").write_text("uncommitted\n")
        self.w.set(go_rc=1)  # what go does outside a Go module

    def assert_untouched(self):
        self.assertEqual(self.w.head(self.other), "my-work")
        self.assertEqual((self.other / "mine.txt").read_text(), "uncommitted\n")
        self.assertIn("my-work", self.w.heads(self.other_remote))

    def test_scripts_act_on_the_project_not_on_the_callers_repo(self):
        self.w.run("open-pr-with-review.sh", "t", cwd=self.other)
        self.w.run("start-slice.sh", "test/x", cwd=self.other)
        self.assert_untouched()
        self.assertEqual(self.w.head(), "test/x")

    def test_a_project_dir_with_another_origin_is_refused(self):
        for script, *args in (["open-pr-with-review.sh", "t"], ["start-slice.sh", "test/x"],
                              ["conveyor-next-action.sh"]):
            r = self.w.run(script, *args, ROUTER_PROXY_DIR=str(self.other))
            self.assertNotEqual(r.returncode, 0, script)
            self.assertIn("refusing to act", r.stderr, script)
        self.assert_untouched()

    def test_state_file_does_not_follow_the_callers_directory(self):
        r = self.w.run("router-conveyor.sh", "record-started", "5", cwd=self.other)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((self.w.proj / ".river" / "router-conveyor-state.json").exists())
        self.assertFalse((self.other / ".river").exists())


class NothingReachesMainTest(Case):
    def main_shas(self):
        return (self.w.git(self.w.proj, "rev-parse", "HEAD"),
                self.w.git(self.w.remote, "rev-parse", "main"))

    def test_a_refused_start_slice_leaves_head_where_it_was(self):
        for branch in ("test/a-coverage", "main"):
            if branch != "main":
                self.w.remote_branch(branch, ahead=True)
            self.w.git(self.w.proj, "checkout", "-q", "-B", "somewhere")
            before = self.main_shas()
            r = self.w.run("start-slice.sh", branch)
            self.assertNotEqual(r.returncode, 0, branch)
            self.assertEqual(self.w.head(), "somewhere", branch)
            self.assertEqual(self.main_shas(), before, branch)

    def test_finish_slice_refuses_on_main(self):
        (self.w.proj / "new_test.go").write_text("package main\n")
        before = self.main_shas()
        for branch in ("test/a-coverage", "main"):
            r = self.w.run("finish-slice.sh", branch, "test: x")
            self.assertNotEqual(r.returncode, 0, branch)
            self.assertEqual(self.main_shas(), before, branch)

    def test_finish_slice_commits_pushes_and_opens_the_pr(self):
        self.assertEqual(self.w.run("start-slice.sh", "test/a-coverage").returncode, 0)
        (self.w.proj / "new_test.go").write_text("package main\n")
        main = self.w.git(self.w.remote, "rev-parse", "main")
        r = self.w.run("finish-slice.sh", "test/a-coverage", "test: x")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('"pr": 41', r.stdout)
        self.assertIn("test/a-coverage", self.w.heads())
        self.assertEqual(self.w.git(self.w.remote, "rev-parse", "main"), main)
        self.assertTrue([c for c in self.w.calls() if c.startswith("pr create")])

    def test_the_oracle_skips_a_package_whose_branch_is_on_origin(self):
        self.w.remote_branch("test/internal-a-coverage", ahead=True)
        self.w.set(coverage={"internal/a": 10.0, "internal/b": 20.0},
                   branch_prs={"test/internal-a-coverage": [{"number": 3, "state": "OPEN"}]})
        r = self.w.run("conveyor-next-action.sh")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('"suggested_branch": "test/internal-b-coverage"', r.stdout)


class EmptyBranchTest(Case):
    ISSUES = [{"number": 7, "title": "feat: x", "body": "", "labels": [{"name": "feature"}]}]

    def oracle(self):
        r = self.w.run("conveyor-next-action.sh")
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_an_empty_branch_does_not_hide_its_issue(self):
        self.w.remote_branch("feat/issue-7")
        self.w.set(issues=self.ISSUES)
        self.assertEqual(self.oracle()["action"], "feature")
        r = self.w.run("start-slice.sh", "feat/issue-7")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_work_without_a_pr_gets_one_that_closes_the_issue(self):
        self.w.remote_branch("feat/issue-7", ahead=True)
        self.w.set(issues=self.ISSUES)
        action = self.oracle()
        self.assertEqual((action["action"], action.get("branch"), action.get("body")),
                         ("open-pr", "feat/issue-7", "Closes #7"))

    def test_a_pr_closed_by_a_human_is_not_reopened(self):
        self.w.remote_branch("feat/issue-7", ahead=True)
        tip = self.w.git(self.w.remote, "rev-parse", "feat/issue-7")
        self.w.set(issues=self.ISSUES,
                   branch_prs={"feat/issue-7": [{"number": 3, "state": "CLOSED", "headRefOid": tip}]})
        self.assertEqual(self.oracle()["action"], "nothing-to-do")

    def test_open_pr_refuses_an_empty_branch(self):
        self.w.git(self.w.proj, "checkout", "-q", "-b", "feat/issue-7")
        r = self.w.run("open-pr-with-review.sh", "feat: x")
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse([c for c in self.w.calls() if c.startswith("pr create")])

    def test_unpushed_local_commits_survive_a_restart(self):
        self.assertEqual(self.w.run("start-slice.sh", "feat/issue-7").returncode, 0)
        self.w.commit(self.w.proj, "never pushed", "wip.txt")
        lost = self.w.git(self.w.proj, "rev-parse", "HEAD")
        self.assertEqual(self.w.run("start-slice.sh", "feat/issue-7").returncode, 0)
        refs = self.w.git(self.w.proj, "for-each-ref", "--format=%(objectname)", "refs/conveyor-backup")
        self.assertIn(lost, refs)


class OtherPrsTest(Case):
    """Green and reviewed PRs: only the conveyor's own are acted on."""

    def open_prs(self, *prs):
        check = {"__typename": "CheckRun", "name": "c", "status": "COMPLETED", "conclusion": "SUCCESS"}
        listed = [{"number": n, "headRefName": branch, "isDraft": draft, "title": "t", "url": "u"}
                  for n, (branch, draft) in enumerate(prs, 1)]
        self.w.set(open_prs=listed, pulls={str(p["number"]): {
            **p, "headRefOid": "a" * 40, "mergeStateStatus": "CLEAN",
            "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS", "contexts": {"nodes": [check]}}}}]},
            "reviews": {"nodes": [{"author": {"login": "copilot-pull-request-reviewer"}}]},
            "reviewThreads": {"nodes": []}} for p in listed})

    def action(self):
        r = self.w.run("conveyor-next-action.sh")
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)["action"]

    def test_foreign_and_draft_prs_are_neither_merged_nor_block_work(self):
        self.open_prs(("my-own-wip", False), ("test/x-coverage", True))
        self.assertEqual(self.action(), "nothing-to-do")
        for number in ("1", "2"):
            self.assertNotEqual(self.w.run("router-conveyor.sh", "merge", number).returncode, 0)
        self.assertFalse([c for c in self.w.calls() if c.startswith("pr merge")])

    def test_conveyor_and_automation_branches_are_still_merged(self):
        for branch in ("test/x-coverage", "feat/issue-7", "chore/changelog-x", "deps/update-x", "fix/zizmor-x"):
            with self.subTest(branch):
                self.open_prs((branch, False))
                self.assertEqual(self.action(), "merge")


class PreflightTest(Case):
    JOB = "06801882-7703-44b5-a5f4-866749123947"

    def jobs(self, errors=0):
        path = self.w.root / "jobs-state.json"
        far = int(time.time() * 1000) + 900_000
        path.write_text(json.dumps({"jobs": {self.JOB: {"state": {"nextRunAtMs": far, "consecutiveErrors": errors}}}}))
        return path

    def tick(self):
        r = self.w.run("conveyor-preflight.sh")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_fresh_agent_lock_leaves_the_jobs_state_alone(self):
        self.w.set(issues=EmptyBranchTest.ISSUES)
        path = self.jobs()
        before = path.read_bytes()
        (self.w.root / "agent.lock").write_text(str(int(time.time())))
        self.tick()
        self.tick()
        self.assertEqual(path.read_bytes(), before)

    def test_feature_backs_off_after_errors(self):
        self.w.set(issues=EmptyBranchTest.ISSUES)
        path = self.jobs(errors=3)
        self.tick()
        delay = json.loads(path.read_text())["jobs"][self.JOB]["state"]["nextRunAtMs"] - time.time() * 1000
        self.assertTrue(200_000 < delay <= 300_000, delay)

    def test_preflight_reads_coverage_but_never_measures_it(self):
        self.w.set(coverage={"internal/a": 10.0})
        path = self.jobs()
        before = path.read_bytes()
        self.tick()
        self.assertEqual(self.w.calls("go"), [])
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(self.w.run("conveyor-next-action.sh").returncode, 0)  # the dispatcher's run
        measured = self.w.calls("go")
        self.tick()
        self.assertEqual(self.w.calls("go"), measured)
        self.assertNotEqual(path.read_bytes(), before)

    def test_a_failed_test_run_is_not_cached(self):
        self.w.set(coverage={"internal/a": 10.0}, go_rc=1)
        self.assertEqual(self.w.run("coverage-gaps.sh").returncode, 0)
        self.assertEqual(self.w.run("coverage-gaps.sh", CONVEYOR_COVERAGE_CACHE_ONLY="1").returncode, 3)


if __name__ == "__main__":
    unittest.main()
