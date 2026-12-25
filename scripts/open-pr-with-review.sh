#!/usr/bin/env bash
# open-pr-with-review.sh <title> [body] — open a PR and immediately request Copilot review.
# Refuses to open if `go build ./...` or `go test ./...` fails, and deletes the
# pushed remote branch so the conveyor re-slices instead of looping on `open-pr`.
# Output: {"pr":101,"url":"https://github.com/pjbrau/openclaw-router-proxy/pull/101"}
set -euo pipefail

TITLE="${1:-}"
BODY="${2:-}"

if [[ -z "$TITLE" ]]; then
  echo "usage: $0 <title> [body]" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/project.sh"
enter_project

abort_with_dead_branch() {
  local reason="$1" logfile="$2"
  echo "$reason — refusing to open PR" >&2
  tail -50 "$logfile" >&2 || true
  local branch
  branch="$(git rev-parse --abbrev-ref HEAD)"
  if [[ "$branch" != "HEAD" && "$branch" != "main" && "$branch" != "master" ]]; then
    git push origin --delete "$branch" >/dev/null 2>&1 || true
    echo "deleted remote branch $branch so conveyor re-slices" >&2
  fi
  exit 1
}

# An empty branch makes no PR, and left on origin it used to hide its issue.
git fetch origin main --quiet
if [[ "$(git rev-list --count origin/main..HEAD)" -eq 0 ]]; then
  echo "no commits ahead of origin/main — refusing to open PR" >&2
  exit 1
fi

BUILD_LOG="$(mktemp -t open-pr-build.XXXXXX.log)"
TEST_LOG="$(mktemp -t open-pr-test.XXXXXX.log)"
trap 'rm -f "$BUILD_LOG" "$TEST_LOG"' EXIT

if ! go build ./... >"$BUILD_LOG" 2>&1; then
  abort_with_dead_branch "go build failed" "$BUILD_LOG"
fi
if ! go test ./... >"$TEST_LOG" 2>&1; then
  abort_with_dead_branch "go test failed" "$TEST_LOG"
fi

PR_URL=$(gh pr create --repo "$REPO" --title "$TITLE" --body "$BODY")
PR_NUMBER=$(gh pr view "$PR_URL" --repo "$REPO" --json number --jq .number)

"$SCRIPT_DIR/request-copilot-review.sh" "$REPO" "$PR_NUMBER" >/dev/null 2>&1 || true

echo "{\"pr\": $PR_NUMBER, \"url\": \"$PR_URL\"}"
