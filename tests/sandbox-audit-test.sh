#!/bin/bash
# Every loosening of a repository's sandbox must be reported by name.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
TMP=$(mktemp -d "${TMPDIR:-/tmp}/sandbox-audit-test.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT
fail=0
check() { # name, expected exit, expected text, jq edit of the standard, repo name
  local dir="$TMP/projects/${5:-fixture}" out rc
  rm -rf "$TMP/projects"; mkdir -p "$dir/.git" "$dir/.claude"
  [ -z "$4" ] || jq "$4" templates/claude-sandbox.json >"$dir/.claude/settings.local.json"
  out=$(bash scripts/sandbox-audit.sh "$TMP/projects" 2>&1); rc=$?
  if [ "$rc" -eq "$2" ] && [[ "$out" == *"$3"* ]]; then echo "ok   $1"; else echo "FAIL $1: exit $rc: $out"; fail=1; fi
}
check "the standard itself"        0 "held in 1 repositories" .
check "other settings are kept"    0 "held in 1" '.permissions.allow = ["Bash(ls)"]'
check "no settings file"           1 "fixture: no sandbox" ""
check "no sandbox block"           1 "no sandbox settings" 'del(.sandbox)'
check "turned off"                 1 "enabled is not true" '.sandbox.enabled = false'
check "may be skipped"             1 "failIfUnavailable is not true" 'del(.sandbox.failIfUnavailable)'
check "commands may leave"         1 "allowUnsandboxedCommands is not false" '.sandbox.allowUnsandboxedCommands = true'
check "commands run unasked"       1 "autoAllowBashIfSandboxed is not false" 'del(.sandbox.autoAllowBashIfSandboxed)'
check "an undeclared command"      1 "undeclared command: npm *" '.sandbox.excludedCommands += ["npm *"]'
check "an undeclared path"         1 "undeclared write: ~" '.sandbox.filesystem.allowWrite += ["~"]'
check "an undeclared host"         1 "undeclared host: *" '.sandbox.network.allowedDomains += ["*"]'
check "an undeclared socket"       1 "undeclared socket: /x" '.sandbox.network.allowUnixSockets = ["/x"]'
check "an unknown loosening"       1 "network.allowAllUnixSockets" '.sandbox.network.allowAllUnixSockets = true'
check "a read rule reopened"       1 "filesystem.allowRead" '.sandbox.filesystem.allowRead = ["~"]'
check "gh cannot check a certificate" 1 "enableWeakerNetworkIsolation is not true" 'del(.sandbox.enableWeakerNetworkIsolation)'
check "hosts no longer strict"     1 "strictAllowlist is not true" '.sandbox.network.strictAllowlist = false'
check "an edit permission"         1 "also widens it: Edit(//etc/**)" '.permissions.allow = ["Edit(//etc/**)"]'
check "an extra directory"         1 "additional directory also widens it: /x" '.permissions.additionalDirectories = ["/x"]'
check "a site approval"            1 "undeclared host: x.test" '.permissions.allow = ["WebFetch(domain:x.test)"]'
check "a site rule it cannot parse" 1 "undeclared host: WebFetch(domain:x.test) " '.permissions.allow = ["WebFetch(domain:x.test) "]'
check "gh back outside"            1 "undeclared command: gh pr *" '.sandbox.excludedCommands += ["gh pr *"]'
check "a declared command"         0 "held in 1" '.sandbox.excludedCommands += ["bash scripts/end-orphaned-apt-test.sh"]' pathfinder
check "another repo's exemption"   1 "undeclared command: bash scripts/end-orphaned-apt-test.sh" '.sandbox.excludedCommands += ["bash scripts/end-orphaned-apt-test.sh"]' craft
check "tighter than the standard"  0 "held in 1" '.sandbox.network.allowedDomains = []'
refused() { # name, expected text; the fixture is whatever stands in $TMP/projects
  local out rc; out=$(bash scripts/sandbox-audit.sh "$TMP/projects" 2>&1); rc=$?
  if [ "$rc" -eq 1 ] && [[ "$out" == *"$2"* ]]; then echo "ok   $1"; else echo "FAIL $1: exit $rc: $out"; fail=1; fi
}
f="$TMP/projects/fixture/.claude"
: >"$f/settings.local.json";                                      refused "an empty file" "could not be read"
echo '{' >"$f/settings.local.json";                               refused "broken JSON" "could not be read"
cat templates/claude-sandbox.json templates/claude-sandbox.json >"$f/settings.local.json"; refused "two documents" "could not be read"
cp templates/claude-sandbox.json "$f/settings.local.json"
echo '{"sandbox":{"excludedCommands":["*"]}}' >"$f/settings.json"; refused "a second file that widens it" "fixture/.claude/settings.json widens"
echo '{' >"$f/settings.json";                                     refused "an unreadable second file" "fixture/.claude/settings.json widens"
echo '{"permissions":{"allow":["Edit(//etc/**)"]}}' >"$f/settings.json"; refused "a committed edit permission" "fixture/.claude/settings.json widens"
rm "$f/settings.json"; mkdir -p "$TMP/user"
user() { # name, expected exit, the owner's settings
  local out rc; printf '%s' "$3" >"$TMP/user/settings.json"
  out=$(bash scripts/sandbox-audit.sh "$TMP/projects" "$TMP/user" 2>&1); rc=$?
  if [ "$rc" -eq "$2" ]; then echo "ok   owner's file: $1"; else echo "FAIL owner's file: $1: exit $rc: $out"; fail=1; fi
}
user "plain"                 0 '{"permissions":{"allow":["Bash(ls)"]}}'
user "a registered site"     0 '{"permissions":{"allow":["WebFetch(domain:medium.com)"]}}'
user "an unregistered site"  1 '{"permissions":{"allow":["WebFetch(domain:x.test)"]}}'
user "an unparsed site rule" 1 '{"permissions":{"allow":["WebFetch(domain:medium.com) "]}}'
user "an edit permission"    1 '{"permissions":{"allow":["Write(//etc/**)"]}}'
user "an extra directory"    1 '{"permissions":{"additionalDirectories":["/x"]}}'
user "a sandbox block"       1 '{"sandbox":{}}'
user "an empty file"         1 ''
mkdir -p "$TMP/empty"
bash scripts/sandbox-audit.sh "$TMP/empty" >/dev/null 2>&1
if [ $? -eq 2 ]; then echo "ok   an empty root is not a pass"; else echo "FAIL an empty root is not a pass"; fail=1; fi
if awk -F'\t' '/^#/ || /^$/ {next} NF != 4 || $4 == "" {bad = 1} {n++} END {exit bad || !n}' scripts/sandbox-exemptions.tsv; then
  echo "ok   every exemption gives a reason"; else echo "FAIL every exemption gives a reason"; fail=1; fi
exit "$fail"
