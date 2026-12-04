#!/bin/bash
# Tests for scripts/lib/lockfiles.jq and scripts/lib/lockfile-path.jq, the one
# definition of "lockfile" shared by the conformance checker and the OSV sweeper.

set -u
LC_ALL=C
export LC_ALL

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB=${LOCKFILES_LIB_UNDER_TEST:-$ROOT/scripts/lib}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/lockfiles-jq-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

passes=0
failures=0
ok() { printf 'ok - %s\n' "$1"; passes=$((passes + 1)); }
not_ok() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }

TREE='{"tree":[
  {"path":"package-lock.json","type":"blob"},
  {"path":"apps/web/pnpm-lock.yaml","type":"blob"},
  {"path":"node_modules/x/package-lock.json","type":"blob"},
  {"path":"yarn.lock","type":"tree"},
  {"path":"src/index.js","type":"blob"},
  {"path":"not-package-lock.json","type":"blob"},
  {"path":"package-lock.json","type":"blob"}
]}'
WANT='["apps/web/pnpm-lock.yaml","node_modules/x/package-lock.json","package-lock.json"]'

run_filter() { printf '%s' "$TREE" | jq -L "$LIB" -c -f "$LIB/lockfiles.jq"; }

# 1. Blobs only, sorted, unique; node_modules is not excluded; trees are skipped.
got=$(run_filter 2>"$TMP/err")
if [ "$got" = "$WANT" ]; then
  ok 'tree yields exactly the sorted unique lockfile blobs'
else
  not_ok "tree filter gave: ${got:-<nothing>} $(head -c 200 "$TMP/err")"
fi

# 2. The path predicate alone, the form the dependabot site uses.
got=$(printf '["bun.lockb","a/yarn.lock","pnpm-lock.yaml.bak","xyarn.lock"]' \
  | jq -L "$LIB" -c 'include "lockfile-path"; [.[] | select(is_lockfile)]' 2>"$TMP/err")
if [ "$got" = '["bun.lockb","a/yarn.lock"]' ]; then
  ok 'is_lockfile anchors on the path segment'
else
  not_ok "is_lockfile gave: ${got:-<nothing>} $(head -c 200 "$TMP/err")"
fi

# 3. No copy of the regex survives anywhere in scripts/ outside scripts/lib/.
copies=$(grep -rl --exclude-dir=lib 'package-lock\\\\.json' "$ROOT/scripts" 2>/dev/null || true)
if [ -z "$copies" ]; then
  ok 'no inline lockfile regex outside scripts/lib'
else
  not_ok "inline lockfile regex remains in: $copies"
fi

# 4. Mutation: an empty module must fail case 1.
mkdir -p "$TMP/mut"
: >"$TMP/mut/lockfile-path.jq"
: >"$TMP/mut/lockfiles.jq"
mut=$(printf '%s' "$TREE" | jq -L "$TMP/mut" -c -f "$TMP/mut/lockfiles.jq" 2>/dev/null)
if [ "$mut" != "$WANT" ]; then
  ok 'an empty lockfiles.jq is detected'
else
  not_ok 'an empty lockfiles.jq still passed'
fi

# 5. This repository holds no path the predicate counts. A fixture stored under
# a lockfile name puts the standards home into the fleet population, and the
# sweeper then fails discover on a repository with no package.json (run
# 47247874233). Fixtures carry a .fixture suffix instead. The listing must be
# non-empty, so a git failure can never read as zero matches.
if git -C "$ROOT" ls-files -z >"$TMP/tracked" 2>"$TMP/err" && [ -s "$TMP/tracked" ]; then
  got=$(jq -L "$LIB" -R -s -c \
    'include "lockfile-path"; split("\u0000") | map(select(length > 0 and is_lockfile))' <"$TMP/tracked" 2>"$TMP/err")
  if [ "$got" = '[]' ]; then
    ok 'no tracked path in this repository is a lockfile'
  else
    not_ok "tracked paths the fleet would scan as lockfiles: ${got:-<jq failed: $(head -c 200 "$TMP/err")>}"
  fi
else
  not_ok "could not list tracked files: $(head -c 200 "$TMP/err")"
fi

# 6. Nor any path the checker's dependency-manifest premise counts: a tracked
# fixture package.json reported alert-premise-stale here. The pattern is read
# from the checker itself, so the two cannot drift apart.
manifest_re=$(grep -F 'test("(^|/)(package\\.json|' "$ROOT/scripts/fleet-conformance.sh" | sed -E 's/.*test\(("[^"]*")\).*/\1/') || manifest_re=""
if [ "$(printf '%s\n' "$manifest_re" | grep -c .)" -ne 1 ]; then
  not_ok "could not read exactly one manifest pattern from fleet-conformance.sh (got: ${manifest_re:-none})"
elif got=$(jq -R -s -c --argjson re "$manifest_re" \
    'split("\u0000") | map(select(length > 0 and test($re)))' <"$TMP/tracked" 2>"$TMP/err"); then
  if [ "$got" = '[]' ]; then
    ok 'no tracked path in this repository is a dependency manifest'
  else
    not_ok "tracked paths the checker would read as dependency manifests: $got"
  fi
else
  not_ok "manifest scan failed: $(head -c 200 "$TMP/err")"
fi

echo "lockfiles-jq: $passes passed, $failures failed"
[ "$failures" -eq 0 ] && [ "$passes" -eq 6 ]
