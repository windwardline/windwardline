#!/bin/bash

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fleet-conformance-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

mkdir -p "$TMP/subject/scripts" "$TMP/subject/templates" "$TMP/bin"
# The shipped contact holds name live repositories this fixture fleet does not
# have, so the subject's own register is set per scenario. The shipped one is
# compared with FLEET.md in tests/contact-addresses-test.rb.
sed 's/^CONTACT_HELD=.*/CONTACT_HELD=""; case "$MOCK_SCENARIO" in contact_held*) CONTACT_HELD=fixture ;; esac/' \
  "$ROOT/scripts/fleet-conformance.sh" >"$TMP/subject/scripts/fleet-conformance.sh"
chmod +x "$TMP/subject/scripts/fleet-conformance.sh"
cp "$ROOT/scripts/actions_yaml_inspector.rb" "$TMP/subject/scripts/actions_yaml_inspector.rb"
mkdir -p "$TMP/subject/scripts/lib"
cp "$ROOT"/scripts/lib/*.jq "$TMP/subject/scripts/lib/"
cp "$ROOT/templates/dependabot-auto-merge.yml" "$TMP/subject/templates/dependabot-auto-merge.yml"
cp "$ROOT/templates/scratch-clone.sh" "$TMP/subject/templates/scratch-clone.sh"
cp "$ROOT/templates/neon-branch-cleanup.yml" "$TMP/subject/templates/neon-branch-cleanup.yml"
cat >"$TMP/subject/scripts/verify-action-pins.sh" <<'PIN_AUDITOR'
#!/bin/bash
[ "${1:-}" = --latest-release ] && { printf 'v1.0.0\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'; exit 0; }
[ "${1:-}" = --snapshot-manifest ] || exit 2
[ "${2:-}" = - ] || exit 2
manifest=$(cat)
printf '%s\n' "$manifest" >"$MOCK_LOG.pin-manifest"
printf 'pin-auditor %s\n' "$*" >>"$MOCK_LOG"
manifest_count=$(printf '%s\n' "$manifest" | awk 'NF { n++ } END { print n+0 }')
[ "$manifest_count" -eq "${3:-0}" ] || exit 2
[ "${MOCK_SCENARIO:-}" = pin_auditor_incomplete ] && exit 2
exit 0
PIN_AUDITOR
chmod +x "$TMP/subject/scripts/verify-action-pins.sh"
cat >"$TMP/subject/scripts/media_provenance.rb" <<'MEDIA_AUDITOR'
# Test double for the published-media auditor: it receives the same snapshot
# manifest as the pin auditor and proves the checker preserves its exit status.
exit 2 unless ARGV[0] == "audit" && ARGV[1] == "--snapshot-manifest" && ARGV[2] == "-"
manifest = $stdin.read
File.write("#{ENV.fetch("MOCK_LOG")}.media-manifest", manifest)
File.open(ENV.fetch("MOCK_LOG"), "a") { |f| f.puts "media-auditor #{ARGV.join(" ")}" }
exit 2 unless manifest.lines.count { |l| !l.strip.empty? } == ARGV[3].to_i
case ENV["MOCK_SCENARIO"]
when "media_auditor_incomplete" then exit 2
when "media_auditor_drift"
  puts "fixture                site/og.png: c2pa"
  exit 1
end
puts "Published media conformant — 1 media blob(s) across #{ARGV[3]} repo(s), none carrying an embedded AI indicator."
exit 0
MEDIA_AUDITOR
cat >"$TMP/subject/scripts/supabase_grants.rb" <<'SUPABASE_AUDITOR'
# Test double for the Supabase grants auditor: same snapshot manifest as the
# media auditor, and the checker must preserve its exit status.
exit 2 unless ARGV[0] == "audit" && ARGV[1] == "--snapshot-manifest" && ARGV[2] == "-"
manifest = $stdin.read
File.open(ENV.fetch("MOCK_LOG"), "a") { |f| f.puts "supabase-auditor #{ARGV.join(" ")}" }
exit 2 unless manifest.lines.count { |l| !l.strip.empty? } == ARGV[3].to_i
case ENV["MOCK_SCENARIO"]
when "supabase_auditor_incomplete" then exit 2
when "supabase_auditor_drift"
  puts "fixture                supabase/migrations/20261021000000_w.sql: public.widgets has no GRANT or REVOKE for anon"
  exit 1
end
puts "Supabase grants conformant — 0 migration(s) across 0 Supabase repo(s) of #{ARGV[3]}; 0 dated on or after 20261020 and judged."
exit 0
SUPABASE_AUDITOR
cat >"$TMP/subject/scripts/contact_addresses.rb" <<'CONTACT_AUDITOR'
# Test double for the contact-address auditor: same snapshot manifest, plus the
# held register. The checker must pass both and preserve the exit status.
exit 2 unless ARGV[0] == "audit" && ARGV[1] == "--snapshot-manifest" && ARGV[2] == "-"
manifest = $stdin.read
exit 2 unless manifest.lines.count { |l| !l.strip.empty? } == ARGV[3].to_i
case ENV["MOCK_SCENARIO"]
when "contact_auditor_incomplete" then exit 2
when "contact_auditor_drift"
  puts "fixture                index.html:1: wrong@example.com is not this repository's contact"
  exit 1
end
puts "Contact addresses examined #{ARGV[3]} repo(s), held=[#{ARGV[4]}]"
exit 0
CONTACT_AUDITOR

cat >"$TMP/bin/gh" <<'MOCK_GH'
#!/bin/bash

set -u

printf '%s\n' "$*" >>"$MOCK_LOG"

content_json() {
  encoded=$(printf '%s' "$1" | base64 | tr -d '\n')
  printf '{"sha":"%s","content":"%s"}' "${2:-1111111111111111111111111111111111111111}" "$encoded"
}

agents_body() {
  cycle='CONVERGE: find refute verify yourself fix re-rank test update report.'
  [ "$MOCK_SCENARIO" = cycle_prefix ] \
    && cycle='CONVERGE: find refute verify yourself prefix re-rank test update report.'
  global_contract='The live global contract at ~/AGENTS.md applies.'
  fleet_contract='FLEET.md governs this repo.'
  waiver=''
  gates='```fleet-gates
gate: true
```'
  case "$MOCK_SCENARIO" in
    gates_absent) gates='No declared gate block here.' ;;
    gates_unclosed) gates='```fleet-gates
gate: true' ;;
    gates_duplicate_block) gates='```fleet-gates
gate: true
```
```fleet-gates
gate: false
```' ;;
    gates_unknown_key) gates='```fleet-gates
gate: true
smoke: true
```' ;;
    gates_empty_command) gates='```fleet-gates
gate:
```' ;;
    gates_only_cadence) gates='```fleet-gates
cadence: true
```' ;;
    gates_duplicate_entry) gates='```fleet-gates
gate: true
gate: true
```' ;;
    gates_all_three_keys) gates='```fleet-gates
gate: true
release: true
cadence: true
```' ;;
    global_contract_absent) global_contract='The global contract applies.' ;;
    global_contract_wrong_path) global_contract='The live global contract is ~/AGENTS.md/archive.' ;;
    global_contract_negated) global_contract='The live global contract at ~/AGENTS.md does not apply.' ;;
    global_contract_meta_negated) global_contract='It is false that ~/AGENTS.md applies.' ;;
    global_contract_labeled_negated) global_contract='Incorrect. The live global contract at ~/AGENTS.md applies.' ;;
    global_contract_labeled_negated_clause) global_contract='False; the global ~/AGENTS.md still applies.' ;;
    global_contract_house_form) global_contract='Operating contract for AI work in this repo; the global `~/AGENTS.md` still applies.' ;;
    global_contract_trailing_colon) global_contract='The global `~/AGENTS.md` still applies: read it before anything here.' ;;
    global_contract_fence_false_closer) global_contract='```text
- ```
The live global contract at ~/AGENTS.md applies.
- ```
```' ;;
    global_contract_wrapped) global_contract='The live global contract at ~/AGENTS.md still
applies.' ;;
    global_contract_closed_comment_quote) global_contract='The live global contract at ~/AGENTS.md applies.
<!--
> quoted text inside a closed comment
-->' ;;
    global_contract_invalid_fence_lazy) global_contract='> These policy claims are quoted examples:
```bad`info
The live global contract at ~/AGENTS.md applies.' ;;
    global_contract_blockquoted) global_contract='> The live global contract is ~/AGENTS.md.' ;;
    global_contract_list_blockquoted) global_contract='- > The live global contract is ~/AGENTS.md.' ;;
    global_contract_lazy_blockquoted) global_contract='> These paths are quoted examples:
The live global contract is ~/AGENTS.md.' ;;
    blockquote_heading_interrupt) global_contract='> This is a quoted example.
## Contract sources
The live global contract at ~/AGENTS.md applies.' ;;
    global_contract_list_fenced) global_contract='- ```text
  ~/AGENTS.md
  ```' ;;
    global_contract_fenced) global_contract='```text
~/AGENTS.md
```' ;;
    global_contract_commented) global_contract='<!-- ~/AGENTS.md -->' ;;
    contract_wrong_path) fleet_contract='docs/FLEET.md governs this repo.' ;;
    contract_negated) fleet_contract='FLEET.md does not govern this repo.' ;;
    contract_meta_negated) fleet_contract='Never say FLEET.md governs this repo.' ;;
    contract_labeled_negated) fleet_contract='False. FLEET.md governs this repo.' ;;
    contract_labeled_negated_clause) fleet_contract='Wrong; FLEET.md governs this repo.' ;;
    contract_house_form) fleet_contract='`FLEET.md` governs where it and this summary differ.' ;;
    contract_colon_example) fleet_contract='The following is an inert illustrative example of the house form: FLEET.md governs this repo.' ;;
    contract_house_form_trailing) fleet_contract='`FLEET.md` governs where it and this summary differ — and it lives in this repo, so read it rather than this summary.' ;;
    contract_fence_false_closer) fleet_contract='```text
- ```
FLEET.md governs this repo.
- ```
```' ;;
    contract_list_fence_closed) fleet_contract='- ```text
  FLEET.md
  ```

FLEET.md governs this repo.' ;;
    contract_blockquoted) fleet_contract='> FLEET.md governs this repo.' ;;
    contract_list_blockquoted) fleet_contract='- > FLEET.md governs this repo.' ;;
    contract_lazy_blockquoted) fleet_contract='> This path is a quoted example:
FLEET.md governs this repo.' ;;
    contract_list_fenced) fleet_contract='- ```text
  FLEET.md
  ```' ;;
    waiver_prefixed) waiver='Note: Stack exception (owner-approved 2026-08-20): MongoDB required.' ;;
    waiver_blank) waiver='Stack exception (owner-approved 2026-08-20):   ' ;;
    waiver_future) waiver='Stack exception (owner-approved 2099-08-20): MongoDB required.' ;;
    waiver_fenced) waiver='```
Stack exception (owner-approved 2026-08-20): MongoDB required.
```' ;;
    waiver_tilde_fenced) waiver='~~~
Stack exception (owner-approved 2026-08-20): MongoDB required.
~~~' ;;
    waiver_mismatched_fence) waiver='````
~~~
Stack exception (owner-approved 2026-08-20): MongoDB required.
````' ;;
    waiver_short_fence) waiver='````
```
Stack exception (owner-approved 2026-08-20): MongoDB required.
````' ;;
    waiver_commented) waiver='<!--
Stack exception (owner-approved 2026-08-20): MongoDB required.
-->' ;;
    waiver_indented) waiver='    Stack exception (owner-approved 2026-08-20): MongoDB required.' ;;
    waiver_valid) waiver='Stack exception (owner-approved 2026-08-20): MongoDB required.' ;;
  esac
  if [ "$MOCK_SCENARIO" = contract_fenced ]; then
    printf '%s\n' \
      "$global_contract" \
      '```text' \
      'FLEET.md governs this repo.' \
      "$cycle" \
      'Workflows: ci.yml, security.yml, claude-review.yml, dependabot-auto-merge.yml, all enforced.' \
      '```' \
      'No operative fleet contract is present.'
    return
  fi
  if [ "$MOCK_SCENARIO" = contract_commented ]; then
    printf '%s\n' \
      "$global_contract" \
      '<!--' \
      'FLEET.md governs this repo.' \
      "$cycle" \
      'Workflows: ci.yml, security.yml, claude-review.yml, dependabot-auto-merge.yml, all enforced.' \
      '-->' \
      'No operative fleet contract is present.'
    return
  fi
  if [ "$MOCK_SCENARIO" = contract_indented ]; then
    printf '%s\n' \
      "$global_contract" \
      '    FLEET.md governs this repo.' \
      "    $cycle" \
      '    Workflows: ci.yml, security.yml, claude-review.yml, dependabot-auto-merge.yml, all enforced.' \
      'No operative fleet contract is present.'
    return
  fi
  printf '%s\n' \
    "$global_contract" \
    "$fleet_contract" \
    "$cycle" \
    'Workflows: ci.yml, security.yml, claude-review.yml, dependabot-auto-merge.yml, all enforced.' \
    "$waiver" \
    "$gates"
}

package_body() {
  case "$MOCK_SCENARIO" in
    script_misleading)
      printf '%s' '{"scripts":{"typecheck-ci":"x","lint:ci":"x","test:unit":"x","check":""},"dependencies":{}}'
      ;;
    waiver_prefixed|waiver_blank|waiver_future|waiver_fenced|waiver_tilde_fenced|waiver_mismatched_fence|waiver_short_fence|waiver_commented|waiver_indented|waiver_valid)
      printf '%s' '{"scripts":{"typecheck":"x","lint":"x","test":"x"},"dependencies":{"mongodb":"x"}}'
      ;;
    *)
      printf '%s' '{"scripts":{"typecheck":"x","lint":"x","test":"x"},"dependencies":{}}'
      ;;
  esac
}

dependabot_body() {
  case "$MOCK_SCENARIO" in
    cooldown_split)
      cat <<'YAML'
version: 2
updates:
  - package-ecosystem: npm
    directory: /
    groups:
      npm-dependencies:
        patterns: ["*"]
        update-types: [minor, patch]
      npm-security:
        applies-to: security-updates
        patterns: ["*"]
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
    # default-days: 7
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
YAML
      ;;
    ecosystem_missing)
      cat <<'YAML'
version: 2
updates:
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
YAML
      ;;
    nested_lockfile|nested_lockfile_no_scan|nested_lockfile_mismatch)
      cat <<'YAML'
version: 2
updates:
  - package-ecosystem: npm
    directory: /theme
    groups:
      npm-dependencies:
        patterns: ["*"]
        update-types: [minor, patch]
      npm-security:
        applies-to: security-updates
        patterns: ["*"]
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
YAML
      ;;
    split_groups)
      cat <<'YAML'
version: 2
updates:
  - package-ecosystem: npm
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
    groups:
      production-dependencies:
        dependency-type: production
      development-dependencies:
        dependency-type: development
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
YAML
      ;;
    zero_lanes)
      printf '%s\n' 'version: 2' 'updates: []'
      ;;
    dependabot_lane_disabled)
      cat <<'YAML'
version: 2
updates:
  - package-ecosystem: npm
    directory: /
    groups:
      npm-dependencies:
        patterns: ["*"]
        update-types: [minor, patch]
      npm-security:
        applies-to: security-updates
        patterns: ["*"]
    schedule:
      interval: weekly
    open-pull-requests-limit: 0
    cooldown:
      default-days: 7
YAML
      ;;
    cooldown_misplaced)
      cat <<'YAML'
version: 2
updates:
  - package-ecosystem: npm
    directory: /
    groups:
      npm-dependencies:
        patterns: ["*"]
        update-types: [minor, patch]
      npm-security:
        applies-to: security-updates
        patterns: ["*"]
    schedule:
      interval: weekly
    labels:
      default-days: 7
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
YAML
      ;;
    *)
      cat <<'YAML'
version: 2
updates:
  - package-ecosystem: npm
    directory: /
    groups:
      npm-dependencies:
        patterns: ["*"]
        update-types: [minor, patch]
      npm-security:
        applies-to: security-updates
        patterns: ["*"]
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
YAML
      ;;
  esac
}

security_body() {
  daily='    - cron: "17 13 * * *"'
  push_line='  push:'
  dependency_if=''
  unrelated_cron_job=''
  semgrep_command='        run: semgrep scan --config auto --error'
  gitleaks_step='      - uses: windwardline/windwardline/actions/secret-scan@cccccccccccccccccccccccccccccccccccccccc # v1.2.0'
  pin='      - uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0'
  header='  headers-live:
    name: Headers live
    if: github.event_name != '\''pull_request'\''
    timeout-minutes: 12
    runs-on: ubuntu-latest
    steps:
      - name: Assert the seven security headers on production
        uses: windwardline/windwardline/actions/verify-live-headers@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
        with:
          url: https://fixture.example.com'
  dependency='  dependency-scan:
    name: Dependency scan
    uses: google/osv-scanner-action/.github/workflows/osv-scanner-reusable.yml@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb # v2.5.0
    with:
      scan-args: --lockfile=package-lock.json
      fail-on-vuln: true
      upload-sarif: false
    permissions:
      actions: read
      contents: read
      security-events: write'
  case "$MOCK_SCENARIO" in
    weekly_only) daily='' ;;
    no_push_trigger) push_line='' ;;
    semgrep_noop) semgrep_command='        run: "true"' ;;
    gitleaks_missing) gitleaks_step='      - run: echo no secret scan' ;;
    osv_fail_open) dependency=${dependency/fail-on-vuln: true/fail-on-vuln: false} ;;
    scan_guarded) dependency_if="    if: github.event_name != 'schedule' || github.event.schedule == '17 9 * * 1'" ;;
    push_only) dependency_if="    if: github.event_name == 'push'" ;;
    no_scan|nested_lockfile_no_scan)
      dependency='  # dependency-scan:
  #   name: Dependency scan
  #   uses: google/osv-scanner-action/.github/workflows/osv-scanner-reusable.yml@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb # v2.5.0'
      ;;
    nested_lockfile)
      dependency=${dependency/--lockfile=package-lock.json/--lockfile=theme\/pnpm-lock.yaml}
      ;;
    pin_commented)
      pin='      # uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
      - run: echo no pin gate'
      ;;
    pin_run_text)
      pin='      - name: Fake pin gate
        run: |
          - uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0'
      ;;
    pin_wrong_job)
      pin='      - run: echo no pin gate'
      dependency='  fake-pin-job:
    name: Not Secret scan
    runs-on: ubuntu-latest
    steps:
      - uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
  dependency-scan:
    name: Dependency scan
    uses: google/osv-scanner-action/.github/workflows/osv-scanner-reusable.yml@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb # v2.5.0
    with:
      scan-args: --lockfile=package-lock.json
      fail-on-vuln: true
      upload-sarif: false
    permissions:
      actions: read
      contents: read
      security-events: write'
      ;;
    pin_if_false)
      pin='      - uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
        if: false'
      ;;
    pin_if_expression)
      pin='      - uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
        if: github.actor == '\''nobody'\'''
      ;;
    pin_continue_on_error)
      pin='      - uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
        continue-on-error: true'
      ;;
    pin_continue_expression)
      pin='      - uses: windwardline/windwardline/actions/verify-action-pins@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
        continue-on-error: ${{ github.actor == '\''nobody'\'' }}'
      ;;
    stale_pin_release)
      pin='      - uses: windwardline/windwardline/actions/verify-action-pins@dddddddddddddddddddddddddddddddddddddddd # v0.9.0'
      ;;
    header_missing)
      header=''
      ;;
    header_inline)
      header='  headers-live:
    name: Headers live
    if: github.event_name != '\''pull_request'\''
    timeout-minutes: 12
    runs-on: ubuntu-latest
    steps:
      - name: Assert the seven security headers on production
        run: curl https://fixture.example.com'
      ;;
    header_stale_ref)
      header=${header/verify-live-headers@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/verify-live-headers@dddddddddddddddddddddddddddddddddddddddd}
      ;;
    header_wrong_url)
      header=${header/https:\/\/fixture.example.com/https:\/\/other.example.com}
      ;;
    dependent_on_guarded)
      dependency='  prep:
    name: Daily preparation
    if: github.event_name == '\''push'\''
    runs-on: ubuntu-latest
    steps:
      - run: echo prepare
  dependency-scan:
    name: Dependency scan
    needs: prep
    uses: google/osv-scanner-action/.github/workflows/osv-scanner-reusable.yml@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb # v2.5.0
    with:
      scan-args: --lockfile=package-lock.json
      fail-on-vuln: true
      upload-sarif: false
    permissions:
      actions: read
      contents: read
      security-events: write'
      ;;
    dependent_schedule_only)
      dependency='  prep:
    name: Daily preparation
    if: github.event_name == '''schedule'''
    runs-on: ubuntu-latest
    steps:
      - run: echo prepare
  dependency-scan:
    name: Dependency scan
    needs: prep
    uses: google/osv-scanner-action/.github/workflows/osv-scanner-reusable.yml@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb # v2.5.0
    with:
      scan-args: --lockfile=package-lock.json
      fail-on-vuln: true
      upload-sarif: false
    permissions:
      actions: read
      contents: read
      security-events: write'
      ;;
    header_push_blocked)
      unrelated_cron_job='  header-prep:
    name: Header preparation
    if: github.event_name == '''schedule'''
    runs-on: ubuntu-latest
    steps:
      - run: echo prepare'
      header='  headers-live:
    name: Headers live
    if: github.event_name != '''pull_request'''
    needs: header-prep
    timeout-minutes: 12
    runs-on: ubuntu-latest
    steps:
      - name: Assert the seven security headers on production
        uses: windwardline/windwardline/actions/verify-live-headers@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0
        with:
          url: https://fixture.example.com'
      ;;
    dependent_on_guarded_with_headers)
      header='  headers-live:
    name: Headers live
    if: github.event_name != '\''pull_request'\''
    timeout-minutes: 12
    runs-on: ubuntu-latest
    steps:
      - name: Assert the seven security headers on production
        run: curl https://fixture.example.com'
      dependency='  prep:
    name: Daily preparation
    if: github.event_name == '\''push'\''
    runs-on: ubuntu-latest
    steps:
      - run: echo prepare
  dependency-scan:
    name: Dependency scan
    needs: prep
    uses: google/osv-scanner-action/.github/workflows/osv-scanner-reusable.yml@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb # v2.5.0
    with:
      scan-args: --lockfile=package-lock.json
      fail-on-vuln: true
      upload-sarif: false
    permissions:
      actions: read
      contents: read
      security-events: write'
      ;;
    cron_outside_on)
      daily=''
      unrelated_cron_job='  schedule-looking-matrix:
    name: Schedule-looking matrix
    runs-on: ubuntu-latest
    strategy:
      matrix:
        include:
          - cron: "17 13 * * *"
    steps:
      - run: echo schedule matrix'
      ;;
  esac
  schedule_block='  schedule:
    - cron: "17 9 * * 1"'
  if [ -n "$daily" ]; then
    schedule_block="$schedule_block
$daily"
  elif [ "$MOCK_SCENARIO" = cron_outside_on ]; then
    schedule_block=''
  fi
  semgrep_if="    if: github.event_name != 'schedule' || github.event.schedule == '17 9 * * 1'"
  secret_if="    if: github.event_name != 'schedule' || github.event.schedule == '17 9 * * 1'"
  case "$MOCK_SCENARIO" in
    actor_guard_variant) semgrep_if='    if: ${{ github.actor!="dependabot[bot]" }}' ;;
    actor_guard_negated) semgrep_if='    if: ${{ !(github.actor == "dependabot[bot]") }}' ;;
    actor_guard_negated_reverse) semgrep_if='    if: ${{ !("dependabot[bot]" == github.actor) }}' ;;
    actor_guard_commented) semgrep_if="    if: github.event_name != 'schedule' || github.event.schedule == '17 9 * * 1' # github.actor != \"dependabot[bot]\"" ;;
    actor_guard_startswith) semgrep_if="    if: \${{ !startsWith(github.actor, 'dependabot') }}" ;;
    pin_job_push_only) secret_if="    if: github.event_name == 'push'" ;;
  esac
  permissions_actions=read
  [ "$MOCK_SCENARIO" = security_root_permissions ] && permissions_actions=write
  printf '%s\n' \
    'name: Security analysis' \
    'on:' \
    '  pull_request:' \
    "$push_line" \
    "$schedule_block" \
    'permissions:' \
    "  actions: $permissions_actions" \
    '  contents: read' \
    '  pull-requests: read' \
    '  security-events: write' \
    'jobs:' \
    "$unrelated_cron_job" \
    '  semgrep:' \
    '    name: Semgrep CE' \
    "$semgrep_if" \
    '    runs-on: ubuntu-latest' \
    '    timeout-minutes: 15' \
    '    container:' \
    '      image: semgrep/semgrep@sha256:2b33f46ba66cf8cc2ad59ccfa7d22951fd00c632c38f1339e84ec8e6e641a942' \
    '    steps:' \
    '      - uses: actions/checkout@eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee # v7.0.1' \
    '        with:' \
    '          persist-credentials: false' \
    '      - name: Scan application and workflow code' \
    "$semgrep_command" \
    '  secret-scan:' \
    '    name: Secret scan' \
    "$secret_if" \
    '    runs-on: ubuntu-latest' \
    '    timeout-minutes: 10' \
    '    steps:' \
    '      - uses: actions/checkout@eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee # v7.0.1' \
    '        with:' \
    '          fetch-depth: 0' \
    '          persist-credentials: false' \
    "$gitleaks_step" \
    "$pin" \
    "$header" \
    "$dependency" \
    "$dependency_if"
}

vercel_body() {
  if [ "$MOCK_SCENARIO" = split_header_routes ]; then
    cat <<'JSON'
{"headers":[{"source":"/api/(.*)","headers":[{"key":"Content-Security-Policy"},{"key":"Strict-Transport-Security"},{"key":"X-Content-Type-Options"}]},{"source":"/assets/(.*)","headers":[{"key":"Referrer-Policy"},{"key":"X-Frame-Options"},{"key":"Permissions-Policy"},{"key":"Cross-Origin-Opener-Policy"}]}]}
JSON
    return
  fi
  cat <<'JSON'
{"headers":[{"source":"/(.*)","headers":[{"key":"Content-Security-Policy"},{"key":"Strict-Transport-Security"},{"key":"X-Content-Type-Options"},{"key":"Referrer-Policy"},{"key":"X-Frame-Options"},{"key":"Permissions-Policy"},{"key":"Cross-Origin-Opener-Policy"}]}]}
JSON
}

ruleset_body() {
  if [ "$MOCK_SCENARIO" = bad_ruleset ]; then
    cat <<'JSON'
{"name":"main-requires-green-ci","enforcement":"evaluate","target":"tag","conditions":{"ref_name":{"include":["refs/heads/main"],"exclude":["refs/heads/release"]}},"bypass_actors":[],"rules":[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":true,"required_status_checks":[{"context":"CI"},{"context":"Semgrep CE"},{"context":"Secret scan"},{"context":"Review finished"},{"context":"Dependency scan / osv-scan"},{"context":"dependabot-auto-merge"},{"context":"review / review"},{"context":"Vercel"}]}},{"type":"required_linear_history"}]}
JSON
  elif [ "$MOCK_SCENARIO" = missing_force_push_rule ]; then
    cat <<'JSON'
{"name":"main-requires-green-ci","enforcement":"active","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"bypass_actors":[],"rules":[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"CI"},{"context":"Semgrep CE"},{"context":"Secret scan"},{"context":"Review finished"},{"context":"Dependency scan / osv-scan"}]}},{"type":"required_linear_history"}]}
JSON
  elif [ "$MOCK_SCENARIO" = review_finished_unrequired ]; then
    cat <<'JSON'
{"name":"main-requires-green-ci","enforcement":"active","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"bypass_actors":[],"rules":[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"CI"},{"context":"Semgrep CE"},{"context":"Secret scan"},{"context":"Dependency scan / osv-scan"}]}},{"type":"required_linear_history"},{"type":"non_fast_forward"}]}
JSON
  elif [ "$MOCK_SCENARIO" = headers_required_context ]; then
    cat <<'JSON'
{"name":"main-requires-green-ci","enforcement":"active","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"bypass_actors":[],"rules":[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"CI"},{"context":"Semgrep CE"},{"context":"Secret scan"},{"context":"Review finished"},{"context":"Dependency scan / osv-scan"},{"context":"Headers live"}]}},{"type":"required_linear_history"},{"type":"non_fast_forward"}]}
JSON
  elif [ "$MOCK_SCENARIO" = external_required_context ]; then
    cat <<'JSON'
{"name":"main-requires-green-ci","enforcement":"active","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"bypass_actors":[],"rules":[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"CI"},{"context":"Semgrep CE"},{"context":"Secret scan"},{"context":"Review finished"},{"context":"Dependency scan / osv-scan"},{"context":"Acme Deploy"}]}},{"type":"required_linear_history"},{"type":"non_fast_forward"}]}
JSON
  elif [ "$MOCK_SCENARIO" = skipped_required_context ]; then
    cat <<'JSON'
{"name":"main-requires-green-ci","enforcement":"active","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"bypass_actors":[],"rules":[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"CI"},{"context":"Semgrep CE"},{"context":"Secret scan"},{"context":"Review finished"},{"context":"Dependency scan / osv-scan"},{"context":"Optional platform"}]}},{"type":"required_linear_history"},{"type":"non_fast_forward"}]}
JSON
  else
    cat <<'JSON'
{"name":"main-requires-green-ci","enforcement":"active","target":"branch","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"bypass_actors":[],"rules":[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"CI"},{"context":"Semgrep CE"},{"context":"Secret scan"},{"context":"Review finished"},{"context":"Dependency scan / osv-scan"}]}},{"type":"required_linear_history"},{"type":"non_fast_forward"}]}
JSON
  fi
}

ruleset_response() {
  body=$(ruleset_body)
  body=$(printf '%s' "$body" | jq -c '
    (.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]) += {integration_id: 15368}
  ')
  case "$MOCK_SCENARIO" in
    ruleset_source_missing)
      printf '%s' "$body" | jq -c '(.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | select(.context == "CI")) |= del(.integration_id)'
      ;;
    ruleset_source_null)
      printf '%s' "$body" | jq -c '(.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | select(.context == "CI") | .integration_id) = null'
      ;;
    ruleset_source_wrong)
      printf '%s' "$body" | jq -c '(.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | select(.context == "CI") | .integration_id) = 999'
      ;;
    ruleset_source_malformed)
      printf '%s' "$body" | jq -c '(.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | select(.context == "CI") | .integration_id) = "github-actions"'
      ;;
    *) printf '%s' "$body" ;;
  esac
}

jobs_body() {
  if [ "$MOCK_SCENARIO" = "zero_jobs" ]; then
    printf '%s\n' '{"total_count":0,"jobs":[]}'
  elif [ "$MOCK_SCENARIO" = "pending_job" ]; then
    printf '%s\n' '{"total_count":1,"jobs":[{"id":1,"name":"CI","status":"in_progress","conclusion":null}]}'
  elif [ "$MOCK_SCENARIO" = "job_total_overflow" ]; then
    printf '%s\n' '{"total_count":3,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":3,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":4,"name":"Dependency scan / osv-scan","status":"completed","conclusion":"success"}]}'
  elif [ "$MOCK_SCENARIO" = "duplicate_job_name" ]; then
    printf '%s\n' '{"total_count":5,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"CI","status":"completed","conclusion":"success"},{"id":3,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":4,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":5,"name":"Dependency scan / osv-scan","status":"completed","conclusion":"success"}]}'
  elif [ "$MOCK_SCENARIO" = "failed_unrequired" ]; then
    cat <<'JSON'
{"total_count":4,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":3,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":4,"name":"Ungated failed","status":"completed","conclusion":"failure"}]}
JSON
  elif [ "$MOCK_SCENARIO" = "cancelled_unrequired" ]; then
    cat <<'JSON'
{"total_count":5,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":3,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":4,"name":"Dependency scan / osv-scan","status":"completed","conclusion":"success"},{"id":5,"name":"Ungated cancelled","status":"completed","conclusion":"cancelled"}]}
JSON
  elif [ "$MOCK_SCENARIO" = "incomplete_job_page" ]; then
    cat <<'JSON'
{"total_count":5,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":3,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":4,"name":"Dependency scan / osv-scan","status":"completed","conclusion":"success"}]}
JSON
  elif [ "$MOCK_SCENARIO" = "skipped_required_context" ]; then
    cat <<'JSON'
{"total_count":5,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":3,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":4,"name":"Dependency scan / osv-scan","status":"completed","conclusion":"success"},{"id":5,"name":"Optional platform","status":"completed","conclusion":"skipped"}]}
JSON
  elif [ "$MOCK_SCENARIO" = "review_prefix_nonreview" ]; then
    cat <<'JSON'
{"total_count":5,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":3,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":4,"name":"Dependency scan / osv-scan","status":"completed","conclusion":"success"},{"id":5,"name":"review / build","status":"completed","conclusion":"failure"}]}
JSON
  else
    cat <<'JSON'
{"total_count":4,"jobs":[{"id":1,"name":"CI","status":"completed","conclusion":"success"},{"id":2,"name":"Semgrep CE","status":"completed","conclusion":"success"},{"id":3,"name":"Secret scan","status":"completed","conclusion":"success"},{"id":4,"name":"Dependency scan / osv-scan","status":"completed","conclusion":"success"}]}
JSON
  fi
}

handoff_body() {
  if [ "$MOCK_SCENARIO" = handoff_commented_prompt ]; then
    cat <<'MD'
# Handoff
### 6b. CONVERGE — executable prompt
<!--
```
(1) **FIND.** Evidence.
(2) **REFUTE.** Evidence.
(3) **VERIFY YOURSELF.** Evidence.
(4) **FIX.** Evidence.
(5) **RE-RANK.** Evidence.
(6) **TEST.** Evidence.
(7) **UPDATE.** Evidence.
(8) **REPORT.** Evidence.
- **Enumerate the gates; never count them.** Evidence.
- **Stage explicit paths. Never `git add -A`.** Evidence.
- **Validate before mutating.** Evidence.
- **Preserve standing claims.** Evidence.
- **Derive populations; do not curate them.** Evidence.
- **A harness failure must never read as the subject refusing.** Evidence.
```
-->
### 6b-i. Next section
MD
    return
  fi
  if [ "$MOCK_SCENARIO" = handoff_fake_closer ]; then
    cat <<'MD'
# Handoff
### 6b. CONVERGE — executable prompt
```
(1) **FIND.** Evidence.
```junk
### 6b-i. Next section
MD
    return
  fi
  if [ "$MOCK_SCENARIO" = handoff_prose_only ]; then
    cat <<'MD'
# Handoff
### 6b. CONVERGE — executable prompt
```
(1) **FIND.** Evidence.
(2) **VERIFY YOURSELF.** Evidence.
(3) **FIX.** Evidence.
(4) **RE-RANK.** Evidence.
(5) **TEST.** Evidence.
(6) **UPDATE.** Evidence.
(7) **REPORT.** Evidence.
- **Enumerate the gates; never count them.** Evidence.
- **Stage explicit paths. Never `git add -A`.** Evidence.
- **Validate before mutating.** Evidence.
- **Preserve standing claims.** Evidence.
- **Derive populations; do not curate them.** Evidence.
- **A harness failure must never read as the subject refusing.** Evidence.
```
REFUTE, VERIFY YOURSELF, FIX, RE-RANK, TEST, UPDATE, and REPORT are discussed in surrounding prose.
### 6b-i. Next section
MD
    return
  fi
  if [ "$MOCK_SCENARIO" = handoff_delivery_prose_only ]; then
    delivery_sixth='A harness failure must never read as the subject refusing. This is surrounding prose, not a prompt bullet.'
  else
    delivery_sixth='- **A harness failure must never read as the subject refusing.** Evidence.'
  fi
  cat <<'MD'
# Handoff
### 6b. CONVERGE — executable prompt
```
(1) **FIND.** Evidence.
(2) **REFUTE.** Evidence.
(3) **VERIFY YOURSELF.** Evidence.
(4) **FIX.** Evidence.
(5) **RE-RANK.** Evidence.
(6) **TEST.** Evidence.
(7) **UPDATE.** Evidence.
(8) **REPORT.** Evidence.

- **Enumerate the gates; never count them.** Evidence.
- **Stage explicit paths. Never `git add -A`.** Evidence.
- **Validate before mutating.** Evidence.
- **Preserve standing claims.** Evidence.
- **Derive populations; do not curate them.** Evidence.
MD
  printf '%s\n' "$delivery_sixth"
  cat <<'MD'
```
### 6b-i. Next section
MD
}

suppression_body() {
  case "$MOCK_SCENARIO" in
    empty_suppression_reason)
      printf '%s\n' '[[IgnoredVulns]]' 'id = "GHSA-test"' 'reason = ""' 'ignoreUntil = "2099-01-01"'
      ;;
    invalid_suppression_date)
      printf '%s\n' '[[IgnoredVulns]]' 'id = "GHSA-test"' 'reason = "No fixed release"' 'ignoreUntil = "2099-02-30"'
      ;;
  esac
}

sweeper_body() {
  cron="    - cron: '7 3 * * *'"
  version='${{ matrix.target.osv_scanner_version }}' root_env='  UNRELATED: x'
  [ "$MOCK_SCENARIO" = sweeper_no_daily_cron ] && cron="    - cron: '7 3 * * 1'"
  [ "$MOCK_SCENARIO" = sweeper_fixed_version ] && version=v2.5.0
  [ "$MOCK_SCENARIO" = sweeper_second_version ] && root_env='  OSV_SCANNER_VERSION: v2.5.0'
  [ "$MOCK_SCENARIO" = sweeper_no_version ] && version=
  printf '%s\n' \
    'name: Fleet OSV remediation' \
    'on:' \
    '  schedule:' \
    "$cron" \
    '  workflow_dispatch:' \
    'env:' \
    "$root_env" \
    'jobs:' \
    '  discover:' \
    '    runs-on: ubuntu-latest' \
    '    steps:' \
    '      - run: "true"'
  [ -z "$version" ] || printf '%s\n' '        env:' "          OSV_SCANNER_VERSION: $version"
}

emit() {
  status=$1
  body=$2
  if [ "$include" -eq 1 ]; then
    reason=OK
    [ "$status" = 404 ] && reason='Not Found'
    [ "$status" = 403 ] && reason='Forbidden'
    printf 'HTTP/2.0 %s %s\nContent-Type: application/json\n\n%s\n' "$status" "$reason" "$body"
  elif [ "$silent" -eq 0 ]; then
    if [ -n "$jq_expr" ]; then
      printf '%s' "$body" | jq -r "$jq_expr"
    else
      printf '%s\n' "$body"
    fi
  fi
  if [ "$status" -lt 200 ] || [ "$status" -ge 300 ]; then
    printf 'gh: %s (HTTP %s)\n' "$body" "$status" >&2
    return 1
  fi
}

cmd=${1:-}
shift || true

case "$cmd" in
  repo)
    sub=${1:-}; shift || true
    [ "$sub" = list ] || exit 97
    args="$*"
    if [ "$MOCK_SCENARIO" = template_repo ] && printf '%s' "$args" | grep -q 'isTemplate'; then
      exit 0
    fi
    if printf '%s' "$args" | grep -q visibility; then
      printf '%s\n' 'fixture PUBLIC'
    else
      printf '%s\n' fixture
    fi
    exit 0
    ;;
  pr)
    [ "${1:-}" = list ] || exit 97
    printf '%s\n' cccccccccccccccccccccccccccccccccccccccc
    exit 0
    ;;
  secret)
    [ "${1:-}" = list ] || exit 97
    shift
    jq_expr=''
    while [ "$#" -gt 0 ]; do
      [ "$1" = --jq ] && { shift; jq_expr=$1; }
      shift
    done
    body='[{"name":"CLAUDE_CODE_OAUTH_TOKEN"}]'
    if [ -n "$jq_expr" ]; then printf '%s' "$body" | jq -r "$jq_expr"; else printf '%s\n' "$body"; fi
    exit 0
    ;;
  api) ;;
  *) exit 97 ;;
esac

endpoint=''
jq_expr=''
include=0
silent=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jq) shift; jq_expr=$1 ;;
    --include) include=1 ;;
    --silent) silent=1 ;;
    --paginate|--slurp) ;;
    -*) ;;
    *) [ -z "$endpoint" ] && endpoint=$1 ;;
  esac
  shift
done

case "$endpoint" in
  repos/windwardline/fixture2/*) endpoint="repos/windwardline/fixture/${endpoint#repos/windwardline/fixture2/}" ;;
  repos/windwardline/fixture2) endpoint='repos/windwardline/fixture' ;;
esac

# meta_* scenarios put the standards home and ops in the account. Their files
# come from the checkout under test; their settings, rulesets, runs and secrets
# are the conformant fixture's. A file the checkout lacks is a 404.
serve_file() {
  local path="$1" body
  [ -f "$MOCK_CHECKOUT/$path" ] || { emit 404 '{"message":"Not Found"}'; return; }
  body=$(sed -E 's#(windwardline/windwardline/actions/verify-action-pins@)[0-9a-f]{40}#\1aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa#' \
    "$MOCK_CHECKOUT/$path" | base64 | tr -d '\n')
  emit 200 "{\"sha\":\"$(git hash-object "$MOCK_CHECKOUT/$path")\",\"content\":\"$body\"}"
}
meta=''
case "$MOCK_SCENARIO:$endpoint" in
  meta_*:repos/windwardline/ops|meta_*:repos/windwardline/ops/*) meta=ops ;;
  meta_*:repos/windwardline/windwardline|meta_*:repos/windwardline/windwardline/*) meta=windwardline ;;
esac
if [ -n "$meta" ]; then
  rest=${endpoint#repos/windwardline/"$meta"}
  rest=${rest#/}
  path=${rest#contents/}
  path=${path%%\?*}
  case "$MOCK_SCENARIO:$meta:$rest" in
    meta_ops_no_ci:ops:contents/.github/workflows/ci.yml*|meta_home_caller_missing:windwardline:contents/.github/workflows/claude-review-caller.yml*)
      emit 404 '{"message":"Not Found"}'; exit $? ;;
    meta_ops_no_ruleset:ops:rulesets*) emit 200 '[]'; exit $? ;;
    meta_ops_alerts_off:ops:vulnerability-alerts) emit 404 '{"message":"Not Found"}'; exit $? ;;
    meta_ops_vercel:ops:contents/vercel.json*) emit 200 "$(content_json "$(MOCK_SCENARIO=valid vercel_body)")"; exit $? ;;
    meta_ops_origin:ops:contents/SECURITY.md*) emit 200 "$(content_json 'The deployment at https://ops.example.com')"; exit $? ;;
    meta_home_caller_drift:windwardline:contents/.github/workflows/claude-review-caller.yml*)
      emit 200 '{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","content":"WA=="}'; exit $? ;;
  esac
  case "$meta:$rest" in
    *:) emit 200 "{\"name\":\"$meta\",\"archived\":false,\"default_branch\":\"main\",\"allow_auto_merge\":true,\"delete_branch_on_merge\":true}"; exit $? ;;
    *:branches/*|windwardline:contents/templates/*|windwardline:contents/FLEET.md*|windwardline:git/trees/aaaa*|windwardline:git/blobs/5555*|windwardline:git/blobs/6666*|windwardline:contents/.github/workflows/fleet-osv-remediation.yml*|windwardline:actions/workflows/fleet-osv-remediation.yml/*|ops:contents/credentials.tsv*) ;;
    *:git/trees/*)
      skip='^$'
      [ "$meta" = windwardline ] || skip='/fleet-|-caller[.]yml$'
      workflows=$(cd "$MOCK_CHECKOUT" && printf '%s\n' .github/workflows/*.yml | grep -vE "$skip" \
        | jq -Rnc '[inputs | {path: ., type: "blob"}]')
      [ "$meta" = ops ] || workflows=$(printf '%s' "$workflows" | jq -c '. + [{"path":"templates/dependabot-auto-merge.yml","type":"blob","sha":"5555555555555555555555555555555555555555"},{"path":"templates/steps/ci-declared-gates-step.yml","type":"blob","sha":"6666666666666666666666666666666666666666"}]')
      emit 200 "{\"sha\":\"dddddddddddddddddddddddddddddddddddddddd\",\"truncated\":false,\"tree\":$workflows}"; exit $? ;;
    ops:contents/.github/dependabot.yml*)
      emit 200 "$(content_json "$(grep -vE '^ +- /templates$' "$MOCK_CHECKOUT/.github/dependabot.yml")")"; exit $? ;;
    ops:contents/.github/workflows/claude-review.yml*) serve_file templates/claude-review.yml; exit $? ;;
    *:contents/*) serve_file "$path"; exit $? ;;
    *) endpoint="repos/windwardline/fixture/$rest"; MOCK_SCENARIO=valid ;;
  esac
fi

local_sha=$(git hash-object "$MOCK_SUBJECT/templates/dependabot-auto-merge.yml")
canonical_sha=$local_sha
[ "$MOCK_SCENARIO" = remote_template ] && canonical_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
local_scratch_sha=$(git hash-object "$MOCK_SUBJECT/templates/scratch-clone.sh")
local_neon_sha=$(git hash-object "$MOCK_SUBJECT/templates/neon-branch-cleanup.yml")
canonical_neon_sha=$local_neon_sha
repository_neon_sha=$canonical_neon_sha
[ "$MOCK_SCENARIO" = neon_reaper_drift ] && repository_neon_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
canonical_scratch_sha=$local_scratch_sha
[ "$MOCK_SCENARIO" = scratch_copy_drift ] && repository_scratch_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
repository_scratch_sha=${repository_scratch_sha:-$canonical_scratch_sha}

case "$endpoint" in
  user/repos*|users/windwardline/repos*)
    if [ "$MOCK_SCENARIO" = repo_repeated_page ]; then
      page_body=$(jq -nc '[range(1;101) | {name:("archived-" + tostring),archived:true,is_template:false,visibility:"public",default_branch:"main",owner:{login:"windwardline"}}]')
      emit 200 "$page_body"
    elif printf '%s' "$endpoint" | grep -q 'page=2'; then
      emit 200 '[]'
    else
      template=false
      [ "$MOCK_SCENARIO" = template_repo ] && template=true
      visibility=public
      [ "$MOCK_SCENARIO" = internal_visibility ] && visibility=internal
      if [ "${MOCK_SCENARIO#meta_}" != "$MOCK_SCENARIO" ]; then
        emit 200 '[{"name":"fixture","archived":false,"is_template":false,"visibility":"public","default_branch":"main","owner":{"login":"windwardline"}},{"name":"ops","archived":false,"is_template":false,"visibility":"private","default_branch":"main","owner":{"login":"windwardline"}},{"name":"windwardline","archived":false,"is_template":false,"visibility":"public","default_branch":"main","owner":{"login":"windwardline"}}]'
      elif [ "$MOCK_SCENARIO" = two_repos ]; then
        emit 200 '[{"name":"fixture","archived":false,"is_template":false,"visibility":"public","default_branch":"main","owner":{"login":"windwardline"}},{"name":"fixture2","archived":false,"is_template":false,"visibility":"public","default_branch":"main","owner":{"login":"windwardline"}}]'
      else
        emit 200 "[{\"name\":\"fixture\",\"archived\":false,\"is_template\":$template,\"visibility\":\"$visibility\",\"default_branch\":\"main\",\"owner\":{\"login\":\"windwardline\"}}]"
      fi
    fi
    ;;
  apps/github-actions)
    case "$MOCK_SCENARIO" in
      app_identity_malformed) emit 200 '{"id":"15368","slug":"github-actions","owner":{"login":"github"}}' ;;
      app_identity_refused) emit 403 '{"message":"Forbidden"}' ;;
      *) emit 200 '{"id":15368,"slug":"github-actions","owner":{"login":"github"}}' ;;
    esac
    ;;
  repos/windwardline/windwardline/contents/templates/claude-review.yml*)
    review_sha=29754dab1a014a0e69ef4a5cfd3f314ba462ff77
    [ "$MOCK_SCENARIO" = review_canonical_drift ] && review_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    [ "$MOCK_SCENARIO" = review_canonical_refused ] && { emit 403 '{"message":"Forbidden"}'; exit $?; }
    emit 200 "{\"sha\":\"$review_sha\",\"content\":\"WA==\"}"
    ;;
  repos/windwardline/windwardline/contents/templates/dependabot-auto-merge.yml*)
    emit 200 "{\"sha\":\"$canonical_sha\",\"content\":\"WA==\"}"
    ;;
  repos/windwardline/windwardline/contents/.github/workflows/fleet-osv-remediation.yml*)
    case "$MOCK_SCENARIO" in
      sweeper_missing_workflow) emit 404 '{"message":"Not Found"}' ;;
      sweeper_workflow_refused) emit 403 '{"message":"Forbidden"}' ;;
      *) emit 200 "$(content_json "$(sweeper_body)")" ;;
    esac
    ;;
  "repos/windwardline/windwardline/actions/workflows/fleet-osv-remediation.yml/runs?event=schedule&per_page=1")
    case "$MOCK_SCENARIO" in
      sweeper_no_runs) emit 200 '{"total_count":0,"workflow_runs":[]}' ;;
      sweeper_runs_refused) emit 403 '{"message":"Forbidden"}' ;;
      *)
        run_age=3600
        conclusion=success
        [ "$MOCK_SCENARIO" = sweeper_stale_run ] && run_age=259200
        [ "$MOCK_SCENARIO" = sweeper_failed_run ] && conclusion=failure
        created=$(jq -nr --argjson age "$run_age" '(now - $age) | floor | todate')
        emit 200 "{\"total_count\":1,\"workflow_runs\":[{\"id\":7,\"event\":\"schedule\",\"status\":\"completed\",\"conclusion\":\"$conclusion\",\"created_at\":\"$created\"}]}"
        ;;
    esac
    ;;
  repos/windwardline/ops/contents/credentials.tsv*)
    # $'...' so the tabs are REAL tabs. With printf '%s' they stay literal
    # backslash-t, awk -F'\t' splits nothing, and every scenario collapses to
    # "no providers" — which would have made the empty-manifest case pass for
    # the wrong reason while hiding the two that matter.
    case "$MOCK_SCENARIO" in
      eph_manifest_unreadable) emit 403 '{"message":"Forbidden"}' ;;
      eph_manifest_empty)
        emit 200 "$(content_json $'service\tprovider\tclass\n')" ;;
      eph_unregistered)
        emit 200 "$(content_json $'service\tprovider\tclass\nneon-api-key\tneon\tuser-managed\nsupabase-access-token\tsupabase\tuser-managed\nnewvendor-api-key\tnewvendor\tuser-managed\n')" ;;
      *)
        emit 200 "$(content_json $'service\tprovider\tclass\nneon-api-key\tneon\tuser-managed\nsupabase-access-token\tsupabase\tuser-managed\n')" ;;
    esac
    ;;
  repos/windwardline/windwardline/contents/templates/neon-branch-cleanup.yml*)
    if [ "$MOCK_SCENARIO" = neon_canonical_refused ]; then
      emit 403 '{"message":"Forbidden"}'
    else
      emit 200 "{\"sha\":\"$canonical_neon_sha\",\"content\":\"WA==\"}"
    fi
    ;;
  repos/windwardline/windwardline/contents/templates/steps/ci-declared-gates-step.yml*)
    if [ "$MOCK_SCENARIO" = ci_step_template_refused ]; then
      emit 403 '{"message":"Forbidden"}'
    else
      # "Z2F0ZXM=" is "gates"; the fixture ci.yml below embeds the same token.
      emit 200 '{"sha":"cccccccccccccccccccccccccccccccccccccccc","content":"Z2F0ZXM="}'
    fi
    ;;
  repos/windwardline/windwardline/contents/templates/scratch-clone.sh*)
    if [ "$MOCK_SCENARIO" = scratch_canonical_refused ]; then
      emit 403 '{"message":"Forbidden"}'
    else
      emit 200 "{\"sha\":\"$canonical_scratch_sha\",\"content\":\"WA==\"}"
    fi
    ;;
  repos/windwardline/fixture/contents/.github/workflows/ci.yml*)
    case "$MOCK_SCENARIO" in
      ci_gates_step_absent)   emit 200 '{"sha":"dddddddddddddddddddddddddddddddddddddddd","content":"bm90aGluZw=="}' ;;
      ci_gates_step_modified) emit 200 '{"sha":"dddddddddddddddddddddddddddddddddddddddd","content":"Z2F0ZQ=="}' ;;
      *)                      emit 200 '{"sha":"dddddddddddddddddddddddddddddddddddddddd","content":"Z2F0ZXM="}' ;;
    esac
    ;;
  repos/windwardline/fixture/contents/.github/workflows/dependabot-auto-merge.yml*)
    emit 200 "{\"sha\":\"$canonical_sha\",\"content\":\"WA==\"}"
    ;;
  repos/windwardline/fixture/contents/.github/workflows/neon-branch-cleanup.yml*)
    case "$MOCK_SCENARIO" in
      neon_configured_without_reaper) emit 404 '{"message":"Not Found"}' ;;
      neon_var_without_key|neon_reaper_drift|neon_ok)
        emit 200 "{\"sha\":\"$repository_neon_sha\",\"content\":\"WA==\"}" ;;
      *) emit 404 '{"message":"Not Found"}' ;;
    esac
    ;;
  repos/windwardline/fixture/actions/variables*)
    case "$MOCK_SCENARIO" in
      neon_configured_without_reaper|neon_var_without_key|neon_reaper_drift|neon_ok)
        emit 200 '{"total_count":1,"variables":[{"name":"NEON_PROJECT_ID"}]}' ;;
      *) emit 200 '{"total_count":0,"variables":[]}' ;;
    esac
    ;;
  repos/windwardline/fixture/contents/scripts/scratch-clone.sh*)
    if [ "$MOCK_SCENARIO" = scratch_copy_missing ]; then
      emit 404 '{"message":"Not Found"}'
    elif [ "$MOCK_SCENARIO" = scratch_copy_refused ]; then
      emit 403 '{"message":"Forbidden"}'
    else
      emit 200 "{\"sha\":\"$repository_scratch_sha\",\"content\":\"WA==\"}"
    fi
    ;;
  repos/windwardline/fixture/contents/.github/dependabot.yml*)
    emit 200 "$(content_json "$(dependabot_body)")"
    ;;
  repos/windwardline/fixture/contents/.github/workflows/security.yml*)
    if [ "$MOCK_SCENARIO" = malformed_required ]; then
      emit 200 '{"sha":"1111111111111111111111111111111111111111","content":"%%%"}'
    elif [ "$MOCK_SCENARIO" = truncated_required ]; then
      emit 200 '{"sha":"1111111111111111111111111111111111111111","content":"YWJjZA"}'
    else
      emit 200 "$(content_json "$(security_body)")"
    fi
    ;;
  repos/windwardline/fixture/contents/.github/workflows/claude-review.yml*)
    caller_sha=29754dab1a014a0e69ef4a5cfd3f314ba462ff77
    [ "$MOCK_SCENARIO" = review_caller_drift ] && caller_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    emit 200 "{\"sha\":\"$caller_sha\",\"content\":\"WA==\"}"
    ;;
  repos/windwardline/fixture/contents/AGENTS.md*)
    emit 200 "$(content_json "$(agents_body)")"
    ;;
  repos/windwardline/fixture/contents/CLAUDE.md*)
    claude='@AGENTS.md
'
    case "$MOCK_SCENARIO" in
      bad_claude) claude='@AGENTS.md
extra' ;;
      claude_no_lf) claude='@AGENTS.md' ;;
      claude_two_lf) claude='@AGENTS.md

' ;;
    esac
    emit 200 "$(content_json "$claude")"
    ;;
  repos/windwardline/fixture/contents/vercel.json*|repos/windwardline/fixture/contents/apps/web/vercel.json*)
    [ "$MOCK_SCENARIO" = vercel_missing ] && { emit 404 '{"message":"Not Found"}'; exit $?; }
    emit 200 "$(content_json "$(vercel_body)")"
    ;;
  repos/windwardline/fixture/contents/package.json*)
    emit 200 "$(content_json "$(package_body)")"
    ;;
  repos/windwardline/fixture/contents/package-lock.json*)
    if [ "$MOCK_SCENARIO" = no_lockfile ]; then emit 404 '{"message":"Not Found"}'; else emit 200 "$(content_json '{}')"; fi
    ;;
  repos/windwardline/fixture/contents/pnpm-lock.yaml*|repos/windwardline/fixture/contents/yarn.lock*|repos/windwardline/fixture/contents/bun.lockb*)
    emit 404 '{"message":"Not Found"}'
    ;;
  repos/windwardline/fixture/contents/.github/workflows*)
    if [ "$endpoint" = 'repos/windwardline/fixture/contents/.github/workflows?ref=main' ]; then
      emit 200 '[{"name":"ci.yml"},{"name":"security.yml"},{"name":"claude-review.yml"},{"name":"dependabot-auto-merge.yml"}]'
    else
      emit 200 "$(content_json 'fixture')"
    fi
    ;;
  repos/windwardline/fixture/contents/SECURITY.md*)
    if [ "$MOCK_SCENARIO" = security_origin_missing ]; then
      emit 200 "$(content_json 'This repository has no declared deployment.')"
    elif [ "$MOCK_SCENARIO" = security_origin_non_ascii ]; then
      # craft's real SECURITY.md carries an arrow here. Under a scheduled task
      # (LANG unset) ruby reads this as US-ASCII and String#scan raises.
      emit 200 "$(content_json 'Report via the workflow (Security → Advisories) for https://fixture.example.com')"
    else
      emit 200 "$(content_json 'This repository and the deployment at https://fixture.example.com')"
    fi
    ;;
  repos/windwardline/fixture/contents/LICENSE*)
    emit 200 "$(content_json 'fixture')"
    ;;
  repos/windwardline/fixture/branches/main)
    emit 200 '{"name":"main","commit":{"sha":"ffffffffffffffffffffffffffffffffffffffff"}}'
    ;;
  repos/windwardline/fixture/git/trees/ffffffffffffffffffffffffffffffffffffffff\?recursive=1)
    if [ "$MOCK_SCENARIO" = no_lockfile ]; then
      lock_entry=''
    elif { [ "$MOCK_SCENARIO" = nested_lockfile ] || [ "$MOCK_SCENARIO" = nested_lockfile_no_scan ] || [ "$MOCK_SCENARIO" = nested_lockfile_mismatch ]; }; then
      lock_entry=',{"path":"theme/pnpm-lock.yaml","type":"blob"}'
    else
      lock_entry=',{"path":"package-lock.json","type":"blob"}'
    fi
    emit 200 "{\"sha\":\"ffffffffffffffffffffffffffffffffffffffff\",\"truncated\":false,\"tree\":[{\"path\":\".github/workflows/ci.yml\",\"type\":\"blob\"},{\"path\":\".github/workflows/security.yml\",\"type\":\"blob\"},{\"path\":\".github/workflows/claude-review.yml\",\"type\":\"blob\"},{\"path\":\".github/workflows/dependabot-auto-merge.yml\",\"type\":\"blob\"}$lock_entry]}"
    ;;
  repos/windwardline/windwardline/git/trees/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\?recursive=1)
    if [ "$MOCK_SCENARIO" = release_action_missing ]; then
      release_paths='[{"path":"actions/verify-action-pins/action.yml","type":"blob"},{"path":"scripts/verify-action-pins.sh","type":"blob"},{"path":"scripts/actions_yaml_inspector.rb","type":"blob"},{"path":"actions/verify-live-headers/action.yml","type":"blob"}]'
    else
      release_paths='[{"path":"actions/verify-action-pins/action.yml","type":"blob"},{"path":"scripts/verify-action-pins.sh","type":"blob"},{"path":"scripts/actions_yaml_inspector.rb","type":"blob"},{"path":"actions/verify-live-headers/action.yml","type":"blob"},{"path":"actions/verify-live-headers/verify-live-headers.sh","type":"blob"}]'
    fi
    emit 200 "{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"truncated\":false,\"tree\":$release_paths}"
    ;;
  repos/windwardline/fixture/contents/netlify.toml*|repos/windwardline/fixture/contents/fly.toml*|repos/windwardline/fixture/contents/render.yaml*|repos/windwardline/fixture/contents/railway.json*|repos/windwardline/fixture/contents/osv-scanner.toml*)
    if { [ "$MOCK_SCENARIO" = empty_suppression_reason ] || [ "$MOCK_SCENARIO" = invalid_suppression_date ]; } \
      && printf '%s' "$endpoint" | grep -q osv-scanner; then
      emit 200 "$(content_json "$(suppression_body)")"
    elif [ "$MOCK_SCENARIO" = false_404_text ] && printf '%s' "$endpoint" | grep -q osv-scanner; then
      emit 403 '{"message":"Not Found while authorization was refused"}'
    else
      emit 404 '{"message":"Not Found"}'
    fi
    ;;
  repos/windwardline/fixture/rulesets\?*)
    if [ "$MOCK_SCENARIO" = ruleset_repeated_page ]; then
      page_body=$(jq -nc '[range(1;101) | {name:(if . == 1 then "main-requires-green-ci" else ("other-" + tostring) end),id:.}]')
      emit 200 "$page_body"
    elif [ "$MOCK_SCENARIO" = ruleset_duplicate_page ]; then
      if printf '%s' "$endpoint" | grep -qE '(^|[?&])page=1($|&)'; then
        page_body=$(jq -nc '[{"name":"main-requires-green-ci","id":1}] + [range(2;101) | {name:("other-" + tostring),id:.}]')
        emit 200 "$page_body"
      else
        emit 200 '[{"name":"main-requires-green-ci","id":101}]'
      fi
    else
      emit 200 '[{"name":"main-requires-green-ci","id":1}]'
    fi
    ;;
  repos/windwardline/fixture/rulesets/1)
    emit 200 "$(ruleset_response)"
    ;;
  repos/windwardline/fixture/branches\?*|repos/windwardline/fixture2/branches\?*)
    case "$MOCK_SCENARIO" in
      unlanded_branch|parked_branch|landed_branch)
        emit 200 '[{"name":"main"},{"name":"docs/stray"}]' ;;
      *) emit 200 '[{"name":"main"}]' ;;
    esac
    ;;
  repos/windwardline/fixture/compare/*)
    if [ "$MOCK_SCENARIO" = landed_branch ]; then
      emit 200 '{"ahead_by":0}'
    else
      emit 200 '{"ahead_by":3}'
    fi
    ;;
  "repos/windwardline/fixture/pulls?state=all&head="*)
    if [ "$MOCK_SCENARIO" = parked_branch ]; then
      emit 200 '[{"number":5,"state":"closed"}]'
    else
      emit 200 '[]'
    fi
    ;;
  repos/windwardline/fixture/pulls*)
    if [ "$MOCK_SCENARIO" = pr_repeated_page ]; then
      page_body=$(jq -nc '[range(1;101) | {number:.,merged_at:"2026-08-19T00:00:00Z",head:{sha:"cccccccccccccccccccccccccccccccccccccccc"},base:{ref:"main"}}]')
      emit 200 "$page_body"
    else
      emit 200 '[{"number":1,"merged_at":"2026-08-19T00:00:00Z","head":{"sha":"cccccccccccccccccccccccccccccccccccccccc"},"base":{"ref":"main"}}]'
    fi
    ;;
  repos/windwardline/fixture/actions/workflows/security.yml)
    case "$MOCK_SCENARIO" in
      workflow_disabled_manually) state=disabled_manually ;;
      workflow_disabled_inactivity) state=disabled_inactivity ;;
      *) state=active ;;
    esac
    emit 200 "{\"path\":\".github/workflows/security.yml\",\"state\":\"$state\"}"
    ;;
  repos/windwardline/fixture/actions/runs\?head_sha=cccccccccccccccccccccccccccccccccccccccc*)
    if [ "$MOCK_SCENARIO" = empty_sample ]; then
      emit 200 '{"total_count":0,"workflow_runs":[]}'
    elif [ "$MOCK_SCENARIO" = stale_status_index ] && printf '%s' "$endpoint" | grep -q 'status=completed'; then
      # GitHub's status filter can omit a completed run for minutes or longer
      # (windwardline-media#46, 2026-11-24). A checker that asks the API to
      # filter sees no CI run and reports its required check as drift.
      emit 200 '{"total_count":0,"workflow_runs":[]}'
    elif [ "$MOCK_SCENARIO" = run_in_progress_present ]; then
      emit 200 '{"total_count":3,"workflow_runs":[{"event":"pull_request","status":"completed","id":12,"path":".github/workflows/claude-review.yml"},{"event":"pull_request","status":"completed","id":9,"path":".github/workflows/ci.yml"},{"event":"pull_request","status":"in_progress","id":11,"path":".github/workflows/ci.yml"}]}'
    elif [ "$MOCK_SCENARIO" = run_repeated_page ]; then
      page_body=$(jq -nc '[range(1;101) | {event:"pull_request",status:"completed",id:.,path:".github/workflows/ci.yml"}] | {total_count:200,workflow_runs:.}')
      emit 200 "$page_body"
    elif [ "$MOCK_SCENARIO" = run_total_overflow ]; then
      emit 200 '{"total_count":1,"workflow_runs":[{"event":"pull_request","status":"completed","id":9,"path":".github/workflows/ci.yml"},{"event":"pull_request","status":"completed","id":10,"path":".github/workflows/security.yml"}]}'
    elif [ "$MOCK_SCENARIO" = incomplete_run_page ]; then
      emit 200 '{"total_count":2,"workflow_runs":[{"event":"pull_request","status":"completed","id":9,"path":".github/workflows/ci.yml"}]}'
    else
      emit 200 '{"total_count":2,"workflow_runs":[{"event":"pull_request","status":"completed","id":9,"path":".github/workflows/ci.yml"},{"event":"pull_request","status":"completed","id":12,"path":".github/workflows/claude-review.yml"}]}'
    fi
    ;;
  repos/windwardline/fixture/actions/runs/12/jobs*)
    # The advisory review failed: it still gates nothing, and the job that says
    # it ended still does.
    if [ "$MOCK_SCENARIO" = review_finished_not_a_job ]; then
      emit 200 '{"total_count":2,"jobs":[{"id":21,"name":"review / gate","status":"completed","conclusion":"success"},{"id":22,"name":"review / review","status":"completed","conclusion":"failure"}]}'
    else
      emit 200 '{"total_count":3,"jobs":[{"id":21,"name":"review / gate","status":"completed","conclusion":"success"},{"id":22,"name":"review / review","status":"completed","conclusion":"failure"},{"id":23,"name":"Review finished","status":"completed","conclusion":"success"}]}'
    fi
    ;;
  repos/windwardline/fixture/actions/runs/9/jobs*)
    if [ "$MOCK_SCENARIO" = job_repeated_page ]; then
      page_body=$(jq -nc '[range(1;101) | {id:.,name:("Job " + tostring),status:"completed",conclusion:"success"}] | {total_count:200,jobs:.}')
      emit 200 "$page_body"
    else
      emit 200 "$(jobs_body)"
    fi
    ;;
  repos/windwardline/fixture/actions/secrets*)
    if [ "$MOCK_SCENARIO" = actions_secret_repeated_page ]; then
      page_body=$(jq -nc '[range(1;101) | {name:(if . == 1 then "CLAUDE_CODE_OAUTH_TOKEN" else ("SECRET_" + tostring) end)}] | {total_count:200,secrets:.}')
      emit 200 "$page_body"
    elif [ "$MOCK_SCENARIO" = neon_key_without_var ] || [ "$MOCK_SCENARIO" = neon_reaper_drift ] || [ "$MOCK_SCENARIO" = neon_ok ]; then
      emit 200 '{"total_count":2,"secrets":[{"name":"CLAUDE_CODE_OAUTH_TOKEN"},{"name":"NEON_API_KEY"}]}'
    else
      emit 200 '{"total_count":1,"secrets":[{"name":"CLAUDE_CODE_OAUTH_TOKEN"}]}'
    fi
    ;;
  repos/windwardline/fixture/dependabot/secrets*)
    if [ "$MOCK_SCENARIO" = dependabot_secret_repeated_page ]; then
      page_body=$(jq -nc '[range(1;101) | {name:(if . == 1 then "FLEET_AUTOMERGE_APP_ID" elif . == 2 then "FLEET_AUTOMERGE_PRIVATE_KEY" else ("SECRET_" + tostring) end)}] | {total_count:200,secrets:.}')
      emit 200 "$page_body"
    elif [ "$MOCK_SCENARIO" = missing_dependabot_secret ]; then
      emit 200 '{"total_count":1,"secrets":[{"name":"FLEET_AUTOMERGE_APP_ID"}]}'
    else
      emit 200 '{"total_count":2,"secrets":[{"name":"FLEET_AUTOMERGE_APP_ID"},{"name":"FLEET_AUTOMERGE_PRIVATE_KEY"}]}'
    fi
    ;;
  repos/windwardline/fixture/vulnerability-alerts)
    emit 204 ''
    ;;
  repos/windwardline/fixture/automated-security-fixes)
    emit 200 '{"enabled":true}'
    ;;
  repos/windwardline/fixture)
    case "$MOCK_SCENARIO" in
      refused_required) emit 403 '{"message":"Not Found text in a refusal"}' ;;
      rate_limited) emit 429 '{"message":"secondary rate limit"}' ;;
      server_error) emit 500 '{"message":"Server Error"}' ;;
      transport_error) exit 1 ;;
      transport_cut)
        [ "$(grep -cxF 'api --include repos/windwardline/fixture' "$MOCK_LOG")" -le 2 ] && { emit 200 '{'; exit 1; }
        emit 200 '{"allow_auto_merge":true,"delete_branch_on_merge":true}'
        ;;
      transport_blip)
        [ "$(grep -cxF 'api --include repos/windwardline/fixture' "$MOCK_LOG")" -le 2 ] && exit 1
        emit 200 '{"allow_auto_merge":true,"delete_branch_on_merge":true}'
        ;;
      empty_required) emit 200 '' ;;
      malformed_json) emit 200 '{' ;;
      branch_deletion_off) emit 200 '{"allow_auto_merge":true,"delete_branch_on_merge":false}' ;;
      *) emit 200 '{"allow_auto_merge":true,"delete_branch_on_merge":true}' ;;
    esac
    ;;
  repos/windwardline/windwardline/contents/FLEET.md*)
    emit 200 "$(content_json "$(cat "$FLEET_MD_LOCAL")")"
    ;;
  repos/windwardline/levelflow-cloud/contents/docs/HANDOFF.md*)
    emit 200 "$(content_json "$(handoff_body)")"
    ;;
  repos/windwardline/levelflow-cloud)
    emit 200 '{"name":"levelflow-cloud","archived":false,"default_branch":"main"}'
    ;;
  repos/windwardline/levelflow-cloud/branches/main)
    emit 200 '{"name":"main","commit":{"sha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"}}'
    ;;
  repos/windwardline/ops|repos/windwardline/second-look|repos/windwardline/windwardline)
    repo_name=${endpoint##*/}
    [ "$MOCK_SCENARIO" = registered_repo_missing ] && [ "$repo_name" = ops ] \
      && { emit 404 '{"message":"Not Found"}'; exit $?; }
    default_branch=main
    [ "$MOCK_SCENARIO" = registered_missing_default ] && [ "$repo_name" = ops ] \
      && { emit 200 '{"name":"ops","archived":false}'; exit $?; }
    emit 200 "{\"name\":\"$repo_name\",\"archived\":false,\"default_branch\":\"$default_branch\"}"
    ;;
  repos/windwardline/ops/branches/*|repos/windwardline/second-look/branches/*|repos/windwardline/windwardline/branches/*)
    repo_and_branch=${endpoint#repos/windwardline/}
    repo_name=${repo_and_branch%%/*}
    encoded_branch=${endpoint##*/}
    branch_name=$encoded_branch
    [ "$MOCK_SCENARIO" = registered_branch_malformed ] && [ "$repo_name" = ops ] \
      && { emit 200 "{\"name\":\"$branch_name\",\"commit\":{\"sha\":\"short\"}}"; exit $?; }
    emit 200 "{\"name\":\"$branch_name\",\"commit\":{\"sha\":\"dddddddddddddddddddddddddddddddddddddddd\"}}"
    ;;
  repos/windwardline/ops/git/trees/dddddddddddddddddddddddddddddddddddddddd\?recursive=1|repos/windwardline/second-look/git/trees/dddddddddddddddddddddddddddddddddddddddd\?recursive=1)
    tree='[]'
    emit 200 "{\"sha\":\"dddddddddddddddddddddddddddddddddddddddd\",\"truncated\":false,\"tree\":$tree}"
    ;;
  repos/windwardline/windwardline/git/trees/dddddddddddddddddddddddddddddddddddddddd\?recursive=1)
    # A workflow template that carries a third-party pin, and a step template
    # that carries none: only the first obliges Dependabot coverage.
    emit 200 '{"sha":"dddddddddddddddddddddddddddddddddddddddd","truncated":false,"tree":[{"path":"templates/dependabot-auto-merge.yml","type":"blob","sha":"5555555555555555555555555555555555555555"},{"path":"templates/steps/ci-declared-gates-step.yml","type":"blob","sha":"6666666666666666666666666666666666666666"}]}'
    ;;
  repos/windwardline/windwardline/git/blobs/5555555555555555555555555555555555555555)
    emit 200 "$(content_json 'jobs:
  lane:
    steps:
      - uses: actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0')"
    ;;
  repos/windwardline/windwardline/git/blobs/6666666666666666666666666666666666666666)
    emit 200 "$(content_json '- name: Declared gates
  run: true')"
    ;;
  repos/windwardline/windwardline/contents/.github/dependabot.yml*)
    case "$MOCK_SCENARIO" in
      template_dependabot_missing) emit 404 '{"message":"Not Found"}' ;;
      template_dir_uncovered) emit 200 "$(content_json 'version: 2
