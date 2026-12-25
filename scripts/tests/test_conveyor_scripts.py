#!/usr/bin/env python3
"""The conveyor scripts against a fake gh/go and a local bare remote.

Run: python3 -m unittest discover -s scripts/tests
"""
import sys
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


if __name__ == "__main__":
    unittest.main()
