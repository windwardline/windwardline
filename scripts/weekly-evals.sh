#!/bin/bash
# Run one round of every app's live-model evals, from origin's default branch.
#
#   bash scripts/weekly-evals.sh [--list] [--projects DIR] [--repos "a b"] [--gap SECONDS]
#
# Step 5 of CADENCE.md. The evals need the Groq key, which stays in this Mac's
# Keychain, so they run here and not in GitHub Actions. The command is the
# `release:` line ending in ` eval` that each repo's AGENTS.md declares.
#
# The population is derived: a repo whose package.json carries a model SDK must
# declare evals, so a new AI feature without them fails here. One round spends
# about nine of the account's 100 daily requests, which production shares. Never
# loop this.
#
# Groq also meters tokens by the minute, across every app, so suites run a
# minute apart. On 2026-12-28 the second suite started inside the first one's
# minute and its last case ran out.
#
# Exit 0: every eval passed. 1: an eval failed, or a repo that calls a model
# declares none. 2: something could not be run or measured, which is not a pass.
set -uo pipefail

PROJECTS="$HOME/Projects" REPOS="" LIST=0 GAP=65
while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST=1; shift ;;
    --projects) PROJECTS=${2:?directory required}; shift 2 ;;
    --gap)
      GAP=${2:?seconds required}; shift 2
      [[ $GAP =~ ^[0-9]+$ ]] || { echo "--gap wants seconds, not '$GAP'" >&2; exit 2; } ;;
    --repos) REPOS=${2:?names required}; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
if [ -z "$REPOS" ]; then
  REPOS=$(gh repo list windwardline --no-archived --limit 200 --json name --jq '.[].name') \
    || { echo "INCOMPLETE: could not list repositories" >&2; exit 2; }
fi

SDK='^(openai|groq-sdk|ai|@ai-sdk/.+|@anthropic-ai/sdk)$'
TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT
failed=0 incomplete=0 seen=0 ran=0 started=0
bad() { failed=1; echo "FAIL        $1: $2"; }
unknown() { incomplete=1; echo "INCOMPLETE  $1: $2"; }

# 0: a package.json at $2 depends on a model SDK. 1: none does. 2: unreadable.
calls_model() {
  local files file found=1
  files=$(git -C "$1" ls-tree -r --name-only "$2") || return 2
  while IFS= read -r file; do
    git -C "$1" show "$2:$file" | jq -e --arg re "$SDK" \
      '(.dependencies // {}) + (.devDependencies // {}) | any(keys[]; test($re))' >/dev/null 2>&1
    case $? in 0) found=0 ;; 1) ;; *) return 2 ;; esac
  done < <(grep -E '(^|/)package\.json$' <<<"$files")
  return "$found"
}

for repo in $REPOS; do
  seen=$((seen + 1))
  dir="$PROJECTS/$repo"
  git -C "$dir" fetch -q origin 2>/dev/null \
    || { unknown "$repo" "no checkout at $dir, or origin did not answer"; continue; }
  ref=$(git -C "$dir" symbolic-ref -q --short refs/remotes/origin/HEAD) || ref=origin/main
  git -C "$dir" rev-parse -q --verify "$ref^{commit}" >/dev/null \
    || { unknown "$repo" "$ref does not resolve"; continue; }

  calls_model "$dir" "$ref"; calls=$?
  [ "$calls" -le 1 ] || { unknown "$repo" "could not read its package files"; continue; }
  evals=$(git -C "$dir" show "$ref:AGENTS.md" 2>/dev/null \
    | awk '/^```fleet-gates$/{o=1;next} o&&/^```$/{o=0} o&&/^release: .* eval$/{sub(/^release: /,"");print}')
  if [ -z "$evals" ]; then
    [ "$calls" -eq 1 ] || bad "$repo" "calls a model and declares no eval in its fleet-gates block"
    continue
  fi
  if [ "$LIST" -eq 1 ]; then echo "EVAL        $repo: $evals"; ran=$((ran + 1)); continue; fi

  copy="$TMP/$repo"
  mkdir "$copy" && git -C "$dir" archive "$ref" | tar -x -C "$copy" \
    || { unknown "$repo" "could not export $ref"; continue; }
  if [ -f "$copy/pnpm-lock.yaml" ]; then install="pnpm install --frozen-lockfile --ignore-scripts"
  else install="npm ci --ignore-scripts --no-audit --no-fund"; fi
  (cd "$copy" && $install) >"$TMP/$repo.install" 2>&1 </dev/null \
    || { unknown "$repo" "dependencies did not install"; tail -5 "$TMP/$repo.install"; continue; }
  while IFS= read -r cmd; do
    [ "$started" -eq 0 ] || [ "$GAP" -eq 0 ] || sleep "$GAP"
    started=1
    if (cd "$copy" && bash -c "$cmd") >"$TMP/$repo.log" 2>&1 </dev/null; then
      ran=$((ran + 1)); echo "PASS        $repo: $cmd"
    elif grep -qF '429 Rate limit reached' "$TMP/$repo.log" && ! grep -qF AssertionError "$TMP/$repo.log"; then
      # Groq's own wording. A spent allowance says nothing about the answers,
      # unless an answer was graded wrong before it ran out. Both suites grade
      # with vitest's expect, whose failures print AssertionError.
      if grep -qF 'per minute' "$TMP/$repo.log"; then
        unknown "$repo" "Groq's per-minute limit cut it short, not the day's; still run it tomorrow, not again today"
      else
        unknown "$repo" "the shared Groq allowance is spent; run it tomorrow, not again today"
      fi
      tail -40 "$TMP/$repo.log"
    else
      ran=$((ran + 1)); bad "$repo" "$cmd"; tail -40 "$TMP/$repo.log"
    fi
  done <<<"$evals"
done

echo "Examined $seen repositories; $ran eval suite(s)."
[ "$ran" -gt 0 ] || { echo "INCOMPLETE: no eval suite ran"; incomplete=1; }
[ "$failed" -eq 0 ] || exit 1
[ "$incomplete" -eq 0 ] || exit 2
