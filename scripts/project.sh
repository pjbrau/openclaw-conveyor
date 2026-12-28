# Sourced by the conveyor scripts: names the one checkout they may act on.
# They used to act on whatever repository the caller stood in, where they could
# delete that repository's remote branch and reset its uncommitted work away.
REPO="${ROUTER_PROXY_REPO:-pjbrau/openclaw-router-proxy}"
PROJECT_DIR="${ROUTER_PROXY_DIR:-${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/openclaw-router-proxy}}"

# enter_project: cd into that checkout, or exit before anything is touched.
enter_project() {
  local url
  unset GIT_DIR GIT_WORK_TREE
  cd "$PROJECT_DIR" 2>/dev/null || {
    echo "conveyor: no checkout at $PROJECT_DIR" >&2
    exit 1
  }
  url="$(git remote get-url origin 2>/dev/null || true)"
  url="${url%/}"
  # The URL is not echoed: it can carry a token.
  if [[ "${url%.git}" != *[:/]"$REPO" ]]; then
    echo "conveyor: refusing to act in $PROJECT_DIR: its origin is not $REPO" >&2
    exit 1
  fi
  PROJECT_DIR="$PWD"
  export ROUTER_PROXY_DIR="$PWD"
}
