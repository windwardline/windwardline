# OSV Remediation Sweeper Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A daily workflow in `windwardline` that turns every fleet repo's fixable OSV findings into one auto-merging lockfile PR, and everything else into an issue that says why.

**Architecture:** `scripts/osv-remediate.sh` has two modes. `discover` derives the population from the App installation and each default-branch tree. `remediate --repo R` acts on one repo with that repo's toolchain already on `PATH`. `.github/workflows/fleet-osv-remediation.yml` runs `discover`, then one matrix leg per repo. Lockfile recognition moves to one shared jq file, read by the sweeper and the conformance checker.

**Tech Stack:** bash (`set -euo pipefail`), jq, Ruby (stdlib JSON/YAML only), osv-scanner v2.7.1, npm/pnpm, gh, GitHub Actions.

**Spec:** `docs/superpowers/specs/2026-12-03-osv-remediation-sweeper-design.md`

## Global Constraints

- The sweeper never edits `osv-scanner.toml`, `package.json`, `pnpm-workspace.yaml`, or any path other than the scanned lockfiles.
- Soak: no version published less than 7 days (604800 s) before the run is selected. npm uses `--before=<now − 7d, ISO-8601 UTC>`. pnpm 10 has no command-line override, so the sweeper reads the `minimumReleaseAge` that governs each lockfile (nearest `pnpm-workspace.yaml`, else `minimum-release-age` in that root's `.npmrc`) and errors before the scan unless it is a plain decimal scalar ≥ 10080: `error: pnpm minimumReleaseAge <value> is below the 7-day soak`. A change to a package `minimumReleaseAgeExclude` or `minimum-release-age-exclude` names is `error`, never a PR. The sweeper never adds an exemption.
- osv-scanner is v2.7.1, installed from the GitHub release with its published SHA-256 checksum verified. The checker asserts that version equals the tag comment on every repo's `osv-scanner-reusable.yml` pin.
- Branch `fleet/osv-remediation-<YYYYMMDD>`. PR title `fix(deps): remediate <n> OSV finding(s)`. Label `osv-remediation`, a human signal only: PRs are found by bot login, branch pattern and same-repo head; issues by bot login and the `<!-- osv-remediation -->` marker. Merge `gh pr merge --squash --auto --delete-branch`. No force-push, ever.
- The cron is `7 14 * * *` (14:07 UTC). Triggers: `workflow_dispatch` inputs `repo` (default empty = all), `dry_run` (boolean, default false), `ref` (default empty = the default branch; acceptance only).
- Auto-merge is armed only when the PR's base is the repo's default branch. A `ref` run prints `would: arm auto-merge (base is not the default branch)` instead. An unprotected base would otherwise merge at once, the case the auto-merge lane's merge-gate hold already refuses.
- Token: `actions/create-github-app-token` at the canary's pinned SHA (`f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0`), `owner: windwardline`. Discover mints `permission-contents: read`. Each remediate leg mints `repositories: <repo>` with `permission-contents`, `permission-pull-requests` and `permission-issues: write`. `SWEEPER_BOT_LOGIN` is `<app-slug>[bot]`. Workflow `permissions: contents: read`.
- Every third-party `uses:` is pinned to a full SHA with an exact-tag comment (`scripts/verify-action-pins.sh`).
- Alert field: a 403 prints `not checked (no permission)`, never `no alert`.
- No `python3 -c`; JSON with jq; parsers that need more than jq are Ruby files under `scripts/`.

## Review Focus

1. **A repo whose scan cannot run** (osv-scanner exits other than 0/1, or writes no JSON): `error` for that repo, never `clean`. Test in Task 4: `scan_failure_is_error`.
2. **A default-branch tree GitHub truncates**: `discover` fails, rather than returning a partial population. Test in Task 3: `truncated_tree_fails`.
3. **The npm registry unreachable while computing a clear date**: the issue says `clear date unknown (registry error)` and the run still errors for that repo. Test in Task 4: `registry_failure_is_error`.
4. **The same advisory reported in two lockfiles of one repo**: one entry in the PR body and the issue, with both lockfiles named. Test in Task 2: `duplicate_across_lockfiles_merged`.
5. **A remediation PR a person already merged or closed today**: the next run neither reopens it nor opens a duplicate when `main` is clean. A closed-unmerged PR with the same content is not recreated. Test in Task 4: `closed_pr_same_content_not_recreated`.

---

### Task 1: Shared lockfile recognition

**Files:**
- Create: `scripts/lib/lockfile-path.jq` (`def is_lockfile`, the one regex) and `scripts/lib/lockfiles.jq` (includes it)
- Modify: `scripts/fleet-conformance.sh`, all three inline lockfile filters (read through `jq -L "$ROOT/scripts/lib"`)
- Test: `tests/lockfiles-jq-test.sh` (new declared `gate:`)

**Interfaces:**
- Produces: `scripts/lib/lockfiles.jq`. Input: a git-trees API response. Output: a sorted, unique JSON array of lockfile paths. The regex is unchanged: `(^|/)(package-lock\.json|pnpm-lock\.yaml|yarn\.lock|bun\.lockb)$`, blobs only.

- [ ] **Step 1: Write `tests/lockfiles-jq-test.sh`.** Cases: (a) a tree with `package-lock.json`, `apps/web/pnpm-lock.yaml` and a `node_modules/x/package-lock.json` blob, plus a `tree` entry named `yarn.lock`, gives exactly `["apps/web/pnpm-lock.yaml","node_modules/x/package-lock.json","package-lock.json"]`. The checker does not exclude `node_modules` today; keep that. (b) No copy of the lockfile regex exists outside `scripts/lib`. (c) Mutation: an empty `lockfiles.jq` makes case (a) fail.
- [ ] **Step 2: Run it.** Expected: FAIL (file missing; 3 inline copies found).
- [ ] **Step 3: Create the jq files and point all three checker sites at them.**
- [ ] **Step 4: Run `bash tests/lockfiles-jq-test.sh` and `bash tests/fleet-conformance-test.sh`.** Expected: both pass; the conformance count stays 234/0.
- [ ] **Step 5: Add the gate line to `AGENTS.md` and commit** `refactor: share lockfile recognition between checker and sweeper`.

### Task 2: Findings classifier

**Files:**
- Create: `scripts/lib/osv-findings.jq`
- Test: `tests/osv-remediate-test.sh` (created here; later tasks add cases)
- Fixtures: `tests/fixtures/osv/{fixable,unfixable,mixed,clean,two-lockfiles}.json` (osv-scanner v2 `--format=json` shape: `.results[].source.path`, `.results[].packages[].package.{name,version,ecosystem}`, `.results[].packages[].vulnerabilities[].{id,affected[].ranges[].events[]}`)

**Interfaces:**
- Produces: `jq -f scripts/lib/osv-findings.jq <osv.json>` →
  `{"fixable":[{"package","version","fixed","ids":[...],"lockfiles":[...]}],"unfixable":[{"package","version","ids":[...],"lockfiles":[...]}],"count":N}`.
  `fixed` is the highest of the per-advisory lowest fixed versions above `version`, in the affected range of that package and ecosystem, compared by semver. A package with any advisory lacking a `fixed` event above `version` is `unfixable`. Sorted by package name.

- [ ] **Step 1: Write cases** `classify_fixable` (cross-spawn 7.0.6 → fixed `7.1.0`, ids `["GHSA-ghv9-86vm-4v8m"]`), `classify_takes_highest_fix_per_package` (minimatch 11.0.4 with fixes 11.0.7 and 11.0.8 → `11.0.8`), `classify_unfixable` (picomatch 4.0.7, `last_affected` only), `classify_clean` (count 0), `duplicate_across_lockfiles_merged` (one entry, `lockfiles` lists both).
- [ ] **Step 2: Run.** Expected: FAIL (filter missing).
- [ ] **Step 3: Write the filter.** Semver comparison splits on `.` and `-` and compares numeric parts numerically. Prerelease fixes are ignored.
- [ ] **Step 4: Run.** Expected: 5 passed.
- [ ] **Step 5: Commit** `feat: classify OSV findings as fixable or not`.

### Task 3: `discover` mode

**Files:**
- Create: `scripts/osv-remediate.sh`
- Test: `tests/osv-remediate-test.sh`

**Interfaces:**
- Consumes: `scripts/lib/lockfiles.jq`.
- Produces: `osv-remediate.sh discover [--repo NAME]` prints to stdout a JSON array, one object per repo with ≥1 lockfile: `{"repo","default_branch","lockfiles":[...],"node_major":"24","package_manager":"npm"|"pnpm@10.34.5"}`. Exit 0 only when the array is non-empty. Data comes from `gh api /installation/repositories --paginate` (non-archived), the default-branch tree with `?recursive=1`, `package.json` `packageManager`, and the `node-version` of the first `actions/setup-node` step in `.github/workflows/ci.yml`.
- Errors (exit 1, naming the repo): a truncated tree; a lockfile other than `package-lock.json`/`pnpm-lock.yaml`; a lockfile whose tree mode is not 100644 or 100755 (`error: <repo>: <path> is not a regular file (mode <m>)`); no declared Node major; a `pnpm-lock.yaml` with no `packageManager`, or one not matching `^pnpm@x.y.z(+sha256|sha512.<hex>)?$`.

- [ ] **Step 1: Write cases** with a `gh` stub that serves fixtures by endpoint: `discover_derives_population` (the five real shapes: four npm repos with Node 24, pathfinder `pnpm@10.34.5`), `discover_skips_repos_without_lockfiles`, `empty_population_fails` (exit 1, message `refusing a vacuous pass`), `truncated_tree_fails`, `unsupported_lockfile_errors` (`yarn.lock`), `discover_rejects_symlinked_lockfile`, `discover_rejects_bad_package_manager`, `discover_single_repo`.
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement `discover`.**
- [ ] **Step 4: Run.** Expected: all discover cases pass, and Task 2's still pass.
- [ ] **Step 5: Commit** `feat: derive the sweeper population from the App installation`.

### Task 4: `remediate` mode

**Files:**
- Modify: `scripts/osv-remediate.sh`
- Create: `scripts/osv_lockfile_diff.rb`
- Test: `tests/osv-remediate-test.sh`, `tests/osv-lockfile-diff-test.rb` (new declared `gate:`)

**Interfaces:**
- Consumes: `osv-findings.jq` output; one `discover` object passed as `--target '<json>'`.
- Produces: `osv-remediate.sh remediate --target JSON [--dry-run] [--ref REF] [--now EPOCH]`. It prints one summary line, `repo<TAB>lockfiles<TAB>packages<TAB>findings<TAB>action`, where action is `clean|pr #N|issue #N|unchanged pr #N|error: <reason>`. Exit 0 except on `error`. `--now` exists for tests; default is `date +%s`.
- `ruby scripts/osv_lockfile_diff.rb --kind npm|pnpm --before F --after F --allow a,b`: exit 0 when `lockfileVersion` is unchanged and every changed or added package entry is in `--allow` or is a new dependency of one. Otherwise exit 1, naming each offending entry.

Flow, in this order (the spec's "Per repository"):
1. Verify the toolchain: `node --version` major equals `node_major`; for pnpm, `pnpm --version` equals the `packageManager` version. On mismatch, `error`.
2. `git clone --depth 1 --branch <ref or default>` from the token-less `https://github.com/windwardline/<repo>.git`. The token travels only as `-c http.https://github.com/.extraHeader` on clone, ls-remote and push; LFS smudge is off. Refuse a lockfile that is not a regular file or resolves through a symlink. For pnpm, check the release-age soak (Global Constraints). Repo tooling runs with every GitHub token unset.
3. Scan each lockfile: `osv-scanner scan --format=json --all-packages --lockfile=<p>` plus `--config=osv-scanner.toml` when present. Exit 0 or 1 with valid JSON continues; anything else, zero packages, or an exit code that disagrees with the JSON is `error`.
4. Clean: close the sweeper's own open PRs (bot login, branch pattern, same-repo head; comment `main is already clean`, delete branch) and its own issues (bot login, marker; same comment). Action `clean`.
5. Any unfixable: write the issue (open or update the one labelled issue), with no PR. Action `issue #N`.
6. Fixable: npm `npm update <pkgs> --package-lock-only --ignore-scripts --before=<iso now−604800> --registry=https://registry.npmjs.org/`; pnpm `pnpm update -r <pkgs> --lockfile-only --no-save --ignore-scripts --ignore-pnpmfile --registry=https://registry.npmjs.org/`. The paths `git status --porcelain` reports must be a subset of the scanned lockfiles, else `error: touched <paths>`. Then run `osv_lockfile_diff.rb`; failure is `error`. For pnpm, a changed package the exclude list names is `error: <pkg> is exempt from the 7-day soak; merge needs a person`.
7. Re-scan. If anything remains, the issue lists each finding. The reason is `in 7-day soak until <publish(fixed)+7d, YYYY-MM-DD>` when the registry says `fixed` is younger than 7 days at `--now`, else `fix outside the declared range`. A registry failure is `error`.
8. If nothing remains: compare the lockfile blob SHAs with each of the sweeper's own open PRs. Same blobs: `unchanged pr #N`; on the default branch an unarmed one is re-armed, other own PRs are closed as superseded, and armed Dependabot lockfile PRs are disarmed. Same blobs as an own PR closed unmerged in the last 7 days: `unchanged` (do not recreate). Otherwise a same-day branch already on the remote is `error`; else commit, push `fleet/osv-remediation-<YYYYMMDD>`, open the PR, arm auto-merge, close older own PRs as `superseded by #N` and delete their branches, then add the label. Every arm requires the PR's files ⊆ the scanned lockfiles and pins `--match-head-commit <verified head>`. Disable auto-merge only on armed `dependabot[bot]` PRs whose files include a scanned lockfile, and comment why. Action `pr #N`.
9. PR body: one row per advisory (id, package, before→after, lockfiles), the scanner result before and after, and the alert field from `repos/<r>/dependabot/alerts?package=<pkg>&state=open`. A 403 prints `not checked (no permission)`.
10. `--dry-run`: every network write (push, PR, issue, comment, close, merge arm, disarm) is printed as `would: ...` and not executed.

- [ ] **Step 1: Write `tests/osv-lockfile-diff-test.rb`.** Cases: named package bump passes; new transitive of a named package passes; an unrelated package version change fails naming it; a `lockfileVersion` 3→2 change fails; pnpm `packages:` and `snapshots:` keys handled. End with a mutation: removing the `lockfileVersion` comparison must make that case pass wrongly. Run it to see it fail, implement, run to pass.
- [ ] **Step 2: Write remediate cases** in `tests/osv-remediate-test.sh`. Use real local git repos (a bare "remote" plus fixtures) and stubs for `osv-scanner`, `npm`, `pnpm`, `node` and `gh`; each stub records its argv to a log. Cases:
  `clean_closes_stale_pr_and_issue`, `fixable_opens_one_pr_and_arms_automerge` (asserts the `--before=` value is `--now` − 604800 in ISO UTC, and only `package-lock.json` changed), `unfixable_files_issue_no_pr`, `soak_files_issue_with_clear_date` (fixed published 2 days before `--now` gives the date +7), `outside_range_files_issue`, `manifest_touch_errors`, `scan_failure_is_error`, `registry_failure_is_error`, `toolchain_mismatch_errors`, `identical_open_pr_untouched`, `different_open_pr_superseded`, `closed_pr_same_content_not_recreated`, `dependabot_lockfile_pr_disarmed`, `alert_403_says_not_checked`, `dry_run_writes_nothing` (no `gh` write verbs in the log, no push to the bare remote), `ref_run_never_arms_automerge`. Fix rounds added `lockfile_churn_errors`, `scan_uses_repo_config`, `token_never_printed`, `repo_tooling_never_sees_token`, `auth_header_scoped_to_github`, `foreign_labelled_pr_and_issue_untouched`, `other_bot_pr_untouched`, `bot_login_required`, `ref_run_leaves_issue_alone`, `label_failure_pushes_nothing`, `label_add_failure_pr_still_found_next_run`, `pr_creation_failure_deletes_branch`, `arm_failure_is_error`, `unchanged_unarmed_pr_is_rearmed`, `rearm_refused_when_pr_has_extra_file`, `rearm_refused_when_head_moved`, `dependabot_unarmed_pr_left_alone`, `unchanged_path_disarms_newly_armed_dependabot`, `pnpm_direct_dep_fix_keeps_manifest`, `zero_package_scan_is_error`, `remediate_unsupported_lockfile_errors`, `remediate_rejects_symlinked_lockfile`, `pnpm_without_release_age_errors`, `pnpm_short_release_age_errors`, `pnpm_release_age_quoted_refused`, `pnpm_release_age_accepted`, `pnpm_nested_lockfile_reads_its_own_workspace`, `pnpm_exempt_package_change_errors` and `pnpm_exemption_on_unrelated_package_ok`.
  End with mutations, each confirmed landed with `grep -c` before its result counts. (a) Delete the "only lockfiles changed" check: `manifest_touch_errors` must then open a PR. (b) Make `discover` return `[]` and exit 0: `empty_population_fails` must catch it. Fix rounds added (c)-(l): token in tooling, swallowed arm failure, zero-package scan, unscoped auth header, files check, fresh-head pin, both symlink guards, the pnpm soak check and its exemption check.
- [ ] **Step 3: Run.** Expected: FAIL.
- [ ] **Step 4: Implement `remediate`,** following the flow above.
- [ ] **Step 5: Run both test files.** Expected: all pass, and both mutations are detected.
- [ ] **Step 6: Add the gate lines to `AGENTS.md` and commit** `feat: remediate fixable OSV findings with one lockfile PR`.

### Task 5: Workflow

**Files:**
- Create: `.github/workflows/fleet-osv-remediation.yml`

**Interfaces:**
- Consumes: `osv-remediate.sh discover` and `remediate`.
- Jobs:
  - `discover` (`Derive population`): mint token (`permission-contents: read`) → `discover [--repo]` → refuse anything but a non-empty array → output `targets` (JSON).
  - `remediate` (`Remediate ${{ matrix.target.repo }}`): `needs: discover`, `strategy: fail-fast: false, matrix: target: ${{ fromJSON(needs.discover.outputs.targets) }}`. Steps: mint a token for this repo only (`repositories:`, contents, pull-requests and issues write) → `actions/setup-node` with `matrix.target.node_major` → when `package_manager` starts with `pnpm@`, derive the version with the discover regex and refuse anything but `x.y.z`, then `pnpm/action-setup` at it → install osv-scanner v2.7.1 with checksum verified → export `SWEEPER_BOT_LOGIN` (`<app-slug>[bot]`) and the commit identity from the users API → `remediate --target "$TARGET"` with `--dry-run` / `--ref` from inputs → append the summary line to `$GITHUB_STEP_SUMMARY`, on failure too.
  - Inputs reach shell only through `env:`, never as `${{ }}` inside `run:`.

- [ ] **Step 1: Write the workflow.** Reuse the canary's token step and the pins already in the fleet for `actions/setup-node` and `pnpm/action-setup` (pathfinder `security.yml`).
- [ ] **Step 2: Lint.** `actionlint .github/workflows/fleet-osv-remediation.yml` → no output. `bash scripts/verify-action-pins.sh` → passes.
- [ ] **Step 3: Commit** `feat: schedule the fleet OSV remediation sweeper`.

### Task 6: Standard, checker, docs

**Files:**
- Modify: `FLEET.md` (new standard entry after the `osv-scanner.toml` entry: "Fixable advisories are remediated by the fleet sweeper", naming the workflow, the script, its tests and this spec; it records that nothing is seeded into fleet-template and why)
- Modify: `scripts/fleet-conformance.sh` (new pass)
- Modify: `tests/fleet-conformance-test.sh` (mock scenarios)
- Modify: `AGENTS.md` (the third workflow that runs here), `CADENCE.md` (the weekly run reads the sweeper's last seven runs)

**Interfaces:**
- The checker pass prints `sweeper:` drift lines:
  - `sweeper:missing-workflow` when `.github/workflows/fleet-osv-remediation.yml` is absent on `windwardline@main`;
  - `sweeper:no-daily-cron` when it has no `schedule` with a daily cron;
  - `sweeper:osv-version-mismatch:<repo>` when a repo's `osv-scanner-reusable.yml` pin tag differs from the workflow's `OSV_SCANNER_VERSION`;
  - `sweeper:stale-run` when the latest `schedule` run is not `success` or is older than 48 h;
  - `sweeper:no-runs` when no scheduled run exists, which is drift and never a pass;
  - `sweeper:no-gate-pins` when no live reusable OSV pin exists to compare.
- The workflow is read through a new `actions_yaml_inspector.rb` `sweeper` mode, so no Ruby lives in the checker body.

- [ ] **Step 1: Add mock scenarios** `sweeper_conformant`, `sweeper_missing_workflow`, `sweeper_stale_run`, `sweeper_no_runs`, `sweeper_version_mismatch`. Each asserts its exact drift line. Run them to see them fail.
- [ ] **Step 2: Implement the pass,** using the checker's existing `required_json`/`optional_json`/`die_incomplete` helpers.
- [ ] **Step 3: Write the FLEET.md entry and the AGENTS.md and CADENCE.md lines.**
- [ ] **Step 4: Run every declared gate plus `bash tests/fleet-conformance-test.sh`.** Expected: all pass.
- [ ] **Step 5: Commit** `feat: codify and enforce the OSV remediation sweeper`.

### Task 7: Land and accept live

- [ ] **Step 1: Open the PR and merge it by hand** (windwardline has no CI) after Steps 1-6 pass locally.
- [ ] **Step 2: Dry run.** `gh workflow run fleet-osv-remediation.yml -f dry_run=true`. Every repo must report `clean`, since all five are clean as of 2026-12-03. (Issues: Read and write was granted 2026-12-03.)
- [ ] **Step 3: Accept on a real vulnerable lockfile.** In thats-extra, push branch `osv-sweeper-acceptance` from `main`, carrying a lockfile with cross-spawn pinned to 7.0.6 (lockfile edit only). Run `gh workflow run fleet-osv-remediation.yml -f repo=thats-extra -f ref=osv-sweeper-acceptance`. Expected: one PR against `osv-sweeper-acceptance`, with cross-spawn ≥7.1.0, only `package-lock.json` changed, and the log line `would: arm auto-merge (base is not the default branch)`. Then close the PR, delete both branches, and confirm none remain. A ref run never arms, so `--match-head-commit` is first exercised by the first unattended default-branch PR, where a failure is an error.
- [ ] **Step 4: Run `bash scripts/fleet-conformance.sh`** after the first scheduled run (14:07 UTC). Expected: no `sweeper:` drift.
