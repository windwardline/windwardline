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
#   ci-NAME.yml, security-NAME.yml, pkg-NAME.json contents of the file in the repo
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
  repos/*/*/contents/.github/workflows/security.yml*)
    name=$(printf '%s' "$endpoint" | cut -d/ -f3)
    [ -e "$GH_FIX/security-$name.yml" ] || notfound
    cat "$GH_FIX/security-$name.yml" ;;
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
    '[{"repo":"craft","default_branch":"main","lockfiles":["package-lock.json"],"node_major":"24","package_manager":"npm","osv_scanner_version":"v2.8.0"},{"repo":"levelflow-cloud","default_branch":"main","lockfiles":["apps/web/package-lock.json","package-lock.json"],"node_major":"24","package_manager":"npm","osv_scanner_version":"v2.8.0"},{"repo":"mimic","default_branch":"main","lockfiles":["package-lock.json"],"node_major":"24","package_manager":"npm","osv_scanner_version":"v2.8.0"},{"repo":"pathfinder","default_branch":"main","lockfiles":["pnpm-lock.yaml"],"node_major":"24","package_manager":"pnpm@10.34.5","osv_scanner_version":"v2.7.1"},{"repo":"thats-extra","default_branch":"main","lockfiles":["package-lock.json"],"node_major":"24","package_manager":"npm","osv_scanner_version":"v2.8.0"}]'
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
  jq '.tree += [{"mode":"100644","type":"blob","path":"yarn.lock"}]' "$DFIX/tree-craft.json" >"$TMP/fx/tree-craft.json"
  discover
  check_fail 'unsupported lockfile: yarn.lock names the repo' "$rc" 1 "$err" 'craft: unsupported lockfile yarn.lock'
}

mixed_lockfile_types_error() {
  fresh_fix
  jq '.tree += [{"mode":"100644","type":"blob","path":"pnpm-lock.yaml"}]' "$DFIX/tree-craft.json" >"$TMP/fx/tree-craft.json"
  discover
  check_fail 'mixed lockfile types' "$rc" 1 "$err" 'craft: mixed lockfile types'
}

discover_rejects_symlinked_lockfile() {
  fresh_fix
  jq '(.tree[] | select(.path == "package-lock.json") | .mode) = "120000"' "$DFIX/tree-craft.json" >"$TMP/fx/tree-craft.json"
  discover
  check_fail 'symlinked lockfile: discover refuses it by mode' "$rc" 1 "$err" \
    'error: craft: package-lock.json is not a regular file (mode 120000)'
  check 'symlinked lockfile: no partial output' "$out" ''
  fresh_fix
  jq '(.tree[] | select(.path == "package-lock.json") | .mode) = "100755"' "$DFIX/tree-craft.json" >"$TMP/fx/tree-craft.json"
  discover
  check 'executable lockfile (100755) is a regular file' "$rc" 0
  fresh_fix
  jq '(.tree[] | select(.path == "package-lock.json")) |= del(.mode)' "$DFIX/tree-craft.json" >"$TMP/fx/tree-craft.json"
  discover
  check_fail 'lockfile with no mode: refused' "$rc" 1 "$err" 'error: craft: package-lock.json is not a regular file (mode none)'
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

discover_rejects_bad_package_manager() {
  fresh_fix
  local bad
  for bad in 'pnpm@9.0.0$(touch x)' 'pnpm@9.0.0;id' 'yarn@4.0.0' 'pnpm@latest'; do
    jq -n --arg v "$bad" '{packageManager: $v}' >"$TMP/fx/pkg-pathfinder.json"
    discover
    check_fail "bad packageManager $bad" "$rc" 1 "$err" "pathfinder: unsupported packageManager"
  done
  echo '{"packageManager":"pnpm@10.34.5+sha512.abc123"}' >"$TMP/fx/pkg-pathfinder.json"
  discover
  check '+sha512 packageManager still accepted' "$rc" 0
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

# The scanner a leg installs is the one its repo's own gate pins.
scanner_version_comes_from_the_gate() {
  local f=$TMP/fx/security-craft.yml bad
  fresh_fix
  rm "$f"
  discover
  check_fail 'no security.yml' "$rc" 1 "$err" 'craft: no osv-scanner version'
  fresh_fix
  sed -i.bak '/uses:/d' "$f"
  discover
  check_fail 'no reusable scan pin' "$rc" 1 "$err" 'craft: no osv-scanner version'
  # The tag becomes part of a download URL, so nothing but a release tag passes.
  for bad in '' '# v2' '# v2.8.0/../../evil' '# main'; do
    fresh_fix
    BAD=$bad perl -pi -e 's/# v2\.8\.0/$ENV{BAD}/' "$f"
    discover
    check_fail "scan pin comment '$bad'" "$rc" 1 "$err" 'craft: no osv-scanner version'
  done
  fresh_fix
  sed -n '/^  dependencies:/,$p' "$f" | sed 's/dependencies/again/; s/v2\.8\.0/v2.7.1/' >"$TMP/second"
  cat "$TMP/second" >>"$f"
  discover
  check_fail 'two gates on two versions' "$rc" 1 "$err" 'craft: no osv-scanner version'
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
  check_fail 'remediate without --target is a usage error' "$rc" 2 "$(cat "$TMP/derr")" 'usage'
  rc=0
  bash "$SWEEP" bogus 2>"$TMP/derr" || rc=$?
  check_fail 'unknown subcommand' "$rc" 2 "$(cat "$TMP/derr")" 'usage'
}

# ---- remediate ------------------------------------------------------------
RFIX=$ROOT/tests/fixtures/remediate
TOKEN=stub-token-for-tests
NOW=$(jq -n '"2026-12-03T14:07:00Z" | fromdate')
DAY=86400
BRANCH=fleet/osv-remediation-20261203
CRAFT='{"repo":"craft","default_branch":"main","lockfiles":["package-lock.json"],"node_major":"24","package_manager":"npm"}'
PATHFINDER='{"repo":"pathfinder","default_branch":"main","lockfiles":["pnpm-lock.yaml"],"node_major":"24","package_manager":"pnpm@10.34.5"}'
WRITES='^api (POST|PATCH|PUT|DELETE) |^pr merge'
BOT='osv-sweeper[bot]'
# HEAD_SHA: what GET pulls/N answers as the head commit unless a case routes it;
# GET pulls/90, the PR a run creates, answers the head this run pushed.
HEAD_SHA=1111111111111111111111111111111111111111

# Stubs for remediate live in their own directory so discover's gh is untouched.
#   gh           answers `gh api` from "METHOD<TAB>GLOB<TAB>STATUS<TAB>FILE"
#                routes, case routes ($TMP/routes.case) before the defaults. An
#                unrouted GET answers 404; an unrouted write fails loudly. Logs
#                "api METHOD ENDPOINT" or "pr merge ARGS" to $GH_LOG and every
#                --input body to $GH_BODIES. STATUS "leak" fails with the token
#                in its message; STATUS "pushed" answers the head of the
#                sweeper branch on the bare remote under $GH_REMOTES.
#   osv-scanner  emits $OSV_BEFORE when the lockfile holds $OSV_MARKER, else
#                $OSV_AFTER, with source.path made absolute as the real one
#                does; exit 1 when it reports a vulnerability. $OSV_RC forces
#                an exit code, $OSV_GARBAGE forces non-JSON output.
#   npm          `update` copies $NPM_AFTER over the lockfile and appends to
#                $NPM_TOUCH; `view PKG time --json` answers $NPM_TIME, or fails
#                when $NPM_VIEW_FAIL is set.
#   pnpm, node   report $PNPM_VERSION and $NODE_VERSION; pnpm update is a no-op.
make_remediate_stubs() {
  mkdir -p "$TMP/rbin" "$TMP/resp"
  cat >"$TMP/rbin/gh" <<'STUB'
#!/bin/bash
if [ "$1" = pr ] && [ "$2" = merge ]; then
  shift 2
  printf 'pr merge %s\n' "$*" >>"$GH_LOG"
  case " $* " in
    *' --auto '*) if [ -n "${GH_MERGE_FAIL:-}" ]; then echo 'GraphQL: auto-merge refused' >&2; exit 1; fi ;;
  esac
  exit 0
fi
[ "$1" = api ] || { printf '%s\n' "$*" >>"$GH_LOG"; echo "stub gh: unexpected: $*" >&2; exit 2; }
shift
method=GET endpoint= jqexpr= input=
while [ $# -gt 0 ]; do
  case $1 in
    -X) method=$2; shift ;;
    --jq) jqexpr=$2; shift ;;
    --input) input=$2; shift ;;
    -H) shift ;;
    --paginate) ;;
    -*) echo "stub gh: unknown flag $1" >&2; exit 2 ;;
    *) endpoint=${1#/} ;;
  esac
  shift
done
printf 'api %s %s\n' "$method" "$endpoint" >>"$GH_LOG"
if [ -n "$input" ]; then
  { printf '=== %s %s\n' "$method" "$endpoint"; cat "$input"; printf '\n'; } >>"$GH_BODIES"
fi
while IFS=$'\t' read -r m glob status file; do
  [ "$m" = "$method" ] || continue
  # shellcheck disable=SC2053
  [[ $endpoint == $glob ]] || continue
  case $status in
    200)
      [ "$file" = none ] && exit 0
      if [ -n "$jqexpr" ]; then jq -r "$jqexpr" "$GH_RESP/$file"; else cat "$GH_RESP/$file"; fi
      exit 0 ;;
    pushed)
      # The head of the sweeper branch this run pushed to the bare remote.
      r=${endpoint#repos/windwardline/}
      sha=$(GIT_LOG=/dev/null git --git-dir="$GH_REMOTES/${r%%/*}.git" for-each-ref \
        --format='%(objectname)' 'refs/heads/fleet/osv-remediation-*' | tail -1)
      body=$(jq -nc --arg s "$sha" '{head: {sha: $s}}')
      if [ -n "$jqexpr" ]; then jq -r "$jqexpr" <<<"$body"; else printf '%s\n' "$body"; fi
      exit 0 ;;
    leak) echo "gh: upstream said $GH_TOKEN (HTTP 500)" >&2; exit 1 ;;
    *) echo "gh: stub refusal (HTTP $status)" >&2; exit 1 ;;
  esac
done < <(cat "$GH_ROUTES_CASE" "$GH_ROUTES_DEFAULT")
if [ "$method" = GET ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
echo "stub gh: unplanned $method $endpoint" >&2
exit 1
STUB
  cat >"$TMP/rbin/osv-scanner" <<'STUB'
#!/bin/bash
printf 'osv-scanner %s\n' "$*" >>"$TOOL_LOG"
if [ -n "${GH_TOKEN+x}${GITHUB_TOKEN+x}${GH_ENTERPRISE_TOKEN+x}" ]; then echo 'TOKEN-SEEN osv-scanner' >>"$TOOL_LOG"; fi
if [ -n "${CLONE_CONFIG:-}" ] && [ -f .git/config ]; then cp .git/config "$CLONE_CONFIG"; fi
lock=
for a in "$@"; do case $a in --lockfile=*) lock=${a#--lockfile=} ;; esac; done
[ -f "$lock" ] || { echo "failed to resolve path: $lock" >&2; exit 127; }
if [ -n "${OSV_GARBAGE:-}" ]; then echo 'Scanning... not json'; exit 1; fi
if [ -n "${OSV_RC:-}" ]; then echo 'internal error' >&2; exit "$OSV_RC"; fi
if grep -q -- "$OSV_MARKER" "$lock"; then src=$OSV_BEFORE; else src=$OSV_AFTER; fi
jq --arg p "$PWD/$lock" '.results |= map(.source.path = $p)' "$src"
if jq -e '[.results[].packages[]? | select((.vulnerabilities // []) | length > 0)] | length > 0' "$src" >/dev/null; then
  exit 1
fi
exit 0
STUB
  cat >"$TMP/rbin/npm" <<'STUB'
#!/bin/bash
printf 'npm %s\n' "$*" >>"$TOOL_LOG"
if [ -n "${GH_TOKEN+x}${GITHUB_TOKEN+x}${GH_ENTERPRISE_TOKEN+x}" ]; then echo "TOKEN-SEEN npm $1" >>"$TOOL_LOG"; fi
case $1 in
  --version) echo 11.6.2 ;;
  update)
    if [ -n "${NPM_AFTER:-}" ]; then cp "$NPM_AFTER" package-lock.json; fi
    if [ -n "${NPM_TOUCH:-}" ]; then echo ' ' >>"$NPM_TOUCH"; fi ;;
  view)
    if [ -n "${NPM_VIEW_FAIL:-}" ]; then echo 'npm error code ENOTFOUND' >&2; exit 1; fi
    cat "$NPM_TIME" ;;
  *) echo "stub npm: unexpected $*" >&2; exit 2 ;;
