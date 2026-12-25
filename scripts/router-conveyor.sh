#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/project.sh"
# Absolute: a path relative to the caller split the state over several files.
STATE_DIR="${ROUTER_CONVEYOR_STATE_DIR:-$PROJECT_DIR/.river}"
STATE_FILE="${ROUTER_CONVEYOR_STATE_FILE:-$STATE_DIR/router-conveyor-state.json}"
# Branches the conveyor and its sibling jobs (changelog, dependency and workflow
# lint) open PRs from. Any other PR belongs to a person or another agent session:
# it is not merged, not pushed to, and does not hold up new work.
BRANCH_PREFIXES="${ROUTER_CONVEYOR_BRANCH_PREFIXES:-test/ feat/issue- chore/changelog- deps/update- fix/zizmor-}"

require_bin() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required binary: $1" >&2
    exit 1
  }
}

require_bin gh
require_bin python3

if [[ -z "${ROUTER_CONVEYOR_STATE_DIR:-}" && ! -d "$PROJECT_DIR" ]]; then
  echo "conveyor: no checkout at $PROJECT_DIR" >&2
  exit 1
fi
mkdir -p "$STATE_DIR"
if [[ ! -f "$STATE_FILE" ]]; then
  cat >"$STATE_FILE" <<'JSON'
{
  "dispatchedFixes": {},
  "lastMergedPr": null,
  "lastStartedPr": null
}
JSON
fi

owner="${REPO%/*}"
name="${REPO#*/}"

pr_snapshot() {
  local pr="$1"
  gh api graphql -f query='query($owner:String!, $name:String!, $number:Int!) { repository(owner:$owner, name:$name) { pullRequest(number:$number) { number title url state headRefName headRefOid isDraft isCrossRepository mergeStateStatus commits(last:1) { nodes { commit { statusCheckRollup { state contexts(first:100) { nodes { __typename ... on CheckRun { name status conclusion } ... on StatusContext { context state } } } } } } } reviews(first:20) { nodes { author { login } body submittedAt state commit { oid } } } reviewThreads(first:100) { nodes { id isResolved isOutdated path line comments(first:20) { nodes { author { login } body url createdAt } } } } } } }' \
    -F owner="$owner" -F name="$name" -F number="$pr"
}

list_open_prs() {
  gh pr list --repo "$REPO" --state open --limit 50 --json number,title,headRefName,updatedAt,url,isDraft,isCrossRepository |
    python3 -c 'import json, sys
own = tuple(sys.argv[1].split())
print(json.dumps([p for p in json.load(sys.stdin) if p["headRefName"].startswith(own)
                  and not p.get("isDraft") and not p.get("isCrossRepository")]))' "$BRANCH_PREFIXES"
}

list_merged_prs() {
  gh pr list --repo "$REPO" --state merged --limit 50 --json number,title,mergedAt,mergeCommit,url
}

classify_pr() {
  local pr="$1"
  local snapshot_file
  snapshot_file="$(mktemp)"
  pr_snapshot "$pr" >"$snapshot_file"
  python3 - "$snapshot_file" "$BRANCH_PREFIXES" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    payload = json.load(f)
pr = payload["data"]["repository"]["pullRequest"]
reviews = pr.get("reviews", {}).get("nodes", [])
threads = pr.get("reviewThreads", {}).get("nodes", [])
summary_seen = any((r.get("author") or {}).get("login") == "copilot-pull-request-reviewer" for r in reviews)
active_threads = []
for thread in threads:
    if thread.get("isResolved") or thread.get("isOutdated"):
        continue
    comments = thread.get("comments", {}).get("nodes", [])
    bodies = [c.get("body", "") for c in comments if (c.get("author") or {}).get("login") == "copilot-pull-request-reviewer"]
    if bodies:
        active_threads.append({
            "id":   thread.get("id"),
            "path": thread.get("path"),
            "line": thread.get("line"),
            "body": bodies[-1]
        })
# CI on the head commit. Until 2026-09-18 merge_ready ignored checks entirely:
# PRs merged 12-136s after opening with `Go tests` FAILURE on every one, and main
# had 0 green runs in 400 (since 2026-07-13). A merge now needs every check green.
ci_nodes = ((pr.get("commits") or {}).get("nodes") or [{}])
rollup = ((ci_nodes[0].get("commit") or {}).get("statusCheckRollup") or {}) if ci_nodes else {}
failed_checks, pending_checks = [], []
for ctx in (rollup.get("contexts") or {}).get("nodes") or []:
    if ctx.get("__typename") == "CheckRun":
        name = ctx.get("name")
        if ctx.get("status") != "COMPLETED":
            pending_checks.append(name)
        elif ctx.get("conclusion") not in ("SUCCESS", "NEUTRAL", "SKIPPED"):
            failed_checks.append(name)
    elif ctx.get("__typename") == "StatusContext":
        name = ctx.get("context")
        st = ctx.get("state")
        if st in ("PENDING", "EXPECTED"):
            pending_checks.append(name)
        elif st != "SUCCESS":
            failed_checks.append(name)
# "Nothing failed" is not a pass: at least one check must have succeeded. The rollup's
# own state also covers contexts beyond the page fetched above.
passed = any(c.get("conclusion") == "SUCCESS" or c.get("state") == "SUCCESS"
             for c in (rollup.get("contexts") or {}).get("nodes") or [])
if failed_checks or rollup.get("state") in ("FAILURE", "ERROR"):
    ci = "failure"
elif pending_checks or not rollup or rollup.get("state") in ("PENDING", "EXPECTED"):
    ci = "pending"   # no rollup yet = checks not registered; never merge on that
elif not passed:
    ci = "unproven"  # only skipped/neutral checks
else:
    ci = "success"

ours = (pr.get("headRefName", "").startswith(tuple(sys.argv[2].split()))
        and not pr.get("isDraft") and not pr.get("isCrossRepository"))

if not ours:
    state = "not_conveyor"
elif not summary_seen:
    state = "waiting_for_summary"
elif active_threads:
    state = "actionable_review"
elif ci == "failure":
    state = "ci_failed"
elif pr.get("mergeStateStatus") == "DIRTY":
    state = "needs_rebase"
elif ci == "pending":
    state = "ci_pending"
elif ci == "unproven":
    state = "ci_unproven"
else:
    state = "merge_ready"
print(json.dumps({
    "pr": pr["number"],
    "title": pr["title"],
    "url": pr["url"],
    "headRefName": pr["headRefName"],
    "headRefOid": pr.get("headRefOid"),
    "state": state,
    "activeThreads": active_threads,
    "summarySeen": summary_seen,
    "mergeStateStatus": pr.get("mergeStateStatus"),
    "ci": ci,
    "failedChecks": sorted(set(failed_checks)),
    "pendingChecks": sorted(set(pending_checks))
}))
PY
  rm -f "$snapshot_file"
}