updates:
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7')" ;;
      template_cooldown_short) emit 200 "$(content_json 'version: 2
updates:
  - package-ecosystem: github-actions
    directories: ["/", "/templates"]
    schedule:
      interval: weekly
    cooldown:
      default-days: 3')" ;;
      *) emit 200 "$(content_json 'version: 2
updates:
  - package-ecosystem: github-actions
    directories: ["/", "/templates"]
    schedule:
      interval: weekly
    cooldown:
      default-days: 7')" ;;
    esac
    ;;
  repos/windwardline/*/contents/.github/workflows/ci.yml*|repos/windwardline/*/contents/.github/workflows/security.yml*)
    emit 404 '{"message":"Not Found"}'
    ;;
  *)
    printf 'unhandled gh endpoint: %s\n' "$endpoint" >&2
    exit 96
    ;;
esac
MOCK_GH
chmod +x "$TMP/bin/gh"

standard() {
  case "$1" in
    duplicate_heading)
      cat <<'MD'
# Standard
### The cycle
1. **FIND.** Evidence.
2. **REFUTE.** Evidence.
3. **VERIFY YOURSELF.** Evidence.
4. **FIX durably.** Evidence.
5. **RE-RANK the sequence.** Evidence.
6. **TEST.** Evidence.
7. **UPDATE.** Evidence.
8. **REPORT.** Evidence.
### Delivery discipline
### The cycle
1. **FIND.** Duplicate.
MD
      ;;
    inexact_heading)
      cat <<'MD'