esac
STUB
  cat >"$TMP/rbin/pnpm" <<'STUB'
#!/bin/bash
printf 'pnpm %s\n' "$*" >>"$TOOL_LOG"
if [ -n "${GH_TOKEN+x}${GITHUB_TOKEN+x}${GH_ENTERPRISE_TOKEN+x}" ]; then echo "TOKEN-SEEN pnpm $1" >>"$TOOL_LOG"; fi
case $1 in
  --version) echo "$PNPM_VERSION" ;;
  update)
    # Real pnpm rewrites a direct dependency's range in package.json unless
    # --no-save is given.
    case " $* " in
      *' --no-save '*) ;;
      *) sed -i.bak 's/"\^7\.0\.0"/"^7.1.0"/' package.json && rm -f package.json.bak ;;
    esac
    if [ -n "${PNPM_AFTER:-}" ]; then cp "$PNPM_AFTER" pnpm-lock.yaml; fi ;;
  *) echo "stub pnpm: unexpected $*" >&2; exit 2 ;;
esac
STUB
  # git: logs argv and the LFS smudge setting to $GIT_LOG, then runs real git.
  local real_git
  real_git=$(command -v git)
  cat >"$TMP/rbin/git" <<STUB
#!/bin/bash
printf '%s\n' "git LFS_SKIP=\${GIT_LFS_SKIP_SMUDGE:-unset} \$*" >>"\$GIT_LOG"
exec "$real_git" "\$@"
STUB
  cat >"$TMP/rbin/node" <<'STUB'
