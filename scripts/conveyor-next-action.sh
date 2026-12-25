#!/usr/bin/env bash
# conveyor-next-action.sh — single call that tells the conveyor exactly what to do.
#
# Output: one JSON object with an "action" field:
#   {"action":"merge",       "pr":N, "title":"...", "url":"..."}
#   {"action":"fix-review",  "pr":N, "title":"...", "url":"...", "threads":[...]}
#   {"action":"wait",        "pr":N, "title":"...", "url":"...", "reason":"..."}
#   {"action":"new-slice",   "package":"internal/providers", "coverage":55.6,
#                             "full_package":"github.com/...", "suggested_branch":"test/..."}
#   {"action":"nothing-to-do","reason":"all packages at 100% coverage"}
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/project.sh"
# Everything below (git, go, the scope gate script) runs in the project checkout.
enter_project

# ── 1. Check for open PRs ───────────────────────────────────────────────────
open_prs_file="$(mktemp)"
"$SCRIPT_DIR/router-conveyor.sh" scan | python3 -c "
import json, sys
data = json.load(sys.stdin)
print(json.dumps(data.get('openPrs', [])))
" >"$open_prs_file"

open_count=$(python3 -c "import json,sys; print(len(json.load(open('$open_prs_file'))))")

if [[ "$open_count" -eq 0 ]]; then
  rm -f "$open_prs_file"

  # ── 1.5. Check for remote branches pushed but never opened as a PR ──────
  # Happens when the agent pushes a branch then fails before running
  # open-pr-with-review.sh.  Preflight handles this action directly (no LLM).
  orphan_json="$(python3 - <<'PY'
import subprocess, json, sys, os, re

repo_root = subprocess.check_output(
    ['git', 'rev-parse', '--show-toplevel'], text=True).strip()

# Refresh remote refs quietly
subprocess.run(['git', 'fetch', '--prune', 'origin'], capture_output=True, cwd=repo_root)

result = subprocess.run(
    ['git', 'branch', '-r', '--format=%(refname:short)'],
    capture_output=True, text=True, cwd=repo_root)
remote_branches = [
    b.strip() for b in result.stdout.splitlines()
    if b.strip().startswith(('origin/test/', 'origin/feat/issue-'))
]

for remote_branch in sorted(remote_branches):
    local_name = remote_branch.removeprefix('origin/')
    feature = re.fullmatch(r'feat/issue-(\d+)', local_name)
    if feature is None and not local_name.startswith('test/'):
        continue  # only the conveyor's own names, not e.g. feat/issue-7-v2

    # Skip if no commits ahead of main (fast-path)
    r = subprocess.run(
        ['git', 'rev-list', '--count', f'origin/main..{remote_branch}'],
        capture_output=True, text=True, cwd=repo_root)
    if int(r.stdout.strip() or '0') == 0:
        continue

    # Skip if branch adds no new test functions vs main.
    # Squash-merges leave the branch "ahead" even after merging; checking for
    # new func Test lines avoids opening duplicate PRs for already-merged content.
    if feature is None:
        diff_r = subprocess.run(
            ['git', 'diff', 'origin/main', remote_branch, '--', '*.go'],
            capture_output=True, text=True, cwd=repo_root)
        has_new_tests = any(
            line.startswith('+func Test')
            for line in diff_r.stdout.splitlines()
        )
        if not has_new_tests:
            continue

    # Skip if a PR is open for this branch, or one already covered this commit
    # (closed by a human, or merged without deleting the branch). A failed lookup
    # proves neither, so it waits for a later tick.
    tip = subprocess.check_output(
        ['git', 'rev-parse', remote_branch], text=True, cwd=repo_root).strip()
    pr_r = subprocess.run(
        ['gh', 'pr', 'list', '--repo', 'pjbrau/openclaw-router-proxy',
         '--head', local_name, '--state', 'all', '--json', 'number,state,headRefOid'],
        capture_output=True, text=True)
    if pr_r.returncode != 0 or any(
            p.get('state') == 'OPEN' or p.get('headRefOid') == tip
            for p in json.loads(pr_r.stdout.strip() or '[]')):
        continue

    # A feature PR must close its issue, or the merged issue is built again.
    body = ''
    if feature:
        state_r = subprocess.run(
            ['gh', 'issue', 'view', feature.group(1), '--repo', 'pjbrau/openclaw-router-proxy',
             '--json', 'state', '-q', '.state'],
            capture_output=True, text=True)
        if state_r.stdout.strip() != 'OPEN':
            continue
        body = f'Closes #{feature.group(1)}'

    # Derive PR title from the latest commit subject
    msg_r = subprocess.run(
        ['git', 'log', '-1', '--format=%s', remote_branch],
        capture_output=True, text=True, cwd=repo_root)
    title = msg_r.stdout.strip() or f'test: coverage slice for {local_name}'

    print(json.dumps({"action": "open-pr", "branch": local_name, "title": title, "body": body}))
    sys.exit(0)