remember_dispatch() {
  local pr="$1"
  local fingerprint="$2"
  python3 - "$STATE_FILE" "$pr" "$fingerprint" <<'PY'
import json, sys
path, pr, fingerprint = sys.argv[1:4]
with open(path) as f:
    data = json.load(f)
data.setdefault("dispatchedFixes", {})[pr] = fingerprint
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

was_dispatched() {
  local pr="$1"
  local fingerprint="$2"
  python3 - "$STATE_FILE" "$pr" "$fingerprint" <<'PY'
import json, sys
path, pr, fingerprint = sys.argv[1:4]
with open(path) as f:
    data = json.load(f)
print("yes" if data.get("dispatchedFixes", {}).get(pr) == fingerprint else "no")
PY
}

record_merged_pr() {
  local pr="$1"
  python3 - "$STATE_FILE" "$pr" <<'PY'
import json, sys
path, pr = sys.argv[1:3]
with open(path) as f:
    data = json.load(f)
data["lastMergedPr"] = int(pr)
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

record_started_pr() {
  local pr="$1"
  python3 - "$STATE_FILE" "$pr" <<'PY'
import json, sys
path, pr = sys.argv[1:3]
with open(path) as f:
    data = json.load(f)
data["lastStartedPr"] = int(pr)
with open(path, "w") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

# merge_pr re-runs the gate itself. A caller holding this script (an LLM included)
# may run `merge` whatever the oracle answered. The head that was classified is
# pinned, so a push between the check and the merge makes GitHub refuse.
merge_pr() {
  local pr="$1" verdict state="" head=""
  verdict="$(classify_pr "$pr")" || verdict=""
  read -r state head < <(python3 -c 'import json, sys
v = json.loads(sys.argv[1] or "{}")
print(v.get("state") or "unknown", v.get("headRefOid") or "")' "$verdict") || true
  if [[ "$state" != "merge_ready" || -z "$head" ]]; then
    echo "merge refused: PR #$pr is '${state:-unknown}', not merge_ready" >&2
    return 1
  fi
  gh pr merge "$pr" --repo "$REPO" --squash --delete-branch --match-head-commit "$head" >/dev/null
  record_merged_pr "$pr"
  gh pr view "$pr" --repo "$REPO" --json state,mergedAt,mergeCommit,url
}

reconcile_state() {
  local open_file merged_file
  open_file="$(mktemp)"
  merged_file="$(mktemp)"
  list_open_prs >"$open_file"
  list_merged_prs >"$merged_file"
  python3 - "$STATE_FILE" "$open_file" "$merged_file" <<'PY'
import json, sys
state_path, open_path, merged_path = sys.argv[1:4]
with open(state_path) as f:
    state = json.load(f)
with open(open_path) as f:
    open_prs = json.load(f)
with open(merged_path) as f:
    merged_prs = json.load(f)
if open_prs:
    state["lastStartedPr"] = max(pr["number"] for pr in open_prs)
if merged_prs:
    state["lastMergedPr"] = max(pr["number"] for pr in merged_prs)
with open(state_path, "w") as f:
    json.dump(state, f, indent=2, sort_keys=True)
    f.write("\n")
print(json.dumps(state, indent=2))
PY
  rm -f "$open_file" "$merged_file"
}

scan() {
  local prs_file
  prs_file="$(mktemp)"
  list_open_prs >"$prs_file"
  python3 - "$prs_file" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    prs = json.load(f)
print(json.dumps({"openPrs": prs}, indent=2))
PY
  rm -f "$prs_file"
}

case "${1:-}" in
  scan)
    scan
    ;;
  classify)
    classify_pr "$2"
    ;;
  merge)
    merge_pr "$2"
    ;;
  reconcile)
    reconcile_state
    ;;
  mark-dispatched)
    remember_dispatch "$2" "$3"
    ;;
  was-dispatched)
    was_dispatched "$2" "$3"
    ;;
  record-started)
    record_started_pr "$2"
    ;;
  *)
    echo "usage: $0 {scan|classify <pr>|merge <pr>|reconcile|mark-dispatched <pr> <fingerprint>|was-dispatched <pr> <fingerprint>|record-started <pr>}" >&2
    exit 1
    ;;
esac