# Standard
### The cycle rewritten
1. **FIND.** Evidence.
2. **REFUTE.** Evidence.
3. **VERIFY YOURSELF.** Evidence.
4. **FIX durably.** Evidence.
5. **RE-RANK the sequence.** Evidence.
6. **TEST.** Evidence.
7. **UPDATE.** Evidence.
8. **REPORT.** Evidence.
### Delivery discipline
MD
      ;;
    wrapped_label)
      cat <<'MD'
# Standard
### The cycle
1. **FIND
   MORE.** Evidence.
2. **REFUTE.** Evidence.
3. **VERIFY YOURSELF.** Evidence.
4. **FIX durably.** Evidence.
5. **RE-RANK the sequence.** Evidence.
6. **TEST.** Evidence.
7. **UPDATE.** Evidence.
8. **REPORT.** Evidence.
### Delivery discipline
MD
      ;;
    ambiguous_label)
      cat <<'MD'
# Standard
### The cycle
1. **FIND / REFUTE.** Evidence.
2. **REFUTE.** Evidence.
3. **VERIFY YOURSELF.** Evidence.
4. **FIX durably.** Evidence.
5. **RE-RANK the sequence.** Evidence.
6. **TEST.** Evidence.
7. **UPDATE.** Evidence.
8. **REPORT.** Evidence.
### Delivery discipline
MD
      ;;
    *)
      cat <<'MD'