PY
  )"
  if [[ -n "$orphan_json" ]]; then
    echo "$orphan_json"
    exit 0
  fi

  # ── 2. Check for open feature issues without an in-progress branch/PR ───
  feature_json="$(python3 - <<'PY'
import subprocess, json, sys, os

REPO = 'pjbrau/openclaw-router-proxy'

result = subprocess.run(
    ['gh', 'issue', 'list', '--repo', REPO,
     '--label', 'feature', '--state', 'open',
     '--json', 'number,title,body,labels'],
    capture_output=True, text=True)
issues = json.loads(result.stdout.strip() or '[]')
# Process lowest-numbered issues first so simpler routing features land before
# complex translator features (e.g. #141–#146 before #149–#157).
issues.sort(key=lambda x: x['number'])

repo_root = subprocess.check_output(
    ['git', 'rev-parse', '--show-toplevel'], text=True).strip()

def _has_label(issue, name):
    return any(l.get('name') == name for l in (issue.get('labels') or []))

# Scope gate: block a feature issue when scripts/feature-scope-gate.sh denies it
# (e.g. a new provider translator for a backend with zero live traffic across
# any deployment). Reversible — labels the issue out-of-scope rather than closing.
def _scope_gate_denied(issue):
    gate = os.path.join(repo_root, 'scripts', 'feature-scope-gate.sh')
    if not os.path.exists(gate):
        return None
    gr = subprocess.run([gate, issue.get('title') or '', issue.get('body') or ''],
                        capture_output=True, text=True)
    if gr.returncode == 3:
        try:
            return json.loads(gr.stdout.strip() or '{}').get('reason', 'out of scope')
        except Exception:
            return 'out of scope'
    return None

def _flag_out_of_scope(number, reason):
    subprocess.run(['gh', 'label', 'create', 'out-of-scope', '--repo', REPO,
                    '--color', '888888',
                    '--description', 'Blocked by scope gate — no observed need',
                    '--force'], capture_output=True)
    subprocess.run(['gh', 'issue', 'edit', str(number), '--repo', REPO,
                    '--add-label', 'out-of-scope'], capture_output=True)
    body = ('🤖 **Scope gate** — blocked by `scripts/feature-scope-gate.sh`.\n\n'
            f'**Reason:** {reason}\n\n'
            'The product already delivers its vision; new backends are only in '
            'scope once they receive real traffic on some deployment. Override by '
            'adding the provider to `SCOPE_GATE_ALLOW`, or remove the '
            '`out-of-scope` label to force a re-queue.')
    subprocess.run(['gh', 'issue', 'comment', str(number), '--repo', REPO,
                    '--body', body], capture_output=True)

