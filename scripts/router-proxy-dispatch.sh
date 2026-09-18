#!/usr/bin/env bash
# router-proxy-dispatch.sh — script-based dispatcher for pjbrau/openclaw-router-proxy.
#
# Simple actions (merge, wait, nothing-to-do, open-pr) execute inline.
# LLM actions (new-slice, fix-review) fire openclaw agent async.
#
# Differences from the generic Python conveyor-dispatch.sh:
#   - Uses conveyor-next-action.sh (router-proxy-specific oracle with state)
#   - Merge goes through router-conveyor.sh (records state)
#   - record-started must be called after every opened PR
#   - Build/test is Go (go build ./... && go test ./...), not make/pip

set -euo pipefail

REPO=pjbrau/openclaw-router-proxy
PROJECT_DIR=/home/petter-brautaset/projects/openclaw-router-proxy
SCRIPTS=/home/petter-brautaset/projects/openclaw-conveyor/scripts
REPO_SLUG=pjbrau-openclaw-router-proxy
LOCK_FILE=/home/petter-brautaset/.openclaw/locks/conveyor-${REPO_SLUG}.lock
LOG_TAG="[router-proxy-dispatch]"
DISCORD_CHANNEL="${CONVEYOR_NOTIFY_CHANNEL:-1495795961069305897}"

# ── Helpers ───────────────────────────────────────────────────────────────────
_notify() {
  openclaw message send --channel discord --target "$DISCORD_CHANNEL" \
    --silent --message "[$REPO_SLUG] $*" 2>/dev/null || true
}

_fire_agent() {
  local model="$1" timeout="$2" prompt="$3"
  # Capture the agent's output. Every other conveyor writes this log; without it
  # this dispatch leaves no trace, so a failed run can only be seen as the cron
  # layer's `job execution timed out` with nothing to explain it.
  local log="/tmp/conveyor-agent-${REPO_SLUG}.log"
  # Per-repo session id: without it the fired agent lands on the conveyor
  # agent's main session and holds its write lock for the whole run, starving
  # the 15-minute watcher ticks that need the same lock (they wait out a
  # hardcoded 10s acquire timeout and surface as `cron: job execution timed out`).
  openclaw agent \
    --agent conveyor \
    --session-id "conveyor-${REPO_SLUG}" \
    --model "$model" \
    --message "$prompt" \
    --timeout "$timeout" > "$log" 2>&1 &
  local pid=$!
  date +%s > "$LOCK_FILE"
  disown "$pid"
  echo "$LOG_TAG agent fired (pid=$pid model=$model timeout=${timeout}s log=$log)"
}

# ── Guard: timestamp-based lock (survives isolated sessions) ─────────────────
MAX_AGENT_AGE=1800
if [[ -f "$LOCK_FILE" ]]; then
  lock_ts=$(cat "$LOCK_FILE")
  age=$(( $(date +%s) - lock_ts ))
  if [[ $age -lt $MAX_AGENT_AGE ]]; then
    echo "$LOG_TAG agent lock is ${age}s old (max ${MAX_AGENT_AGE}s) — skipping this tick"
    exit 0
  fi
  echo "$LOG_TAG stale lock (${age}s) — clearing"
  rm -f "$LOCK_FILE"
fi

cd "$PROJECT_DIR"

# ── Run oracle ────────────────────────────────────────────────────────────────
action_json="$(bash "$SCRIPTS/conveyor-next-action.sh")"
action="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["action"])' "$action_json")"

echo "$LOG_TAG action=$action"