# Standard
### The cycle
1. **FIND.** Evidence.
2. **REFUTE.** Evidence.
3. **VERIFY YOURSELF.** Evidence.
4. **FIX durably.** Evidence.
5. **RE-RANK the sequence.** Evidence.
6. **TEST.** Evidence.
7. **UPDATE.** Evidence.
8. **REPORT.** Evidence.
### Delivery discipline
MD
      ;;
  esac
  cat <<'MD'
- **Enumerate the gates; never count them.** Evidence.
- **Stage explicit paths. Never `git add -A`.** Evidence.
- **Validate before mutating.** Evidence.
- **Preserve standing claims.** Evidence.
- **Derive populations; do not curate them.** Evidence.
- **A harness failure must never read as the subject refusing.** Evidence.
### Operational completion and artifact rules
- **Then:** Continue.
- **No model identifiers.** Evidence.
MD
  cat <<'MD'
## Repository visibility
| Repo | Why |
|---|---|
| `ops` | Private |
| `second-look` | Private |
## Held repos
| Repo | Behind |
|---|---|
MD
  case "$1" in
    contact_held|contact_hold_only_in_doc) printf '| `fixture` | contact addresses |\n' ;;
  esac
  cat <<'MD'
## Exceptions register
| Repo | Exception |
|---|---|
| `windwardline` | No deployment |
MD
  # The Exceptions register's conditional row must close BEFORE the next heading
  # opens, or it lands in the wrong section and every register comparison fails.
  if [ "$1" != register_mismatch ]; then
    cat <<'MD'
