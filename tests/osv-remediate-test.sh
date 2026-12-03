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

# ---- discover -------------------------------------------------------------
SWEEP=$ROOT/scripts/osv-remediate.sh
DFIX=$ROOT/tests/fixtures/discover

# A gh stand-in on PATH: `gh api ENDPOINT [--paginate] [--jq EXPR] [-H ...]`
# is answered from fixture files in $GH_FIX, and argv is logged to $GH_LOG.
#   repos.json                 one page of /installation/repositories
#   tree-NAME.json | .409      git tree (a .409 marker answers "empty repository")
#   ci-NAME.yml, pkg-NAME.json contents of the file in the repo
# Anything absent answers 404, so an unplanned request fails loudly.
make_gh_stub() {
  mkdir -p "$TMP/bin"
  cat >"$TMP/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$GH_LOG"
[ "$1" = api ] || { echo "stub gh: unexpected: $*" >&2; exit 2; }
endpoint=${2#/}
shift 2
jqexpr=
while [ $# -gt 0 ]; do
  case $1 in
    --jq) jqexpr=$2; shift ;;
    -H) shift ;;
  esac
  shift
done
emit() {
  if [ -n "$jqexpr" ]; then jq -r "$jqexpr" "$1"; else cat "$1"; fi
}
notfound() { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
case $endpoint in
  installation/repositories*)
    emit "$GH_FIX/repos.json"
    if [ -e "$GH_FIX/repos.fail" ]; then echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; fi ;;
  repos/*/*/git/trees/*)
    name=$(printf '%s' "$endpoint" | cut -d/ -f3)
    if [ -e "$GH_FIX/tree-$name.409" ]; then echo "gh: Git Repository is empty. (HTTP 409)" >&2; exit 1; fi
    [ -e "$GH_FIX/tree-$name.json" ] || notfound
    emit "$GH_FIX/tree-$name.json" ;;
  repos/*/*/contents/.github/workflows/ci.yml*)
    name=$(printf '%s' "$endpoint" | cut -d/ -f3)
    [ -e "$GH_FIX/ci-$name.yml" ] || notfound
    cat "$GH_FIX/ci-$name.yml" ;;
  repos/*/*/contents/package.json*)
    name=$(printf '%s' "$endpoint" | cut -d/ -f3)
    [ -e "$GH_FIX/pkg-$name.json" ] || notfound
    cat "$GH_FIX/pkg-$name.json" ;;
  *) notfound ;;
esac
STUB
  chmod +x "$TMP/bin/gh"
}
make_gh_stub

# fresh_fix: a private copy of the fixtures for a case to alter.
fresh_fix() { rm -rf "$TMP/fx"; cp -R "$DFIX" "$TMP/fx"; }

# discover [ARGS...]: run the sweeper's discover mode; sets out, err, rc.
discover() {
  : >"$TMP/gh.log"
  rc=0
  out=$(GH_FIX=$TMP/fx GH_LOG=$TMP/gh.log PATH="$TMP/bin:$PATH" bash "$SWEEP" discover "$@" 2>"$TMP/derr") || rc=$?
  err=$(cat "$TMP/derr")
}

# check_fail NAME RC WANT_RC ERR WANT_SUBSTRING
check_fail() {
  case $4 in
    *"$5"*) if [ "$2" = "$3" ]; then ok "$1"; else not_ok "$1: exit $2 want $3 ($4)"; fi ;;
    *) not_ok "$1: exit $2, stderr did not contain '$5': $4" ;;
  esac
}

discover_derives_population() {
  fresh_fix
  discover
  check 'discover: exit 0' "$rc" 0
  check 'discover: five repos, sorted, archived and lockfile-free excluded' "$(printf '%s' "$out" | jq -c .)" \
    '[{"repo":"craft","default_branch":"main","lockfiles":["package-lock.json"],"node_major":"24","package_manager":"npm"},{"repo":"levelflow-cloud","default_branch":"main","lockfiles":["apps/web/package-lock.json","package-lock.json"],"node_major":"24","package_manager":"npm"},{"repo":"mimic","default_branch":"main","lockfiles":["package-lock.json"],"node_major":"24","package_manager":"npm"},{"repo":"pathfinder","default_branch":"main","lockfiles":["pnpm-lock.yaml"],"node_major":"24","package_manager":"pnpm@10.34.5"},{"repo":"thats-extra","default_branch":"main","lockfiles":["package-lock.json"],"node_major":"24","package_manager":"npm"}]'
  case $(cat "$TMP/gh.log") in
    *'installation/repositories'*'--paginate'*) ok 'discover: reads every page of the installation' ;;
    *) not_ok "discover: no --paginate on the installation call: $(cat "$TMP/gh.log")" ;;
  esac
  case $(cat "$TMP/gh.log") in
    *old-thing*) not_ok 'discover: fetched an archived repo' ;;
    *) ok 'discover: never fetches an archived repo' ;;
  esac
}

discover_skips_repos_without_lockfiles() {
  fresh_fix
  discover
  got=$(printf '%s' "$out" | jq -c '[.[].repo] | index("windwardline")')
  check 'discover: repo with no lockfile is absent' "$got" 'null'
}

discover_skips_empty_repository() {
  fresh_fix
  rm "$TMP/fx/tree-mimic.json"
  : >"$TMP/fx/tree-mimic.409"
  discover
  check 'discover: empty repo skipped, rest kept' "$(printf '%s' "$out" | jq -c '[.[].repo]')" \
    '["craft","levelflow-cloud","pathfinder","thats-extra"]'
  case $err in
    *mimic*empty*) ok 'discover: names the skipped empty repo on stderr' ;;
    *) not_ok "discover: no skip note: $err" ;;
  esac
}