# ── Dispatch ──────────────────────────────────────────────────────────────────
case "$action" in

  wait|nothing-to-do)
    reason="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("reason",""))' "$action_json")"
    echo "$LOG_TAG nothing to do: $reason"
    exit 0
    ;;

  merge)
    pr="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["pr"])' "$action_json")"
    echo "$LOG_TAG merging PR #$pr"
    bash "$SCRIPTS/router-conveyor.sh" merge "$pr"
    _notify "merged PR #$pr"
    ;;

  merge-validated)
    pr="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["pr"])' "$action_json")"
    echo "$LOG_TAG merging PR #$pr (local-validated — CI infra failure bypassed with --admin)"
    bash "$SCRIPTS/router-conveyor.sh" merge "$pr" --admin
    _notify "merged PR #$pr (local-validated, CI infra bypassed)"
    ;;

  open-pr)
    branch="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["branch"])' "$action_json")"
    title="$(python3  -c 'import json,sys; print(json.loads(sys.argv[1])["title"])'  "$action_json")"
    echo "$LOG_TAG opening PR for orphan branch $branch"
    git fetch origin "$branch"
    git checkout -B "$branch" "origin/$branch"
    pr_url="$(bash "$SCRIPTS/open-pr-with-review.sh" "$title" "")"
    pr_num="$(gh pr list --repo "$REPO" --head "$branch" --state open --json number -q '.[0].number')"
    bash "$SCRIPTS/router-conveyor.sh" record-started "$pr_num"
    _notify "opened PR #$pr_num for $branch"
    ;;

  fix-review)
    pr="$(python3    -c 'import json,sys; print(json.loads(sys.argv[1])["pr"])'     "$action_json")"
    branch="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("headRefName","?"))' "$action_json")"
    echo "$LOG_TAG fix-review PR #$pr — firing agent"
    _notify "fix-review fired for PR #$pr ($branch)"
    # CI-failure fix: record the head so the oracle gives this commit one attempt.
    ci_fp="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("ciFingerprint",""))' "$action_json")"
    [[ -n "$ci_fp" ]] && bash "$SCRIPTS/router-conveyor.sh" mark-dispatched "$pr" "$ci_fp"
    _fire_agent "fannyclaw/auto" 900 "$(cat <<PROMPT
⚠️ Automated fix-review for ${REPO}. One action, then stop.

Project dir: ${PROJECT_DIR}
Scripts:     ${SCRIPTS}

Oracle result:
${action_json}

Check out the branch. Apply the minimal fix from threads[]. If failedChecks[] is
non-empty, make those CI checks pass: read the failing run with
  gh run list --repo ${REPO} --branch ${branch} --limit 3
  gh run view --repo ${REPO} <id> --log-failed
The "test" workflow also runs `bash scripts/check-test-logf.sh .` — tests must
assert (t.Errorf/t.Fatalf), not t.Logf a failure.
Then verify:
  cd ${PROJECT_DIR}
  go build ./...
  go test ./...
  bash scripts/check-test-logf.sh .
Fix failures until all pass. Then:
  git add -A && git commit -m "fix: address review" && git push
Do NOT open a new PR. Stop.
PROMPT
)"
    ;;

  new-slice)
    branch="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["suggested_branch"])' "$action_json")"
    pkg="$(python3    -c 'import json,sys; print(json.loads(sys.argv[1])["package"])'          "$action_json")"
    echo "$LOG_TAG new-slice for $pkg — firing agent"
    _notify "new-slice fired for $pkg ($branch)"
    _fire_agent "fannyclaw/auto" 1200 "$(cat <<PROMPT
⚠️ Automated test-coverage task for ${REPO}. One action, then stop.

Project dir: ${PROJECT_DIR}
Scripts:     ${SCRIPTS}

Oracle result:
${action_json}

The JSON includes uncovered_fns:[{fn,file,pct},...] — use this list directly.
Do NOT run coverage tools or read source files to discover what to test.
Pick 2-4 functions with lowest pct (prioritise 0%). Read only those function bodies.
Write one focused test file for the named package.