| `ops` | No deployment |
MD
  fi
  cat <<'MD'
## Ephemeral resource register
| Provider | Creates on its own | Reaped by |
|---|---|---|
| `neon` | preview database per deployment | neon-branch-cleanup.yml |
| `supabase` | preview and persistent branches | required before branching is enabled |
MD
  if [ "$1" = eph_stale ]; then
    cat <<'MD'
| `goneaway` | nothing any more | the provider left |
MD
  fi
}

passes=0
failures=0
# The checker waits these seconds between retries of an unanswered read.
export FLEET_RETRY_DELAYS='0 0 0'
CASE_FILTER=${CASE_FILTER:-}

run_with_timeout() {
  ruby -rtimeout -e '
    seconds = Integer(ENV.fetch("FLEET_TEST_TIMEOUT", "90"))
    pid = Process.spawn(*ARGV, pgroup: true)
    status = nil
    begin
      Timeout.timeout(seconds) { _waited, status = Process.wait2(pid) }
    rescue Timeout::Error
      warn "test subject exceeded #{seconds}s; terminating process group"
      begin
        Process.kill("TERM", -pid)
      rescue Errno::ESRCH
      end
      begin
        Process.wait(pid)
      rescue Errno::ECHILD
      end
      exit 124
    end
    exit(status.exitstatus || 128 + status.termsig)
  ' "$@"
}

# run_case queues a case; collect_cases prints results in order. Each case is one
# independent run of the checker, so they go JOBS at a time, gated by tokens in a
# pipe because bash 3.2 has no `wait -n`. A case that leaves no result failed.
JOBS=${FLEET_TEST_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}
QUEUED=""
mkfifo "$TMP/slots"
exec 9<>"$TMP/slots"
for ((slot = 0; slot < JOBS; slot++)); do printf '.' >&9; done

run_case() {
  if [ -n "$CASE_FILTER" ]; then
    case "$1" in *"$CASE_FILTER"*) ;; *) return ;; esac
  fi
  case " $QUEUED " in *" $1 "*) printf 'duplicate case name: %s\n' "$1" >&2; exit 2 ;; esac
  QUEUED="$QUEUED $1"
  IFS= read -r -n 1 -u 9 _
  { run_case_now "$@" >"$TMP/partial-$1" 2>&1; mv "$TMP/partial-$1" "$TMP/result-$1"; printf '.' >&9; } &
}

run_case_now() {
  name=$1
  scenario=$2
  expected_rc=$3
  pattern=$4
  standard "$scenario" >"$TMP/standard-$name.md"
  : >"$TMP/log-$name"
  PATH="$TMP/bin:$PATH" \
    MOCK_SCENARIO="$scenario" \
    MOCK_LOG="$TMP/log-$name" \
    MOCK_SUBJECT="$TMP/subject" MOCK_CHECKOUT="$ROOT" \
    FLEET_MD_LOCAL="$TMP/standard-$name.md" \
    run_with_timeout bash "$TMP/subject/scripts/fleet-conformance.sh" >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq "$expected_rc" ] && grep -qE "$pattern" "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
  else
    printf 'not ok - %s (expected rc=%s /%s/, got rc=%s)\n' "$name" "$expected_rc" "$pattern" "$rc"
    sed -n '1,100p' "$TMP/out-$name" | sed 's/^/  /'
  fi
}

collect_cases() {
  local queued
  wait
  for queued in $QUEUED; do
    if [ -s "$TMP/result-$queued" ]; then
      cat "$TMP/result-$queued"
    else
      printf 'not ok - %s (left no result)\n' "$queued"
    fi
    if [ -s "$TMP/result-$queued" ] && [ "$(head -1 "$TMP/result-$queued")" = "ok - $queued" ]; then
      passes=$((passes + 1))
    else
      failures=$((failures + 1))
    fi
  done
  QUEUED=""
}

