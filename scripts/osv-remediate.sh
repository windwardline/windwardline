#!/usr/bin/env bash
# Fleet OSV remediation sweeper.
#
#   osv-remediate.sh discover [--repo NAME]
#       Print a JSON array, one object per fleet repo that has a lockfile:
#       {repo, default_branch, lockfiles, node_major, package_manager,
#       osv_scanner_version}. The last is the tag on that repo's own scan gate.
#       Needs an App installation token in GH_TOKEN (gh api /installation/repositories).
#   osv-remediate.sh remediate --target JSON [--dry-run] [--ref REF] [--now EPOCH]
#       Act on one discover object: scan its lockfiles, then report it clean,
#       file an issue, or open one lockfile-only PR (the spec's "Per
#       repository"). Prints one line on stdout,
#       repo<TAB>lockfiles<TAB>packages<TAB>findings<TAB>action, with action
#       clean | pr #N | issue #N | unchanged pr #N | error: REASON; progress and
#       `would:` lines go to stderr. Exit 0 except on error. Needs GH_TOKEN and
#       the repo's toolchain (node, npm or pnpm, osv-scanner) on PATH.
set -euo pipefail

here=$(cd "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")" && pwd)
LIB="$here/lib"
NODE_MAJOR_HELPER="$here/osv_node_major.rb"
YAML_INSPECTOR="$here/actions_yaml_inspector.rb"
DIFF_HELPER="$here/osv_lockfile_diff.rb"
RELEASE_AGE_HELPER="$here/osv_pnpm_release_age.rb"
OWNER=windwardline
LABEL=osv-remediation
ISSUE_MARKER='<!-- osv-remediation -->'
SOAK=604800

die() { printf 'osv-remediate: %s\n' "$*" >&2; exit 1; }
usage() {
  printf 'usage: osv-remediate.sh discover [--repo NAME] | remediate --target JSON [--dry-run] [--ref REF] [--now EPOCH]\n' >&2
  exit 2
}

# api_raw PATH: GET a file's raw contents; failure text lands in $api_err.
api_raw() {
  gh api "$1" -H 'Accept: application/vnd.github.raw+json' 2>"$api_err"
}