#!/bin/bash
if [ -n "${GH_TOKEN+x}${GITHUB_TOKEN+x}${GH_ENTERPRISE_TOKEN+x}" ]; then echo 'TOKEN-SEEN node' >>"$TOOL_LOG"; fi
echo "$NODE_VERSION"
STUB
  chmod +x "$TMP/rbin"/*

  echo '[]' >"$TMP/resp/empty"
  echo '{}' >"$TMP/resp/obj"
  echo '{"number":77}' >"$TMP/resp/issue77"
  echo '{"number":90}' >"$TMP/resp/pull90"
  echo "{\"head\":{\"sha\":\"$HEAD_SHA\"}}" >"$TMP/resp/prhead"
  echo '[{"filename":"package-lock.json"}]' >"$TMP/resp/files-npm"
  echo '[{"filename":"pnpm-lock.yaml"}]' >"$TMP/resp/files-pnpm"
  printf '%s\n' \
    'GET	repos/windwardline/*/issues?labels=osv-remediation&state=open*	200	empty' \
    'GET	repos/windwardline/*/issues?labels=osv-remediation&state=closed*	200	empty' \
    'GET	repos/windwardline/*/labels/osv-remediation	200	obj' \
    'GET	repos/windwardline/*/pulls?state=open*	200	empty' \
    'GET	repos/windwardline/*/pulls?state=closed*	200	empty' \
    'GET	repos/windwardline/craft/pulls/*/files*	200	files-npm' \
    'GET	repos/windwardline/pathfinder/pulls/*/files*	200	files-pnpm' \
    'GET	repos/windwardline/*/pulls/90	pushed	-' \
    'GET	repos/windwardline/*/pulls/[0-9]*	200	prhead' \
    'GET	repos/windwardline/*/dependabot/alerts*	200	empty' \
    'POST	repos/windwardline/*/issues	200	issue77' \
    'POST	repos/windwardline/*/issues/*/comments	200	obj' \
    'POST	repos/windwardline/*/issues/*/labels	200	empty' \
    'PATCH	repos/windwardline/*/issues/*	200	obj' \
    'POST	repos/windwardline/*/pulls	200	pull90' \
    'PATCH	repos/windwardline/*/pulls/*	200	obj' \
    'DELETE	repos/windwardline/*/git/refs/heads/*	200	none' \
    >"$TMP/routes.default"

  # A clone of https://github.com/windwardline/R.git lands
  # on the bare repo $TMP/remotes/R.git; commits carry a test identity.
  cat >"$TMP/gitconfig" <<EOF
[user]
	name = OSV Sweeper Test
	email = sweeper-test@example.invalid
[init]
	defaultBranch = main
[protocol "file"]
	allow = always
[url "file://$TMP/remotes/"]
	insteadOf = https://github.com/windwardline/
EOF
}
make_remediate_stubs

tgit() { GIT_CONFIG_GLOBAL=$TMP/gitconfig GIT_CONFIG_NOSYSTEM=1 git "$@"; }
# route METHOD GLOB STATUS FILE: a case route, matched before the defaults.
route() { printf '%s\t%s\t%s\t%s\n' "$@" >>"$TMP/routes.case"; }
# respond NAME JSON: a response file for route.
respond() { printf '%s\n' "$2" >"$TMP/resp/$1"; }

# make_remote NAME KIND: a bare repo whose main holds a vulnerable lockfile,
# plus a branch `throwaway` at the same commit.
make_remote() {
  local src=$TMP/src-$1 bare=$TMP/remotes/$1.git
  rm -rf "$src" "$bare"
  mkdir -p "$src" "$bare"
  if [ "$2" = pnpm ]; then
    cp "$RFIX/pnpm-package.json" "$src/package.json"
    cp "$RFIX/pnpm-lock.yaml.fixture" "$src/pnpm-lock.yaml"
    cp "$RFIX/pnpm-workspace.yaml" "$src/pnpm-workspace.yaml"
  else
    cp "$RFIX/package.json.fixture" "$src/package.json"
    cp "$RFIX/lock-before.json" "$src/package-lock.json"
  fi
  tgit -C "$src" init -q
  tgit -C "$src" add -A
  tgit -C "$src" commit -q -m init
  tgit -C "$src" branch throwaway
  tgit -C "$bare" init -q --bare
  tgit -C "$src" push -q "$bare" main throwaway
}

# reset_case [pnpm]: a fresh remote, no case routes, and the default scenario:
# one fixable finding that npm update clears.
reset_case() {
  : >"$TMP/routes.case"
  if [ "${1:-npm}" = pnpm ]; then make_remote pathfinder pnpm; else make_remote craft npm; fi
  OSV_BEFORE=$RFIX/osv-before.json
  OSV_AFTER=$RFIX/osv-after.json
  OSV_MARKER='"7.0.6"'
  OSV_RC=
  OSV_GARBAGE=
  NPM_AFTER=$RFIX/lock-after.json
  NPM_TOUCH=
  NPM_VIEW_FAIL=
  NPM_TIME=$TMP/npm-time.json
  echo '{}' >"$NPM_TIME"
  NODE_VERSION=v24.11.1
  PNPM_VERSION=10.34.5
  PNPM_AFTER=
  GH_MERGE_FAIL=
  BOT_LOGIN=$BOT
}

# published_days_ago VERSION DAYS [array]: registry time for VERSION, DAYS
# before NOW. npm before 12 prints `npm view PKG time --json` as an object;
# npm 12 wraps that object in a one-element array, and `array` emits that.
published_days_ago() {
  jq -n --arg v "$1" --argjson t $((NOW - $2 * DAY)) --arg shape "${3:-object}" \
    '{($v): ($t | todate | sub("Z$"; ".123Z"))} | if $shape == "array" then [.] else . end' >"$NPM_TIME"
}

# remediate TARGET [ARGS...]: run remediate; sets out, err, rc.
remediate() {
  : >"$TMP/gh.log"
  : >"$TMP/gh.bodies"
  : >"$TMP/tool.log"
  : >"$TMP/git.log"
  rm -f "$TMP/clone-config"
  rc=0
  out=$(cd "$TMP" && env GH_TOKEN="$TOKEN" GITHUB_TOKEN="$TOKEN" GH_ENTERPRISE_TOKEN="$TOKEN" CLONE_CONFIG="$TMP/clone-config" GH_LOG="$TMP/gh.log" GH_BODIES="$TMP/gh.bodies" GH_RESP="$TMP/resp" \
    SWEEPER_BOT_LOGIN="$BOT_LOGIN" GH_REMOTES="$TMP/remotes" GIT_LOG="$TMP/git.log" GH_MERGE_FAIL="$GH_MERGE_FAIL" PNPM_AFTER="$PNPM_AFTER" \
    GH_ROUTES_CASE="$TMP/routes.case" GH_ROUTES_DEFAULT="$TMP/routes.default" TOOL_LOG="$TMP/tool.log" \
    OSV_BEFORE="$OSV_BEFORE" OSV_AFTER="$OSV_AFTER" OSV_MARKER="$OSV_MARKER" OSV_RC="$OSV_RC" OSV_GARBAGE="$OSV_GARBAGE" \
    NPM_AFTER="$NPM_AFTER" NPM_TOUCH="$NPM_TOUCH" NPM_VIEW_FAIL="$NPM_VIEW_FAIL" NPM_TIME="$NPM_TIME" \
    NODE_VERSION="$NODE_VERSION" PNPM_VERSION="$PNPM_VERSION" \
    GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1 PATH="$TMP/rbin:$PATH" \
    bash "$SWEEP" remediate --target "$1" --now "$NOW" "${@:2}" 2>"$TMP/rerr") || rc=$?
  err=$(cat "$TMP/rerr")
}

# has NAME FILE ERE / lacks NAME FILE ERE: a log line matches, or none does.
has() {
  local hits
  hits=$(grep -cE -- "$3" "$2")
  if [ "$hits" -gt 0 ]; then ok "$1"; else not_ok "$1: no /$3/ in $(basename "$2"): $(head -c 600 "$2")"; fi
}
lacks() {
  local hits
  hits=$(grep -cE -- "$3" "$2")
  if [ "$hits" -eq 0 ]; then ok "$1"; else not_ok "$1: found /$3/ in $(basename "$2"): $(grep -E -- "$3" "$2" | head -3)"; fi
}
# action NAME WANT: the summary line's action field.
action() { check "$1" "$(printf '%s' "$out" | cut -f5)" "$2"; }
# remote_branches NAME: the bare remote's branches on one line.
remote_branches() { tgit -C "$TMP/remotes/$1.git" for-each-ref --format='%(refname:short)' refs/heads | tr '\n' ' '; }

# pr_json NUMBER REF SHA [LOGIN] [REPO] [ARMED]: a pull object as the pulls
# listing returns it; by default the sweeper's own, into main, armed.
pr_json() {
  jq -nc --argjson n "$1" --arg ref "$2" --arg sha "$3" --arg login "${4:-$BOT}" \
    --arg repo "${5:-windwardline/craft}" --arg armed "${6:-armed}" \
    '{number: $n, user: {login: $login}, head: {ref: $ref, sha: $sha, repo: {full_name: $repo}},
      base: {ref: "main"}, auto_merge: (if $armed == "armed" then {merge_method: "squash"} else null end)}'
}
# open_pulls JSON...: the open PR listing answers these pull objects.
open_pulls() {
  printf '%s\n' "$@" | jq -sc . >"$TMP/resp/openpulls"
  route GET 'repos/windwardline/craft/pulls?state=open*' 200 openpulls
}

clean_closes_stale_pr_and_issue() {
  reset_case
  OSV_BEFORE=$RFIX/osv-after.json
  respond open '[{"number":12,"pull_request":{"merged_at":null}},{"number":13,"user":{"login":"osv-sweeper[bot]"},"body":"findings <!-- osv-remediation -->"}]'
  route GET 'repos/windwardline/craft/issues?labels=osv-remediation&state=open*' 200 open
  open_pulls "$(pr_json 12 fleet/osv-remediation-20261201 aaa111)"
  remediate "$CRAFT"
  check 'clean: exit 0' "$rc" 0
  check 'clean: summary line' "$out" "$(printf 'craft\t1\t4\t0\tclean')"
  has 'clean: comments on the stale PR' "$TMP/gh.log" '^api POST repos/windwardline/craft/issues/12/comments$'
  has 'clean: closes the stale PR' "$TMP/gh.log" '^api PATCH repos/windwardline/craft/pulls/12$'
  has 'clean: deletes its branch' "$TMP/gh.log" '^api DELETE repos/windwardline/craft/git/refs/heads/fleet/osv-remediation-20261201$'
  has 'clean: closes the issue' "$TMP/gh.log" '^api PATCH repos/windwardline/craft/issues/13$'
  has 'clean: comment says main is already clean' "$TMP/gh.bodies" 'main is already clean'
  lacks 'clean: no update run' "$TMP/tool.log" '^npm update'
}

fixable_opens_one_pr_and_arms_automerge() {
  reset_case
  remediate "$CRAFT"
  check 'fixable: exit 0' "$rc" 0
  check 'fixable: summary line' "$out" "$(printf 'craft\t1\t3\t1\tpr #90')"
  has 'fixable: npm update under a 7-day --before, pinned registry' "$TMP/tool.log" \
    '^npm update cross-spawn --package-lock-only --ignore-scripts --before=2026-11-26T14:07:00Z --registry=https://registry.npmjs.org/$'
  check 'fixable: dated branch pushed' "$(remote_branches craft)" "$BRANCH main throwaway "
  check 'fixable: only package-lock.json changed' \
    "$(tgit -C "$TMP/remotes/craft.git" diff --name-only main "$BRANCH")" 'package-lock.json'
  has 'fixable: PR title' "$TMP/gh.bodies" '"title":"fix\(deps\): remediate 1 OSV finding\(s\)"'
  has 'fixable: PR from the dated branch to main' "$TMP/gh.bodies" "\"head\":\"$BRANCH\",\"base\":\"main\""
  has 'fixable: PR labelled' "$TMP/gh.log" '^api POST repos/windwardline/craft/issues/90/labels$'
  has 'fixable: auto-merge armed, pinned to the pushed head' "$TMP/gh.log" \
    "^pr merge 90 -R windwardline/craft --squash --auto --delete-branch --match-head-commit $(tgit -C "$TMP/remotes/craft.git" rev-parse "$BRANCH")\$"
  has 'fixable: body row names advisory, versions, lockfile, alert' "$TMP/gh.bodies" \
    '\| GHSA-ghv9-86vm-4v8m \| cross-spawn \| 7\.0\.6 → 7\.1\.0 \| package-lock\.json \| no alert \|'
  has 'fixable: body gives the scanner result after' "$TMP/gh.bodies" 'Scanner after: none'
  case "$out$err$(cat "$TMP/gh.bodies")" in
    *"$TOKEN"*) not_ok 'fixable: the token never reaches output or a body' ;;
    *) ok 'fixable: the token never reaches output or a body' ;;
  esac
}

unfixable_files_issue_no_pr() {
  reset_case
  OSV_BEFORE=$RFIX/osv-unfixable.json
  OSV_MARKER='"name"'
  remediate "$CRAFT"
  check 'unfixable: exit 0' "$rc" 0
  action 'unfixable: issue #77' 'issue #77'
  has 'unfixable: issue opened with the label' "$TMP/gh.bodies" '"labels":\["osv-remediation"\]'
  has 'unfixable: issue names the finding and why' "$TMP/gh.bodies" 'picomatch \| 4\.0\.7 \| package-lock\.json \| no fixed version'
  lacks 'unfixable: no update run' "$TMP/tool.log" '^npm update'
  lacks 'unfixable: no PR' "$TMP/gh.log" 'pulls$'
  check 'unfixable: nothing pushed' "$(remote_branches craft)" 'main throwaway '
}

soak_files_issue_with_clear_date() {
  reset_case
  NPM_AFTER=
  published_days_ago 7.1.0 2
  remediate "$CRAFT"
  check 'soak npm: exit 0' "$rc" 0
  action 'soak npm: issue' 'issue #77'
  has 'soak npm: clear date is publish + 7 days' "$TMP/gh.bodies" 'in 7-day soak until 2026-12-08'
  lacks 'soak npm: no PR' "$TMP/gh.log" 'pulls$'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  published_days_ago 7.1.0 2
  remediate "$PATHFINDER"
  check 'soak pnpm: exit 0' "$rc" 0
  has 'soak pnpm: pnpm update -r --lockfile-only --no-save, no scripts, no pnpmfile, pinned registry' "$TMP/tool.log" '^pnpm update -r cross-spawn --lockfile-only --no-save --ignore-scripts --ignore-pnpmfile --registry=https://registry.npmjs.org/$'
  has 'soak pnpm: clear date from the registry' "$TMP/gh.bodies" 'in 7-day soak until 2026-12-08'
  lacks 'soak pnpm: no PR' "$TMP/gh.log" 'pulls$'
}

outside_range_files_issue() {
  reset_case
  NPM_AFTER=
  published_days_ago 7.1.0 30
  remediate "$CRAFT"
  check 'outside range: exit 0' "$rc" 0
  action 'outside range: issue' 'issue #77'
  has 'outside range: reason named' "$TMP/gh.bodies" 'fix outside the declared range'
}

# npm 12 prints the time map as a one-element array; the clear date is read
# from it all the same.
soak_clear_date_from_array_shaped_npm_view() {
  reset_case
  NPM_AFTER=
  published_days_ago 7.1.0 2 array
  remediate "$CRAFT"
  check 'soak, array-shaped npm view: exit 0' "$rc" 0
  action 'soak, array-shaped npm view: issue' 'issue #77'
  has 'soak, array-shaped npm view: clear date is publish + 7 days' "$TMP/gh.bodies" 'in 7-day soak until 2026-12-08'
  lacks 'soak, array-shaped npm view: no registry error' "$TMP/gh.bodies" 'registry error'
}

# Any other shape is a registry error, never a guessed date.
npm_view_time_bad_shape_is_registry_error() {
  local shape t
  t=$(jq -n --argjson t $((NOW - 2 * DAY)) '$t | todate')
  for shape in '[]' "[{\"7.1.0\":\"$t\"},{\"7.1.0\":\"$t\"}]" "[\"$t\"]" "\"$t\"" '{}' '[{}]' "{\"7.1.0\":1}"; do
    reset_case
    NPM_AFTER=
    printf '%s\n' "$shape" >"$NPM_TIME"
    remediate "$CRAFT"
    check "npm view time $shape: exit 1" "$rc" 1
    action "npm view time $shape: registry error" 'error: registry error for cross-spawn; issue #77'
    has "npm view time $shape: issue says so" "$TMP/gh.bodies" 'clear date unknown \(registry error\)'
  done
}

manifest_touch_errors() {
  reset_case
  NPM_TOUCH=package.json
  remediate "$CRAFT"
  check 'manifest touch: exit 1' "$rc" 1
  action 'manifest touch: error names the path' 'error: touched package.json'
  lacks 'manifest touch: no writes' "$TMP/gh.log" "$WRITES"
  check 'manifest touch: nothing pushed' "$(remote_branches craft)" 'main throwaway '
}

scan_uses_repo_config() {
  reset_case
  OSV_BEFORE=$RFIX/osv-after.json
  remediate "$CRAFT"
  lacks 'scan config: none without osv-scanner.toml' "$TMP/tool.log" 'config='
  printf '[[IgnoredVulns]]\nid = "GHSA-0000-0000-0000"\nreason = "test"\n' >"$TMP/src-craft/osv-scanner.toml"
  tgit -C "$TMP/src-craft" add osv-scanner.toml
  tgit -C "$TMP/src-craft" commit -q -m config
  tgit -C "$TMP/src-craft" push -q "$TMP/remotes/craft.git" main
  remediate "$CRAFT"
  has 'scan config: the repo'"'"'s osv-scanner.toml is passed' "$TMP/tool.log" \
    '^osv-scanner scan --format=json --all-packages --lockfile=package-lock.json --config=osv-scanner.toml$'
}

lockfile_churn_errors() {
  reset_case
  jq '.packages["node_modules/ms"].version = "2.1.4"' "$RFIX/lock-after.json" >"$TMP/churn.json"
  NPM_AFTER=$TMP/churn.json
  remediate "$CRAFT"
  check 'lockfile churn: exit 1' "$rc" 1
  case $out in *'error: lockfile diff of package-lock.json: osv_lockfile_diff: node_modules/ms: changed'*) ok 'lockfile churn: names the entry' ;;
    *) not_ok "lockfile churn: $out" ;; esac
  lacks 'lockfile churn: no writes' "$TMP/gh.log" "$WRITES"
}

scan_failure_is_error() {
  reset_case
  OSV_RC=2
  remediate "$CRAFT"
  check 'scan exit 2: exit 1' "$rc" 1
  action 'scan exit 2: error, never clean' 'error: scan of package-lock.json failed (osv-scanner exit 2): internal error'
  lacks 'scan exit 2: no writes' "$TMP/gh.log" "$WRITES"
  reset_case
  OSV_GARBAGE=1
  remediate "$CRAFT"
  check 'scan without JSON: exit 1' "$rc" 1
  action 'scan without JSON: error' 'error: scan of package-lock.json wrote no valid JSON'
}

registry_failure_is_error() {
  reset_case
  NPM_AFTER=
  NPM_VIEW_FAIL=1
  remediate "$CRAFT"
  check 'registry failure: exit 1' "$rc" 1
  action 'registry failure: error after the issue' 'error: registry error for cross-spawn; issue #77'
  has 'registry failure: issue says so' "$TMP/gh.bodies" 'clear date unknown \(registry error\)'
}

toolchain_mismatch_errors() {
  reset_case
  NODE_VERSION=v22.3.0
  remediate "$CRAFT"
  check 'node mismatch: exit 1' "$rc" 1
  action 'node mismatch: error' 'error: toolchain: node v22.3.0, repo declares 24'
  lacks 'node mismatch: nothing scanned' "$TMP/tool.log" '^osv-scanner'
  reset_case pnpm
  PNPM_VERSION=10.0.0
  remediate "$PATHFINDER"
  check 'pnpm mismatch: exit 1' "$rc" 1
  action 'pnpm mismatch: error' 'error: toolchain: pnpm 10.0.0, repo declares 10.34.5'
}

# open_pr_with_blob SHA [armed|unarmed] [LOGIN] [REPO] [PULL_JSON...]: an open
# PR #12 at head $HEAD_SHA whose package-lock.json is SHA, by default the
# sweeper's and armed, listed with any further pull objects. It carries no
# label: identity is author and branch.
open_pr_with_blob() {
  respond blob12 "{\"sha\":\"$1\"}"
  route GET "repos/windwardline/craft/contents/package-lock.json?ref=$HEAD_SHA" 200 blob12
  open_pulls "$(pr_json 12 fleet/osv-remediation-20261202 "$HEAD_SHA" "${3:-$BOT}" "${4:-windwardline/craft}" "${2:-armed}")" "${@:5}"
}

identical_open_pr_untouched() {
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")"
  remediate "$CRAFT"
  check 'identical open PR: exit 0' "$rc" 0
  action 'identical open PR: unchanged' 'unchanged pr #12'
  lacks 'identical open PR: no writes' "$TMP/gh.log" "$WRITES"
  check 'identical open PR: nothing pushed' "$(remote_branches craft)" 'main throwaway '
}

different_open_pr_superseded() {
  reset_case
  open_pr_with_blob 0000000000000000000000000000000000000000
  remediate "$CRAFT"
  check 'different open PR: exit 0' "$rc" 0
  action 'different open PR: new PR' 'pr #90'
  has 'different open PR: comment says superseded by #90' "$TMP/gh.bodies" 'superseded by #90'
  has 'different open PR: old PR closed' "$TMP/gh.log" '^api PATCH repos/windwardline/craft/pulls/12$'
  has 'different open PR: old branch deleted' "$TMP/gh.log" \
    '^api DELETE repos/windwardline/craft/git/refs/heads/fleet/osv-remediation-20261202$'
}

closed_pr_same_content_not_recreated() {
  reset_case
  local at
  at=$(jq -nr --argjson t $((NOW - DAY)) '$t | todate')
  # #11 closed unmerged yesterday; #10 merged; #9 closed unmerged 8 days ago.
  # All three carry the same content; only #11 may suppress a new PR.
  local old
  old=$(jq -nr --argjson t $((NOW - 8 * DAY)) '$t | todate')
  jq -nc --arg at "$at" --arg old "$old" \
    --argjson p11 "$(pr_json 11 fleet/osv-remediation-20261202 ccc333)" \
    --argjson p10 "$(pr_json 10 fleet/osv-remediation-20261201 fff666)" \
    --argjson p9 "$(pr_json 9 fleet/osv-remediation-20261125 ggg777)" \
    '[$p10 + {closed_at: $at, merged_at: $at, updated_at: $at},
      $p9 + {closed_at: $old, merged_at: null, updated_at: $old},
      $p11 + {closed_at: $at, merged_at: null, updated_at: $at}]' >"$TMP/resp/closed"
  respond blob11 "{\"sha\":\"$(git hash-object "$RFIX/lock-after.json")\"}"
  route GET 'repos/windwardline/craft/pulls?state=closed*' 200 closed
  route GET 'repos/windwardline/craft/contents/package-lock.json?ref=ccc333' 200 blob11
  route GET 'repos/windwardline/craft/contents/package-lock.json?ref=fff666' 200 blob11
  route GET 'repos/windwardline/craft/contents/package-lock.json?ref=ggg777' 200 blob11
  remediate "$CRAFT"
  check 'closed PR, same content: exit 0' "$rc" 0
  action 'closed PR, same content: not recreated' 'unchanged pr #11 (closed)'
  lacks 'closed PR, same content: no writes, nothing reopened' "$TMP/gh.log" "$WRITES"
  lacks 'closed PR, same content: neither the merged nor the 8-day-old PR is compared' "$TMP/gh.log" 'ref=(fff666|ggg777)'
  check 'closed PR, same content: nothing pushed' "$(remote_branches craft)" 'main throwaway '
}

dependabot_lockfile_pr_disarmed() {
  reset_case
  respond prs '[{"number":55,"user":{"login":"dependabot[bot]"},"auto_merge":{"merge_method":"squash"},"base":{"ref":"main"}},{"number":56,"user":{"login":"dependabot[bot]"},"auto_merge":{"merge_method":"squash"},"base":{"ref":"main"}},{"number":57,"user":{"login":"someone"},"auto_merge":{"merge_method":"squash"},"base":{"ref":"main"}}]'
  respond files55 '[{"filename":"package.json"},{"filename":"package-lock.json"}]'
  respond files56 '[{"filename":".github/workflows/ci.yml"}]'
  route GET 'repos/windwardline/craft/pulls?state=open*' 200 prs
  route GET 'repos/windwardline/craft/pulls/55/files*' 200 files55
  route GET 'repos/windwardline/craft/pulls/56/files*' 200 files56
  remediate "$CRAFT"
  check 'dependabot: exit 0' "$rc" 0
  has 'dependabot: lockfile PR disarmed' "$TMP/gh.log" '^pr merge 55 -R windwardline/craft --disable-auto$'
  has 'dependabot: and told why' "$TMP/gh.log" '^api POST repos/windwardline/craft/issues/55/comments$'
  lacks 'dependabot: a PR without the lockfile stays armed' "$TMP/gh.log" '^pr merge 56|issues/56/'
  lacks 'dependabot: a person'"'"'s PR is never read' "$TMP/gh.log" '/57'
}

alert_403_says_not_checked() {
  reset_case
  route GET 'repos/windwardline/craft/dependabot/alerts*' 403 none
  remediate "$CRAFT"
  check 'alert 403: exit 0' "$rc" 0
  has 'alert 403: not checked (no permission)' "$TMP/gh.bodies" '\| not checked \(no permission\) \|'
  lacks 'alert 403: never "no alert"' "$TMP/gh.bodies" 'no alert'
}

dry_run_writes_nothing() {
  reset_case
  respond open '[{"number":13,"user":{"login":"osv-sweeper[bot]"},"body":"findings <!-- osv-remediation -->"}]'
  route GET 'repos/windwardline/craft/issues?labels=osv-remediation&state=open*' 200 open
  route GET 'repos/windwardline/craft/labels/osv-remediation' 404 none
  remediate "$CRAFT" --dry-run
  check 'dry run: exit 0' "$rc" 0
  action 'dry run: action' 'pr (dry run)'
  lacks 'dry run: no gh write verbs' "$TMP/gh.log" "$WRITES"
  check 'dry run: nothing pushed' "$(remote_branches craft)" 'main throwaway '
  case $err in *"would: push $BRANCH"*'would: open PR'*'would: arm auto-merge'*) ok 'dry run: prints each write it would make' ;;
    *) not_ok "dry run: would-lines missing: $err" ;; esac
}

ref_run_never_arms_automerge() {
  reset_case
  remediate "$CRAFT" --ref throwaway
  check 'ref run: exit 0' "$rc" 0
  has 'ref run: PR based on the ref' "$TMP/gh.bodies" '"base":"throwaway"'
  lacks 'ref run: auto-merge never armed' "$TMP/gh.log" '^pr merge'
  case $err in *'would: arm auto-merge (base is not the default branch)'*) ok 'ref run: says why it did not arm' ;;
    *) not_ok "ref run: no note: $err" ;; esac
}

token_never_printed() {
  reset_case
  route GET 'repos/windwardline/craft/issues?labels=osv-remediation&state=open*' leak none
  OSV_BEFORE=$RFIX/osv-after.json
  remediate "$CRAFT"
  check 'token: a failing read is an error' "$rc" 1
  case "$out$err" in
    *"$TOKEN"*) not_ok 'token: scrubbed from captured error text' ;;
    *'upstream said ***'*) ok 'token: scrubbed from captured error text' ;;
    *) not_ok "token: error text missing: $out" ;;
  esac
}

repo_tooling_never_sees_token() {
  reset_case
  remediate "$CRAFT"
  check 'tooling token: fixable run exit 0' "$rc" 0
  lacks 'tooling token: node, npm and osv-scanner never see a token' "$TMP/tool.log" 'TOKEN-SEEN'
  if [ -f "$TMP/clone-config" ]; then
    ok 'tooling token: the clone config was captured'
    lacks 'tooling token: no token in the clone config' "$TMP/clone-config" "$TOKEN"
    lacks 'tooling token: no credential in any URL' "$TMP/clone-config" 'x-access-token|extraHeader'
    has 'tooling token: origin is the token-less URL' "$TMP/clone-config" 'url = https://github.com/windwardline/craft.git$'
  else
    not_ok 'tooling token: the clone config was captured'
  fi
  reset_case
  NPM_AFTER=
  published_days_ago 7.1.0 2
  remediate "$CRAFT"
  has 'tooling token: npm view ran' "$TMP/tool.log" '^npm view cross-spawn time --json --registry=https://registry.npmjs.org/$'
  lacks 'tooling token: npm view never sees a token' "$TMP/tool.log" 'TOKEN-SEEN'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  published_days_ago 7.1.0 2
  remediate "$PATHFINDER"
  has 'tooling token: pnpm update ran' "$TMP/tool.log" '^pnpm update '
  lacks 'tooling token: pnpm never sees a token' "$TMP/tool.log" 'TOKEN-SEEN'
}

# foreign_items: labelled items the sweeper does not own: #14 a person's PR from
# a sweeper-shaped branch, #16 a bot PR from another branch, #15 a person's issue
# with the marker, #17 a bot issue without it.
foreign_items() {
  respond open '[{"number":14,"pull_request":{"merged_at":null}},{"number":16,"pull_request":{"merged_at":null}},{"number":15,"user":{"type":"User"},"body":"<!-- osv-remediation -->"},{"number":17,"user":{"login":"osv-sweeper[bot]"},"body":"other"}]'
  route GET 'repos/windwardline/craft/issues?labels=osv-remediation&state=open*' 200 open
  open_pulls "$(pr_json 14 fleet/osv-remediation-20261201 ddd444 someone)" "$(pr_json 16 feature/x eee555)"
}

foreign_labelled_pr_and_issue_untouched() {
  reset_case
  OSV_BEFORE=$RFIX/osv-after.json
  foreign_items
  remediate "$CRAFT"
  check 'foreign items, clean: exit 0' "$rc" 0
  action 'foreign items, clean: clean' 'clean'
  lacks 'foreign items, clean: nothing closed, commented or deleted' "$TMP/gh.log" "$WRITES"
  reset_case
  OSV_BEFORE=$RFIX/osv-unfixable.json
  OSV_MARKER='"name"'
  foreign_items
  remediate "$CRAFT"
  action 'foreign items, unfixable: a new sweeper issue' 'issue #77'
  has 'foreign items, unfixable: the new issue carries the marker' "$TMP/gh.bodies" '<!-- osv-remediation -->'
  lacks 'foreign items, unfixable: no foreign issue edited' "$TMP/gh.log" 'issues/1[4-7]'
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")" armed "$BOT" someone/craft
  remediate "$CRAFT"
  action 'fork PR: a new PR, the fork is not superseded' 'pr #90'
  lacks 'fork PR: never closed or its branch deleted' "$TMP/gh.log" '^api (POST|PATCH|DELETE) .*(pulls/12$|issues/12/|refs/heads/fleet/osv-remediation-20261202)'
}

ref_run_leaves_issue_alone() {
  reset_case
  OSV_BEFORE=$RFIX/osv-unfixable.json
  OSV_MARKER='"name"'
  respond open '[{"number":13,"user":{"login":"osv-sweeper[bot]"},"body":"findings <!-- osv-remediation -->"}]'
  route GET 'repos/windwardline/craft/issues?labels=osv-remediation&state=open*' 200 open
  remediate "$CRAFT" --ref throwaway
  check 'ref run, unfixable: exit 0' "$rc" 0
  action 'ref run, unfixable: names the issue it left alone' 'issue #13 (ref run)'
  lacks 'ref run, unfixable: no issue write' "$TMP/gh.log" "$WRITES"
  case $err in *'would: update issue #13 (ref run)'*) ok 'ref run, unfixable: says it would update' ;;
    *) not_ok "ref run, unfixable: $err" ;; esac
  reset_case
  OSV_BEFORE=$RFIX/osv-unfixable.json
  OSV_MARKER='"name"'
  remediate "$CRAFT" --ref throwaway
  action 'ref run, no issue yet: none opened' 'issue (ref run)'
  lacks 'ref run, no issue yet: no write' "$TMP/gh.log" "$WRITES"
  reset_case
  OSV_BEFORE=$RFIX/osv-after.json
  respond open '[{"number":13,"user":{"login":"osv-sweeper[bot]"},"body":"findings <!-- osv-remediation -->"}]'
  route GET 'repos/windwardline/craft/issues?labels=osv-remediation&state=open*' 200 open
  remediate "$CRAFT" --ref throwaway
  action 'ref run, clean: clean' 'clean'
  lacks 'ref run, clean: issue not closed' "$TMP/gh.log" "$WRITES"
  case $err in *'would: close issue #13 (ref run)'*) ok 'ref run, clean: says it would close' ;;
    *) not_ok "ref run, clean: $err" ;; esac
}

label_failure_pushes_nothing() {
  reset_case
  route GET 'repos/windwardline/craft/labels/osv-remediation' 500 none
  remediate "$CRAFT"
  check 'label failure: exit 1' "$rc" 1
  action 'label failure: error' 'error: could not read label osv-remediation: gh: stub refusal (HTTP 500)'
  check 'label failure: nothing pushed' "$(remote_branches craft)" 'main throwaway '
  lacks 'label failure: no writes' "$TMP/gh.log" "$WRITES"
}

pr_creation_failure_deletes_branch() {
  reset_case
  route POST 'repos/windwardline/craft/pulls' 422 none
  remediate "$CRAFT"
  check 'PR creation failure: exit 1' "$rc" 1
  action 'PR creation failure: error says the branch went' \
    "error: open PR failed: gh: stub refusal (HTTP 422); pushed branch $BRANCH deleted"
  check 'PR creation failure: the pushed branch is gone' "$(remote_branches craft)" 'main throwaway '
}

arm_failure_is_error() {
  reset_case
  GH_MERGE_FAIL=1
  remediate "$CRAFT"
  check 'arm failure: exit 1' "$rc" 1
  action 'arm failure: error names the PR' 'error: arm failed for pr #90: GraphQL: auto-merge refused'
  lacks 'arm failure: nothing after the failed arm' "$TMP/gh.log" '^api POST repos/windwardline/craft/issues/90/labels$'
}

unchanged_unarmed_pr_is_rearmed() {
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")" unarmed
  remediate "$CRAFT"
  check 'unarmed open PR: exit 0' "$rc" 0
  action 'unarmed open PR: unchanged' 'unchanged pr #12'
  has 'unarmed open PR: re-armed' "$TMP/gh.log" "^pr merge 12 -R windwardline/craft --squash --auto --delete-branch --match-head-commit $HEAD_SHA\$"
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")" unarmed
  GH_MERGE_FAIL=1
  remediate "$CRAFT"
  check 'unarmed open PR, re-arm fails: exit 1' "$rc" 1
  action 'unarmed open PR, re-arm fails: error' 'error: arm failed for pr #12: GraphQL: auto-merge refused'
}

pnpm_direct_dep_fix_keeps_manifest() {
  reset_case pnpm
  OSV_MARKER='7.0.6'
  PNPM_AFTER=$RFIX/pnpm-lock-after.yaml
  remediate "$PATHFINDER"
  check 'pnpm direct dep: exit 0' "$rc" 0
  action 'pnpm direct dep: a PR' 'pr #90'
  check 'pnpm direct dep: only pnpm-lock.yaml changed' \
    "$(tgit -C "$TMP/remotes/pathfinder.git" diff --name-only main "$BRANCH")" 'pnpm-lock.yaml'
}

zero_package_scan_is_error() {
  reset_case
  OSV_BEFORE=$ROOT/tests/fixtures/osv/clean.json
  open_pulls "$(pr_json 12 fleet/osv-remediation-20261201 aaa111)"
  remediate "$CRAFT"
  check 'zero packages: exit 1' "$rc" 1
  action 'zero packages: error, never clean' 'error: package-lock.json scanned 0 packages'
  lacks 'zero packages: nothing closed' "$TMP/gh.log" "$WRITES"
}

auth_header_scoped_to_github() {
  reset_case
  remediate "$CRAFT"
  check 'auth header: exit 0' "$rc" 0
  has 'auth header: clone carries the github.com-scoped header' "$TMP/git.log" \
    '^git LFS_SKIP=1 -c http\.https://github\.com/\.extraHeader=Authorization: basic [^ ]+ -c filter\.lfs\.smudge= -c filter\.lfs\.process= -c filter\.lfs\.required=false clone '
  has 'auth header: push carries the scoped header' "$TMP/git.log" \
    '^git LFS_SKIP=[^ ]+ -c http\.https://github\.com/\.extraHeader=Authorization: basic [^ ]+ -C [^ ]+ push '
  lacks 'auth header: never the unscoped key' "$TMP/git.log" 'http\.extraHeader='
  lacks 'auth header: the raw token never in argv' "$TMP/git.log" "$TOKEN"
}

dependabot_unarmed_pr_left_alone() {
  reset_case
  respond prs '[{"number":58,"user":{"login":"dependabot[bot]"},"auto_merge":null,"base":{"ref":"main"}}]'
  respond files58 '[{"filename":"package-lock.json"}]'
  route GET 'repos/windwardline/craft/pulls?state=open*' 200 prs
  route GET 'repos/windwardline/craft/pulls/58/files*' 200 files58
  remediate "$CRAFT"
  check 'dependabot unarmed: exit 0' "$rc" 0
  lacks 'dependabot unarmed: never disarmed or commented' "$TMP/gh.log" '^pr merge 58|issues/58/'
  case $err in *'#58 touches a scanned lockfile; auto-merge is not armed'*) ok 'dependabot unarmed: says so' ;;
    *) not_ok "dependabot unarmed: no note: $err" ;; esac
}

unchanged_path_disarms_newly_armed_dependabot() {
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")" armed "$BOT" windwardline/craft \
    '{"number":55,"user":{"login":"dependabot[bot]"},"auto_merge":{"merge_method":"squash"},"base":{"ref":"main"}}'
  respond files55 '[{"filename":"package-lock.json"}]'
  route GET 'repos/windwardline/craft/pulls/55/files*' 200 files55
  remediate "$CRAFT"
  check 'unchanged + dependabot: exit 0' "$rc" 0
  action 'unchanged + dependabot: unchanged' 'unchanged pr #12'
  has 'unchanged + dependabot: armed lockfile PR disarmed' "$TMP/gh.log" '^pr merge 55 -R windwardline/craft --disable-auto$'
  has 'unchanged + dependabot: comment names our PR' "$TMP/gh.bodies" '#12 from the fleet OSV sweeper'
}

remediate_unsupported_lockfile_errors() {
  reset_case
  remediate '{"repo":"craft","default_branch":"main","lockfiles":["yarn.lock"],"node_major":"24","package_manager":"npm"}'
  check 'remediate unsupported lockfile: exit 1' "$rc" 1
  action 'remediate unsupported lockfile: error' 'error: unsupported lockfile yarn.lock for npm'
  lacks 'remediate unsupported lockfile: nothing cloned' "$TMP/git.log" ' clone '
}

bot_login_required() {
  reset_case
  BOT_LOGIN=
  remediate "$CRAFT"
  check 'no bot login: exit 1' "$rc" 1
  action 'no bot login: error' 'error: SWEEPER_BOT_LOGIN is not set'
  lacks 'no bot login: nothing cloned' "$TMP/git.log" ' clone '
  reset_case
  BOT_LOGIN=osv-sweeper
  remediate "$CRAFT"
  action 'bot login without [bot]: error' 'error: SWEEPER_BOT_LOGIN is not a bot login: osv-sweeper'
}

label_add_failure_pr_still_found_next_run() {
  reset_case
  route POST 'repos/windwardline/craft/issues/90/labels' 500 none
  remediate "$CRAFT"
  check 'label add failure: exit 1' "$rc" 1
  action 'label add failure: error' 'error: label failed for pr #90: gh: stub refusal (HTTP 500)'
  has 'label add failure: armed before the label' "$TMP/gh.log" '^pr merge 90 .*--auto'
  check 'label add failure: the branch stays for the PR' "$(remote_branches craft)" "$BRANCH main throwaway "
  # Next run: PR #90 is unlabelled and armed, with the same content; an older
  # sweeper PR #12 that run 1 never reached is still open.
  local sha
  sha=$(tgit -C "$TMP/remotes/craft.git" rev-parse "$BRANCH")
  : >"$TMP/routes.case"
  respond blob90 "{\"sha\":\"$(git hash-object "$RFIX/lock-after.json")\"}"
  respond blob12 '{"sha":"0000000000000000000000000000000000000000"}'
  route GET "repos/windwardline/craft/contents/package-lock.json?ref=$sha" 200 blob90
  route GET 'repos/windwardline/craft/contents/package-lock.json?ref=bbb222' 200 blob12
  open_pulls "$(pr_json 12 fleet/osv-remediation-20261202 bbb222)" "$(pr_json 90 "$BRANCH" "$sha")"
  remediate "$CRAFT"
  check 'label add failure, next run: exit 0' "$rc" 0
  action 'label add failure, next run: found as ours' 'unchanged pr #90'
  lacks 'label add failure, next run: no second PR' "$TMP/gh.log" '^api POST repos/windwardline/craft/pulls$'
  has 'label add failure, next run: the older PR superseded' "$TMP/gh.log" '^api PATCH repos/windwardline/craft/pulls/12$'
  has 'label add failure, next run: by #90' "$TMP/gh.bodies" 'superseded by #90'
}

other_bot_pr_untouched() {
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")" unarmed 'other-app[bot]'
  remediate "$CRAFT"
  check 'other bot: exit 0' "$rc" 0
  action 'other bot: its PR is not ours, so a new one' 'pr #90'
  lacks 'other bot: never armed, closed, commented or deleted' "$TMP/gh.log" \
    '^pr merge 12|^api (POST|PATCH|DELETE) .*(pulls/12$|issues/12/|refs/heads/fleet/osv-remediation-20261202)'
}

rearm_refused_when_pr_has_extra_file() {
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")" unarmed
  respond files12 '[{"filename":"package-lock.json"},{"filename":".github/workflows/ci.yml"}]'
  route GET 'repos/windwardline/craft/pulls/12/files*' 200 files12
  remediate "$CRAFT"
  check 'extra file: exit 1' "$rc" 1
  action 'extra file: error names the path' 'error: pr #12 carries .github/workflows/ci.yml'
  lacks 'extra file: never armed' "$TMP/gh.log" '^pr merge 12'
  reset_case
  respond files90 '[{"filename":"package-lock.json"},{"filename":"package.json"}]'
  route GET 'repos/windwardline/craft/pulls/90/files*' 200 files90
  remediate "$CRAFT"
  action 'extra file on a new PR: error' 'error: pr #90 carries package.json'
  lacks 'extra file on a new PR: never armed' "$TMP/gh.log" '^pr merge 90'
}

# The listing shows #12 at HEAD_SHA with the verified blob; a fresh read of
# the PR shows another head. Nothing verified that head, so nothing is armed.
rearm_refused_when_head_moved() {
  reset_case
  open_pr_with_blob "$(git hash-object "$RFIX/lock-after.json")" unarmed
  respond moved '{"head":{"sha":"2222222222222222222222222222222222222222"}}'
  route GET 'repos/windwardline/craft/pulls/12' 200 moved
  remediate "$CRAFT"
  check 'head moved: exit 1' "$rc" 1
  action 'head moved: error' 'error: pr #12 head moved since verification'
  lacks 'head moved: no merge call' "$TMP/gh.log" '^pr merge'
  reset_case
  route GET 'repos/windwardline/craft/pulls/90' 200 moved
  remediate "$CRAFT"
  action 'head moved on a new PR: error' 'error: pr #90 head moved since verification'
  lacks 'head moved on a new PR: no merge call' "$TMP/gh.log" '^pr merge'
}

# commit_remote NAME: commit the working tree of $TMP/src-NAME and push main.
commit_remote() {
  tgit -C "$TMP/src-$1" add -A
  tgit -C "$TMP/src-$1" commit -q --allow-empty -m change
  tgit -C "$TMP/src-$1" push -q "$TMP/remotes/$1.git" main
}

# The clone's lockfile is a symlink, or sits under a symlinked directory, so a
# scan or update would read or write outside the clone. Nothing runs on it.
remediate_rejects_symlinked_lockfile() {
  reset_case
  cp "$RFIX/lock-before.json" "$TMP/outside-lock.json"
  rm "$TMP/src-craft/package-lock.json"
  ln -s "$TMP/outside-lock.json" "$TMP/src-craft/package-lock.json"
  commit_remote craft
  remediate "$CRAFT"
  check 'symlinked lockfile: exit 1' "$rc" 1
  action 'symlinked lockfile: error' 'error: package-lock.json is not a regular file'
  lacks 'symlinked lockfile: never scanned' "$TMP/tool.log" '^(osv-scanner|npm update)'
  lacks 'symlinked lockfile: nothing written' "$TMP/gh.log" "$WRITES"
  check 'symlinked lockfile: the target is untouched' "$(cmp -s "$RFIX/lock-before.json" "$TMP/outside-lock.json" && echo same)" same
  reset_case
  mkdir -p "$TMP/outside-dir"
  cp "$RFIX/lock-before.json" "$TMP/outside-dir/package-lock.json"
  mkdir -p "$TMP/src-craft/apps"
  ln -s "$TMP/outside-dir" "$TMP/src-craft/apps/web"
  commit_remote craft
  remediate '{"repo":"craft","default_branch":"main","lockfiles":["apps/web/package-lock.json"],"node_major":"24","package_manager":"npm"}'
  check 'lockfile under a symlinked directory: exit 1' "$rc" 1
  action 'lockfile under a symlinked directory: error' 'error: apps/web/package-lock.json resolves through a symlink'
  lacks 'lockfile under a symlinked directory: never scanned' "$TMP/tool.log" '^(osv-scanner|npm update)'
}

# pnpm_settings WORKSPACE NPMRC: replace pathfinder's pnpm-workspace.yaml and
# .npmrc on main with these contents; `-` removes the file.
pnpm_settings() {
  local src=$TMP/src-pathfinder
  if [ "$1" = - ]; then rm -f "$src/pnpm-workspace.yaml"; else printf '%s\n' "$1" >"$src/pnpm-workspace.yaml"; fi
  if [ "$2" = - ]; then rm -f "$src/.npmrc"; else printf '%s\n' "$2" >"$src/.npmrc"; fi
  commit_remote pathfinder
}

# pnpm_age_refused NAME WANT_VALUE: the run errors on the soak and updates nothing.
pnpm_age_refused() {
  check "$1: exit 1" "$rc" 1
  action "$1: error" "error: pnpm minimumReleaseAge $2 is below the 7-day soak"
  lacks "$1: no update ran" "$TMP/tool.log" '^pnpm update'
  lacks "$1: nothing written" "$TMP/gh.log" "$WRITES"
}

pnpm_without_release_age_errors() {
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings - -
  remediate "$PATHFINDER"
  pnpm_age_refused 'no pnpm-workspace.yaml, no .npmrc' unset
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings $'packages:\n  - .' 'registry=https://registry.npmjs.org/'
  remediate "$PATHFINDER"
  pnpm_age_refused 'neither file sets the release age' unset
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings 'packages: [' -
  remediate "$PATHFINDER"
  check 'malformed pnpm-workspace.yaml: exit 1' "$rc" 1
  case $(printf '%s' "$out" | cut -f5) in
    'error: could not read pnpm minimumReleaseAge: '*) ok 'malformed pnpm-workspace.yaml: error names the setting' ;;
    *) not_ok "malformed pnpm-workspace.yaml: $(printf '%s' "$out" | cut -f5)" ;;
  esac
  lacks 'malformed pnpm-workspace.yaml: no update ran' "$TMP/tool.log" '^pnpm update'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  printf 'minimumReleaseAge: 10080\n' >"$TMP/outside-workspace.yaml"
  rm "$TMP/src-pathfinder/pnpm-workspace.yaml"
  ln -s "$TMP/outside-workspace.yaml" "$TMP/src-pathfinder/pnpm-workspace.yaml"
  commit_remote pathfinder
  remediate "$PATHFINDER"
  action 'symlinked pnpm-workspace.yaml: refused, never followed' \
    'error: could not read pnpm minimumReleaseAge: pnpm-workspace.yaml is a symlink'
  # A clean repo is still refused: the setting is checked before the scan.
  reset_case pnpm
  OSV_BEFORE=$RFIX/osv-after.json
  pnpm_settings - -
  remediate "$PATHFINDER"
  pnpm_age_refused 'clean scan without the setting' unset
}

pnpm_short_release_age_errors() {
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings 'minimumReleaseAge: 1440' -
  remediate "$PATHFINDER"
  pnpm_age_refused 'one-day release age' 1440
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings 'minimumReleaseAge: 7d' -
  remediate "$PATHFINDER"
  pnpm_age_refused 'non-integer release age' 7d
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings - 'minimum-release-age=60'
  remediate "$PATHFINDER"
  pnpm_age_refused '.npmrc release age of an hour' 60
  # The workspace file wins over .npmrc, as pnpm reads it.
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings 'minimumReleaseAge: 1440' 'minimum-release-age=20160'
  remediate "$PATHFINDER"
  pnpm_age_refused 'workspace value wins over .npmrc' 1440
}

# Only a plain decimal scalar is an age. Each other shape YAML can give the
# digits 10080 (or more) is refused, never coerced.
pnpm_release_age_quoted_refused() {
  local yaml want
  while IFS='|' read -r yaml want; do
    reset_case pnpm
    OSV_MARKER='7.0.6'
    pnpm_settings "$yaml" -
    remediate "$PATHFINDER"
    pnpm_age_refused "release age written as $yaml" "$want"
  done <<'EOF'
minimumReleaseAge: '10080'|"10080"
minimumReleaseAge: "20160"|"20160"
minimumReleaseAge: 010080|010080
minimumReleaseAge: 10080.0|10080.0
minimumReleaseAge: 1.008e4|1.008e4
minimumReleaseAge: 168:00:00|168:00:00
minimumReleaseAge: !!int 10080|tag:yaml.org,2002:int "10080"
minimumReleaseAge: &a 10080|&a "10080"
EOF
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings $'age: &a 10080\nminimumReleaseAge: *a' -
  remediate "$PATHFINDER"
  pnpm_age_refused 'release age given by an alias' '*a'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings $'base: &b\n  minimumReleaseAge: 10080\n<<: *b' -
  remediate "$PATHFINDER"
  check 'release age through a merge key: exit 1' "$rc" 1
  action 'release age through a merge key: refused' \
    'error: could not read pnpm minimumReleaseAge: pnpm-workspace.yaml uses a merge key or a non-scalar key'
  lacks 'release age through a merge key: no update ran' "$TMP/tool.log" '^pnpm update'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  pnpm_settings - 'minimum-release-age="10080"'
  remediate "$PATHFINDER"
  npmrc_refused '.npmrc release age in quotes' 1 minimum-release-age 'age is not plain digits'
}

# npmrc_refused NAME LINE KEY WHY: the run errors on an .npmrc release-age line
# it cannot read plainly, naming the line and key and never the value.
npmrc_refused() {
  check "$1: exit 1" "$rc" 1
  action "$1: error" "error: could not read pnpm minimumReleaseAge: .npmrc line $2: $4 for key \"$3\""
  lacks "$1: no update ran" "$TMP/tool.log" '^pnpm update'
  lacks "$1: nothing written" "$TMP/gh.log" "$WRITES"
}

# A line the parser cannot read plainly is an error, whatever the workspace
# file says, so no exempt package can pass as unlisted.
pnpm_npmrc_unreadable_refused() {
  local rc_line key why
  while IFS='|' read -r rc_line key why; do
    pnpm_exempt '' "$rc_line"
    remediate "$PATHFINDER"
    npmrc_refused ".npmrc ($rc_line)" 1 "$key" "$why"
  done <<'EOF'
minimum-release-age-exclude="cross-spawn"|minimum-release-age-exclude|exclude entry is not a plain package name
minimum-release-age-exclude[]='cross-spawn'|minimum-release-age-exclude[]|exclude entry is not a plain package name
minimum-release-age-exclude=${EXEMPT}|minimum-release-age-exclude|exclude entry is not a plain package name
minimum-release-age-exclude=cross-spawn # soak|minimum-release-age-exclude|exclude entry is not a plain package name
minimum-release-age-exclude=cross-spawn ; soak|minimum-release-age-exclude|exclude entry is not a plain package name
minimum-release-age=10080 # a week|minimum-release-age|age is not plain digits
minimum-release-age=${AGE}|minimum-release-age|age is not plain digits
minimumReleaseAge=10080|minimumReleaseAge|unrecognised release-age key
minimumReleaseAgeExclude=cross-spawn|minimumReleaseAgeExclude|unrecognised release-age key
minimum_release_age=10080|minimum_release_age|unrecognised release-age key
Minimum-Release-Age-Exclude=cross-spawn|Minimum-Release-Age-Exclude|unrecognised release-age key
EOF
  # A key with no value to read is refused too.
  pnpm_exempt '' 'minimum-release-age-exclude'
  remediate "$PATHFINDER"
  npmrc_refused '.npmrc release-age key with no =' 1 minimum-release-age-exclude 'no plain value'
  # The line number counts the lines before it.
  pnpm_exempt '' $'registry=https://registry.npmjs.org/\n\nminimum-release-age-exclude="cross-spawn"'
  remediate "$PATHFINDER"
  npmrc_refused '.npmrc refusal names its line' 3 minimum-release-age-exclude 'exclude entry is not a plain package name'
}

# Plain lines are read as before.
pnpm_npmrc_plain_accepted() {
  pnpm_exempt '' 'minimum-release-age-exclude=@scope/*,foo'
  remediate "$PATHFINDER"
  action '.npmrc plain exclude list: a PR' 'pr #90'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  PNPM_AFTER=$RFIX/pnpm-lock-after.yaml
  pnpm_settings - 'minimum-release-age=10080'
  remediate "$PATHFINDER"
  action '.npmrc plain age: a PR' 'pr #90'
}

# ini splits lines on [\r\n]+, so a bare carriage return can end a comment and
# start a key this parser would read as part of the comment. Refused outright,
# wherever it sits.
pnpm_npmrc_carriage_return_refused() {
  local rc_text label
  for rc_text in $'; note\rminimum-release-age-exclude=cross-spawn' $'registry=https://registry.npmjs.org/\r'; do
    label=".npmrc with a carriage return (${rc_text//$'\r'/\\r})"
    pnpm_exempt '' "$rc_text"
    remediate "$PATHFINDER"
    check "$label: exit 1" "$rc" 1
    action "$label: refused" 'error: could not read pnpm minimumReleaseAge: .npmrc contains a carriage return; refusing to parse'
    lacks "$label: no update ran" "$TMP/tool.log" '^pnpm update'
    lacks "$label: nothing written" "$TMP/gh.log" "$WRITES"
  done
}

# An ini section scopes the keys under it, which this parser does not model.
# A section header line is refused, whatever keys follow it.
pnpm_npmrc_section_refused() {
  local rc_text label
  for rc_text in $'[ci]\nminimum-release-age-exclude=cross-spawn' $'registry=https://registry.npmjs.org/\n  [x] ' '[]'; do
    label=".npmrc section (${rc_text//$'\n'/ | })"
    pnpm_exempt '' "$rc_text"
    remediate "$PATHFINDER"
    check "$label: exit 1" "$rc" 1
    action "$label: refused" 'error: could not read pnpm minimumReleaseAge: .npmrc has an ini section header; refusing to parse'
    lacks "$label: no update ran" "$TMP/tool.log" '^pnpm update'
    lacks "$label: nothing written" "$TMP/gh.log" "$WRITES"
  done
  # A line that opens with a bracket is refused even without the close.
  pnpm_exempt '' $'[ci\nminimum-release-age-exclude=cross-spawn'
  remediate "$PATHFINDER"
  action '.npmrc line opening with [: refused' \
    'error: could not read pnpm minimumReleaseAge: .npmrc has an ini section header; refusing to parse'
  # A bracket that is not the whole line is not a section.
  pnpm_exempt '' $'; [not a section]\nminimum-release-age-exclude[]=react'
  remediate "$PATHFINDER"
  action '.npmrc bracket in a comment and a key: a PR' 'pr #90'
}

# ini trims JavaScript whitespace, which includes U+00A0, U+3000 and the BOM;
# Ruby's \s and strip do not. Any non-ASCII byte is refused before a line is
# read, so a section or comment cannot hide behind one. The bytes are written
# as UTF-8 escapes so the case does not depend on the locale.
pnpm_npmrc_non_ascii_refused() {
  local rc_text label
  for label in nbsp-section bom-start ideographic-space-key; do
    case $label in
      nbsp-section) rc_text=$'\xc2\xa0[ci]\nminimum-release-age-exclude=cross-spawn' ;;
      bom-start) rc_text=$'\xef\xbb\xbf[ci]\nminimum-release-age-exclude=cross-spawn' ;;
      ideographic-space-key) rc_text=$'\xe3\x80\x80minimum-release-age-exclude=cross-spawn' ;;
    esac
    pnpm_exempt '' "$rc_text"
    remediate "$PATHFINDER"
    check ".npmrc non-ASCII ($label): exit 1" "$rc" 1
    action ".npmrc non-ASCII ($label): refused" \
      'error: could not read pnpm minimumReleaseAge: .npmrc contains non-ASCII characters; refusing to parse'
    lacks ".npmrc non-ASCII ($label): no update ran" "$TMP/tool.log" '^pnpm update'
    lacks ".npmrc non-ASCII ($label): nothing written" "$TMP/gh.log" "$WRITES"
  done
}

# A lockfile in a subdirectory is governed by the nearest pnpm-workspace.yaml
# at or above it, not the repository root's.
pnpm_nested_lockfile_reads_its_own_workspace() {
  local nested='{"repo":"pathfinder","default_branch":"main","lockfiles":["apps/web/pnpm-lock.yaml"],"node_major":"24","package_manager":"pnpm@10.34.5"}'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  mkdir -p "$TMP/src-pathfinder/apps/web"
  git -C "$TMP/src-pathfinder" mv pnpm-lock.yaml apps/web/pnpm-lock.yaml
  printf 'minimumReleaseAge: 1440\n' >"$TMP/src-pathfinder/apps/web/pnpm-workspace.yaml"
  commit_remote pathfinder
  remediate "$nested"
  pnpm_age_refused 'nested workspace of one day, root of seven' 1440
  reset_case pnpm
  OSV_MARKER='7.0.6'
  PNPM_AFTER=$RFIX/pnpm-lock-after.yaml
  mkdir -p "$TMP/src-pathfinder/apps/web"
  git -C "$TMP/src-pathfinder" mv pnpm-lock.yaml apps/web/pnpm-lock.yaml
  printf 'minimumReleaseAge: 1440\n' >"$TMP/src-pathfinder/pnpm-workspace.yaml"
  printf 'minimumReleaseAge: 20160\n' >"$TMP/src-pathfinder/apps/web/pnpm-workspace.yaml"
  commit_remote pathfinder
  respond files-nested '[{"filename":"apps/web/pnpm-lock.yaml"}]'
  route GET 'repos/windwardline/pathfinder/pulls/*/files*' 200 files-nested
  remediate "$nested"
  action 'nested workspace of fourteen days, root of one: a PR' 'pr #90'
  has 'nested workspace: the body states the nested value' "$TMP/gh.bodies" 'minimumReleaseAge` of 20160 minutes'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  mkdir -p "$TMP/src-pathfinder/apps/web"
  git -C "$TMP/src-pathfinder" mv pnpm-lock.yaml apps/web/pnpm-lock.yaml
  printf 'minimumReleaseAge: 10080\n' >"$TMP/src-pathfinder/apps/web/pnpm-workspace.yaml"
  printf 'minimum-release-age-exclude[]=cross-spawn\n' >"$TMP/src-pathfinder/.npmrc"
  printf 'registry=https://registry.npmjs.org/\n' >"$TMP/src-pathfinder/apps/web/.npmrc"
  commit_remote pathfinder
  PNPM_AFTER=$RFIX/pnpm-lock-after.yaml
  route GET 'repos/windwardline/pathfinder/pulls/*/files*' 200 files-nested
  remediate "$nested"
  action 'nested workspace: .npmrc read from its own root, not the repo root' 'pr #90'
}

