#!/usr/bin/env bash
# start-slice.sh <branch-name> — sync main and create a fresh branch.
# Output: {"branch":"test/cmd-proxy-coverage","base":"main","sha":"abc123"}
set -euo pipefail

BRANCH="${1:-}"
REMOTE="${2:-origin}"

if [[ -z "$BRANCH" ]]; then
  echo "usage: $0 <branch-name> [remote]" >&2
  exit 1
fi

source "$(dirname "${BASH_SOURCE[0]}")/project.sh"
enter_project

# Every refusal comes before HEAD moves: a refusal used to leave the checkout on
# main, where the caller's next commit and push went.
if [[ "$BRANCH" == "main" || "$BRANCH" == "master" ]] || ! git check-ref-format "refs/heads/$BRANCH"; then
  echo "error: '$BRANCH' is not a usable work branch name" >&2
  exit 1
fi

git fetch "$REMOTE" main --quiet
# An empty branch on the remote (pushed after a failed commit) is reused.
remote_sha="$(git ls-remote --heads "$REMOTE" "refs/heads/$BRANCH" | cut -f1)"
if [[ -n "$remote_sha" && "$(git rev-list --count "$REMOTE/main..$remote_sha" 2>/dev/null || echo unknown)" != "0" ]]; then
  echo "error: branch '$BRANCH' already has commits on $REMOTE — cannot recreate" >&2
  exit 1
fi

git checkout main --quiet
git reset --hard "$REMOTE/main" --quiet

# A local branch of this name is left over from a failed run. Its commits may
# never have been pushed, so they stay reachable under refs/conveyor-backup/.
if git show-ref --verify --quiet "refs/heads/$BRANCH"; then
  git update-ref "refs/conveyor-backup/$BRANCH/$(git rev-parse --short "refs/heads/$BRANCH")" "refs/heads/$BRANCH"
  git branch -D "$BRANCH" --quiet
fi

git checkout -b "$BRANCH" --quiet

sha=$(git rev-parse HEAD)
echo "{\"branch\": \"$BRANCH\", \"base\": \"main\", \"sha\": \"$sha\"}"