bash ${SCRIPTS}/start-slice.sh ${branch}
<write tests>
go test ./...
git add -A && git commit -m "test: coverage for ${pkg}" && git push
*** NEVER use gh pr create directly ***
bash ${SCRIPTS}/open-pr-with-review.sh "test: coverage for ${pkg}" ""
pr_num=\$(gh pr list --repo ${REPO} --head ${branch} --state open --json number -q '.[0].number')
bash ${SCRIPTS}/router-conveyor.sh record-started "\$pr_num"
Stop.
PROMPT
)"
    ;;

  feature)
    issue="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("issue","?"))' "$action_json")"
    branch="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("branch","?"))' "$action_json")"
    echo "$LOG_TAG feature #$issue ($branch) — firing agent"
    _notify "feature fired for issue #$issue ($branch)"
    _fire_agent "fannyclaw/auto" 1800 "$(cat <<PROMPT
⚠️ Automated feature task for ${REPO}. One action, then stop.

Project dir: ${PROJECT_DIR}
Scripts:     ${SCRIPTS}

Oracle result:
${action_json}

Read the issue body above. Implement minimally to satisfy the acceptance criteria.
Grep before reading files; only read what you need to touch.

bash ${SCRIPTS}/start-slice.sh ${branch}
<implement>
go build ./...
go test ./...
git add -A && git commit -m "feat: <title from issue>" && git push
*** NEVER use gh pr create directly ***
bash ${SCRIPTS}/open-pr-with-review.sh "feat: <title>" "Closes #${issue}"
pr_num=\$(gh pr list --repo ${REPO} --head ${branch} --state open --json number -q '.[0].number')
bash ${SCRIPTS}/router-conveyor.sh record-started "\$pr_num"
Stop.
PROMPT
)"
    ;;

  brainstorm)
    reason="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("reason",""))' "$action_json")"
    tech_watch="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("tech_watch",""))' "$action_json")"
    echo "$LOG_TAG brainstorm (reason=$reason) — firing agent"
    _notify "brainstorm fired: $reason"
    _fire_agent "fannyclaw/auto" 900 "$(cat <<PROMPT
⚠️ Automated brainstorm for ${REPO}. Create targeted issues or skip if unwarranted, then stop.

Project dir: ${PROJECT_DIR}
Trigger:     ${reason}

## Step 1 — Load product context
Read ${PROJECT_DIR}/BRAINSTORM_CONTEXT.md fully.

## Step 2 — Load existing issues (deduplication)
  Open:   gh issue list --repo ${REPO} --state open   --limit 100 --json number,title
  Closed: gh issue list --repo ${REPO} --state closed --limit 50  --json number,title

## Step 3 — Tech-watch signals (primary input)
${tech_watch:-"(no tech-watch report — assess from product context only)"}

## Step 4 — Decision
Apply a strict quality bar:
- If product serves its purpose and no signals exist → create 0 issues, record timestamp, stop.
- If tech_watch has BRAINSTORM: YES signals → create 2-5 issues targeting those signals directly.
- If trigger is queue_critical → create 3-6 issues covering highest-priority genuine gaps.

Each issue must pass: "Would this make the product considerably better, not just bigger?"

## Step 5 — Create issues (only if warranted)
  gh issue create --repo ${REPO} --label feature \\
    --title "feat: <title>" \\
    --body "\$(cat <<'BODY'
## Objective
<why this matters and what changed to make it necessary>

## Acceptance Criteria
- [ ] <specific, testable criterion>
BODY
)"

## Step 6 — Record timestamp
  date +%s > ~/.openclaw/last-brainstorm-at

Stop.
PROMPT
)"
    ;;

  *)
    echo "$LOG_TAG unknown action '$action' — firing fallback agent" >&2
    _notify "unknown action '$action' — fallback agent fired"
    _fire_agent "fannyclaw/auto" 1800 "$(cat <<PROMPT
⚠️ Automated task for ${REPO}. One action, then stop.

Project dir: ${PROJECT_DIR}
Scripts:     ${SCRIPTS}

Oracle result (unrecognised action — use judgment):
${action_json}
PROMPT
)"
    ;;
esac