for issue in issues:
    number = issue['number']
    # Derive expected branch name for this issue
    branch = f'feat/issue-{number}'

    # Skip if the branch on origin carries work. An empty one (pushed after a
    # failed commit) is not in progress: start-slice reuses it.
    r = subprocess.run(
        ['git', 'ls-remote', '--heads', 'origin', branch],
        capture_output=True, text=True, cwd=repo_root)
    if r.stdout.strip():
        ahead = subprocess.run(
            ['git', 'rev-list', '--count', f'origin/main..{r.stdout.split()[0]}'],
            capture_output=True, text=True, cwd=repo_root)
        if ahead.stdout.strip() != '0':  # has commits, or unknown here
            continue

    # Skip if an open PR already references this issue
    pr_r = subprocess.run(
        ['gh', 'pr', 'list', '--repo', REPO,
         '--search', f'#{number}', '--state', 'open', '--json', 'number'],
        capture_output=True, text=True)
    if json.loads(pr_r.stdout.strip() or '[]'):
        continue

    # Skip issues already parked out-of-scope (avoids re-labelling every tick)
    if _has_label(issue, 'out-of-scope'):
        continue

    # Scope gate — park out-of-scope and skip if the backend has no real usage
    _reason = _scope_gate_denied(issue)
    if _reason is not None:
        _flag_out_of_scope(number, _reason)
        continue

    print(json.dumps({
        'action': 'feature',
        'issue':  number,
        'title':  issue['title'],
        'body':   issue['body'],
        'branch': branch,
    }))
    sys.exit(0)
PY
  )"
  if [[ -n "$feature_json" ]]; then
    echo "$feature_json"
    exit 0
  fi

  # ── 3. No open PRs — find next coverage target ─────────────────────────
  gaps_file="$(mktemp)"
  gaps_rc=0
  "$SCRIPT_DIR/coverage-gaps.sh" >"$gaps_file" || gaps_rc=$?
  if [[ "$gaps_rc" -eq 3 ]]; then
    # Cache-only caller, and nothing measured for this commit yet.
    rm -f "$gaps_file"
    echo '{"action":"wait","reason":"coverage not measured for this commit yet; the scheduled dispatcher run measures it"}'
    exit 0
  fi
  [[ "$gaps_rc" -eq 0 ]] || exit "$gaps_rc"
  python3 - "$gaps_file" <<'PY'
import json, sys, subprocess
with open(sys.argv[1]) as f:
    gaps = json.load(f)

def branch_for(pkg):
    return 'test/' + pkg.replace('/', '-') + '-coverage'

# start-slice refuses a branch that carries commits on origin, so a package whose
# branch does is left alone and the next one is taken.
heads = subprocess.run(['git', 'ls-remote', '--heads', 'origin', 'refs/heads/test/*'],
                       capture_output=True, text=True, check=True).stdout
taken = set()
for sha, ref in (line.split() for line in heads.splitlines()):
    ahead = subprocess.run(['git', 'rev-list', '--count', f'origin/main..{sha}'],
                           capture_output=True, text=True)
    if ahead.stdout.strip() != '0':
        taken.add(ref.removeprefix('refs/heads/'))
targets = [p for p in gaps if p['coverage'] < 100.0 and branch_for(p['package']) not in taken]
if not targets:
    print(json.dumps({"action": "nothing-to-do",
                      "reason": "every package is at 100% coverage or has unmerged work on origin"}))
    sys.exit(0)
target = targets[0]
pkg = target['package']
branch = branch_for(pkg)

# Compute uncovered functions via go test -coverprofile
import os, tempfile, re as rego
repo_root = subprocess.check_output(['git', 'rev-parse', '--show-toplevel'],
                                     text=True).strip()
uncovered = []
# The profile runs the package's tests; a cache-only caller only needs the action.
if os.environ.get('CONVEYOR_COVERAGE_CACHE_ONLY') != '1':
    cov_file = tempfile.mktemp(suffix='.out')
    try:
        subprocess.run(
            ['go', 'test', '-coverprofile', cov_file, target['full_package']],
            capture_output=True, cwd=repo_root
        )
        result = subprocess.run(
            ['go', 'tool', 'cover', '-func', cov_file],
            capture_output=True, text=True, cwd=repo_root
        )
        for line in result.stdout.splitlines():
            m = rego.match(r'(\S+)\s+(\S+)\s+([\d.]+)%', line)
            if m and m.group(3) != '100.0' and not line.startswith('total:'):
                file_func = m.group(1).split(':')[-1] + ':' + m.group(2)
                uncovered.append({'fn': m.group(2), 'file': m.group(1).split(':')[0].split('/')[-1], 'pct': float(m.group(3))})
    finally:
        if os.path.exists(cov_file):
            os.unlink(cov_file)

