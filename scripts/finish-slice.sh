#!/usr/bin/env bash
# finish-slice.sh <branch> <title> [body] — the agent's one way to commit, push
# and open the PR. It refuses unless HEAD is <branch> and <branch> is not main,
# so a failed earlier step cannot end in a push to main.
# With an open PR for the branch (fix-review) it only commits and pushes.
set -euo pipefail

BRANCH="${1:-}"
TITLE="${2:-}"
BODY="${3:-}"

if [[ -z "$BRANCH" || -z "$TITLE" ]]; then
  echo "usage: $0 <branch> <title> [body]" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/project.sh"
enter_project

head="$(git symbolic-ref --quiet --short HEAD || true)"
if [[ "$BRANCH" == "main" || "$BRANCH" == "master" || "$head" != "$BRANCH" ]]; then
  echo "finish-slice: HEAD is '${head:-detached}', not a work branch named '$BRANCH' — nothing committed or pushed" >&2
  exit 1
fi

git add -A
git diff --cached --quiet || git commit --quiet -m "$TITLE"

git fetch origin main --quiet
if [[ "$(git rev-list --count origin/main..HEAD)" -eq 0 ]]; then
  echo "finish-slice: no commits ahead of origin/main — nothing pushed" >&2
  exit 1
fi
git push --quiet -u origin "$BRANCH"

open_pr="$(gh pr list --repo "$REPO" --head "$BRANCH" --state open --json number -q '.[0].number')"
if [[ -n "$open_pr" ]]; then
  echo "{\"pr\": $open_pr, \"pushed\": true}"
  exit 0
fi

result="$(bash "$SCRIPT_DIR/open-pr-with-review.sh" "$TITLE" "$BODY")"
pr="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["pr"])' "$result")"
bash "$SCRIPT_DIR/router-conveyor.sh" record-started "$pr"
echo "$result"