# pnpm_exempt EXCLUDE_YAML NPMRC: pathfinder with the default 10080 soak, these
# exemptions, and an update that moves cross-spawn.
pnpm_exempt() {
  reset_case pnpm
  OSV_MARKER='7.0.6'
  PNPM_AFTER=$RFIX/pnpm-lock-after.yaml
  pnpm_settings "$(printf 'minimumReleaseAge: 10080\n%s' "$1")" "$2"
}

pnpm_exempt_package_change_errors() {
  local yaml label
  for yaml in $'minimumReleaseAgeExclude:\n  - cross-spawn' $'minimumReleaseAgeExclude:\n  - cross-*' \
    $'minimumReleaseAgeExclude:\n  - cross-spawn@7.1.0' $'minimumReleaseAgeExclude:\n  - c?oss-spawn' \
    $'minimumReleaseAgeExclude:\n  - cross-spawn@7.0.9 || 7.1.0' $'minimumReleaseAgeExclude:\n  - cross-spawn@^7.0.9' \
    $'minimumReleaseAgeExclude:\n  - cross-*@7.0.9'; do
    label=${yaml//$'\n'/ }
    pnpm_exempt "$yaml" -
    remediate "$PATHFINDER"
    check "exempt ($label): exit 1" "$rc" 1
    action "exempt ($label): error" 'error: cross-spawn is exempt from the 7-day soak; merge needs a person'
    lacks "exempt ($label): no PR opened" "$TMP/gh.log" '^api POST repos/windwardline/pathfinder/pulls$'
    check "exempt ($label): nothing pushed" "$(remote_branches pathfinder)" 'main throwaway '
  done
  pnpm_exempt '' 'minimum-release-age-exclude[]=cross-spawn'
  remediate "$PATHFINDER"
  action 'exempt in .npmrc: error' 'error: cross-spawn is exempt from the 7-day soak; merge needs a person'
  pnpm_exempt $'minimumReleaseAgeExclude: cross-spawn' -
  remediate "$PATHFINDER"
  action 'exclude that is not a list: refused' \
    'error: could not read pnpm minimumReleaseAge: minimumReleaseAgeExclude is not a list of package names'
}

pnpm_exemption_on_unrelated_package_ok() {
  pnpm_exempt $'minimumReleaseAgeExclude:\n  - webpack\n  - \'@acme/*\'\n  - cross-spawnx' 'minimum-release-age-exclude[]=react'
  remediate "$PATHFINDER"
  check 'unrelated exemptions: exit 0' "$rc" 0
  action 'unrelated exemptions: a PR' 'pr #90'
}

# pnpm holds every version an exact entry does not name to the soak, so a move
# to another version is an ordinary update. pathfinder kept minimatch@11.0.10
# after leaving it, and the sweeper refused 11.0.22 there on 2026-12-30.
pnpm_exemption_of_another_version_ok() {
  local yaml label
  for yaml in $'minimumReleaseAgeExclude:\n  - cross-spawn@7.0.9' $'minimumReleaseAgeExclude:\n  - cross-spawn@7.0.9 || 7.1.1' \
    $'minimumReleaseAgeExclude:\n  - cross-spawn@7.1.0-rc.1'; do
    label=${yaml//$'\n'/ }
    pnpm_exempt "$yaml" -
    remediate "$PATHFINDER"
    check "other version exempt ($label): exit 0" "$rc" 0
    action "other version exempt ($label): a PR" 'pr #90'
  done
}

pnpm_release_age_accepted() {
  reset_case pnpm
  OSV_MARKER='7.0.6'
  PNPM_AFTER=$RFIX/pnpm-lock-after.yaml
  remediate "$PATHFINDER"
  check 'release age 10080: exit 0' "$rc" 0
  action 'release age 10080: a PR' 'pr #90'
  has 'release age 10080: the PR body states the value read' "$TMP/gh.bodies" 'minimumReleaseAge` of 10080 minutes'
  reset_case pnpm
  OSV_MARKER='7.0.6'
  PNPM_AFTER=$RFIX/pnpm-lock-after.yaml
  pnpm_settings $'packages:\n  - .' 'minimum-release-age=20160'
  remediate "$PATHFINDER"
  action 'release age from .npmrc: a PR' 'pr #90'
  has 'release age from .npmrc: the PR body states the value read' "$TMP/gh.bodies" 'minimumReleaseAge` of 20160 minutes'
}

# run_mutant CASE SCRIPT: run CASE against SCRIPT with its output hidden and
# its results kept out of the totals; sets mutant_failures.
run_mutant() {
  local p=$passes f=$failures saved=$SWEEP
  SWEEP=$2
  "$1" >"$TMP/mutant.out"
  SWEEP=$saved
  mutant_failures=$((failures - f))
  passes=$p
  failures=$f
}

# copy_scripts DIR: a private copy of scripts/ for a mutant.
copy_scripts() { rm -rf "$1"; mkdir -p "$1"; cp -R "$ROOT/scripts/." "$1/"; }

# Mutation (a): without the lockfile-only check the manifest case opens a PR.
mutation_lockfile_only_check() {
  local m=$TMP/mut-a before after
  copy_scripts "$m"
  before=$(grep -c 'fail "touched' "$m/osv-remediate.sh")
  sed -i.bak '/fail "touched/d' "$m/osv-remediate.sh"
  after=$(grep -c 'fail "touched' "$m/osv-remediate.sh")
  if [ "$before" -ne 1 ] || [ "$after" -ne 0 ]; then
    not_ok "mutation (a) did not land: $before before, $after after"
    return
  fi
  run_mutant manifest_touch_errors "$m/osv-remediate.sh"
  if [ "$mutant_failures" -gt 0 ] && grep -q '^api POST repos/windwardline/craft/pulls$' "$TMP/gh.log"; then
    ok 'mutation (a): without the lockfile-only check the manifest case opens a PR, and is caught'
  else
    not_ok "mutation (a) survived: $mutant_failures failures; gh log: $(cat "$TMP/gh.log")"
  fi
}

# Mutation (c): osv-scanner run without `untrusted` (one env -u dropped) is
# caught by repo_tooling_never_sees_token.
mutation_tooling_token() {
  local m=$TMP/mut-c before after
  copy_scripts "$m"
  before=$(grep -c 'untrusted osv-scanner' "$m/osv-remediate.sh")
  sed -i.bak 's/untrusted osv-scanner/osv-scanner/' "$m/osv-remediate.sh"
  after=$(grep -c 'untrusted osv-scanner' "$m/osv-remediate.sh")
  if [ "$before" -ne 1 ] || [ "$after" -ne 0 ]; then
    not_ok "mutation (c) did not land: $before before, $after after"
    return
  fi
  run_mutant repo_tooling_never_sees_token "$m/osv-remediate.sh"
  if [ "$mutant_failures" -gt 0 ] && grep -q 'TOKEN-SEEN osv-scanner' "$TMP/tool.log"; then
    ok 'mutation (c): osv-scanner given the token is caught by repo_tooling_never_sees_token'
  else
    not_ok "mutation (c) survived: $mutant_failures failures"
  fi
}

# Mutation (j2): an unchecked pin comment would reach the download URL.
# shellcheck disable=SC2016 # the fragment is script text, not an expansion
mutation_scanner_version_check() {
  mutate j2 '[[ $scanner =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||' 'true ||' scanner_version_comes_from_the_gate
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then ok 'mutation (j2): an unchecked scanner version is caught by scanner_version_comes_from_the_gate'
  else not_ok 'mutation (j2) survived'; fi
}

# Mutation (b): a discover that returns [] and exits 0 is caught.
mutation_empty_population() {
  local m=$TMP/mut-b
  copy_scripts "$m"
  sed -i.bak 's/^discover() {$/discover() { printf "[]\\n"; return 0  # MUTANT/' "$m/osv-remediate.sh"
  if [ "$(grep -c '# MUTANT' "$m/osv-remediate.sh")" -ne 1 ]; then
    not_ok 'mutation (b) did not land'
    return
  fi
  run_mutant empty_population_fails "$m/osv-remediate.sh"
  if [ "$mutant_failures" -gt 0 ]; then
    ok 'mutation (b): a discover returning [] is caught by empty_population_fails'
  else
    not_ok 'mutation (b) survived'
  fi
}
# mutate NAME FROM TO CASE [FILE]: replace the single line-fragment FROM with TO
# in FILE (default osv-remediate.sh) in a copy of scripts/, prove it landed,
# and run CASE against the copy.
mutate() {
  local m=$TMP/mut-$1 f=${5:-osv-remediate.sh} before after
  copy_scripts "$m"
  before=$(grep -cF -- "$2" "$m/$f")
  FROM=$2 TO=$3 perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/' "$m/$f"
  after=$(grep -cF -- "$2" "$m/$f")
  if [ "$before" -ne 1 ] || [ "$after" -ne 0 ]; then
    not_ok "mutation ($1) did not land: $before before, $after after"
    mutant_failures=-1
    return
  fi
  run_mutant "$4" "$m/osv-remediate.sh"
}

# Mutation (d): a failed arm that is not an error is caught.
# shellcheck disable=SC2016 # the fragments are script text, not expansions
mutation_arm_failure() {
  mutate d 'fail "arm failed for pr #$n: $(cat "$work/write.err")"' ':' arm_failure_is_error
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then ok 'mutation (d): a swallowed arm failure is caught by arm_failure_is_error'
  else not_ok 'mutation (d) survived'; fi
}

# Mutation (e): without the zero-package check an empty scan reads clean.
# shellcheck disable=SC2016 # the fragment is script text, not an expansion
mutation_zero_packages() {
  mutate e '|| fail "$p scanned 0 packages"' '|| :' zero_package_scan_is_error
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then ok 'mutation (e): an empty scan read as clean is caught by zero_package_scan_is_error'
  else not_ok 'mutation (e) survived'; fi
}

# Mutation (f): an unscoped extraHeader is caught.
mutation_unscoped_header() {
  mutate f 'http.https://github.com/.extraHeader' 'http.extraHeader' auth_header_scoped_to_github
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then ok 'mutation (f): an unscoped auth header is caught by auth_header_scoped_to_github'
  else not_ok 'mutation (f) survived'; fi
}

# Mutation (g): arming without the files check is caught.
# shellcheck disable=SC2016 # the fragment is script text, not an expansion
mutation_files_check() {
  mutate g '[ -z "$extra" ] || fail "pr #$n carries${extra}"' ':' rearm_refused_when_pr_has_extra_file
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ] && grep -q '^pr merge 90 .*--auto' "$TMP/gh.log"; then
    ok 'mutation (g): arming a PR that carries a non-lockfile is caught by rearm_refused_when_pr_has_extra_file'
  else not_ok "mutation (g) survived: $mutant_failures failures"; fi
}

# Mutation (h): arm goes back to pinning the head it reads fresh, with no
# drift check, and is caught by rearm_refused_when_head_moved.
# shellcheck disable=SC2016 # the fragments are script text, not expansions
mutation_fresh_head_pin() {
  local m=$TMP/mut-h f n
  copy_scripts "$m"
  local check='[ "$sha" = "$verified" ] || fail "pr #$n head moved since verification"' pin='--match-head-commit "$verified"'
  for f in "$check" "$pin"; do
    n=$(grep -cF -- "$f" "$m/osv-remediate.sh")
    [ "$n" -eq 1 ] || { not_ok "mutation (h) did not land: $n copies of $f"; return; }
  done
  C=$check P=$pin perl -pi -e 's/\Q$ENV{C}\E/:/; s/\Q$ENV{P}\E/--match-head-commit "\$sha"/' "$m/osv-remediate.sh"
  if grep -qF -- 'head moved since verification' "$m/osv-remediate.sh" ||
    ! grep -qF -- '--match-head-commit "$sha"' "$m/osv-remediate.sh"; then
    not_ok 'mutation (h) did not land'
    return
  fi
  run_mutant rearm_refused_when_head_moved "$m/osv-remediate.sh"
  if [ "$mutant_failures" -gt 0 ] && grep -q '^pr merge 90 .*--match-head-commit 2222222222222222222222222222222222222222$' "$TMP/gh.log"; then
    ok 'mutation (h): pinning the freshly read head is caught by rearm_refused_when_head_moved'
  else not_ok "mutation (h) survived: $mutant_failures failures"; fi
}

# Mutation (i): discover without the mode check lists a symlinked lockfile.
# shellcheck disable=SC2016 # the fragment is script text, not an expansion
mutation_discover_mode_check() {
  mutate i '*) die "error: $name: $path is not a regular file (mode $mode)" ;;' '*) ;;' discover_rejects_symlinked_lockfile
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then ok 'mutation (i): a symlinked lockfile listed by discover is caught by discover_rejects_symlinked_lockfile'
  else not_ok 'mutation (i) survived'; fi
}

# Mutation (j): remediate without its regular-file guard scans and updates
# through the symlink, and is caught.
# shellcheck disable=SC2016 # the fragments are script text, not expansions
mutation_remediate_regular_file() {
  local m=$TMP/mut-j f n
  copy_scripts "$m"
  local isfile='if ! { [ -f "$clone/$p" ] && [ ! -L "$clone/$p" ]; }; then fail "$p is not a regular file"; fi'
  local resolved='[ "$real" = "$root/$p" ] || fail "$p resolves through a symlink"'
  for f in "$isfile" "$resolved"; do
    n=$(grep -cF -- "$f" "$m/osv-remediate.sh")
    [ "$n" -eq 1 ] || { not_ok "mutation (j) did not land: $n copies of $f"; return; }
  done
  A=$isfile B=$resolved perl -pi -e 's/\Q$ENV{A}\E/:/; s/\Q$ENV{B}\E/:/' "$m/osv-remediate.sh"
  if [ "$(grep -cF -- 'is not a regular file' "$m/osv-remediate.sh")" -ne 1 ] ||
    [ "$(grep -cF -- 'resolves through a symlink' "$m/osv-remediate.sh")" -ne 0 ]; then
    not_ok 'mutation (j) did not land'
    return
  fi
  run_mutant remediate_rejects_symlinked_lockfile "$m/osv-remediate.sh"
  if [ "$mutant_failures" -gt 0 ] && grep -q '^npm update' "$TMP/tool.log"; then
    ok 'mutation (j): updating through a symlinked lockfile is caught by remediate_rejects_symlinked_lockfile'
  else not_ok "mutation (j) survived: $mutant_failures failures"; fi
}

# Mutation (k): a remediate that never checks the pnpm release age updates
# without the soak, and is caught.
# shellcheck disable=SC2016 # the fragment is script text, not an expansion
mutation_pnpm_soak_check() {
  mutate k 'fail "pnpm minimumReleaseAge $release_age is below the 7-day soak"' ':' pnpm_short_release_age_errors
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ] && grep -q '^pnpm update' "$TMP/tool.log"; then
    ok 'mutation (k): a pnpm update under a one-day release age is caught by pnpm_short_release_age_errors'
  else not_ok "mutation (k) survived: $mutant_failures failures"; fi
}