print(json.dumps({
    "action":           "new-slice",
    "package":          pkg,
    "full_package":     target['full_package'],
    "coverage":         target['coverage'],
    "suggested_branch": branch,
    "uncovered_fns":    uncovered
}))
PY
  rm -f "$gaps_file"
  exit 0
fi

# ── 3. Classify each open PR and return the highest-priority action ─────────
classify_dir="$(mktemp -d)"
python3 -c "
import json, sys
with open('$open_prs_file') as f:
    prs = json.load(f)
print(json.dumps([p['number'] for p in prs]))
" | python3 -c "
import json, sys, subprocess, os
numbers = json.load(sys.stdin)
script = os.path.join('$SCRIPT_DIR', 'router-conveyor.sh')
results = []
for n in numbers:
    r = subprocess.run([script, 'classify', str(n)], capture_output=True, text=True)
    if r.returncode == 0 and r.stdout.strip():
        results.append(json.loads(r.stdout.strip()))

# Priority: merge_ready > actionable_review > ci_failed > waiting_for_summary > ci_pending > needs_rebase
for state in ('merge_ready', 'actionable_review', 'ci_failed', 'waiting_for_summary', 'ci_pending', 'ci_unproven', 'needs_rebase'):
    for r in results:
        if r.get('state') == state:
            if state == 'merge_ready':
                print(json.dumps({
                    'action': 'merge',
                    'pr':     r['pr'],
                    'title':  r['title'],
                    'url':    r['url']
                }))
            elif state == 'actionable_review':
                print(json.dumps({
                    'action':  'fix-review',
                    'pr':      r['pr'],
                    'title':   r['title'],
                    'url':     r['url'],
                    'headRefName': r.get('headRefName'),
                    'threads': r.get('activeThreads', []),
                    'failedChecks': r.get('failedChecks', [])
                }))
            elif state == 'ci_failed':
                # One fix attempt per head: a CI failure the agent cannot fix
                # (infra, flaky runner) is deterministic on the same commit, and
                # re-firing every tick is the loop shape that burned 327 drive
                # attempts on the EAA scanner. A fix push makes a new head → new attempt.
                fp = 'ci:' + str(r.get('headRefOid'))
                seen = subprocess.run([script, 'was-dispatched', str(r['pr']), fp],
                                      capture_output=True, text=True).stdout.strip()
                if seen == 'yes':
                    print(json.dumps({
                        'action': 'wait',
                        'pr':     r['pr'],
                        'title':  r['title'],
                        'url':    r['url'],
                        'reason': 'CI still failing after a fix attempt on this head (%s) — needs a human' % ', '.join(r.get('failedChecks', []))
                    }))
                else:
                    print(json.dumps({
                        'action':  'fix-review',
                        'pr':      r['pr'],
                        'title':   r['title'],
                        'url':     r['url'],
                        'headRefName': r.get('headRefName'),
                        'threads': [],
                        'failedChecks': r.get('failedChecks', []),
                        'ciFingerprint': fp
                    }))
            else:
                reason = ('no check succeeded (only skipped or neutral) — needs a human'
                          if state == 'ci_unproven'
                          else 'PR has a merge conflict — needs rebase'
                          if state == 'needs_rebase'
                          else 'waiting for CI: ' + ', '.join(r.get('pendingChecks', []) or ['checks not registered yet'])
                          if state == 'ci_pending'
                          else 'waiting for Copilot review summary')
                print(json.dumps({
                    'action': 'wait',
                    'pr':     r['pr'],
                    'title':  r['title'],
                    'url':    r['url'],
                    'reason': reason
                }))
            sys.exit(0)

# All PRs still waiting
prs_list = [r.get('pr') for r in results]
print(json.dumps({'action': 'wait', 'reason': 'all open PRs waiting for Copilot review', 'prs': prs_list}))
"

rm -f "$open_prs_file"
rm -rf "$classify_dir"
