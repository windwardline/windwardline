#!/usr/bin/env bash
# Fleet OSV remediation sweeper.
#
#   osv-remediate.sh discover [--repo NAME]
#       Print a JSON array, one object per fleet repo that has a lockfile:
#       {repo, default_branch, lockfiles, node_major, package_manager}.
#       Needs an App installation token in GH_TOKEN (gh api /installation/repositories).
#   osv-remediate.sh remediate --target JSON
#       Not implemented yet.
set -euo pipefail

here=$(cd "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")" && pwd)
LIB="$here/lib"
NODE_MAJOR_HELPER="$here/osv_node_major.rb"

die() { printf 'osv-remediate: %s\n' "$*" >&2; exit 1; }
usage() { printf 'usage: osv-remediate.sh discover [--repo NAME] | remediate --target JSON\n' >&2; exit 2; }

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

    while IFS= read -r path; do
      case ${path##*/} in
        package-lock.json | pnpm-lock.yaml) ;;
        *) die "$name: unsupported lockfile $path" ;;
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
    else
      pm=npm
    fi

    local ci major
    ci=$(api_raw "repos/$full/contents/.github/workflows/ci.yml?ref=$branch") ||
      die "$name: no declared Node major (ci.yml unreadable: $(cat "$api_err"))"
    major=$(printf '%s' "$ci" | ruby "$NODE_MAJOR_HELPER" 2>"$api_err") ||
      die "$name: no declared Node major ($(cat "$api_err"))"

    results=$(printf '%s' "$results" | jq -c \
      --arg repo "$name" --arg branch "$branch" --argjson lockfiles "$lockfiles" \
      --arg major "$major" --arg pm "$pm" \
      '. + [{repo: $repo, default_branch: $branch, lockfiles: $lockfiles, node_major: $major, package_manager: $pm}]')
  done < <(printf '%s' "$repos" | jq -c '.[]')

  [ "$(printf '%s' "$results" | jq length)" -gt 0 ] ||
    die "${only:+$only: }no repository with a lockfile found, refusing a vacuous pass"
  printf '%s\n' "$results"
}

[ $# -ge 1 ] || usage
cmd=$1
shift
case $cmd in
  discover) discover "$@" ;;
  remediate) printf 'osv-remediate: remediate is not implemented\n' >&2; exit 2 ;;
  *) usage ;;
esac
