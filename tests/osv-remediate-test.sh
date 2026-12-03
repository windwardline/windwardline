#!/bin/bash
# Tests for the OSV remediation sweeper. One function per named case; add a case
# by writing a function and listing it in CASES.

set -u
LC_ALL=C
export LC_ALL

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB=$ROOT/scripts/lib
FIX=$ROOT/tests/fixtures/osv
TMP=$(mktemp -d "${TMPDIR:-/tmp}/osv-remediate-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

passes=0
failures=0
ok() { printf 'ok - %s\n' "$1"; passes=$((passes + 1)); }
not_ok() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }

# classify FILE [JQ_PATH_EXPR]: run the classifier, print compact JSON.
classify() { jq -L "$LIB" -c -f "$LIB/osv-findings.jq" "$1" 2>"$TMP/err"; }

# check NAME GOT WANT
check() {
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    not_ok "$1: got ${2:-<nothing>} want $3 $(head -c 200 "$TMP/err" 2>/dev/null)"
  fi
}

classify_fixable() {
  check 'fixable: cross-spawn 7.0.6 fixed at 7.1.0' "$(classify "$FIX/fixable.json")" \
    '{"fixable":[{"package":"cross-spawn","version":"7.0.6","fixed":"7.1.0","ids":["GHSA-ghv9-86vm-4v8m"],"lockfiles":["package-lock.json"]}],"unfixable":[],"count":1}'
}

classify_takes_highest_fix_per_package() {
  got=$(classify "$FIX/mixed.json" | jq -c '.fixable[] | select(.package == "minimatch") | [.fixed, .ids]')
  check 'highest fix wins across advisories (11.0.7 and 11.0.8 give 11.0.8)' "$got" \
    '["11.0.8",["GHSA-mm11-0007-aaaa","GHSA-mm11-0008-bbbb"]]'
  got=$(classify "$FIX/mixed.json" | jq -c '[.fixable[] | select(.package == "cross-spawn") | .fixed]')
  check 'affected entries for other packages are ignored (7.0.8 from cross-spawn alias does not outrank 7.1.0)' "$got" '["7.1.0"]'
  got=$(classify "$FIX/mixed.json" | jq -c '[.fixable[].package], [.unfixable[].package], .count')
  check 'mixed: sorted by package, split fixable and unfixable' "$got" \
    '["cross-spawn","minimatch"]
["picomatch"]
3'
}

classify_unfixable() {
  check 'unfixable: last_affected only' "$(classify "$FIX/unfixable.json")" \
    '{"fixable":[],"unfixable":[{"package":"picomatch","version":"4.0.7","ids":["GHSA-pm40-0007-cccc"],"lockfiles":["package-lock.json"]}],"count":1}'
}

classify_prerelease_fix_is_unfixable() {
  jq '.results[0].packages[0].vulnerabilities[0].affected[0].ranges[0].events[1].fixed = "7.1.0-rc.1"' \
    "$FIX/fixable.json" >"$TMP/pre.json"
  got=$(classify "$TMP/pre.json" | jq -c '[(.fixable | length), (.unfixable | length)]')
  check 'prerelease fixed value is ignored, leaving the package unfixable' "$got" '[0,1]'
}

classify_one_unfixable_advisory_taints_package() {
  jq '.results[0].packages[0].vulnerabilities += [{"id":"GHSA-zzzz-0000-zzzz","affected":[{"package":{"name":"cross-spawn","ecosystem":"npm"},"ranges":[{"type":"SEMVER","events":[{"introduced":"0"},{"last_affected":"9.0.0"}]}]}]}]' \
    "$FIX/fixable.json" >"$TMP/taint.json"
  got=$(classify "$TMP/taint.json" | jq -c '[(.fixable | length), (.unfixable[0].ids)]')
  check 'any advisory without a fix makes the package unfixable' "$got" \
    '[0,["GHSA-ghv9-86vm-4v8m","GHSA-zzzz-0000-zzzz"]]'
}

classify_range_must_apply_to_version() {
  # Installed 7.2.0 is above the only fixed event, so the range does not apply.
  jq '.results[0].packages[0].package.version = "7.2.0"' "$FIX/fixable.json" >"$TMP/above.json"
  got=$(classify "$TMP/above.json" | jq -c '[(.fixable | length), (.unfixable | length)]')
  check 'a range the version is already past gives no fix' "$got" '[0,1]'
}

classify_semver_compares_numerically() {
  jq '.results[0].packages[0].package.version = "11.0.4"
      | .results[0].packages[0].vulnerabilities[0].affected[0].ranges[0].events = [{"introduced":"11.0.0"},{"fixed":"11.0.10"}]
      | .results[0].packages[0].vulnerabilities[0].affected[0].package.name = "cross-spawn"' \
    "$FIX/fixable.json" >"$TMP/num.json"
  got=$(classify "$TMP/num.json" | jq -c '.fixable[0].fixed')
  check '11.0.10 is above 11.0.4 (numeric, not lexical)' "$got" '"11.0.10"'
}

classify_clean() {
  check 'clean: no findings' "$(classify "$FIX/clean.json")" '{"fixable":[],"unfixable":[],"count":0}'
}

duplicate_across_lockfiles_merged() {
  check 'same package in two lockfiles is one entry listing both' "$(classify "$FIX/two-lockfiles.json")" \
    '{"fixable":[{"package":"cross-spawn","version":"7.0.6","fixed":"7.1.0","ids":["GHSA-ghv9-86vm-4v8m"],"lockfiles":["apps/web/package-lock.json","package-lock.json"]}],"unfixable":[],"count":1}'
}

CASES="
classify_fixable
classify_takes_highest_fix_per_package
classify_unfixable
classify_prerelease_fix_is_unfixable
classify_one_unfixable_advisory_taints_package
classify_range_must_apply_to_version
classify_semver_compares_numerically
classify_clean
duplicate_across_lockfiles_merged
"

for c in $CASES; do "$c"; done

echo "osv-remediate: $passes passed, $failures failed"
[ "$failures" -eq 0 ] && [ "$passes" -gt 0 ]
