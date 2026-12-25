#!/usr/bin/env bash
# coverage-gaps.sh — report per-package test coverage, sorted ascending.
# Output: JSON array [{"package":"cmd/proxy","coverage":45.4,"full_package":"github.com/..."}, ...]
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/project.sh"
enter_project

# Detect module name from go.mod (works for any Go repo)
MODULE=$(awk '/^module /{print $2; exit}' go.mod)

# Optional ignore/ceiling file: one entry per line, "package[:max_pct]".
#   - "package"        → never select this package (treat as done)
#   - "package:73"     → treat package as done once coverage >= 73%
# Blank lines and #-comments are ignored. Lets us retire packages whose
# remaining gap is structurally untestable (e.g. main(), huge-arg wiring,
# browser-launching helpers) so the oracle stops re-dispatching them forever.
IGNORE_FILE="${CONVEYOR_COVERAGE_IGNORE:-$PROJECT_DIR/.conveyor-coverage-ignore}"

# go test over the whole module can take many minutes, so the result is cached per
# (origin/main, HEAD, ignore file). CONVEYOR_COVERAGE_CACHE_ONLY=1 (preflight,
# which ticks every minute) never runs the tests: with nothing cached it exits 3.
CACHE_FILE="${CONVEYOR_COVERAGE_CACHE:-$PROJECT_DIR/.river/coverage-cache.json}"
key="$(git rev-parse -q --verify origin/main || true) $(git rev-parse -q --verify HEAD || true) $({ cat "$IGNORE_FILE" 2>/dev/null || true; } | sha256sum | cut -c1-16)"
if python3 - "$CACHE_FILE" "$key" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        cached = json.load(f)
    if cached["key"] != sys.argv[2]:
        sys.exit(1)
    print(json.dumps(cached["packages"], indent=2))
except (OSError, ValueError, KeyError, TypeError):
    sys.exit(1)
PY
then
  exit 0
fi
[[ "${CONVEYOR_COVERAGE_CACHE_ONLY:-}" != "1" ]] || exit 3

cover_out="$(mktemp)"
test_rc=0
go test -cover ./... >"$cover_out" 2>/dev/null || test_rc=$?
# A failed run or an edited tree says nothing lasting about this commit.
if [[ "$test_rc" -ne 0 || -n "$(git status --porcelain -- '*.go' go.mod go.sum)" ]]; then
  CACHE_FILE=""
fi

python3 - "$cover_out" "$MODULE" "$IGNORE_FILE" "$CACHE_FILE" "$key" <<'PY'
import sys, json, re, os

cover_file, module = sys.argv[1], sys.argv[2]
ignore_file = sys.argv[3] if len(sys.argv) > 3 else ''

# Parse ignore/ceiling file → {package: max_pct}; max_pct None means always skip.
ceilings = {}
if ignore_file and os.path.exists(ignore_file):
    with open(ignore_file) as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith('#'):
                continue
            if ':' in line:
                pkg, _, pct = line.partition(':')
                pkg = pkg.strip()
                try:
                    ceilings[pkg] = float(pct.strip())
                except ValueError:
                    ceilings[pkg] = None
            else:
                ceilings[line] = None

def is_done(pkg, cov):
    if pkg not in ceilings:
        return False
    cap = ceilings[pkg]
    return cap is None or cov >= cap

packages = []

with open(cover_file) as f:
    for line in f:
        line = line.strip()
        # "ok  github.com/.../pkg  (cached)  coverage: 45.4% of statements"
        m = re.match(r'ok\s+(\S+)\s+\S+\s+coverage:\s+([\d.]+)%', line)
        if m:
            full = m.group(1)
            cov  = float(m.group(2))
            pkg  = full[len(module) + 1:] if full.startswith(module + '/') else full
            if is_done(pkg, cov):
                continue
            packages.append({"package": pkg, "coverage": cov, "full_package": full})
            continue
        # "?   github.com/.../pkg  [no test files]"
        m2 = re.match(r'\?\s+(\S+)\s+\[no test files\]', line)
        if m2:
            full = m2.group(1)
            pkg  = full[len(module) + 1:] if full.startswith(module + '/') else full
            packages.append({"package": pkg, "coverage": 0.0, "full_package": full})

packages.sort(key=lambda p: p['coverage'])
cache_file, key = sys.argv[4], sys.argv[5]
if cache_file:
    os.makedirs(os.path.dirname(cache_file) or '.', exist_ok=True)
    with open(cache_file + '.tmp', 'w') as f:
        json.dump({"key": key, "packages": packages}, f)
    os.replace(cache_file + '.tmp', cache_file)
print(json.dumps(packages, indent=2))
PY

rm -f "$cover_out"