discover() {
  local only=
  while [ $# -gt 0 ]; do
    case $1 in
      --repo) [ $# -ge 2 ] || usage; only=$2; shift 2 ;;
      *) usage ;;
    esac
  done

  api_err=$(mktemp "${TMPDIR:-/tmp}/osv-discover.XXXXXX")
  trap 'rm -f "$api_err"' EXIT

  local repos
  repos=$(gh api /installation/repositories --paginate \
    --jq '.repositories[] | select(.archived | not) | {name, full_name, default_branch}' |
    jq -s -c 'sort_by(.name)') || die "could not list installation repositories"
  if [ -n "$only" ]; then
    repos=$(printf '%s' "$repos" | jq -c --arg n "$only" 'map(select(.name == $n))')
    [ "$(printf '%s' "$repos" | jq length)" -gt 0 ] ||
      die "$only: not in the installation, or archived"
  fi

  local results='[]' entry name full branch tree lockfiles path
  while IFS= read -r entry; do
    name=$(printf '%s' "$entry" | jq -r .name)
    full=$(printf '%s' "$entry" | jq -r .full_name)
    branch=$(printf '%s' "$entry" | jq -r .default_branch)

    if ! tree=$(gh api "repos/$full/git/trees/$branch?recursive=1" 2>"$api_err"); then
      case $(cat "$api_err") in
        *'HTTP 409'*)
          printf 'osv-remediate: %s: repository is empty, skipping\n' "$name" >&2
          continue ;;
        *) die "$name: could not fetch the git tree: $(cat "$api_err")" ;;
      esac
    fi
    [ "$(printf '%s' "$tree" | jq -r '.truncated')" = false ] ||
      die "$name: tree is truncated, lockfiles cannot be enumerated"

    lockfiles=$(printf '%s' "$tree" | jq -L "$LIB" -c -f "$LIB/lockfiles.jq")
    [ "$(printf '%s' "$lockfiles" | jq length)" -gt 0 ] || continue

    local mode
    while IFS= read -r path; do
      case ${path##*/} in
        package-lock.json | pnpm-lock.yaml) ;;
        *) die "$name: unsupported lockfile $path" ;;
      esac
      # The trees API lists a symlink as a blob of mode 120000. A lockfile
      # that is a link would let a scan read, and an update write, its target.
      mode=$(printf '%s' "$tree" | jq -r --arg p "$path" 'first(.tree[] | select(.path == $p) | .mode) // "none"')
      case $mode in
        100644 | 100755) ;;
        *) die "error: $name: $path is not a regular file (mode $mode)" ;;
      esac
    done < <(printf '%s' "$lockfiles" | jq -r '.[]')

    local has_npm has_pnpm pm
    has_npm=$(printf '%s' "$lockfiles" | jq 'any(.[]; endswith("package-lock.json"))')
    has_pnpm=$(printf '%s' "$lockfiles" | jq 'any(.[]; endswith("pnpm-lock.yaml"))')
    [ "$has_npm $has_pnpm" != 'true true' ] || die "$name: mixed lockfile types"

    if [ "$has_pnpm" = true ]; then
      local pkg
      pkg=$(api_raw "repos/$full/contents/package.json?ref=$branch") ||
        die "$name: could not fetch package.json: $(cat "$api_err")"
      pm=$(printf '%s' "$pkg" | jq -r '.packageManager // empty') ||
        die "$name: package.json is not valid JSON"
      [ -n "$pm" ] || die "$name: pnpm-lock.yaml needs packageManager in package.json"
      pm_re='^pnpm@[0-9]+\.[0-9]+\.[0-9]+(\+sha(256|512)\.[0-9a-f]+)?$'
      [[ $pm =~ $pm_re ]] ||
        die "$name: unsupported packageManager $pm"
    else
      pm=npm
    fi

    local ci major
    ci=$(api_raw "repos/$full/contents/.github/workflows/ci.yml?ref=$branch") ||
      die "$name: no declared Node major (ci.yml unreadable: $(cat "$api_err"))"
    major=$(printf '%s' "$ci" | ruby "$NODE_MAJOR_HELPER" 2>"$api_err") ||
      die "$name: no declared Node major ($(cat "$api_err"))"

    # The leg scans with the version the repo's gate uses, or it could call a
    # lockfile clean that the gate still fails. Dependabot moves the pins, and
    # its tag comment is what verify-action-pins.sh proves against the SHA.
    # The tag names a download, so only a plain release tag passes.
    local security scanner
    security=$(api_raw "repos/$full/contents/.github/workflows/security.yml?ref=$branch") ||
      die "$name: no osv-scanner version (security.yml unreadable: $(cat "$api_err"))"
    scanner=$(printf '%s' "$security" | ruby "$YAML_INSPECTOR" uses 2>"$api_err" | jq -r '
      [.[] | select(.value | startswith("google/osv-scanner-action/.github/workflows/osv-scanner-reusable.yml@"))
       | .comment_token] | unique | join(",")') ||
      die "$name: no osv-scanner version ($(cat "$api_err"))"
    [[ $scanner =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
      die "$name: no osv-scanner version (the scan gate's pin comments read '$scanner'; want one release tag)"

    results=$(printf '%s' "$results" | jq -c \
      --arg repo "$name" --arg branch "$branch" --argjson lockfiles "$lockfiles" \
      --arg major "$major" --arg pm "$pm" --arg scanner "$scanner" \
      '. + [{repo: $repo, default_branch: $branch, lockfiles: $lockfiles, node_major: $major, package_manager: $pm,
             osv_scanner_version: $scanner}]')
  done < <(printf '%s' "$repos" | jq -c '.[]')

  [ "$(printf '%s' "$results" | jq length)" -gt 0 ] ||
    die "${only:+$only: }no repository with a lockfile found, refusing a vacuous pass"
  printf '%s\n' "$results"
}

# ---- remediate --------------------------------------------------------------

# Summary-line state; `-` until known.
r_repo=- r_locks=- r_pkgs=- r_findings=- summarized=0 work='' dry=0 release_age=

# scrub TEXT: the token never leaves this process; one line, bounded.
scrub() {
  local s=$1
  if [ -n "${GH_TOKEN:-}" ]; then s=${s//"$GH_TOKEN"/***}; fi
  s=${s//$'\n'/ }
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "${s:0:400}"
}
summary() { printf '%s\t%s\t%s\t%s\t%s\n' "$r_repo" "$r_locks" "$r_pkgs" "$r_findings" "$1"; summarized=1; }
finish() { summary "$1"; exit 0; }
fail() { summary "error: $(scrub "$1")"; exit 1; }
note() { printf 'osv-remediate: %s\n' "$(scrub "$*")" >&2; }
on_exit() {
  local rc=$?
  if [ -n "$work" ]; then rm -rf "$work"; fi
  if [ "$summarized" = 0 ]; then summary "error: unexpected failure (exit $rc)"; exit 1; fi
}

# untrusted CMD...: run a tool that reads the cloned repo (its config, scripts,
# pnpmfile) with every GitHub token removed from its environment. The token
# can write contents, pull requests and issues in this repo; repo code must
# never run with it in its environment.
untrusted() { env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN "$@"; }

# authgit ARGS...: git with the token as a header for this command only, so no
# URL or config on disk ever carries it. The header is scoped to
# https://github.com/: an unscoped one would go to any host git contacts, such
# as an LFS endpoint a repo's .lfsconfig names.
authgit() { git -c "http.https://github.com/.extraHeader=Authorization: basic $auth" "$@"; }

# Registry every resolution and publish time comes from, whatever the repo's
# .npmrc or pnpm-workspace.yaml says.
REGISTRY_FLAG=--registry=https://registry.npmjs.org/

iso() { jq -nr --argjson t "$1" '$t | todate'; }
day() { jq -nr --argjson t "$1" '$t | strftime("%Y-%m-%d")'; }

# get ENDPOINT [GH ARGS...]: a read; the body on stdout, failure text in api_err.
get() { gh api "$1" "${@:2}" 2>"$work/api.err" </dev/null; }
api_err() { cat "$work/api.err"; }

# attempt DESC CMD...: a network write. Under --dry-run it only prints
# `would:`. Returns the command's status; its output is in write.out and
# write.err, for callers that must clean up before failing.
attempt() {
  local desc=$1
  shift
  if [ "$dry" = 1 ]; then
    printf 'would: %s\n' "$(scrub "$desc")" >&2
    return 0
  fi
  note "$desc"
  "$@" >"$work/write.out" 2>"$work/write.err" </dev/null
}

# write DESC CMD...: a network write whose failure is the run's error.
write() { attempt "$@" || fail "$1 failed: $(cat "$work/write.err")"; }

# ghw DESC METHOD ENDPOINT [JSON]: a gh api write.
ghw() {
  if [ $# -ge 4 ]; then
    printf '%s' "$4" >"$work/req.json"
    write "$1" gh api -X "$2" "$3" --input "$work/req.json"
  else
    write "$1" gh api -X "$2" "$3"
  fi
}

# take_number WHAT: `created` becomes "#N" from the last write, or "(dry run)".
take_number() {
  if [ "$dry" = 1 ]; then
    created='(dry run)'
    return 0
  fi
  created=$(jq -r '.number // empty' "$work/write.out" 2>/dev/null) || created=
  case $created in '' | *[!0-9]*) fail "$1 returned no number" ;; esac
  created="#$created"
}

# abandon_branch BRANCH REASON: delete a branch this run pushed, then fail.
abandon_branch() {
  if attempt "delete pushed branch $1" authgit -C "$clone" push --quiet origin --delete "refs/heads/$1"; then
    fail "$2; pushed branch $1 deleted"
  fi
  fail "$2; pushed branch $1 could not be deleted: $(cat "$work/write.err")"
}

comment() { ghw "comment on #$1" POST "repos/$full/issues/$1/comments" "$(jq -nc --arg b "$2" '{body: $b}')"; }

ensure_label() {
  if get "repos/$full/labels/$LABEL" >/dev/null; then return 0; fi
  case $(api_err) in
    *'HTTP 404'*) ;;
    *) fail "could not read label $LABEL: $(api_err)" ;;
  esac
  ghw "create label $LABEL" POST "repos/$full/labels" \
    "$(jq -nc --arg n "$LABEL" '{name: $n, color: "d93f0b", description: "Opened by the fleet OSV remediation sweeper"}')"
}

# own_prs: read a JSON array of pull objects on stdin; `heads` becomes
# [{number, ref, sha, armed}] for those the sweeper owns: opened by this App's
# bot login from a fleet/osv-remediation-YYYYMMDD branch of this repository,
# into $base. The label is only a human signal: anyone can add it, and a failed
# label-add must not hide a PR from the next run. A ref run never touches PRs
# against another branch.
own_prs() {
  local all n
  all=$(jq -c 'if type == "array" then . else error("not an array") end') || fail "the PR list is not valid JSON"
  heads=$(jq -c --arg full "$full" --arg b "$base" --arg bot "$bot" \
    '[.[] | select(.user.login == $bot and .head.repo.full_name == $full and .base.ref == $b
       and ((.head.ref // "") | test("^fleet/osv-remediation-[0-9]{8}$")))
     | {number, ref: .head.ref, sha: .head.sha, armed: (.auto_merge != null)}]' <<<"$all") ||
    fail "the PR list is not valid JSON"
  for n in $(jq -r --arg bot "$bot" --arg full "$full" \
    '.[] | select(((.head.ref // "") | test("^fleet/osv-remediation-[0-9]{8}$"))
       and (.user.login != $bot or .head.repo.full_name != $full)) | .number' <<<"$all"); do
    note "#$n is on a sweeper-shaped branch but was not opened by $bot from $full; leaving it alone"
  done
}

# closed_own_prs: `heads` becomes the sweeper's PRs closed unmerged in the
# last 7 days. Pages run newest-updated first and stop once a full page ends
# before the cut, since a PR closed after the cut was updated after it too.
closed_own_prs() {
  local pg=1 page all='[]' n last cut=$((now - SOAK))
  while :; do
    page=$(get "repos/$full/pulls?state=closed&sort=updated&direction=desc&per_page=100&page=$pg") ||
      fail "could not list closed PRs: $(api_err)"
    n=$(jq -e 'if type == "array" then length else error("not an array") end' <<<"$page") ||
      fail "closed PRs are not valid JSON"
    all=$(jq -c --argjson a "$all" '$a + .' <<<"$page") || fail "closed PRs are not valid JSON"
    [ "$n" -eq 100 ] || break
    last=$(jq -r '.[-1].updated_at | fromdate' <<<"$page") || fail "closed PR #? has no updated_at"
    [ "$last" -ge "$cut" ] || break
    pg=$((pg + 1))
  done
  all=$(jq -c --argjson cut "$cut" \
    '[.[] | select(.merged_at == null and .closed_at != null and (.closed_at | fromdate) >= $cut)]' <<<"$all") ||
    fail "closed PRs are not valid JSON"
  own_prs <<<"$all"
}

# arm N SHA: arm auto-merge on the sweeper's PR #N, pinned to SHA, the head
# whose lockfile content this run verified, and only when every file the PR
# carries is a scanned lockfile. The fresh head read only detects drift: if it
# is not SHA, nothing is armed. A push after that read leaves SHA stale, so
# GitHub refuses the arm.
arm() {
  local n=$1 verified=$2 sha files p q extra='' known
  [[ $verified =~ ^[0-9a-f]{40}$ ]] || fail "PR #$n has no verified head commit"
  sha=$(get "repos/$full/pulls/$n" --jq .head.sha) || fail "could not read PR #$n: $(api_err)"
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || fail "PR #$n has no head commit"
  [ "$sha" = "$verified" ] || fail "pr #$n head moved since verification"
  files=$(get "repos/$full/pulls/$n/files?per_page=100" --paginate --jq '.[].filename') ||
    fail "could not list the files of #$n: $(api_err)"
  [ -n "$files" ] || fail "pr #$n carries no files"
  while IFS= read -r p; do
    known=
    for q in "${locks[@]}"; do [ "$p" = "$q" ] && known=1; done
    [ -n "$known" ] || extra+=" $p"
  done <<<"$files"
  [ -z "$extra" ] || fail "pr #$n carries${extra}"
  attempt "arm auto-merge on #$n at $verified" gh pr merge "$n" -R "$full" --squash --auto --delete-branch --match-head-commit "$verified" ||
    fail "arm failed for pr #$n: $(cat "$work/write.err")"
}

# issue_write DESC METHOD ENDPOINT [JSON]: an issue write. Issues describe the
# default branch, so a ref run only prints what it would do.
issue_write() {
  if [ "$base" != "$default_branch" ]; then
    printf 'would: %s (ref run)\n' "$(scrub "$1")" >&2
    return 0
  fi
  ghw "$@"
}

# close_prs HEADS MESSAGE: comment, close, and delete the branch of each PR.
close_prs() {
  local i len num ref
  len=$(jq length <<<"$1")
  for ((i = 0; i < len; i++)); do
    num=$(jq -r ".[$i].number" <<<"$1")
    ref=$(jq -r ".[$i].ref" <<<"$1")
    comment "$num" "$2"
    ghw "close PR #$num" PATCH "repos/$full/pulls/$num" '{"state":"closed"}'
    ghw "delete branch $ref" DELETE "repos/$full/git/refs/heads/$ref"
  done
}

# scan OUT: scan every lockfile into one osv-scanner JSON document at OUT, with
# each result's source.path the repo-relative lockfile path.
scan() {
  local p rc vulns cfg=()
  if [ -f "$clone/osv-scanner.toml" ]; then cfg=(--config=osv-scanner.toml); fi
  : >"$work/scan.parts"
  for p in "${locks[@]}"; do
    rc=0
    (cd "$clone" && untrusted osv-scanner scan --format=json --all-packages --lockfile="$p" "${cfg[@]}") \
      >"$work/scan.json" 2>"$work/scan.err" </dev/null || rc=$?
    case $rc in
      0 | 1) ;;
      *) fail "scan of $p failed (osv-scanner exit $rc): $(tail -c 300 "$work/scan.err")" ;;
    esac
    vulns=$(jq -e '.results | if type == "array" then [.[].packages[]? | select((.vulnerabilities // []) | length > 0)] | length else error end' \
      "$work/scan.json" 2>/dev/null) || fail "scan of $p wrote no valid JSON"
    # --all-packages lists every package, so zero means nothing was examined.
    [ "$(jq '[.results[].packages[]?] | length' "$work/scan.json")" -gt 0 ] || fail "$p scanned 0 packages"
    if { [ "$rc" = 1 ] && [ "$vulns" = 0 ]; } || { [ "$rc" = 0 ] && [ "$vulns" != 0 ]; }; then
      fail "scan of $p: osv-scanner exit $rc disagrees with its JSON ($vulns vulnerable packages)"
    fi
    jq -c --arg p "$p" '.results | map(.source.path = $p)' "$work/scan.json" >>"$work/scan.parts" ||
      fail "scan of $p: could not read its results"
  done
  jq -s -c '{results: add}' "$work/scan.parts" >"$1" || fail "could not merge the scan results"
}

# classify SCAN OUT: osv-findings.jq over a merged scan.
classify() {
  jq -L "$LIB" -c -f "$LIB/osv-findings.jq" "$1" >"$2" 2>"$work/jq.err" ||
    fail "could not classify the scan: $(cat "$work/jq.err")"
}

# write_issue ROWS: open or update the labelled issue; `issue_ref` is "#N".
# ROWS is [{ids, package, version, lockfiles, reason}].
write_issue() {
  local n title body existing
  n=$(jq length <<<"$1")
  title="OSV remediation: $n finding(s) need a person"
  body=$(jq -r --arg base "$base" --arg at "$(iso "$now")" --arg marker "$ISSUE_MARKER" '
    "The fleet OSV sweeper cannot fix these findings on `\($base)` with a lockfile-only PR.\n\n"
    + "| Advisory | Package | Version | Lockfiles | Reason |\n|---|---|---|---|---|\n"
    + (map("| \(.ids | join(", ")) | \(.package) | \(.version) | \(.lockfiles | join(", ")) | \(.reason) |") | join("\n"))
    + "\n\nScanned \($at). Each run rewrites this issue; the first clean scan of `\($base)` closes it.\n\n"
    + $marker' <<<"$1") ||
    fail "could not build the issue body"
  existing=$(jq -r 'first(.[]) // empty' <<<"$open_issues")
  if [ "$base" = "$default_branch" ]; then ensure_label; fi
  if [ -n "$existing" ]; then
    issue_write "update issue #$existing" PATCH "repos/$full/issues/$existing" \
      "$(jq -nc --arg t "$title" --arg b "$body" '{title: $t, body: $b}')"
    issue_ref="#$existing"
    if [ "$base" != "$default_branch" ]; then issue_ref+=' (ref run)'; fi
  elif [ "$base" != "$default_branch" ]; then
    issue_write "open issue: $title"
    issue_ref='(ref run)'
  else
    ghw "open issue: $title" POST "repos/$full/issues" \
      "$(jq -nc --arg t "$title" --arg b "$body" --arg l "$LABEL" '{title: $t, body: $b, labels: [$l]}')"
    take_number "issue creation"
    issue_ref=$created
  fi
}

# soak_reason PACKAGE FIXED: `reason` for a fix the update did not reach. A
# registry failure is named in the reason and recorded in registry_failed.
soak_reason() {
  local times published epoch
  if ! times=$(cd "$clone" && untrusted npm view "$1" time --json "$REGISTRY_FLAG" 2>"$work/npm.err" </dev/null); then
    note "npm view $1 failed: $(cat "$work/npm.err")"
    reason='clear date unknown (registry error)'
    registry_failed+=" $1"
    return 0
  fi
  # npm before 12 prints the time map as an object; npm 12 wraps it in a
  # one-element array. Any other shape reads as no publish time.
  if ! published=$(jq -er --arg v "$2" '(if type == "array" and length == 1 then .[0] else . end) | objects | .[$v] | strings' <<<"$times" 2>/dev/null) ||
    ! epoch=$(jq -n --arg t "$published" '$t | sub("\\.[0-9]+Z$"; "Z") | fromdate' 2>/dev/null); then
    note "registry has no readable publish time for $1@$2"
    reason='clear date unknown (registry error)'
    registry_failed+=" $1"
    return 0
  fi
  if [ $((epoch + SOAK)) -gt "$now" ]; then
    reason="in 7-day soak until $(day $((epoch + SOAK)))"
  else
    reason='fix outside the declared range'
  fi
}

# disarm_dependabot OURS: turn auto-merge off on every open Dependabot PR into
# $base that touches a scanned lockfile, and say why (spec: two auto-merged
# lockfile rewrites from one base corrupted pathfinder's lockfile on 2026-09-21).
disarm_dependabot() {
  local list n files p touches armed
  list=$(get "repos/$full/pulls?state=open&per_page=100" --paginate \
    --jq '.[] | {number, login: .user.login, base: .base.ref, armed: (.auto_merge != null)}') ||
    fail "could not list open PRs: $(api_err)"
  list=$(printf '%s' "$list" | jq -s -c --arg b "$base" 'map(select(.login == "dependabot[bot]" and .base == $b))') ||
    fail "could not read the open PR list"
  for n in $(jq -r '.[].number' <<<"$list"); do
    files=$(get "repos/$full/pulls/$n/files?per_page=100" --paginate --jq '.[].filename') ||
      fail "could not list the files of #$n: $(api_err)"
    touches=
    for p in "${locks[@]}"; do
      case $'\n'"$files"$'\n' in *$'\n'"$p"$'\n'*) touches=1 ;; esac
    done
    # Only a PR that rewrites a scanned lockfile can collide with ours.
    [ -n "$touches" ] || continue
    armed=$(jq -r --argjson n "$n" '.[] | select(.number == $n) | .armed' <<<"$list")
    if [ "$armed" != true ]; then
      note "#$n touches a scanned lockfile; auto-merge is not armed"
      continue
    fi
    write "disarm auto-merge on #$n" gh pr merge "$n" -R "$full" --disable-auto
    comment "$n" "Auto-merge disabled: $1 from the fleet OSV sweeper rewrites the same lockfile, and two lockfile rewrites merged from one base corrupt it. The auto-merge lane re-arms this PR on Dependabot's next push."
  done
}

# pr_body: `body` becomes the remediation PR's body, from the scans before and after.
pr_body() {
  local pkg enc found text alerts='{}'
  for pkg in $(jq -r '[.fixable[].package] | unique | .[]' "$work/findings.json"); do
    enc=$(jq -rn --arg p "$pkg" '$p | @uri')
    if found=$(get "repos/$full/dependabot/alerts?package=$enc&state=open&per_page=100" --paginate --jq '.[] | "#\(.number)"'); then
      if [ -z "$found" ]; then text='no alert'; else text="open: ${found//$'\n'/, }"; fi
    else
      case $(api_err) in
        *'HTTP 403'*) text='not checked (no permission)' ;;
        *) fail "could not read Dependabot alerts for $pkg: $(api_err)" ;;
      esac
    fi
    alerts=$(jq -c --arg p "$pkg" --arg t "$text" '. + {($p): $t}' <<<"$alerts")
  done
  body=$(jq -r --slurpfile B "$work/before.json" --slurpfile A "$work/after.json" --argjson alerts "$alerts" \
    --arg kind "$kind" --arg before "$before_iso" --arg age "$ages" --argjson nlocks "${#locks[@]}" '
    def vers($scan; $pkg; $locks):
      [$scan.results[] | select(.source.path as $s | $locks | index($s)) | .packages[]?
       | select(.package.name == $pkg) | .package.version] | unique;
    [ .fixable[] as $f | $f.ids[] as $id
      | (vers($A[0]; $f.package; $f.lockfiles) - vers($B[0]; $f.package; $f.lockfiles)) as $new
      | "| \($id) | \($f.package) | \($f.version) → \(if $new == [] then "removed" else ($new | join(", ")) end) | \($f.lockfiles | join(", ")) | \($alerts[$f.package]) |" ] as $rows
    | "Updates only the packages these OSV advisories name, in the lockfile alone.\n\n"
      + "| Advisory | Package | Before → after | Lockfiles | Dependabot alert |\n|---|---|---|---|---|\n"
      + ($rows | join("\n"))
      + "\n\nScanner before: \(.count) finding(s) across \($nlocks) lockfile(s).\nScanner after: none.\n\n"
      + (if $kind == "npm" then "Soak: no version published after \($before) was eligible."
         else "Soak: the repository'"'"'s own `minimumReleaseAge` of \($age) minutes applied." end)
      + "\n\nOpened by the fleet OSV remediation sweeper."' "$work/findings.json") || fail "could not build the PR body"
}

remediate() {
  local target='' ref='' default_branch node_major pm lockjson p
  while [ $# -gt 0 ]; do
    case $1 in
      --target) [ $# -ge 2 ] || usage; target=$2; shift 2 ;;
      --ref) [ $# -ge 2 ] || usage; ref=$2; shift 2 ;;
      --now) [ $# -ge 2 ] || usage; now=$2; shift 2 ;;
      --dry-run) dry=1; shift ;;
      *) usage ;;
    esac
  done
  [ -n "$target" ] || usage
  now=${now:-$(date +%s)}
  case $now in '' | *[!0-9]*) usage ;; esac

  repo=$(jq -er '.repo | strings | select(test("^[A-Za-z0-9._-]+$"))' <<<"$target" 2>/dev/null) ||
    die "--target has no usable repo"
  default_branch=$(jq -er '.default_branch | strings' <<<"$target" 2>/dev/null) || die "$repo: --target has no default_branch"
  node_major=$(jq -er '.node_major | strings' <<<"$target" 2>/dev/null) || die "$repo: --target has no node_major"
  pm=$(jq -er '.package_manager | strings' <<<"$target" 2>/dev/null) || die "$repo: --target has no package_manager"
  lockjson=$(jq -ec '.lockfiles | select(type == "array" and length > 0 and all(.[]; type == "string"))' <<<"$target" 2>/dev/null) ||
    die "$repo: --target has no lockfiles"
  mapfile -t locks < <(jq -r '.[]' <<<"$lockjson")
  [ "${#locks[@]}" = "$(jq length <<<"$lockjson")" ] || die "$repo: could not read the lockfile list"

  r_repo=$repo
  # The App's bot login (`<app-slug>[bot]`) is what makes a PR or issue ours.
  bot=${SWEEPER_BOT_LOGIN:-}
  r_locks=${#locks[@]}
  work=$(mktemp -d "${TMPDIR:-/tmp}/osv-remediate.XXXXXX")
  trap on_exit EXIT
  full=$OWNER/$repo
  base=${ref:-$default_branch}
  clone=$work/repo
  for p in "${locks[@]}"; do
    case $p in '' | /* | *..*) fail "unsafe lockfile path $p" ;; esac
  done

  [ -n "$bot" ] || fail "SWEEPER_BOT_LOGIN is not set"
  case $bot in *'[bot]') ;; *) fail "SWEEPER_BOT_LOGIN is not a bot login: $bot" ;; esac

  # 1. Toolchain: the versions the repository declares.
  local nv got want lockname
  nv=$(untrusted node --version 2>&1) || fail "node --version failed: $nv"
  got=${nv#v}
  [ "${got%%.*}" = "$node_major" ] || fail "toolchain: node $nv, repo declares $node_major"
  case $pm in
    npm)
      got=$(untrusted npm --version 2>&1) || fail "npm --version failed: $got"
      kind=npm lockname=package-lock.json ;;
    pnpm@*)
      want=${pm#pnpm@}
      want=${want%%+*}
      got=$(untrusted pnpm --version 2>&1) || fail "pnpm --version failed: $got"
      [ "$got" = "$want" ] || fail "toolchain: pnpm $got, repo declares $want"
      kind=pnpm lockname=pnpm-lock.yaml ;;
    *) fail "unsupported package manager $pm" ;;
  esac
  for p in "${locks[@]}"; do
    [ "${p##*/}" = "$lockname" ] || fail "unsupported lockfile $p for $pm"
  done

  # 2. Clone shallowly. The token travels only as a header on clone, ls-remote
  #    and push; the origin URL and .git/config never hold it.
  [ -n "${GH_TOKEN:-}" ] || fail "GH_TOKEN is not set"
  auth=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\n') || fail "could not encode the token"
  [ -n "$auth" ] || fail "could not encode the token"
  # LFS content is never fetched: no smudge filter runs and no LFS host is asked.
  GIT_LFS_SKIP_SMUDGE=1 authgit -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false \
    clone --quiet --depth 1 --branch "$base" "https://github.com/$full.git" "$clone" \
    2>"$work/git.err" </dev/null || fail "clone of $base failed: $(cat "$work/git.err")"
  local gitcfg
  gitcfg=$(cat "$clone/.git/config") || fail "could not read the clone's git config"
  case $gitcfg in *"$GH_TOKEN"* | *"$auth"*) fail "the clone's git config holds the token" ;; esac
  # Every lockfile must be a regular file reached without a symlink, or the
  # scan reads and the update writes outside the clone.
  local root real
  root=$(realpath "$clone") || fail "could not resolve the clone"
  for p in "${locks[@]}"; do
    if ! { [ -f "$clone/$p" ] && [ ! -L "$clone/$p" ]; }; then fail "$p is not a regular file"; fi
    real=$(realpath "$clone/$p") || fail "could not resolve $p"
    [ "$real" = "$root/$p" ] || fail "$p resolves through a symlink"
  done
  # pnpm resolves under the repository's own minimumReleaseAge, and the PR
  # merges unattended, so the setting that governs each lockfile must hold the
  # 7-day soak. pnpm 10 takes no command-line override of it, so it is read
  # and refused rather than overridden. Checked before the scan, so a repo
  # without it errors every day, clean or not.
  local -A exempt_of=()
  local settings ages=''
  if [ "$kind" = pnpm ]; then
    for p in "${locks[@]}"; do
      settings=$(untrusted ruby "$RELEASE_AGE_HELPER" settings "$clone" "$(dirname "$p")" 2>"$work/age.err") ||
        fail "could not read pnpm minimumReleaseAge: $(cat "$work/age.err")"
      release_age=$(jq -er '.age | strings' <<<"$settings") || fail "could not read pnpm minimumReleaseAge for $p"
      if [ "$(jq -r '.age_ok' <<<"$settings")" != true ] || ! [[ $release_age =~ ^[0-9]{1,9}$ ]] ||
        [ "$release_age" -lt $((SOAK / 60)) ]; then
        fail "pnpm minimumReleaseAge $release_age is below the 7-day soak"
      fi
      exempt_of[$p]=$(jq -ec '.exclude | arrays' <<<"$settings") || fail "could not read the soak exemptions for $p"
      case ", $ages, " in *", $release_age, "*) ;; *) ages+=${ages:+, }$release_age ;; esac
    done
  fi

  # 3. Scan.
  scan "$work/before.json"
  classify "$work/before.json" "$work/findings.json"
  r_pkgs=$(jq '[.results[].packages[]?] | length' "$work/before.json")
  r_findings=$(jq .count "$work/findings.json")

  local items n
  items=$(get "repos/$full/issues?labels=$LABEL&state=open&per_page=100" --paginate --jq '.[]') ||
    fail "could not list open $LABEL items: $(api_err)"
  items=$(printf '%s' "$items" | jq -s -c .) || fail "open $LABEL items are not valid JSON"
  # An issue is the sweeper's only when this App's bot opened it and it carries
  # the marker write_issue adds; anything else with the label is someone
  # else's. Issues get their label at creation, so listing by label is safe.
  open_issues=$(jq -c --arg m "$ISSUE_MARKER" --arg bot "$bot" \
    '[.[] | select(.pull_request == null and .user.login == $bot and ((.body // "") | contains($m))) | .number]' <<<"$items") ||
    fail "open $LABEL items are not valid JSON"
  for n in $(jq -r --argjson own "$open_issues" '.[] | select(.pull_request == null) | .number | select(. as $x | $own | index($x) | not)' <<<"$items"); do
    note "#$n carries the $LABEL label but is not a sweeper issue; leaving it alone"
  done
  # PRs are found by author and branch, never by label.
  items=$(get "repos/$full/pulls?state=open&per_page=100" --paginate --jq '.[]') ||
    fail "could not list open PRs: $(api_err)"
  items=$(printf '%s' "$items" | jq -s -c .) || fail "open PRs are not valid JSON"
  own_prs <<<"$items"
  open_prs=$heads

  # 4. Clean: nothing to fix, so nothing of ours stays open.
  if [ "$r_findings" = 0 ]; then
    close_prs "$open_prs" "$base is already clean: the fleet OSV sweeper found no findings in its lockfiles."
    for n in $(jq -r '.[]' <<<"$open_issues"); do
      issue_write "comment on #$n" POST "repos/$full/issues/$n/comments" \
        "$(jq -nc --arg b "$base is already clean: the fleet OSV sweeper found no findings in its lockfiles." '{body: $b}')"
      issue_write "close issue #$n" PATCH "repos/$full/issues/$n" '{"state":"closed","state_reason":"completed"}'
    done
    finish clean
  fi

  # 5. A finding with no fix needs a person: issue, no PR.
  if [ "$(jq '.unfixable | length' "$work/findings.json")" -gt 0 ]; then
    write_issue "$(jq -c '[.unfixable[] | . + {reason: "no fixed version"}]
      + [.fixable[] | . + {reason: "fixed in \(.fixed); held while a finding has no fix"}]' "$work/findings.json")"
    finish "issue $issue_ref"
  fi

  # 6. Update only the named packages, under the 7-day soak.
  local pkgs_s dir
  local -a pkgs
  before_iso=$(iso $((now - SOAK)))
  for p in "${locks[@]}"; do
    pkgs_s=$(jq -r --arg p "$p" '[.fixable[] | select(.lockfiles | index($p)) | .package] | unique | .[]' "$work/findings.json")
    # A lockfile with no finding has nothing to update.
    [ -n "$pkgs_s" ] || continue
    mapfile -t pkgs <<<"$pkgs_s"
    dir=$(dirname "$p")
    if [ "$kind" = npm ]; then
      (cd "$clone/$dir" && untrusted npm update "${pkgs[@]}" --package-lock-only --ignore-scripts --before="$before_iso" "$REGISTRY_FLAG") \
        >"$work/update.out" 2>"$work/update.err" </dev/null || fail "npm update in $dir failed: $(tail -c 300 "$work/update.err")"
    else
      (cd "$clone/$dir" && untrusted pnpm update -r "${pkgs[@]}" --lockfile-only --no-save --ignore-scripts --ignore-pnpmfile "$REGISTRY_FLAG") \
        >"$work/update.out" 2>"$work/update.err" </dev/null || fail "pnpm update in $dir failed: $(tail -c 300 "$work/update.err")"
    fi
  done

  # Only the scanned lockfiles may change, and only in the named packages.
  local status line path stray='' is_lock hits
  local -a changed=()
  status=$(git -C "$clone" status --porcelain=v1 --untracked-files=all) || fail "git status failed"
  while IFS= read -r line; do
    [ -n "$line" ] || continue # an empty status is one empty line
    path=${line:3}
    is_lock=
    for p in "${locks[@]}"; do [ "$p" = "$path" ] && is_lock=1; done
    if [ -n "$is_lock" ]; then changed+=("$path"); else stray+=" $path"; fi
  done <<<"$status"
  [ -z "$stray" ] || fail "touched${stray}"
  for p in "${changed[@]}"; do
    git -C "$clone" show "HEAD:$p" >"$work/lock.before" 2>"$work/git.err" || fail "could not read $p at HEAD"
    ruby "$DIFF_HELPER" --kind "$kind" --before "$work/lock.before" --after "$clone/$p" \
      --allow "$(jq -r --arg p "$p" '[.fixable[] | select(.lockfiles | index($p)) | .package] | unique | join(",")' "$work/findings.json")" \
      2>"$work/diff.err" || fail "lockfile diff of $p: $(cat "$work/diff.err")"
    # A version the repo exempts from the soak resolves at any age. That stays
    # a human decision, so a change to one never rides an unattended merge.
    if [ "$kind" = pnpm ] && [ "${exempt_of[$p]}" != '[]' ]; then
      hits=$(untrusted ruby "$RELEASE_AGE_HELPER" exempt "$work/lock.before" "$clone/$p" "${exempt_of[$p]}" 2>"$work/age.err") ||
        fail "could not check soak exemptions in $p: $(cat "$work/age.err")"
      [ -z "$hits" ] || fail "${hits//$'\n'/, } is exempt from the 7-day soak; merge needs a person"
    fi
  done

  # 7. Re-scan. Anything left goes to the issue with its reason.
  scan "$work/after.json"
  classify "$work/after.json" "$work/after-findings.json"
  if [ "$(jq .count "$work/after-findings.json")" -gt 0 ]; then
    local i len entry rows='[]'
    registry_failed=
    len=$(jq '.fixable | length' "$work/after-findings.json")
    for ((i = 0; i < len; i++)); do
      entry=$(jq -c ".fixable[$i]" "$work/after-findings.json")
      soak_reason "$(jq -r .package <<<"$entry")" "$(jq -r .fixed <<<"$entry")"
      rows=$(jq -c --argjson e "$entry" --arg r "$reason" '. + [$e + {reason: $r}]' <<<"$rows")
    done
    rows=$(jq -c --slurpfile f "$work/after-findings.json" '. + [$f[0].unfixable[] | . + {reason: "no fixed version"}]' <<<"$rows")
    write_issue "$rows"
    [ -z "$registry_failed" ] || fail "registry error for ${registry_failed# }; issue $issue_ref"
    finish "issue $issue_ref"
  fi
  [ "${#changed[@]}" -gt 0 ] || fail "re-scan is clean but no lockfile changed"

  # 8. Same content as an open PR, or one closed unmerged in the last 7 days:
  #    leave it. A merged or closed PR is never reopened.
  local -A blob=()
  for p in "${locks[@]}"; do
    blob[$p]=$(git -C "$clone" hash-object -- "$p") || fail "could not hash $p"
  done
  same_content() {
    local q got
    for q in "${locks[@]}"; do
      if ! got=$(get "repos/$full/contents/$q?ref=$1" --jq .sha); then
        case $(api_err) in
          *'HTTP 404'*) return 1 ;;
          *) fail "could not read $q at $1: $(api_err)" ;;
        esac
      fi
      [ "$got" = "${blob[$q]}" ] || return 1
    done
    return 0
  }
  len=$(jq length <<<"$open_prs")
  for ((i = 0; i < len; i++)); do
    if same_content "$(jq -r ".[$i].sha" <<<"$open_prs")"; then
      n=$(jq -r ".[$i].number" <<<"$open_prs")
      # An earlier run whose arm or label failed left this PR unarmed, and
      # any PR it was to supersede still open; finish that work now, or the
      # run would report green over a PR that can never merge.
      if [ "$base" = "$default_branch" ] && [ "$(jq -r ".[$i].armed" <<<"$open_prs")" != true ]; then
        arm "$n" "$(jq -r ".[$i].sha" <<<"$open_prs")"
      fi
      close_prs "$(jq -c --argjson n "$n" 'map(select(.number != $n))' <<<"$open_prs")" "superseded by #$n"
      disarm_dependabot "#$n"
      finish "unchanged pr #$n"
    fi
  done
  closed_own_prs
  len=$(jq length <<<"$heads")
  for ((i = 0; i < len; i++)); do
    if same_content "$(jq -r ".[$i].sha" <<<"$heads")"; then
      finish "unchanged pr #$(jq -r ".[$i].number" <<<"$heads") (closed)"
    fi
  done

  # New content. Everything that can fail without writing (body, label, branch
  # check) runs before the push; after it, a failed PR creation deletes the
  # pushed branch so nothing is left that no run can reach.
  local branch existing title pr body pushed
  branch="fleet/osv-remediation-$(jq -nr --argjson t "$now" '$t | strftime("%Y%m%d")')"
  existing=$(authgit -C "$clone" ls-remote --heads origin "refs/heads/$branch" 2>"$work/git.err") ||
    fail "could not list remote branches: $(cat "$work/git.err")"
  [ -z "$existing" ] || fail "branch $branch already exists on the remote"
  title="fix(deps): remediate $r_findings OSV finding(s)"
  pr_body
  ensure_label
  git -C "$clone" checkout -q -b "$branch" 2>"$work/git.err" || fail "could not branch: $(cat "$work/git.err")"
  git -C "$clone" add -- "${changed[@]}" 2>"$work/git.err" || fail "could not stage: $(cat "$work/git.err")"
  git -C "$clone" commit -q -m "$title" 2>"$work/git.err" || fail "could not commit: $(cat "$work/git.err")"
  pushed=$(git -C "$clone" rev-parse HEAD 2>"$work/git.err") || fail "could not read the commit: $(cat "$work/git.err")"
  write "push $branch" authgit -C "$clone" push --quiet origin "HEAD:refs/heads/$branch"
  jq -nc --arg t "$title" --arg h "$branch" --arg b "$base" --arg body "$body" \
    '{title: $t, head: $h, base: $b, body: $body}' >"$work/pr.json" || fail "could not build the PR request"
  attempt "open PR $title" gh api -X POST "repos/$full/pulls" --input "$work/pr.json" ||
    abandon_branch "$branch" "open PR failed: $(cat "$work/write.err")"
  if [ "$dry" = 1 ]; then
    pr='(dry run)'
  else
    pr=$(jq -r '.number // empty' "$work/write.out" 2>/dev/null) || pr=
    case $pr in '' | *[!0-9]*) abandon_branch "$branch" "PR creation returned no number" ;; esac
    pr="#$pr"
  fi
  if [ "$base" != "$default_branch" ]; then
    printf 'would: arm auto-merge (base is not the default branch)\n' >&2
  elif [ "$dry" = 1 ]; then
    attempt "arm auto-merge on $pr" :
  else
    arm "${pr#\#}" "$pushed"
  fi
  close_prs "$open_prs" "superseded by $pr"
  disarm_dependabot "$pr"
  # The label is for people; the next run finds this PR by author and branch,
  # so a failed label-add strands nothing.
  jq -nc --arg l "$LABEL" '{labels: [$l]}' >"$work/label.json" || fail "could not build the label request"
  attempt "label PR $pr" gh api -X POST "repos/$full/issues/${pr#\#}/labels" --input "$work/label.json" ||
    fail "label failed for pr $pr: $(cat "$work/write.err")"
  finish "pr $pr"
}

[ $# -ge 1 ] || usage
cmd=$1
shift
case $cmd in
  discover) discover "$@" ;;
  remediate) remediate "$@" ;;
  *) usage ;;
esac