# Mutation (l): without the exemption check a change to an exempt package
# opens a PR, and is caught.
# shellcheck disable=SC2016 # the fragment is script text, not an expansion
mutation_pnpm_exempt_check() {
  mutate l '[ -z "$hits" ] || fail "${hits//$'"'"'\n'"'"'/, } is exempt from the 7-day soak; merge needs a person"' ':' pnpm_exempt_package_change_errors
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ] && grep -q "): no PR opened: found" "$TMP/mutant.out"; then
    ok 'mutation (l): an exempt package riding a PR is caught by pnpm_exempt_package_change_errors'
  else not_ok "mutation (l) survived: $mutant_failures failures"; fi
}

# Mutation (m): reading npm view time as a bare object only turns the npm 12
# array shape into a registry error, and is caught.
mutation_npm_time_array_shape() {
  mutate m '(if type == "array" and length == 1 then .[0] else . end) | ' '' soak_clear_date_from_array_shaped_npm_view
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ] && grep -q 'registry error' "$TMP/gh.bodies"; then
    ok 'mutation (m): an array-shaped npm view read as a registry error is caught by soak_clear_date_from_array_shaped_npm_view'
  else not_ok "mutation (m) survived: $mutant_failures failures"; fi
}

# Mutation (n): without the carriage-return guard a key hidden behind a comment
# slips past the parser and a PR opens, and is caught.
mutation_npmrc_carriage_return() {
  mutate n 'raise Unreadable, ".npmrc contains a carriage return; refusing to parse" if text.include?("\r")' 'nil' \
    pnpm_npmrc_carriage_return_refused osv_pnpm_release_age.rb
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then
    ok 'mutation (n): an .npmrc with a carriage return read anyway is caught by pnpm_npmrc_carriage_return_refused'
  else not_ok 'mutation (n) survived'; fi
}

