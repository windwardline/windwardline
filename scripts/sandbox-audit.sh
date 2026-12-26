#!/bin/bash
# sandbox-audit.sh [PROJECTS_ROOT [OWNER_CLAUDE_DIR]]
# Every repository under ~/Projects runs its Claude Code sessions in a sandbox.
# The setting lives in an untracked local file, so nothing but this read notices
# it go. Repositories are found, never listed, so a new one cannot be missed.
#
# templates/claude-sandbox.json is the standard. A repository may add a command,
# a writable path or a host only with a row in sandbox-exemptions.tsv that gives
# the reason. Exit 0 clean, 1 on drift, 2 when the check could not run.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd) || exit 2
root=${1:-/Users/peacock/Projects}
owner=${2:-}
[ $# -gt 0 ] || owner=/Users/peacock/.claude
standard="$here/../templates/claude-sandbox.json"
register="$here/sandbox-exemptions.tsv"
jq -e '.sandbox.enabled == true' "$standard" >/dev/null || { echo "sandbox-audit: standard unreadable: $standard" >&2; exit 2; }
[ -r "$register" ] || { echo "sandbox-audit: register unreadable: $register" >&2; exit 2; }

# Claude Code honours network.strictAllowlist only in user or managed settings.
# Here an unlisted host asks first; a session nobody is watching is refused.
# A site rule that does not parse is reported whole, never skipped.
# shellcheck disable=SC2016
site='def site: select(startswith("WebFetch(domain:")) | (capture("^WebFetch\\(domain:(?<h>[^)[:space:]]+)\\)$").h // .);'
# shellcheck disable=SC2016
filter="$site"'
  (if length == 1 and (.[0] | type) == "object" then .[0] else error("not one object") end)
  | $standard[0].sandbox as $std
  | ($register | split("\n") | map(select(test("^[^#]")) | split("\t"))) as $rows
  | def declared($kind): [$rows[] | select(.[0] == $repo and .[1] == $kind and ((.[3] // "") | length) > 0) | .[2]];
  def extra($kind; $mine; $base): (($mine // []) - $base - declared($kind))[] | "undeclared \($kind): \(.)";
  (.permissions // {}) as $p | .sandbox as $s
  | if ($s | type) != "object" then "no sandbox settings" else
      (["enabled", "failIfUnavailable", "allowUnsandboxedCommands", "autoAllowBashIfSandboxed"][]
        | select($s[.] != $std[.]) | "\(.) is not \($std[.])"),
      (if $s.network.strictAllowlist == true then empty else "network.strictAllowlist is not true" end),
      (($p.allow // [])[] | select(test("^(Edit|Write)")) | "permission rule also widens it: \(.)"),
      (($p.additionalDirectories // [])[] | "additional directory also widens it: \(.)"),
      extra("command"; $s.excludedCommands; $std.excludedCommands),
      extra("write"; $s.filesystem.allowWrite; $std.filesystem.allowWrite),
      extra("host"; ($s.network.allowedDomains // []) + [($p.allow // [])[] | site]; $std.network.allowedDomains),
      extra("socket"; $s.network.allowUnixSockets; []),
      (($s | keys[]) as $k | select($std | has($k) | not) | "unexpected setting: \($k)"),
      (($s.filesystem // {} | keys[]) as $k | select($std.filesystem | has($k) | not) | "unexpected setting: filesystem.\($k)"),
      (($s.network // {} | keys[]) as $k | select($k != "allowUnixSockets" and ($std.network | has($k) | not)) | "unexpected setting: network.\($k)")
    end'

found=0 fail=0
# The owner's own files reach every repository. They hold no sandbox block, and a
# site approved there needs a row under the repository name "all".
if [ -n "$owner" ]; then
  for f in "$owner/settings.json" "$owner/settings.local.json"; do
    [ -e "$f" ] || continue
    jq -e -s --rawfile register "$register" "$site"'
      [$register | split("\n")[] | split("\t") | select(.[0] == "all" and .[1] == "host") | .[2]] as $hosts
      | length == 1 and (.[0] | (has("sandbox") | not)
        and ((.permissions.additionalDirectories // []) == [])
        and ([(.permissions.allow // [])[] | select(test("^(Edit|Write)"))] == [])
        and ([(.permissions.allow // [])[] | site] - $hosts == []))' "$f" >/dev/null 2>&1 \
      || { echo "$f widens every sandbox, or it could not be read"; fail=1; }
  done
fi
for git in "$root"/*/.git; do
  [ -e "$git" ] || continue
  found=$((found + 1))
  dir=${git%/.git} repo=$(basename "${git%/.git}")
  settings="$dir/.claude/settings.local.json"
  if [ ! -e "$settings" ]; then
    echo "$repo: no sandbox: copy templates/claude-sandbox.json to .claude/settings.local.json"; fail=1; continue
  fi
  # Claude Code merges the lists from every settings file, so one file holds them.
  if [ -e "$dir/.claude/settings.json" ] && ! jq -e 'has("sandbox") | not' "$dir/.claude/settings.json" >/dev/null 2>&1; then
    echo "$repo: sandbox settings also in .claude/settings.json, or it could not be read"; fail=1
  fi
  # -s, and one object required: jq says nothing about an empty file and exits 0.
  if ! rows=$(jq -rs --arg repo "$repo" --slurpfile standard "$standard" --rawfile register "$register" "$filter" "$settings" 2>/dev/null); then
    echo "$repo: sandbox settings could not be read"; fail=1; continue
  fi
  [ -z "$rows" ] || { printf '%s\n' "$rows" | sed "s|^|$repo: sandbox: |"; fail=1; }
done
[ "$found" -gt 0 ] || { echo "sandbox-audit: no repositories under $root" >&2; exit 2; }
[ "$fail" -ne 0 ] || echo "Sandbox standard held in $found repositories."
exit "$fail"