run_locale_independence_case() {
  name=non-ascii-security-md-survives-unset-locale
  if [ -n "$CASE_FILTER" ]; then
    case "$name" in *"$CASE_FILTER"*) ;; *) return ;; esac
  fi
  standard valid >"$TMP/standard-$name.md"
  : >"$TMP/log-$name"
  # The locale is cleared deliberately. Run this under a UTF-8 shell without
  # clearing it and the case passes whether or not the fix is present, which
  # is a test that cannot fail.
  # A subshell, not env(1): run_with_timeout is a shell function and env cannot
  # invoke one. The first draft of this test used env, got exit 127, and passed
  # anyway because 127 is not 2 — a test that examined nothing.
  (
    unset LANG LC_ALL LC_CTYPE
    PATH="$TMP/bin:$PATH" \
    MOCK_SCENARIO=security_origin_non_ascii \
    MOCK_LOG="$TMP/log-$name" \
    MOCK_SUBJECT="$TMP/subject" MOCK_CHECKOUT="$ROOT" \
    FLEET_MD_LOCAL="$TMP/standard-$name.md" \
    run_with_timeout bash "$TMP/subject/scripts/fleet-conformance.sh"
  ) >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -ne 2 ] && [ "$rc" -ne 127 ] \
    && grep -q 'REPO' "$TMP/out-$name" \
    && ! grep -qE 'invalid byte sequence|could not be derived unambiguously' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (non-ASCII SECURITY.md must not abort the audit; rc=%s)\n' "$name" "$rc"
    sed -n '1,60p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

run_no_graphql_case() {
  name=no-graphql
  standard valid >"$TMP/standard-$name.md"
  : >"$TMP/log-$name"
  PATH="$TMP/bin:$PATH" \
    MOCK_SCENARIO=valid \
    MOCK_LOG="$TMP/log-$name" \
    MOCK_SUBJECT="$TMP/subject" MOCK_CHECKOUT="$ROOT" \
    FLEET_MD_LOCAL="$TMP/standard-$name.md" \
    bash "$TMP/subject/scripts/fleet-conformance.sh" >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ] && ! grep -qE '^(repo|pr) ' "$TMP/log-$name" \
    && ! grep -qE 'gh (repo|pr) list' "$ROOT/scripts/fleet-conformance.sh" "$ROOT/scripts/verify-action-pins.sh"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (GraphQL-backed gh command observed or rc=%s)\n' "$name" "$rc"
    grep -E '^(repo|pr) ' "$TMP/log-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

# An unanswered read is asked four times. An answer, a refusal included, is final.
run_read_attempts_case() {
  local scenario expected name rc attempts
  while read -r scenario expected; do
    name="read-attempts-$scenario"
    standard "$scenario" >"$TMP/standard-$name.md"
    : >"$TMP/log-$name"
    PATH="$TMP/bin:$PATH" \
      MOCK_SCENARIO="$scenario" \
      MOCK_LOG="$TMP/log-$name" \
      MOCK_SUBJECT="$TMP/subject" MOCK_CHECKOUT="$ROOT" \
      FLEET_MD_LOCAL="$TMP/standard-$name.md" \
      run_with_timeout bash "$TMP/subject/scripts/fleet-conformance.sh" >"$TMP/out-$name" 2>&1
    rc=$?
    attempts=$(grep -cxF 'api --include repos/windwardline/fixture' "$TMP/log-$name")
    if [ "$rc" -eq 2 ] && [ "$attempts" -eq "$expected" ]; then
      printf 'ok - %s\n' "$name"
      passes=$((passes + 1))
    else
      printf 'not ok - %s (expected rc=2 after %s attempts, got rc=%s after %s)\n' "$name" "$expected" "$rc" "$attempts"
      failures=$((failures + 1))
    fi
  done <<'CASES'
transport_error 4
refused_required 1
rate_limited 1
server_error 1
CASES
}

run_snapshot_case() {
  name=single-immutable-snapshot
  standard valid >"$TMP/standard-$name.md"
  : >"$TMP/log-$name"
  PATH="$TMP/bin:$PATH" \
    MOCK_SCENARIO=valid \
    MOCK_LOG="$TMP/log-$name" \
    MOCK_SUBJECT="$TMP/subject" MOCK_CHECKOUT="$ROOT" \
    FLEET_MD_LOCAL="$TMP/standard-$name.md" \
    run_with_timeout bash "$TMP/subject/scripts/fleet-conformance.sh" >"$TMP/out-$name" 2>&1
  rc=$?
  branch_reads=$(grep -c 'repos/windwardline/fixture/branches/main' "$TMP/log-$name" || true)
  enumeration_reads=$(grep -c 'user/repos?affiliation=owner' "$TMP/log-$name" || true)
  pin_manifest_calls=$(grep -c '^pin-auditor --snapshot-manifest - 1$' "$TMP/log-$name" || true)
  expected_manifest=$'fixture\tffffffffffffffffffffffffffffffffffffffff'
  actual_manifest=$(cat "$TMP/log-$name.pin-manifest" 2>/dev/null || true)
  bad_content_refs=$(awk '/contents\// && $0 !~ /\?ref=[0-9a-f]{40}([[:space:]]|$)/ { print }' "$TMP/log-$name")
  if [ "$rc" -eq 0 ] && [ "$branch_reads" -eq 1 ] && [ "$enumeration_reads" -eq 1 ] \
    && [ "$pin_manifest_calls" -eq 1 ] && [ "$actual_manifest" = "$expected_manifest" ] \
    && [ -z "$bad_content_refs" ] \
    && ! grep -q 'ref=main' "$TMP/log-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (rc=%s, fixture branch reads=%s, enumerations=%s, pin manifests=%s; every audit must share one exact snapshot)\n' \
      "$name" "$rc" "$branch_reads" "$enumeration_reads" "$pin_manifest_calls"
    [ "$actual_manifest" = "$expected_manifest" ] \
      || printf '  pin manifest: %q (expected %q)\n' "$actual_manifest" "$expected_manifest"
    [ -z "$bad_content_refs" ] || printf '%s\n' "$bad_content_refs" | sed 's/^/  /'
    sed -n '1,100p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

run_template_universal_case() {
  name=template-universal-passes
  standard valid >"$TMP/standard-$name.md"
  : >"$TMP/log-$name"
  PATH="$TMP/bin:$PATH" \
    MOCK_SCENARIO=template_repo \
    MOCK_LOG="$TMP/log-$name" \
    MOCK_SUBJECT="$TMP/subject" MOCK_CHECKOUT="$ROOT" \
    FLEET_MD_LOCAL="$TMP/standard-$name.md" \
    bash "$TMP/subject/scripts/fleet-conformance.sh" >"$TMP/out-$name" 2>&1
  rc=$?
  rows=$(grep -cE '^fixture[[:space:]]+✓' "$TMP/out-$name")
  if [ "$rc" -eq 0 ] && [ "$rows" -eq 2 ] \
    && grep -q 'Dependency scan cadence conformant — 1 live scan repo' "$TMP/out-$name" \
    && grep -q 'Visibility conformant' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (expected main + universal rows and scan/visibility coverage; rc=%s rows=%s)\n' "$name" "$rc" "$rows"
    sed -n '1,120p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

run_pin_auditor_scope_case() {
  name=pin-auditor-local-path-scope
  root="$TMP/pin-scope"
  mkdir -p "$root/.github/workflows/nested" "$root/templates/nested"
  printf '%s\n' 'name: Top level' 'on: workflow_dispatch' 'jobs: {}' >"$root/.github/workflows/top.yml"
  printf '%s\n' 'name: Nested docs example' 'uses: actions/checkout@v4' >"$root/.github/workflows/nested/example.yml"
  printf '%s\n' 'name: Nested template example' 'uses: actions/checkout@v4' >"$root/templates/nested/example.yml"
  TMPDIR="$TMP" bash "$ROOT/scripts/verify-action-pins.sh" --local "$root" >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 2 ] && grep -q 'Scanned 1 workflow file' "$TMP/out-$name" \
    && grep -q 'classified zero third-party refs' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (nested examples must be ignored without allowing a vacuous pass; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-local-actions-remain-recursive
  mkdir -p "$root/.github/actions/nested"
  printf '%s\n' 'name: Nested action' 'runs:' '  using: composite' '  steps:' '    - uses: actions/checkout@v4' >"$root/.github/actions/nested/action.yml"
  TMPDIR="$TMP" bash "$ROOT/scripts/verify-action-pins.sh" --local "$root" >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'pin-unpinned:actions/checkout@v4' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (nested composite actions must remain audited; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-local-repo-actions-remain-recursive
  mkdir -p "$root/actions/nested"
  printf '%s\n' 'name: Repo action' 'runs:' '  using: composite' '  steps:' '    - uses: actions/setup-node@v4' >"$root/actions/nested/action.yml"
  TMPDIR="$TMP" bash "$ROOT/scripts/verify-action-pins.sh" --local "$root" >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'pin-unpinned:actions/setup-node@v4' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (actions/**/action.yml must be audited; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

run_pin_auditor_failure_cases() {
  local name rc fixture_bin fixture_root cache_root

  name=pin-auditor-local-enumeration-failure-is-incomplete
  fixture_root="$TMP/pin-find-root"
  fixture_bin="$TMP/pin-find-bin"
  mkdir -p "$fixture_root/.github/workflows" "$fixture_bin"
  printf '%s\n' 'name: Empty fixture' 'on: workflow_dispatch' 'jobs: {}' \
    >"$fixture_root/.github/workflows/fixture.yml"
  cat >"$fixture_bin/find" <<'PIN_FIND'
#!/bin/bash
printf '%s\n' "$FIND_FIXTURE_FILE"
exit 1
PIN_FIND
  chmod +x "$fixture_bin/find"
  PATH="$fixture_bin:$PATH" FIND_FIXTURE_FILE="$fixture_root/.github/workflows/fixture.yml" \
    TMPDIR="$TMP" bash "$ROOT/scripts/verify-action-pins.sh" --local "$fixture_root" \
    >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 2 ] && grep -qE 'enumerat|find|incomplete|could not' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (failed local file enumeration must be incomplete; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-multiple-flow-uses-cannot-pass
  fixture_root="$TMP/pin-flow-root"
  fixture_bin="$TMP/pin-flow-bin"
  mkdir -p "$fixture_root/.github/workflows" "$fixture_bin"
  printf '%s\n' \
    'name: Flow pins' \
    'on: push' \
    'jobs:' \
    '  audit:' \
    '    runs-on: ubuntu-latest' \
    '    steps: [{uses: actions/setup-node@v4}, {uses: windwardline/internal@main}]' \
    >"$fixture_root/.github/workflows/flow.yml"
  TMPDIR="$TMP" bash "$ROOT/scripts/verify-action-pins.sh" --local "$fixture_root" \
    >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 1 ] && grep -qE 'pin-(unpinned|multiple|ambiguous)' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (multiple uses keys on one line cannot hide a ref; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-quoted-uses-key-cannot-pass
  fixture_root="$TMP/pin-quoted-key-root"
  mkdir -p "$fixture_root/.github/workflows"
  printf '%s\n' \
    'name: Quoted key' \
    'on: push' \
    'jobs:' \
    '  audit:' \
    '    runs-on: ubuntu-latest' \
    '    steps:' \
    '      - "uses": actions/checkout@v4' \
    >"$fixture_root/.github/workflows/quoted.yml"
  TMPDIR="$TMP" bash "$ROOT/scripts/verify-action-pins.sh" --local "$fixture_root" \
    >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'pin-unpinned:actions/checkout@v4' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (quoted uses key cannot hide a ref; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-comment-punctuation-is-exact
  fixture_root="$TMP/pin-punctuation-root"
  fixture_bin="$TMP/pin-punctuation-bin"
  mkdir -p "$fixture_root/.github/workflows" "$fixture_bin"
  printf '%s\n' \
    'name: Punctuated pin comment' \
    'on: workflow_dispatch' \
    'jobs:' \
    '  pin:' \
    '    runs-on: ubuntu-latest' \
    '    steps:' \
    '      - uses: actions/checkout@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0}, explanation' \
    >"$fixture_root/.github/workflows/pin.yml"
  cat >"$fixture_bin/git" <<'PIN_PUNCTUATION_GIT'
#!/bin/bash
[ "${1:-}" = ls-remote ] || exit 97
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v1.0.0\n'
PIN_PUNCTUATION_GIT
  chmod +x "$fixture_bin/git"
  PATH="$fixture_bin:$PATH" TMPDIR="$TMP" \
    bash "$ROOT/scripts/verify-action-pins.sh" --local "$fixture_root" >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'pin-comment-wrong:actions/checkout#v1.0.0},' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (comment punctuation must not be normalized away; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-malformed-tree-is-incomplete
  fixture_bin="$TMP/pin-tree-bin"
  mkdir -p "$fixture_bin"
  ln -s /usr/bin/true "$fixture_bin/sleep"
  cat >"$fixture_bin/gh" <<'PIN_TREE_GH'
#!/bin/bash
case "$*" in
  'api repos/windwardline/fixture') printf '%s\n' '{"default_branch":"main"}' ;;
  'api repos/windwardline/fixture/git/trees/main?recursive=1') printf '%s\n' '{}' ;;
  *) printf 'unexpected gh call: %s\n' "$*" >&2; exit 97 ;;
esac
PIN_TREE_GH
  chmod +x "$fixture_bin/gh"
  PATH="$fixture_bin:$PATH" TMPDIR="$TMP" \
    bash "$ROOT/scripts/verify-action-pins.sh" --repo fixture >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 2 ] && grep -qE 'tree.*(shape|malformed|could not)|audit.*could not' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (malformed successful tree response must be incomplete; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-malformed-content-is-incomplete
  fixture_bin="$TMP/pin-content-bin"
  mkdir -p "$fixture_bin"
  ln -s /usr/bin/true "$fixture_bin/sleep"
  cat >"$fixture_bin/gh" <<'PIN_CONTENT_GH'
#!/bin/bash
case "$*" in
  'api repos/windwardline/fixture') printf '%s\n' '{"default_branch":"main"}' ;;
  'api repos/windwardline/fixture/git/trees/main?recursive=1')
    printf '%s\n' '{"truncated":false,"tree":[{"path":".github/workflows/ci.yml","type":"blob"}]}' ;;
  'api repos/windwardline/fixture/contents/.github/workflows/ci.yml?ref=main')
    printf '%s\n' '{"content":"bmFtZTogeAo="}' '{' ;;
  *) printf 'unexpected gh call: %s\n' "$*" >&2; exit 97 ;;
esac
PIN_CONTENT_GH
  chmod +x "$fixture_bin/gh"
  PATH="$fixture_bin:$PATH" TMPDIR="$TMP" \
    bash "$ROOT/scripts/verify-action-pins.sh" --repo fixture >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 2 ] && grep -qE 'content|decode|malformed|audit.*could not' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (partially parseable content response must be incomplete; rc=%s)\n' "$name" "$rc"
    sed -n '1,80p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi

  name=pin-auditor-refresh-failure-is-incomplete
  fixture_root="$TMP/pin-refresh-root"
  fixture_bin="$TMP/pin-refresh-bin"
  cache_root="$TMP/pin-refresh-cache"
  mkdir -p "$fixture_root/.github/workflows" "$fixture_bin" "$cache_root"
  printf '%s\n' \
    'name: Pin refresh' \
    'on: workflow_dispatch' \
    'jobs:' \
    '  pin:' \
    '    runs-on: ubuntu-latest' \
    '    steps:' \
    '      - uses: actions/checkout@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v9.9.9' \
    >"$fixture_root/.github/workflows/pin.yml"