# Mutation (o): without the section guard a section header is read past, and
# is caught.
mutation_npmrc_section() {
  mutate o 'if NPMRC_SECTION.match?(line) || line.lstrip.start_with?("[")' 'if false' \
    pnpm_npmrc_section_refused osv_pnpm_release_age.rb
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then
    ok 'mutation (o): an .npmrc section header read past is caught by pnpm_npmrc_section_refused'
  else not_ok 'mutation (o) survived'; fi
}

# Mutation (p): without the non-ASCII guard a line ini trims differently is
# read past, and is caught.
mutation_npmrc_non_ascii() {
  mutate p 'raise Unreadable, ".npmrc contains non-ASCII characters; refusing to parse" unless bytes.ascii_only?' 'nil' \
    pnpm_npmrc_non_ascii_refused osv_pnpm_release_age.rb
  [ "$mutant_failures" -lt 0 ] && return
  if [ "$mutant_failures" -gt 0 ]; then
    ok 'mutation (p): an .npmrc with non-ASCII bytes read anyway is caught by pnpm_npmrc_non_ascii_refused'
  else not_ok 'mutation (p) survived'; fi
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
discover_rejects_symlinked_lockfile
discover_single_repo
pnpm_needs_package_manager
discover_rejects_bad_package_manager
no_declared_node_major_errors
scanner_version_comes_from_the_gate
tree_fetch_failure_is_not_skipped
installation_listing_failure_fails
dispatcher_usage
clean_closes_stale_pr_and_issue
fixable_opens_one_pr_and_arms_automerge
unfixable_files_issue_no_pr
soak_files_issue_with_clear_date
outside_range_files_issue
soak_clear_date_from_array_shaped_npm_view
npm_view_time_bad_shape_is_registry_error
manifest_touch_errors
lockfile_churn_errors
scan_uses_repo_config
scan_failure_is_error
registry_failure_is_error
toolchain_mismatch_errors
identical_open_pr_untouched
different_open_pr_superseded
closed_pr_same_content_not_recreated
dependabot_lockfile_pr_disarmed
alert_403_says_not_checked
dry_run_writes_nothing
ref_run_never_arms_automerge
token_never_printed
repo_tooling_never_sees_token
foreign_labelled_pr_and_issue_untouched
ref_run_leaves_issue_alone
label_failure_pushes_nothing
pr_creation_failure_deletes_branch
arm_failure_is_error
unchanged_unarmed_pr_is_rearmed
pnpm_direct_dep_fix_keeps_manifest
zero_package_scan_is_error
auth_header_scoped_to_github
dependabot_unarmed_pr_left_alone
unchanged_path_disarms_newly_armed_dependabot
remediate_unsupported_lockfile_errors
bot_login_required
label_add_failure_pr_still_found_next_run
other_bot_pr_untouched
rearm_refused_when_pr_has_extra_file
rearm_refused_when_head_moved
remediate_rejects_symlinked_lockfile
pnpm_without_release_age_errors
pnpm_short_release_age_errors
pnpm_release_age_accepted
pnpm_release_age_quoted_refused
pnpm_npmrc_unreadable_refused
pnpm_npmrc_plain_accepted
pnpm_npmrc_carriage_return_refused
pnpm_npmrc_section_refused
pnpm_npmrc_non_ascii_refused
pnpm_nested_lockfile_reads_its_own_workspace
pnpm_exempt_package_change_errors
pnpm_exemption_on_unrelated_package_ok
pnpm_exemption_of_another_version_ok
mutation_lockfile_only_check
mutation_empty_population
mutation_tooling_token
mutation_arm_failure
mutation_zero_packages
mutation_unscoped_header
mutation_files_check
mutation_fresh_head_pin
mutation_discover_mode_check
mutation_scanner_version_check
mutation_remediate_regular_file
mutation_pnpm_soak_check
mutation_pnpm_exempt_check
mutation_npm_time_array_shape
mutation_npmrc_carriage_return
mutation_npmrc_section
mutation_npmrc_non_ascii
"

for c in $CASES; do "$c"; done

echo "osv-remediate: $passes passed, $failures failed"
[ "$failures" -eq 0 ] && [ "$passes" -gt 0 ]
