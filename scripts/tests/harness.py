"""A throwaway world for the conveyor scripts: bare remote, checkout, fake gh and go.

The environment is built from nothing, so a test cannot reach a real credential,
git config or checkout.
"""
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent

FAKE_GH = '''#!@PYTHON@
import json, os, sys
root = os.environ["FAKE_ROOT"]
args = sys.argv[1:]
with open(os.path.join(root, "gh.log"), "a") as log:
    log.write(json.dumps(args) + "\\n")
with open(os.path.join(root, "world.json")) as f:
    world = json.load(f)

def opt(name):
    return args[args.index(name) + 1] if name in args else None

cmd = args[:2]
if cmd == ["pr", "list"]:
    head, state = opt("--head"), opt("--state")
    if head:
        prs = [p for p in world.get("branch_prs", {}).get(head, []) if state == "all" or p["state"] == "OPEN"]
    elif state == "open" and "--search" not in args:
        prs = world.get("open_prs", [])
    else:
        prs = []
    if "-q" in args:  # only ever ".[0].number"
        print(prs[0]["number"] if prs else "")
    else:
        print(json.dumps(prs))
elif cmd == ["issue", "list"]:
    print(json.dumps(world.get("issues", [])))
elif cmd == ["issue", "view"]:
    print(world.get("issue_state", "OPEN"))
elif cmd == ["pr", "create"]:
    print("https://github.com/pjbrau/openclaw-router-proxy/pull/41")
elif cmd == ["pr", "view"]:
    print("41" if "--jq" in args else "{}")
elif cmd == ["api", "graphql"]:
    number = next(a.split("=", 1)[1] for a in args if a.startswith("number="))
    print(json.dumps({"data": {"repository": {"pullRequest": world["pulls"][number]}}}))
'''

FAKE_GO = '''#!@PYTHON@
import json, os, sys
root = os.environ["FAKE_ROOT"]
args = sys.argv[1:]
with open(os.path.join(root, "go.log"), "a") as log:
    log.write(" ".join(args) + "\\n")
with open(os.path.join(root, "world.json")) as f:
    world = json.load(f)
if args[:2] == ["test", "-cover"]:
    for pkg, pct in world.get("coverage", {}).items():
        print("ok  \\texample.test/proxy/%s\\t0.1s\\tcoverage: %s%% of statements" % (pkg, pct))
sys.exit(world.get("go_rc", 0))
'''


class World:
    def __init__(self):
        self.root = Path(tempfile.mkdtemp(prefix="conveyor-test-"))
        self.remote = self.root / "remote" / "pjbrau" / "openclaw-router-proxy.git"
        self.proj = self.root / "openclaw-router-proxy"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name, source in (("gh", FAKE_GH), ("go", FAKE_GO)):
            tool = bin_dir / name
            tool.write_text(source.replace("@PYTHON@", sys.executable))
            tool.chmod(0o755)
        self.env = {
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "HOME": str(self.root),
            "FAKE_ROOT": str(self.root),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
            "ROUTER_PROXY_DIR": str(self.proj),
            "CONVEYOR_PREFLIGHT_LOCK": str(self.root / "preflight.lock"),
            "AGENT_LOCK_FILE": str(self.root / "agent.lock"),
            "JOBS_STATE": str(self.root / "jobs-state.json"),
        }
        self.state = {}
        self.set()
        self.new_repo(self.remote, self.proj)

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def set(self, **world):
        self.state.update(world)
        (self.root / "world.json").write_text(json.dumps(self.state))

    def git(self, cwd, *args):
        r = subprocess.run(["git", *args], cwd=cwd, env=self.env, capture_output=True, text=True, timeout=60)
        assert r.returncode == 0, f"git {args}: {r.stderr}"
        return r.stdout.strip()

    def new_repo(self, remote, clone):
        self.git(self.root, "init", "-q", "--bare", "-b", "main", str(remote))
        self.git(self.root, "clone", "-q", str(remote), str(clone))
        self.git(clone, "checkout", "-q", "-B", "main")
        (clone / ".gitignore").write_text(".river/\n")
        (clone / "go.mod").write_text("module example.test/proxy\n")
        self.commit(clone, "init")
        self.git(clone, "push", "-q", "-u", "origin", "main")

    def commit(self, repo, message, name=None, content="x\n"):
        if name:
            (repo / name).write_text(content)
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", message)

    def remote_branch(self, name, ahead=False):
        """Push `name` to origin from main, optionally with one commit of its own."""
        self.git(self.proj, "checkout", "-q", "-b", "tmp-branch", "main")
        if ahead:
            self.commit(self.proj, f"work on {name}", "work_test.go", "package main\n\nfunc TestWork() {}\n")
        self.git(self.proj, "push", "-q", "origin", f"tmp-branch:refs/heads/{name}")
        self.git(self.proj, "checkout", "-q", "main")
        self.git(self.proj, "branch", "-q", "-D", "tmp-branch")

    def heads(self, remote=None):
        return self.git(remote or self.remote, "for-each-ref", "--format=%(refname:short)", "refs/heads").split()

    def head(self, repo=None):
        return self.git(repo or self.proj, "rev-parse", "--abbrev-ref", "HEAD")

    def run(self, script, *args, cwd=None, **env):
        return subprocess.run(["bash", str(SCRIPTS / script), *args], cwd=cwd or self.root,
                              env={**self.env, **env}, capture_output=True, text=True, timeout=120)

    def calls(self, tool="gh"):
        log = self.root / f"{tool}.log"
        lines = log.read_text().splitlines() if log.exists() else []
        return [" ".join(json.loads(line)) for line in lines] if tool == "gh" else lines
