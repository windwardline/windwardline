#!/bin/bash
# Tests for templates/scratch-clone.sh, the fleet helper every repo carries
# byte-identical as scripts/scratch-clone.sh.
#
# The non-vacuity guard once piped `git status` into `grep -q` under pipefail.
# grep exits at its first match, git then dies of SIGPIPE, and pipefail reads
# that as failure: a repository with many ignored paths was refused as having
# none (reproduced 5 of 5 at 20,000 paths, 2026-12-03). That is exactly the
# repository the helper exists for, so the large case is the one that matters.

set -u
LC_ALL=C
export LC_ALL

ROOT=$(cd "$(dirname "$0")/.." && pwd)
HELPER=${SCRATCH_CLONE_UNDER_TEST:-$ROOT/templates/scratch-clone.sh}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/scratch-clone-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

passes=0
failures=0
ok() { printf 'ok - %s\n' "$1"; passes=$((passes + 1)); }
not_ok() { printf 'not ok - %s\n' "$1"; failures=$((failures + 1)); }

# make_repo DIR IGNORED_COUNT: a committed repo whose .gitignore matches
# IGNORED_COUNT files that exist on disk, plus one tracked source file.
make_repo() {
  local dir=$1 count=$2 i
  mkdir -p "$dir"
  git -C "$dir" init -q
  : >"$dir/.gitignore"
  for ((i = 1; i <= count; i++)); do
    printf 'ign%d\n' "$i" >>"$dir/.gitignore"
    : >"$dir/ign$i"
  done
  echo 'tracked' >"$dir/src.txt"
  git -C "$dir" add .gitignore src.txt
  git -C "$dir" -c user.email=t@t -c user.name=t commit -qm init
}

run_helper() {
  ( cd "$1" && bash "$HELPER" "$2" --no-git ) >"$TMP/out" 2>"$TMP/err"
}

# 1. A repository with many ignored paths is copied, and nothing ignored leaks.
make_repo "$TMP/large" 20000
[ "$(git -C "$TMP/large" status --ignored=matching --porcelain | wc -l | tr -d ' ')" -ge 20000 ] \
  || { echo 'large fixture not built' >&2; exit 2; }
if run_helper "$TMP/large" "$TMP/large-out"; then
  if [ -f "$TMP/large-out/src.txt" ] && [ ! -e "$TMP/large-out/ign1" ]; then
    ok 'a repository with 20,000 ignored paths is copied without them'
  else
    not_ok 'large repository copied, but the tracked file is missing or an ignored one leaked'
  fi
else
  not_ok "a repository with 20,000 ignored paths was refused: $(head -c 200 "$TMP/err")"
fi

# 2. A repository that ignores nothing is still refused (the guard is live).
make_repo "$TMP/none" 0
if run_helper "$TMP/none" "$TMP/none-out"; then
  not_ok 'a repository that ignores nothing was copied; the non-vacuity guard is dead'
elif grep -q 'no ignored paths' "$TMP/err"; then
  ok 'a repository that ignores nothing is refused by name'
else
  not_ok "a repository that ignores nothing failed for another reason: $(head -c 200 "$TMP/err")"
fi

# 3. A failing git status is reported as itself, never as "no ignored paths".
make_repo "$TMP/broken" 1
mkdir -p "$TMP/fakebin"
cat >"$TMP/fakebin/git" <<FAKE
#!/bin/bash
for a in "\$@"; do [ "\$a" = status ] && { echo 'fatal: simulated' >&2; exit 128; }; done
exec $(command -v git) "\$@"
FAKE
chmod +x "$TMP/fakebin/git"
if ( cd "$TMP/broken" && PATH="$TMP/fakebin:$PATH" bash "$HELPER" "$TMP/broken-out" --no-git ) >"$TMP/out" 2>"$TMP/err"; then
  not_ok 'a failing git status was treated as success'
elif grep -q 'no ignored paths' "$TMP/err"; then
  not_ok 'a failing git status was misreported as "no ignored paths"'
else
  ok 'a failing git status is reported as a git failure'
fi

# The windwardline copy must equal the template it is canonical for.
if cmp -s "$ROOT/templates/scratch-clone.sh" "$ROOT/scripts/scratch-clone.sh"; then
  ok 'scripts/scratch-clone.sh is byte-identical to the template'
else
  not_ok 'scripts/scratch-clone.sh differs from templates/scratch-clone.sh'
fi

echo "scratch-clone: $passes passed, $failures failed"
[ "$failures" -eq 0 ] && [ "$passes" -eq 4 ]
