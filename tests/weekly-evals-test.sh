#!/bin/bash
# weekly-evals.sh against invented repositories: it must run what origin
# declares, and never pass when it examined nothing or could not run.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
SCRIPT=$PWD/scripts/weekly-evals.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$T/bin" "$T/p"
printf '#!/bin/sh\nexit "${FAKE_NPM:-0}"\n' >"$T/bin/npm"
chmod +x "$T/bin/npm"
export PATH="$T/bin:$PATH"

repo() { # name, package.json body, fleet-gates line
  local o="$T/o/$1"
  mkdir -p "$o"
  git init -q -b main "$o"
  printf '%s\n' "$2" >"$o/package.json"
  printf '# x\n\n```fleet-gates\ngate: true\n%s\n```\n' "$3" >"$o/AGENTS.md"
  git -C "$o" add .
  git -C "$o" -c user.name=t -c user.email=t@example.com commit -qm x
  git clone -q "$o" "$T/p/$1"
}
SDK='{"dependencies":{"openai":"1"}}'
repo plain '{"dependencies":{"zod":"1"}}' 'release: true'
repo script '{"scripts":{"ai":"x"},"dependencies":{"zod":"1"}}' 'release: true'
repo broken '{"dependencies":' 'release: true'
repo good "$SDK" 'release: true eval'
repo wrong "$SDK" 'release: echo assertion-detail; false eval'
repo limited "$SDK" 'release: echo "Error: 429 Rate limit reached for model x on requests per day (RPD): Limit 100, Used 100"; false eval'
repo minute "$SDK" 'release: echo "Error: 429 Rate limit reached for model x on tokens per minute (TPM): Limit 8000, Used 5964"; false eval'
repo mixed "$SDK" 'release: echo "AssertionError: expected 1 to be 2"; echo "Error: 429 Rate limit reached for model x"; false eval'
repo again "$SDK" 'release: true eval'
repo none "$SDK" 'release: npm run e2e'

fail=0
check() { # name, expected exit, expected text, args...
  local name=$1 want=$2 text=$3 out got
  shift 3
  out=$(bash "$SCRIPT" --projects "$T/p" --gap 0 "$@" 2>&1)
  got=$?
  if [ "$got" = "$want" ] && grep -qF -- "$text" <<<"$out"; then
    echo "ok   $name"
  else
    echo "FAIL $name: exit $got, wanted $want and '$text'"
    echo "$out"
    fail=1
  fi
}
check "a passing suite passes" 0 "PASS        good" --repos "plain good"
check "a failing suite fails with its detail" 1 "assertion-detail" --repos "good wrong"
check "a model with no evals fails" 1 "declares no eval" --repos "good none"
check "a spent allowance is not a pass" 2 "allowance is spent" --repos "good limited"
check "a minute's limit is not called a day's" 2 "per-minute limit" --repos "good minute"
check "a limit does not hide a real failure" 1 "AssertionError" --repos "mixed"
check "a missing checkout is not a pass" 2 "no checkout" --repos "good absent"
check "nothing to run is not a pass" 2 "no eval suite ran" --repos "plain"
check "a script named ai is not a model" 0 "Examined 2" --repos "script good"
check "an unreadable package file is not a pass" 2 "could not read" --repos "broken good"
check "listing runs nothing" 0 "EVAL        wrong" --list --repos "wrong"
FAKE_NPM=1 check "a failed install is not a pass" 2 "did not install" --repos "good"
# The checkout may sit on another branch; origin's declaration is what counts.
git -C "$T/p/good" checkout -q -b other && : >"$T/p/good/AGENTS.md"
check "origin is read, not the checkout" 0 "PASS        good" --repos "good"
# One allowance a minute is shared, so suites are spaced; the first is not.
mkdir -p "$T/slept"
printf '#!/bin/sh\necho "$1" >>"%s/slept/log"\n' "$T" >"$T/bin/sleep"
chmod +x "$T/bin/sleep"
check "suites are spaced" 0 "2 eval suite(s)" --gap 7 --repos "plain good script again"
if [ "$(cat "$T/slept/log" 2>/dev/null)" = 7 ]; then echo "ok   one gap between two suites"
else echo "FAIL one gap between two suites: slept '$(cat "$T/slept/log" 2>/dev/null)'"; fail=1; fi
check "a gap must be a number" 2 "--gap wants seconds" --gap soon --repos "good"
exit "$fail"
