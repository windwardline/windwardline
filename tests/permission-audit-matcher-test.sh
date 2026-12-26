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

# The bare form is the sandbox's; the Bash(...) form must still be reported.
eval "$(grep -E "^(LOCAL_BAD|SANDBOX_ENTRY)=" scripts/permission-audit.sh)"
got=$(printf '%s\n' '      "gh pr *",' '      "Bash(gh pr *)",' '      "Bash(gh api *)"' \
  | grep -nE "$LOCAL_BAD" | grep -vE "$SANDBOX_ENTRY" | cut -d: -f1 | paste -sd, -)
if [ "$got" = 2,3 ]; then echo "ok   gh permissions are reported, sandbox entries are not"; else echo "FAIL gh entries: got lines $got"; fail=1; fi
left=$(grep -nE "$LOCAL_BAD" templates/claude-sandbox.json | grep -vE "$SANDBOX_ENTRY")
if [ -z "$left" ]; then echo "ok   the sandbox standard raises no permission finding"; else echo "FAIL the sandbox standard is flagged: $left"; fail=1; fi
exit "$fail"
