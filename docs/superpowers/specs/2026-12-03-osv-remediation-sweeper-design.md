# OSV remediation sweeper — design

Status: approved by the owner, 2026-12-03 (approach, 7-day soak, and the design as written).

## Why

On 2026-12-03 the scheduled `Security analysis` had been red for three days in
levelflow-cloud, mimic, pathfinder and thats-extra. The cause was cross-spawn
7.0.6 (GHSA-ghv9-86vm-4v8m, critical), which GitHub reviewed on 2026-12-01.
GitHub raised no Dependabot alert in any repo, although each repo's SBOM
listed the package. With no alert there was no Dependabot PR. Dependabot's
one-package minimatch PR (thats-extra#107) failed the same whole-lockfile gate
on cross-spawn and could not merge. The fix was one lockfile update per repo,
done by hand.

This is the second time. On 2026-09-14 js-yaml and sharp jammed the lane the
same way. The fleet already detects the failure every day. What it lacks is
anything that acts on it, so a red scan waits for a person.

## Goal

When a fleet repo's default-branch lockfile has OSV findings and every finding
has a released fix inside the repo's existing version ranges, a pull request
carrying all the fixes opens within a day, with auto-merge armed. The repo's own
CI and `main-requires-green-ci` ruleset decide whether it merges.

When a finding cannot be fixed that way, the repo gets an issue that names
each finding and the reason, and nothing else changes.

## Non-goals

- Editing `osv-scanner.toml`. Accepting a risk is a human decision.
- Editing any manifest or policy file: `package.json`, overrides,
  `pnpm-workspace.yaml` quarantine exemptions. The sweeper changes lockfiles
  only, so it can never cross a semver range a human chose.
- Replacing Dependabot. Its version lanes and security updates stay as they are.
- Ecosystems the fleet does not use. Today that is npm (craft, levelflow-cloud,
  mimic, thats-extra) and pnpm (pathfinder).

## Anti-goals

- A run that examined nothing and reports success.
- A PR that turns a scan green by any means other than upgrading a package.
- A second open remediation PR for the same repo, or a force-push.

## Approaches considered

1. **Central sweeper in `windwardline` (chosen by the owner, 2026-12-03).** One
   scheduled workflow here mints the fleet App token, derives the population,
   and remediates each repo. It uses credentials this repo already holds and
   the daily canary already proves. No repo workflow changes. Cost: a fix lands
   up to a day after the scan turns red.
2. **A reusable job in each repo's `security.yml`.** It reacts as soon as its
   scan fails, but it needs the App credential as an Actions secret in every
   repo, where today it exists only as a Dependabot secret. That means five new
   credential copies, manifest rows and checker rules, plus a workflow change
   in every repo.
3. **A step in the Monday fleet-health cadence on the owner's Mac.** Rejected:
   it runs weekly, and only while the app is open.

Changing Dependabot configuration cannot help: the root cause was that GitHub
never raised the alert.

## Design

### Where it runs

- `.github/workflows/fleet-osv-remediation.yml`, in this repo.
- Triggers: a daily cron at 03:07 UTC, six hours before the repos' earliest
  dependency scan (moved from 14:07 on 2026-12-30, so a lapsed suppression is
  fixed before a scan fails on it), plus `workflow_dispatch` with two inputs: `repo` (one repo, default
  all) and `dry_run` (default false).
- Token: `actions/create-github-app-token`, pinned to the same SHA as the
  canary, with `owner: windwardline`. The workflow's own `GITHUB_TOKEN` keeps
  `contents: read`.
- Logic: `scripts/osv-remediate.sh`, so it runs and is tested locally the same
  way it runs in CI. The workflow is a thin wrapper.

### Population

Derived each run, never listed by hand:

1. Every repository in the App installation that is not archived.
2. Every recognised lockfile at any path in each default-branch tree, using
   the same recognition the conformance checker uses for its
   dependency-scan population. Both read from one shared definition, so the
   two cannot drift.

A repository with a recognised lockfile that the sweeper cannot handle (a new
ecosystem) is an error for that repository, not a skip. Zero repositories, or
zero lockfiles across the fleet, fails the run.

Held repos are included. The craft hold covers its scan schedule and its
auto-merge lane order, not whether its dependencies are fixed.

### Per repository

1. Clone the default branch shallowly with the App token.
2. Scan each lockfile with `osv-scanner` at the version the fleet's scan uses
   (v2.7.1 today), installed from the release with its checksum verified, and
   with the repo's `osv-scanner.toml` when present. JSON output.
3. **No findings.** If an open remediation PR exists, close it with a comment
   saying `main` is already clean and delete its branch. Close any open
   remediation issue the same way. Done.
4. **Any finding with no fixed version.** Open or update the repo's
   remediation issue listing each such finding. No PR. The scan stays red,
   which is correct: someone has to decide.
5. **Every finding fixable.** Update only the affected packages, under a
   7-day soak in every repository (owner-ruled 2026-12-03): no version
   published less than seven days before the run is ever selected.
   - npm: `npm update <pkgs> --package-lock-only --ignore-scripts
     --before=<run time minus 7 days>`
   - pnpm: `pnpm update -r <pkgs> --lockfile-only`, which applies the repo's
     own `minimumReleaseAge` and exemptions. The sweeper reads the setting
     that governs each lockfile first and errors unless it is a plain integer
     of at least 10080. A move to an exempt version errors for a person.
     The sweeper never adds an exemption.

   Why: the PR merges unattended, and a fresh release is the supply-chain
   window that every other unattended merge in the fleet already waits out
   (`cooldown: default-days: 7`). A fix younger than seven days goes to the
   issue with the date it clears; a person may merge sooner by hand. On the
   2026-12-03 incident the sweeper would have opened its PRs on 12-05.

   Then assert that the only changed paths are the lockfiles scanned. Any
   other change aborts that repository.
6. Re-scan. If findings remain, write the issue instead of a PR and name the
   reason for each one where it can be read: a fix outside the declared range,
   or a fix still inside the 7-day soak (npm or pnpm), with the date it clears.
7. Zero findings: commit as the App, branch
   `fleet/osv-remediation-<YYYYMMDD>`, open the PR, and arm
   `gh pr merge --squash --auto --delete-branch`. If an older remediation PR is
   open, close it as superseded and delete its branch. Branches are never
   force-pushed. If an open remediation PR already carries the same lockfile
   content, the run leaves it alone.

The PR title is `fix(deps): remediate <n> OSV finding(s)`. The body lists
each advisory, package, version before and after, the scanner result before
(the findings) and after (none), and whether GitHub has a Dependabot alert for
each, because the absence is the reason this PR exists.

### Reporting

- The job summary has one row per repository: lockfiles scanned, packages
  scanned, findings, action taken (`clean`, `pr #n`, `issue #n`, `error`).
- The run fails if any repository errored or the population was empty. A
  repository that needs a person (an issue) does not fail the run; its own red
  scan already says so, and the issue says why.
- `dry_run` performs every step except push, PR, issue and close, and prints
  what it would have done.

## Codifying it

- **FLEET.md:** a new standard entry, "Fixable advisories are remediated by the
  fleet sweeper," naming this design, the workflow, the script and its test.
  It also states that `osv-scanner.toml` and policy files are never edited
  automatically.
- **Checker:** `scripts/fleet-conformance.sh` asserts that the workflow exists
  with its daily cron, and that its latest scheduled run succeeded within 48
  hours. It reads the result remotely, as it does for other workflows.
- **Population tie:** the sweeper and the checker share one lockfile
  recognition. A test fails if they diverge.
- **fleet-template:** nothing to seed. The sweeper reaches every repository
  through the App installation, which is `all`, so a new repository is
  covered the day it is created. The FLEET.md entry states this so the
  closure rule's "seeded into fleet-template" clause reads as considered, not
  skipped.
- **AGENTS.md:** the repository contract names the second workflow that runs
  here.
- **CADENCE.md:** the weekly run reads the sweeper's last seven runs.

## Testing

`tests/osv-remediate-test.sh`, a declared `gate:`, runs the script against
real git repositories in a temp directory, with `osv-scanner`, `npm`, `pnpm`
and `gh` replaced by stubs that record their calls. Cases:

- clean repo → no PR, stale PR and issue closed
- all fixable → one PR, auto-merge armed, only lockfiles changed
- one unfixable finding → issue, no PR
- fix younger than seven days (npm and pnpm) → issue naming the clear date, no PR
- an update that touches a manifest → that repository errors
- an unsupported lockfile type → that repository errors
- empty population → run fails
- an open PR with identical content → untouched
- an open PR with different content → closed as superseded, new PR opened
- `dry_run` → no writes

It ends with two mutations. Deleting the "only lockfiles changed" assertion
must let the manifest case open a PR. Deleting the empty-population check must
let an empty run pass. Each mutation is confirmed to have landed before its
result counts.

Acceptance is live: a `workflow_dispatch` dry run against the whole fleet that
reports every repository as clean today, then a real run against a throwaway
branch carrying a known-vulnerable lockfile that yields a correct PR. That
throwaway is cleaned up afterwards.

## Calls made after the builder check

These were settled by the designer, not the owner. Each can be overruled.

- **No parent walk.** The sweeper updates only the packages an advisory names.
  When the fix lies outside a parent's range, the finding goes to the issue as
  "fix outside the declared range". Walking up the tree would turn a lockfile
  refresh into a resolver that touches packages no advisory names.
- **Open Dependabot lockfile PRs.** The sweeper's PR fixes every finding, so it
  supersedes them. Dependabot closes a PR a merged change supersedes: it closed
  thats-extra#107 on 2026-12-03. Two auto-merged lockfile rewrites from one base
  corrupted pathfinder's lockfile on 2026-09-21. To prevent a repeat, when the
  sweeper opens its PR it disarms auto-merge on every open Dependabot PR in that
  repository that touches the same lockfile, and comments why. Disarming is
  reversible: the auto-merge lane re-arms on Dependabot's next push.
- **Tool version and churn.** The lockfile is written by the version the
  repository declares: `packageManager` when present, otherwise npm bundled
  with the Node major in the repository's CI `setup-node`. A repository that
  declares neither errors. Beyond "only lockfiles changed", the diff check
  parses both lockfiles: `lockfileVersion` must not change, and every changed
  package entry must be a named package, a dependency it newly pulls in, in
  npm an existing dependency whose declared range it raised (at the location
  npm resolves from it, and never through a newly added parent), or an existing
  entry whose only change is its edge to a named package. A pnpm snapshot
  records its dependencies' resolved versions, so a transitive fix rewrites
  its parent (pathfinder's minimatch run, 2026-12-05). A raised range is a
  move the fix demanded: vite 8.3.4 to 8.4.2 raised rolldown `~1.2.12` to
  `~1.4.0` and rolldown's exact pins moved its bindings, and refusing that
  left craft on a 9.1 advisory (2026-12-16). A dependency npm refreshes
  inside an unchanged range passes only when every entry that loads it is
  already allowed, so the refresh stays inside the fix's own subtree; one
  loader outside it, the root or a workspace included, aborts (owner-ruled
  2026-12-16, after thats-extra's `@rolldown/pluginutils` held the same fix). Only a
  pure refresh qualifies: version, `resolved` and `integrity` move, `resolved`
  is the registry tarball for that exact name and version, and no dependency,
  install script or `bin` appears, since CI and deploys run install scripts. The
  version must be plain `x.y.z` and must not go down: the 7-day cutoff can
  step back below a version locked within the week, and a prerelease fails
  closed.
  Anything else aborts that repository.
- **Dependabot alert field.** Reported only when the App can read alerts. A
  403 prints "not checked (no permission)", never "no alert".

## Open for the builder

- The App's permissions must include `issues: write` and `pull_requests: write`.
  It already arms auto-merge, so `contents` and `pull_requests` are known.
  `issues` is not. If it is missing, granting it is an owner action in the App
  settings.
- How to compute a soak clear date: the fixed version's publish time plus
  seven days, from the registry.
- The label name for issues and PRs (proposal: `osv-remediation`), created on
  first use.
