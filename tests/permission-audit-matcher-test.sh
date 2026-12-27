#!/bin/bash
# The edited-marker check in permission-audit.sh must accept every form of
# matcher that covers Bash. It once errored on an entry with no matcher, which
# means every tool, and reported a registered hook as missing. The filter is
# read from the script, so what is tested is what runs.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

filter=$(sed -n "s/^jq -e '\(\[\.hooks\.PostToolUse.*edited-marker.*\)' \"\$G\".*/\1/p" scripts/permission-audit.sh)
[ "$(printf '%s\n' "$filter" | grep -c .)" -eq 1 ] || { echo "FAIL: the edited-marker filter was not found exactly once"; exit 1; }

fail=0
check() { # name, expected true|false, PostToolUse entries
  local got
  got=$(jq -n --argjson e "$3" '{hooks: {PostToolUse: $e}}' | jq "$filter" 2>&1)
  if [ "$got" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: expected $2, got $got"; fail=1; fi
}
hook='"hooks":[{"command":"/x/edited-marker.sh"}]'
check "Bash in a list"            true  "[{\"matcher\":\"Edit|Bash\",$hook}]"
check "no matcher is every tool"  true  "[{$hook}]"
check "empty matcher"             true  "[{\"matcher\":\"\",$hook}]"
check "star matcher"              true  "[{\"matcher\":\"*\",$hook}]"
check "an unrelated bare entry"   true  "[{\"hooks\":[]},{\"matcher\":\"Bash\",$hook}]"
check "a matcher without Bash"    false "[{\"matcher\":\"Edit|Write\",$hook}]"
check "a different hook"          false '[{"hooks":[{"command":"/x/other.sh"}]}]'
check "no entries"                false '[]'

# The connector guard counts only when a crash of it blocks the call.
filter=$(sed -n "s/^jq -e '\(\[\.hooks\.PreToolUse.*connector-write-guard.*\)' \"\$G\".*/\1/p" scripts/permission-audit.sh)
[ "$(printf '%s\n' "$filter" | grep -c .)" -eq 1 ] || { echo "FAIL: the connector-guard filter was not found exactly once"; exit 1; }
guard() { # name, expected, hook entry, matcher
  local got
  got=$(jq -n --argjson h "$3" --arg m "${4-mcp__.*}" '{hooks: {PreToolUse: [{matcher: $m, hooks: [$h]}]}}' | jq "$filter" 2>&1)
  if [ "$got" = "$2" ]; then echo "ok   $1"; else echo "FAIL $1: expected $2, got $got"; fail=1; fi
}
guard "connector guard, blocking"      true  '{"command":"/x/connector-write-guard.py","onFailure":"block"}'
guard "connector guard, failing open"  false '{"command":"/x/connector-write-guard.py"}'
blocking='{"command":"/x/connector-write-guard.py","onFailure":"block"}'
guard "connector guard, every tool"    true  "$blocking" ""
guard "connector guard, shell only"    false "$blocking" "Bash"
guard "connector guard, one connector" false "$blocking" "mcp__plugin_stripe_.*"
guard "connector guard, absent"        false '{"command":"/x/other.sh"}'

# The standard adds nothing the permission audit forbids.
eval "$(grep -E "^LOCAL_BAD=" scripts/permission-audit.sh)"
got=$(printf '%s\n' '"Bash(ls)",' '"Bash(gh pr *)",' '"Bash(gh api *)"' | grep -nE "$LOCAL_BAD" | cut -d: -f1 | paste -sd, -)
if [ "$got" = 2,3 ]; then echo "ok   gh wildcards are still reported"; else echo "FAIL gh wildcards: got lines $got"; fail=1; fi
# A shell handed a wildcard runs anything. Two sat on standing allow in the
# workspace file, one behind the DNS admin key, and this audit said "clean".
got=$(printf '%s\n' "\"Bash(bash -c ' *)\"," '"Bash(zsh -lc *)",' "\"Bash(wl-secret a=B -- /bin/sh -c ' *)\"," '"Bash(bash -c:*)",' \
  '"Bash(bash *)",' '"Bash(/bin/sh:*)",' '"Bash(bash -e -o pipefail -c *)",' '"Bash(tcsh -c *)",' '"Bash(bash -euo pipefail *)",' '"Bash(bash --rcfile x *)",' '"Bash(bash --rcfile x -c *)",' "\"Bash(bash -c 'wl-secret a=B -- npm *)\"," \
  "\"Bash(zsh -c 'stripe get /v1/account')\"," '"Bash(bash scripts/x.sh *)",' '"Bash(git show:*)",' '"Bash(ssh *)",' "\"Bash(sh -c 'ls *.md')\"" | grep -nE "$LOCAL_BAD" | cut -d: -f1 | paste -sd, -)
if [ "$got" = 1,2,3,4,5,6,7,8,9,10,11,12 ]; then echo "ok   shell wildcards are reported, fixed commands are not"; else echo "FAIL shell wildcards: got lines $got"; fail=1; fi
left=$(grep -nE "$LOCAL_BAD" templates/claude-sandbox.json)
if [ -n "$LOCAL_BAD" ] && [ -z "$left" ]; then echo "ok   the sandbox standard raises no permission finding"; else echo "FAIL the sandbox standard is flagged: $left"; fail=1; fi
exit "$fail"