cat >"$fixture_bin/git" <<'PIN_REFRESH_GIT'
#!/bin/bash
[ "${1:-}" = ls-remote ] || exit 97
state=${0%/*}/git-state
if [ ! -e "$state" ]; then
  printf 'seen\n' >"$state"
  printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\trefs/tags/v1.0.0\n'
  exit 0
fi
exit 1
PIN_REFRESH_GIT
  chmod +x "$fixture_bin/git"
  PATH="$fixture_bin:$PATH" TMPDIR="$cache_root" \
    bash "$ROOT/scripts/verify-action-pins.sh" --local "$fixture_root" >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 2 ] && grep -qE 'tag lookup failed|AUDIT INCOMPLETE' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (failed forced tag refresh must be incomplete; rc=%s)\n' "$name" "$rc"
    sed -n '1,100p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

run_pin_auditor_git_tree_case() {
  name=pin-auditor-git-tree-is-immutable
  fixture_root="$TMP/pin-git-tree-root"
  fixture_bin="$TMP/pin-git-tree-bin"
  real_git=$(command -v git)
  mkdir -p "$fixture_root/.github/workflows" "$fixture_bin"
  "$real_git" -C "$fixture_root" init -q
  printf '%s\n' \
    'name: Immutable pin source' \
    'on: workflow_dispatch' \
    'jobs:' \
    '  pin:' \
    '    runs-on: ubuntu-latest' \
    '    steps:' \
    '      - uses: actions/checkout@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa # v1.0.0' \
    >"$fixture_root/.github/workflows/pin.yml"
  "$real_git" -C "$fixture_root" add .github/workflows/pin.yml
  "$real_git" -C "$fixture_root" -c user.name=Test -c user.email=test@example.com commit -qm good
  good_sha=$("$real_git" -C "$fixture_root" rev-parse HEAD)
  printf '%s\n' \
    'name: Mutated pin source' \
    'on: workflow_dispatch' \
    'jobs:' \
    '  pin:' \
    '    runs-on: ubuntu-latest' \
    '    steps:' \
    '      - uses: actions/checkout@v4' \
    >"$fixture_root/.github/workflows/pin.yml"
  "$real_git" -C "$fixture_root" add .github/workflows/pin.yml
  "$real_git" -C "$fixture_root" -c user.name=Test -c user.email=test@example.com commit -qm bad
  bad_sha=$("$real_git" -C "$fixture_root" rev-parse HEAD)
  "$real_git" -C "$fixture_root" replace "$good_sha" "$bad_sha"
  {
    printf '%s\n' '#!/bin/bash'
    printf '%s\n' 'if [ "${1:-}" = ls-remote ]; then'
    printf '%s\n' '  printf "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\trefs/tags/v1.0.0\\n"'
    printf '%s\n' '  exit 0'
    printf '%s\n' 'fi'
    printf 'exec %q "$@"\n' "$real_git"
  } >"$fixture_bin/git"
  chmod +x "$fixture_bin/git"
  PATH="$fixture_bin:$PATH" TMPDIR="$TMP" \
    bash "$ROOT/scripts/verify-action-pins.sh" --git-tree "$fixture_root" "$good_sha" \
    >"$TMP/out-$name" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ] && grep -q 'All action pin comments name the tag' "$TMP/out-$name"; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (audit must read the exact commit, ignoring worktree and replacement refs; rc=%s)\n' "$name" "$rc"
    sed -n '1,100p' "$TMP/out-$name" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}

run_case valid-fixture valid 0 'Fleet conformant'
run_case template-repo-included template_repo 0 'fixture[[:space:]]+✓'
run_case template-pins-covered valid 0 'Template pins follow Dependabot — github-actions lane covers / /templates'
run_case template-dependabot-missing-cannot-pass template_dependabot_missing 1 'template-pins:dependabot-missing'
run_case template-dir-uncovered-cannot-pass template_dir_uncovered 1 'template-pins:uncovered:/templates'
run_case template-cooldown-short-cannot-pass template_cooldown_short 1 'template-pins:cooldown-3days'
run_case internal-visibility-cannot-pass internal_visibility 1 'visibility:.*internal|visibility.*INTERNAL'
run_case branch-deletion-off-cannot-pass branch_deletion_off 1 'delete-branch-on-merge:off'
run_case unlanded-branch-cannot-pass unlanded_branch 1 'unlanded-branch:docs/stray'
run_case parked-branch-with-closed-pr-passes parked_branch 0 'Unlanded branches conformant'
run_case branch-not-ahead-passes landed_branch 0 'Unlanded branches conformant'
run_case required-refusal-aborts refused_required 2 'HTTP 403|refused'
run_case rate-limit-aborts rate_limited 2 'HTTP 429|refused'
run_case server-error-aborts server_error 2 'HTTP 500|refused'
run_case transport-error-aborts transport_error 2 'no parseable HTTP status|could not be read'
run_case dropped-read-is-retried transport_blip 0 'Fleet conformant'
run_case cut-body-is-retried transport_cut 0 'Fleet conformant'
run_case false-404-text-aborts false_404_text 2 'HTTP 403|refused'
run_case empty-required-body-aborts empty_required 2 'empty required body'
run_case malformed-required-json-aborts malformed_json 2 'malformed JSON'
run_case malformed-required-body-aborts malformed_required 2 'malformed|decode|empty'
run_case truncated-base64-body-aborts truncated_required 2 'malformed|decode|base64'
run_case duplicate-cycle-heading-aborts duplicate_heading 2 'exactly one.*The cycle|heading'
run_case inexact-cycle-heading-aborts inexact_heading 2 'exactly one.*The cycle|heading'
run_case wrapped-cycle-label-aborts wrapped_label 2 'label|wrapped|parse'
run_case ambiguous-cycle-label-aborts ambiguous_label 2 'label|ambiguous|parse'
run_case cycle-steps-use-token-boundaries cycle_prefix 1 'converge-order:FIX|cycle:FIX'
run_case handoff-cycle-is-structural handoff_prose_only 1 'HANDOFF.md-6b:.*cycle'
run_case handoff-delivery-rules-are-bullets handoff_delivery_prose_only 1 'HANDOFF.md-6b:.*delivery'
run_case handoff-fence-needs-real-closer handoff_fake_closer 1 'HANDOFF.md-6b:.*prompt-fence-structure'
run_case handoff-commented-prompt-is-not-executable handoff_commented_prompt 1 'HANDOFF.md-6b:.*prompt-fence-structure'
run_case remote-template-is-canonical remote_template 0 'Fleet conformant'
run_case canonical-template-survives-two-repo-loop two_repos 0 'fixture2[[:space:]]+✓'
run_case scratch-copy-must-exist scratch_copy_missing 1 'missing:scratch-clone.sh'
run_case scratch-copy-must-match-template scratch_copy_drift 1 'scratch-clone:differs-from-template'
run_case scratch-copy-refusal-is-incomplete scratch_copy_refused 2 'scratch-clone.sh.*HTTP 403|refused'
run_case scratch-template-refusal-is-incomplete scratch_canonical_refused 2 'scratch-clone template.*HTTP 403|refused'

# Neon preview-branch reaper. Each half of the NEON_PROJECT_ID / NEON_API_KEY
# pair is worse alone than neither: a variable without a key reaps nothing while
# reporting healthy, and a key without a variable is a live credential with no
# consumer. Byte-identity is checked wherever the file exists because a seeded
# copy edited into a no-op is the failure the workflow exists to prevent.
run_case neon-configured-repo-must-carry-reaper neon_configured_without_reaper 1 'neon:configured-without-reaper'
run_case neon-project-id-without-api-key neon_var_without_key 1 'neon:project-id-without-api-key'
run_case neon-api-key-without-project-id neon_key_without_var 1 'neon:api-key-without-project-id'
run_case neon-reaper-must-match-template neon_reaper_drift 1 'neon-reaper:differs-from-template'
run_case neon-template-refusal-is-incomplete neon_canonical_refused 2 'neon reaper template.*HTTP 403|refused'
run_case neon-fully-configured-is-clean neon_ok 0 'Fleet conformant'

# Ephemeral resource register. The population is derived from ops/credentials.tsv,
# so a provider adopted without a register row fails, a row whose provider left
# fails, and a manifest that cannot be read is INCOMPLETE rather than a pass —
# a register compared against nothing would otherwise be green for the wrong
# reason. This is the check that will be waiting for a vendor nobody has thought
# of yet.
run_case ephemeral-new-vendor-needs-a-register-row eph_unregistered 1 'newvendor.*no Ephemeral resource register row'
run_case ephemeral-departed-provider-row-is-stale eph_stale 1 'goneaway.*no credential behind it'
run_case ephemeral-empty-manifest-is-incomplete eph_manifest_empty 2 'yielded no providers|credential manifest'
run_case ephemeral-unreadable-manifest-is-incomplete eph_manifest_unreadable 2 'credential manifest.*403|refused|could not be read'
run_case failed-job-must-be-required failed_unrequired 1 'unrequired-job:Ungated_failed'
run_case cancelled-job-must-be-required cancelled_unrequired 1 'unrequired-job:Ungated_cancelled'
run_case empty-required-check-sample-aborts empty_sample 2 'required-check.*empty|sample.*empty|no PR-triggered'
run_case zero-jobs-aborts zero_jobs 2 'returned zero jobs'
run_case incomplete-run-pagination-aborts incomplete_run_page 2 'workflow run.*(incomplete|ended early)|expected.*workflow run'
run_case incomplete-job-pagination-aborts incomplete_job_page 2 'jobs.*(incomplete|ended early)|expected.*jobs'
run_case repeated-repository-page-aborts repo_repeated_page 2 'repository enumeration.*repeated pagination identity|pagination made no progress'
run_case repeated-pull-request-page-aborts pr_repeated_page 2 'closed pull requests.*repeated pagination identity|pagination made no progress'
run_case repeated-workflow-run-page-aborts run_repeated_page 2 'workflow runs.*repeated pagination identity|pagination made no progress'
run_case repeated-job-page-aborts job_repeated_page 2 'jobs page.*repeated pagination identity|pagination made no progress'
run_case repeated-ruleset-page-aborts ruleset_repeated_page 2 'ruleset listing.*repeated pagination identity|pagination made no progress'
run_case repeated-actions-secret-page-aborts actions_secret_repeated_page 2 'Actions secret listing.*repeated pagination identity|pagination made no progress'
run_case repeated-dependabot-secret-page-aborts dependabot_secret_repeated_page 2 'Dependabot secret listing.*repeated pagination identity|pagination made no progress'
run_case pending-job-aborts pending_job 2 'unfinished job|evidence is not final'
run_case workflow-run-total-overflow-aborts run_total_overflow 2 'workflow run pagination exceeded total_count'
run_case stale-status-index-cannot-hide-a-run stale_status_index 0 'Fleet conformant'
run_case in-progress-run-is-excluded-not-read run_in_progress_present 0 'Fleet conformant'
run_case job-total-overflow-aborts job_total_overflow 2 'jobs pagination exceeded total_count'
run_case duplicate-actions-job-name-is-drift duplicate_job_name 1 'duplicate-actions-job:CI'
run_case weekly-only-dependency-scan-fails weekly_only 1 'daily-cron|daily cron'
run_case security-workflow-must-trigger-on-push no_push_trigger 1 'security-yml:no-push-trigger|not-push-live'
run_case semgrep-name-cannot-mask-noop semgrep_noop 1 'security-yml:semgrep-not-canonical'
run_case secret-name-cannot-mask-missing-gitleaks gitleaks_missing 1 'security-yml:secret-scan-not-canonical|security-yml:no-pin-gate'
run_case osv-cannot-disable-vulnerability-failure osv_fail_open 1 'dependency-scan:dependency-scan:not-canonical'
run_case daily-cron-must-run-live-job scan_guarded 1 'daily-cron.*no-live-job|daily cron.*no live job|dependency-scan.*schedule guard'
run_case push-only-job-is-not-daily-live push_only 1 'daily-cron.*no-live-job|job-level condition'
run_case daily-job-needs-live-schedule-path dependent_on_guarded 1 'daily-cron.*no-live-job|dependency.*schedule'
run_case osv-needs-chain-must-admit-pr-and-push dependent_schedule_only 1 'dependency-scan.*not-pull-request-live|dependency-scan.*not-push-live'
run_case disabled-security-workflow-cannot-pass workflow_disabled_manually 1 'security-workflow:disabled_manually'
run_case inactivity-disabled-security-workflow-cannot-pass workflow_disabled_inactivity 1 'security-workflow:disabled_inactivity'
run_case unrelated-daily-job-cannot-mask-osv-needs dependent_on_guarded_with_headers 1 'dependency-scan.*daily|dependency.*schedule|not-daily-live'
run_case cron-outside-on-is-not-a-daily-trigger cron_outside_on 1 'dependency-scan:no-daily-cron|daily cron'
run_case expected-scan-cannot-delete-itself no_scan 1 'dependency-scan:missing-live-job|missing.*dependency.scan'
run_case nested-lockfile-remains-in-scan-population nested_lockfile_no_scan 1 'dependency-scan:missing-live-job|missing.*dependency.scan'
run_case nested-lockfile-with-scan-is-conformant nested_lockfile 0 'Fleet conformant'
run_case nested-lockfile-inputs-must-match-tree nested_lockfile_mismatch 1 'lockfile-population-mismatch'
run_case sweeper-conformant valid 0 'Remediation sweeper conformant'
run_case sweeper-missing-workflow sweeper_missing_workflow 1 'sweeper:missing-workflow'
run_case sweeper-no-daily-cron sweeper_no_daily_cron 1 'sweeper:no-daily-cron'
run_case sweeper-stale-run sweeper_stale_run 1 'sweeper:stale-run'
run_case sweeper-failed-run-is-stale sweeper_failed_run 1 'sweeper:stale-run'
run_case sweeper-no-runs sweeper_no_runs 1 'sweeper:no-runs'
run_case sweeper-fixed-version sweeper_fixed_version 1 'sweeper:scanner-version-not-derived'
run_case sweeper-second-version sweeper_second_version 1 'sweeper:scanner-version-not-derived'
run_case sweeper-no-version sweeper_no_version 1 'sweeper:scanner-version-not-derived'
run_case sweeper-workflow-refusal-is-incomplete sweeper_workflow_refused 2 'fleet-osv-remediation.yml.*HTTP 403|refused'
run_case sweeper-runs-refusal-is-incomplete sweeper_runs_refused 2 'fleet-osv-remediation.yml.*HTTP 403|refused'
run_case sweeper-tie-without-gate-pins-is-drift no_scan 1 'sweeper:no-gate-pins'
run_case zero-expected-scan-population-aborts no_lockfile 2 'expected.*scan population.*zero|lockfile population.*zero'
run_case dependabot-ecosystems-are-tree-derived ecosystem_missing 1 'dependabot:ecosystem-path-population'
run_case cooldown-is-per-lane cooldown_split 1 'cooldown:.*lane|cooldown.*github-actions'
run_case cooldown-value-must-be-nested cooldown_misplaced 1 'cooldown:.*lane|cooldown.*npm.*missing'
run_case zero-update-lanes-aborts zero_lanes 2 'at least one live lane|no live update lanes|could not be parsed structurally'
run_case disabled-dependabot-lane-is-drift dependabot_lane_disabled 1 'dependabot:lane1-npm-disabled'
run_case split-lockfile-groups-are-drift split_groups 1 'dependabot:lane1-npm-split-groups'
run_case exact-claude-pointer bad_claude 1 'claude-pointer|CLAUDE.md:not-exact'
run_case claude-pointer-requires-one-lf claude_no_lf 1 'claude-pointer|CLAUDE.md:not-exact'
run_case claude-pointer-rejects-two-lfs claude_two_lf 1 'claude-pointer|CLAUDE.md:not-exact'
run_case package-scripts-are-exact-nonblank-keys script_misleading 1 'script:typecheck.*script:lint.*script:test'
run_case stack-waiver-must-be-anchored waiver_prefixed 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-reason-is-nonblank waiver_blank 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-cannot-be-future-dated waiver_future 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-example-is-not-live waiver_fenced 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-tilde-fence-is-not-live waiver_tilde_fenced 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-mismatched-fence-is-not-live waiver_mismatched_fence 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-short-closer-is-not-live waiver_short_fence 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-comment-is-not-live waiver_commented 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-indented-code-is-not-live waiver_indented 1 'stack-deviation:.*unrecorded'
run_case stack-waiver-valid-shape waiver_valid 0 'Fleet conformant'
run_case fenced-contract-is-not-live contract_fenced 1 'converge-citation:absent|converge-cycle|gates-unenumerated'
run_case commented-contract-is-not-live contract_commented 1 'converge-citation:absent|converge-cycle|gates-unenumerated'
run_case indented-contract-is-not-live contract_indented 1 'converge-citation:absent|converge-cycle|gates-unenumerated'
run_case global-contract-is-required global_contract_absent 1 'global-contract-citation:absent'
run_case global-contract-path-is-exact global_contract_wrong_path 1 'global-contract-citation:absent'
run_case global-contract-must-be-affirmative global_contract_negated 1 'global-contract-applicability:absent'
run_case meta-negated-global-contract-is-not-affirmative global_contract_meta_negated 1 'global-contract-applicability:absent'
run_case labeled-negation-cannot-lend-force-to-a-global-affirmation global_contract_labeled_negated 1 'global-contract-applicability:absent'
run_case labeled-negation-clause-cannot-lend-force-to-a-global-affirmation global_contract_labeled_negated_clause 1 'global-contract-applicability:absent'
run_case house-form-global-contract-is-affirmative global_contract_house_form 0 'Fleet conformant'
run_case a-trailing-colon-does-not-end-the-global-claim global_contract_trailing_colon 0 'Fleet conformant'
run_case list-prefixed-line-cannot-close-a-root-fence global_contract_fence_false_closer 1 'global-contract-citation:absent'
run_case wrapped-global-contract-is-affirmative global_contract_wrapped 0 'Fleet conformant'
run_case closed-comment-blockquote-is-inert global_contract_closed_comment_quote 0 'Fleet conformant'
run_case invalid-fence-cannot-end-lazy-blockquote global_contract_invalid_fence_lazy 1 'global-contract-citation:absent'
run_case blockquoted-global-contract-is-not-live global_contract_blockquoted 1 'global-contract-citation:absent'
run_case list-blockquoted-global-contract-is-not-live global_contract_list_blockquoted 1 'global-contract-citation:absent'
run_case lazy-blockquoted-global-contract-is-not-live global_contract_lazy_blockquoted 1 'global-contract-citation:absent'
run_case heading-ends-lazy-blockquote blockquote_heading_interrupt 0 'Fleet conformant'
run_case list-fenced-global-contract-is-not-live global_contract_list_fenced 1 'global-contract-citation:absent'
run_case fenced-global-contract-is-not-live global_contract_fenced 1 'global-contract-citation:absent'
run_case commented-global-contract-is-not-live global_contract_commented 1 'global-contract-citation:absent'
run_case fleet-contract-path-is-exact contract_wrong_path 1 'converge-citation:absent'
run_case fleet-contract-must-be-affirmative contract_negated 1 'converge-applicability:absent'
run_case meta-negated-fleet-contract-is-not-affirmative contract_meta_negated 1 'converge-applicability:absent'
run_case labeled-negation-cannot-lend-force-to-a-fleet-affirmation contract_labeled_negated 1 'converge-applicability:absent'
run_case labeled-negation-clause-cannot-lend-force-to-a-fleet-affirmation contract_labeled_negated_clause 1 'converge-applicability:absent'
run_case house-form-fleet-contract-is-affirmative contract_house_form 0 'Fleet conformant'
run_case a-colon-introduced-example-is-not-an-affirmation contract_colon_example 1 'converge-applicability:absent'
run_case declared-gates-block-is-required gates_absent 1 'declared-gates:absent'
run_case declared-gates-block-must-close gates_unclosed 2 'unclosed fenced block'
run_case declared-gates-block-must-be-singular gates_duplicate_block 1 'declared-gates:duplicate-block'
run_case declared-gates-key-set-is-closed gates_unknown_key 1 'declared-gates:malformed-line'
run_case declared-gates-command-must-be-nonblank gates_empty_command 1 'declared-gates:malformed-line'
run_case declared-gates-needs-at-least-one-gate gates_only_cadence 1 'declared-gates:no-gate-entry'
run_case declared-gates-entries-are-unique gates_duplicate_entry 1 'declared-gates:duplicate-entry'
run_case declared-gates-accepts-all-three-keys gates_all_three_keys 0 'Fleet conformant'
run_case ci-must-run-the-declared-gates ci_gates_step_absent 1 'ci-yml:declared-gates-step-absent-or-modified'
run_case ci-declared-gates-step-must-be-byte-identical ci_gates_step_modified 1 'ci-yml:declared-gates-step-absent-or-modified'
run_case ci-step-template-refusal-is-incomplete ci_step_template_refused 2 'declared-gates CI step template|Forbidden|HTTP 403'
run_case house-form-fleet-contract-with-trailing-qualifier-is-affirmative contract_house_form_trailing 0 'Fleet conformant'
run_case list-prefixed-line-cannot-close-a-root-fence-around-the-fleet-clause contract_fence_false_closer 1 'converge-citation:absent'
run_case list-nested-fence-still-closes-at-its-indented-closer contract_list_fence_closed 0 'Fleet conformant'
run_case blockquoted-fleet-contract-is-not-live contract_blockquoted 1 'converge-citation:absent'
run_case list-blockquoted-fleet-contract-is-not-live contract_list_blockquoted 1 'converge-citation:absent'
run_case lazy-blockquoted-fleet-contract-is-not-live contract_lazy_blockquoted 1 'converge-citation:absent'
run_case list-fenced-fleet-contract-is-not-live contract_list_fenced 1 'converge-citation:absent'
run_case pin-gate-must-be-live-use pin_commented 1 'security-yml:no-pin-gate'
run_case pin-gate-cannot-be-run-text pin_run_text 1 'security-yml:no-pin-gate'
run_case pin-gate-must-be-in-secret-scan pin_wrong_job 1 'security-yml:no-pin-gate'
run_case pin-gate-cannot-be-disabled pin_if_false 1 'security-yml:no-pin-gate'
run_case pin-gate-cannot-have-conditional-expression pin_if_expression 1 'security-yml:no-pin-gate'
run_case pin-gate-cannot-continue-on-error pin_continue_on_error 1 'security-yml:no-pin-gate'
run_case pin-gate-cannot-have-expression-continue pin_continue_expression 1 'security-yml:no-pin-gate'
run_case pin-gate-must-use-current-release stale_pin_release 1 'security-yml:pin-gate-not-current-v1.0.0'
run_case current-release-must-contain-shared-actions release_action_missing 2 'current fleet-action release.*required action path'
run_case security-root-permissions-are-exact security_root_permissions 1 'security-yml:root-permissions-not-canonical'
run_case production-header-job-is-required header_missing 1 'headers-live-job-count-0|canonical-header-probes:0/1'
run_case inline-header-probe-is-not-evidence header_inline 1 'headers-live-not-canonical|canonical-header-probes:0/1'
run_case header-probe-must-use-current-release header_stale_ref 1 'headers-live-not-current-v1.0.0'
run_case header-probe-url-matches-security-scope header_wrong_url 1 'headers-live-url-mismatch'
run_case header-needs-chain-must-admit-push header_push_blocked 1 'headers-live-not-push-live'
run_case production-origin-population-is-derived-and-nonvacuous security_origin_missing 2 'derived production-origin population is zero'
run_case actor-guard-syntax-cannot-escape actor_guard_variant 1 'security-yml:skips-dependabot'
run_case actor-guard-negated-equality-cannot-escape actor_guard_negated 1 'security-yml:skips-dependabot'
run_case actor-guard-reversed-negated-equality-cannot-escape actor_guard_negated_reverse 1 'security-yml:skips-dependabot'
run_case actor-guard-in-comment-is-not-live actor_guard_commented 0 'Fleet conformant'
run_case actor-guard-startswith-cannot-escape actor_guard_startswith 1 'security-yml:skips-dependabot'
run_case pin-gate-job-must-admit-pull-requests pin_job_push_only 1 'security-yml:no-pin-gate'
run_case dependabot-app-secrets-required missing_dependabot_secret 1 'dependabot-secret:FLEET_AUTOMERGE_PRIVATE_KEY'
run_case empty-suppression-reason-fails empty_suppression_reason 1 'suppression GHSA-test:.*reason'
run_case invalid-calendar-date-fails invalid_suppression_date 1 'suppression GHSA-test:.*valid.*date|not a valid.*date'
run_case ruleset-shape-and-forbidden-contexts bad_ruleset 1 'ruleset:not-active.*ruleset:not-branch-target.*ruleset:not-default-branch-only.*ruleset:strict-on.*ruleset-forbids:dependabot-auto-merge.*ruleset-forbids:review_/_review.*ruleset-lacks:block-force-pushes.*required-context-not-actions-job:Vercel'
run_case ruleset-source-must-be-present ruleset_source_missing 1 'ruleset-source:CI:any'
run_case ruleset-source-cannot-be-null ruleset_source_null 1 'ruleset-source:CI:any'
run_case ruleset-source-must-be-github-actions ruleset_source_wrong 1 'ruleset-source:CI:999'
run_case ruleset-source-shape-is-validated ruleset_source_malformed 2 'ruleset.*shape|unexpected response shape'
run_case ruleset-listing-is-paginated ruleset_duplicate_page 2 'multiple main-requires-green-ci rulesets'
run_case github-actions-app-shape-is-validated app_identity_malformed 2 'GitHub Actions App identity.*shape'
run_case github-actions-app-refusal-aborts app_identity_refused 2 'GitHub Actions App identity.*HTTP 403|refused'
run_case review-caller-template-is-frozen review_canonical_drift 2 'review caller.*behavior lock|canonical review caller differs'
run_case review-caller-template-refusal-aborts review_canonical_refused 2 'review caller template.*HTTP 403|refused'
run_case review-caller-copies-are-identical review_caller_drift 1 'review-caller:differs-from-template'
run_case merges-wait-for-the-review review_finished_unrequired 1 'ruleset-lacks:Review_finished.*unrequired-job:Review_finished'
run_case the-review-wait-must-be-a-live-job review_finished_not_a_job 1 'required-context-not-actions-job:Review_finished'
run_case force-push-rule-is-separate missing_force_push_rule 1 'ruleset-lacks:block-force-pushes'
run_case required-context-must-be-actions-job external_required_context 1 'required-context-not-actions-job:Acme_Deploy'
run_case headers-live-is-never-a-pr-required-context headers_required_context 1 'ruleset-forbids:Headers_live'
run_case skipped-job-name-proves-membership skipped_required_context 0 'Fleet conformant'
run_case headers-must-share-catchall-route split_header_routes 1 'vercel-catchall-routes|vercel-headers-catchall'
# The standards home and ops carry the same CI as everyone. The home's own files
# are served from this checkout, so the suite proves this repo, not a fixture.
run_case standards-home-meets-the-standard meta_valid 0 'windwardline +✓'
run_case ops-meets-the-standard meta_valid 0 'ops +✓'
run_case no-repo-is-exempt-from-ci meta_ops_no_ci 1 'ops +.*missing:.github/workflows/ci.yml'
run_case no-repo-is-exempt-from-the-ruleset meta_ops_no_ruleset 1 'ops +.*ruleset:missing'
run_case no-repo-is-exempt-from-alerts meta_ops_alerts_off 1 'ops +.*dependabot-alerts:off'
run_case a-deploying-repo-loses-its-exception meta_ops_vercel 1 'ops +.*no-deployment-stale:carries-vercel.json'
run_case a-named-origin-ends-the-exception meta_ops_origin 1 'ops +.*no-deployment-stale:SECURITY.md-names-an-origin'
run_case the-home-review-caller-is-locked meta_home_caller_drift 1 'windwardline +.*review-caller:differs-from-template'
run_case the-home-review-caller-is-required meta_home_caller_missing 1 'windwardline +.*missing:.github/workflows/claude-review-caller.yml'
run_case other-repos-still-need-vercel-json vercel_missing 1 'fixture +.*missing:vercel.json'
run_case missing-registered-default-aborts registered_missing_default 2 'ops repository identity.*shape|default_branch'
run_case malformed-registered-branch-aborts registered_branch_malformed 2 'ops default branch snapshot.*shape'
run_case review-prefix-in-nonreview-workflow-is-a-gate-candidate review_prefix_nonreview 1 'unrequired-job:review_/_build'
run_case policy-registers-match-code register_mismatch 2 'Exceptions register does not match checker NO_DEPLOYMENT'
run_case registered-repo-must-exist registered_repo_missing 2 'ops repository identity.*absent|ops.*HTTP 404'
run_case pin-auditor-incomplete-preserves-exit-two pin_auditor_incomplete 2 'ACTION PIN AUDIT INCOMPLETE'
run_case media-auditor-runs-on-a-conformant-fleet valid 0 'Published media conformant'
run_case media-auditor-drift-fails media_auditor_drift 1 'site/og.png: c2pa'
run_case media-auditor-incomplete-preserves-exit-two media_auditor_incomplete 2 'PUBLISHED MEDIA AUDIT INCOMPLETE'
run_case supabase-auditor-drift-fails supabase_auditor_drift 1 'public.widgets has no GRANT or REVOKE for anon'
run_case supabase-auditor-incomplete-preserves-exit-two supabase_auditor_incomplete 2 'SUPABASE GRANTS AUDIT INCOMPLETE'
run_case contact-auditor-runs-on-a-conformant-fleet valid 0 'Contact addresses examined [0-9]+ repo\(s\), held=\[\]'
run_case contact-auditor-drift-fails contact_auditor_drift 1 "wrong@example.com is not this repository's contact"
run_case contact-auditor-incomplete-preserves-exit-two contact_auditor_incomplete 2 'CONTACT ADDRESS AUDIT INCOMPLETE'
run_case contact-holds-reach-the-auditor contact_held 0 'held=\[fixture\]'
run_case contact-hold-missing-from-the-document-aborts contact_held_only_in_code 2 'does not match checker held populations'
run_case contact-hold-missing-from-the-checker-aborts contact_hold_only_in_doc 2 'does not match checker held populations'
# The registers the checker hardcodes are compared, in every other test, against
# a FIXTURE FLEET.md this suite writes itself. That can only ever prove the
# checker agrees with the fixture. On 2026-08-31 a register row was edited in
# the real FLEET.md and the suite stayed green at 203/203 while a live run
# aborted on the first read — the third time in this effort that a green harness
# was measuring something other than the subject. This case reads the shipped
# document and the shipped script, so document-versus-checker divergence fails
# here rather than waiting for someone to run the fleet.
run_register_matches_document_case() {
  name=doc-registers-match-the-shipped-checker
  if [ -n "$CASE_FILTER" ]; then
    case "$name" in *"$CASE_FILTER"*) ;; *) return ;; esac
  fi
  mismatch=''
  for pair in 'NO_DEPLOYMENT:## Exceptions register' 'PRIVATE_BY_DESIGN:## Repository visibility'; do
    var=${pair%%:*}
    heading=${pair#*:}
    doc_set=$(awk -v heading="$heading" '
      $0 == heading { insection=1; next }
      insection && /^## / { exit }
      insection && /^\| *`/ { split($0, c, "`"); print c[2] }' "$ROOT/FLEET.md" | LC_ALL=C sort -u | tr '\n' ' ')
    code_set=$(awk -F '"' -v var="$var" '$0 ~ "^" var "=\"" { print $2; exit }' \
      "$ROOT/scripts/fleet-conformance.sh" | tr ' ' '\n' | awk 'NF' | LC_ALL=C sort -u | tr '\n' ' ')
    if [ -z "$doc_set" ] || [ -z "$code_set" ]; then
      mismatch="$mismatch $var(read-empty doc='$doc_set' code='$code_set')"
    elif [ "$doc_set" != "$code_set" ]; then
      mismatch="$mismatch $var(doc='$doc_set' code='$code_set')"
    fi
  done
  if [ -z "$mismatch" ]; then
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  else
    printf 'not ok - %s (%s)\n' "$name" "$mismatch"
    failures=$((failures + 1))
  fi
}
# Top-level templates/*.yml are audited as real workflows by
# scripts/verify-action-pins.sh. A snippet placed there parses as no workflow
# root, which aborts the whole pin audit at exit 2 and invalidates every drift
# classification in the run — a fleet-wide outage from one misplaced file. That
# happened on 2026-09-01 with the declared-gates CI step, and the mocked suite
# could not see it: the harness serves its own template content, so only a live
# run noticed. This reads the SHIPPED templates directory.
run_templates_are_workflows_case() {
  name=top-level-templates-parse-as-workflows
  if [ -n "$CASE_FILTER" ]; then
    case "$name" in *"$CASE_FILTER"*) ;; *) return ;; esac
  fi
  bad=""
  checked=0
  for f in "$ROOT"/templates/*.yml "$ROOT"/templates/*.yaml; do
    [ -e "$f" ] || continue
    checked=$((checked + 1))
    ruby "$ROOT/scripts/actions_yaml_inspector.rb" security <"$f" >/dev/null 2>&1 \
      || bad="$bad $(basename "$f")"
  done
  if [ "$checked" -eq 0 ]; then
    printf 'not ok - %s (examined no template; the glob found nothing)\n' "$name"
    failures=$((failures + 1))
  elif [ -n "$bad" ]; then
    printf 'not ok - %s (not workflow-shaped:%s)\n' "$name" "$bad"
    failures=$((failures + 1))
  else
    printf 'ok - %s\n' "$name"
    passes=$((passes + 1))
  fi
}
run_templates_are_workflows_case

run_register_matches_document_case

run_locale_independence_case
if [ -z "$CASE_FILTER" ]; then
  run_template_universal_case
  run_no_graphql_case
  run_read_attempts_case
  run_snapshot_case
  run_pin_auditor_scope_case
  run_pin_auditor_failure_cases
  run_pin_auditor_git_tree_case
fi

collect_cases
printf '%s passed; %s failed\n' "$passes" "$failures"
[ "$failures" -eq 0 ]