empty_population_fails() {
  fresh_fix
  for n in craft levelflow-cloud mimic pathfinder thats-extra; do
    jq '.tree |= map(select(.path | test("lock") | not))' "$DFIX/tree-$n.json" >"$TMP/fx/tree-$n.json"
  done
  discover
  check_fail 'empty population: repos without lockfiles' "$rc" 1 "$err" 'refusing a vacuous pass'
  fresh_fix
  echo '{"total_count":0,"repositories":[]}' >"$TMP/fx/repos.json"
  discover
  check_fail 'empty population: no repositories' "$rc" 1 "$err" 'refusing a vacuous pass'
}

truncated_tree_fails() {
  fresh_fix
  jq '.truncated = true' "$DFIX/tree-mimic.json" >"$TMP/fx/tree-mimic.json"
  discover
  check_fail 'truncated tree: exit 1 naming the repo' "$rc" 1 "$err" 'mimic: tree is truncated'
  check 'truncated tree: no partial output' "$out" ''
}

unsupported_lockfile_errors() {
  fresh_fix
  jq '.tree += [{"type":"blob","path":"yarn.lock"}]' "$DFIX/tree-craft.json" >"$TMP/fx/tree-craft.json"
  discover
  check_fail 'unsupported lockfile: yarn.lock names the repo' "$rc" 1 "$err" 'craft: unsupported lockfile yarn.lock'
}

mixed_lockfile_types_error() {
  fresh_fix
  jq '.tree += [{"type":"blob","path":"pnpm-lock.yaml"}]' "$DFIX/tree-craft.json" >"$TMP/fx/tree-craft.json"
  discover
  check_fail 'mixed lockfile types' "$rc" 1 "$err" 'craft: mixed lockfile types'
}

discover_single_repo() {
  fresh_fix
  discover --repo pathfinder
  check 'single repo: only that repo' "$(printf '%s' "$out" | jq -c '[.[].repo]')" '["pathfinder"]'
  case $(cat "$TMP/gh.log") in
    *craft*) not_ok 'single repo: fetched another repo' ;;
    *) ok 'single repo: no other repo is fetched' ;;
  esac
  discover --repo nonesuch
  check_fail 'single repo: not in the installation' "$rc" 1 "$err" 'nonesuch'
  discover --repo old-thing
  check_fail 'single repo: archived' "$rc" 1 "$err" 'old-thing'
  discover --repo windwardline
  check_fail 'single repo: no lockfile' "$rc" 1 "$err" 'windwardline'
}

pnpm_needs_package_manager() {
  fresh_fix
  rm "$TMP/fx/pkg-pathfinder.json"
  discover
  check_fail 'pnpm without package.json: names the repo' "$rc" 1 "$err" 'pathfinder'
  echo '{"name":"pathfinder"}' >"$TMP/fx/pkg-pathfinder.json"
  discover
  check_fail 'pnpm without packageManager' "$rc" 1 "$err" 'pathfinder: pnpm-lock.yaml needs packageManager'
  echo '{"packageManager":"pnpm@10.34.5+sha512.abc123"}' >"$TMP/fx/pkg-pathfinder.json"
  discover
  check 'packageManager kept verbatim with its hash suffix' \
    "$(printf '%s' "$out" | jq -r '.[] | select(.repo=="pathfinder") | .package_manager')" 'pnpm@10.34.5+sha512.abc123'
}

no_declared_node_major_errors() {
  fresh_fix
  rm "$TMP/fx/ci-craft.yml"
  discover
  check_fail 'no ci.yml' "$rc" 1 "$err" 'craft: no declared Node major'
  fresh_fix
  sed -i.bak "s/node-version: '24'/node-version-file: .nvmrc/" "$TMP/fx/ci-craft.yml"
  discover
  check_fail 'node-version-file' "$rc" 1 "$err" 'craft: no declared Node major'
  fresh_fix
  sed -i.bak "s/node-version: '24'/node-version: 24.1.0/" "$TMP/fx/ci-craft.yml"
  discover
  check 'node-version 24.1.0 gives major "24"' "$(printf '%s' "$out" | jq -r '.[0].node_major')" '24'
}

tree_fetch_failure_is_not_skipped() {
  fresh_fix
  rm "$TMP/fx/tree-mimic.json"
  discover
  check_fail 'tree 404 is exit 1 naming the repo' "$rc" 1 "$err" 'mimic'
}

installation_listing_failure_fails() {
  fresh_fix
  : >"$TMP/fx/repos.fail"
  discover
  check_fail 'listing fails after one page: exit 1 with a message' "$rc" 1 "$err" 'could not list installation repositories'
  check 'listing fails after one page: no partial output' "$out" ''
}

dispatcher_usage() {
  rc=0
  bash "$SWEEP" remediate 2>"$TMP/derr" || rc=$?
  check_fail 'remediate: not implemented yet' "$rc" 2 "$(cat "$TMP/derr")" 'not implemented'
  rc=0
  bash "$SWEEP" bogus 2>"$TMP/derr" || rc=$?
  check_fail 'unknown subcommand' "$rc" 2 "$(cat "$TMP/derr")" 'usage'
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
discover_derives_population
discover_skips_repos_without_lockfiles
discover_skips_empty_repository
empty_population_fails
truncated_tree_fails
unsupported_lockfile_errors
mixed_lockfile_types_error
discover_single_repo
pnpm_needs_package_manager
no_declared_node_major_errors
tree_fetch_failure_is_not_skipped
installation_listing_failure_fails
dispatcher_usage
"

for c in $CASES; do "$c"; done

echo "osv-remediate: $passes passed, $failures failed"
[ "$failures" -eq 0 ] && [ "$passes" -gt 0 ]
