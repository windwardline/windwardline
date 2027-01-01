# windwardline — fleet standards home, operating contract

Operating contract for AI work in this repo; the global `~/AGENTS.md` still applies. Work here follows the CONVERGE cycle and delivery discipline in `FLEET.md` — find → refute → verify yourself → fix → re-rank → test → update → report; enumerate the gates rather than counting them, stage explicit paths, validate before mutating, preserve standing claims, derive populations rather than curating them, and never let a harness failure read as the subject refusing. `FLEET.md` governs where it and this summary differ — and it lives in this repo, so read it rather than this summary. It carries the same CI, ruleset and auto-merge lane as every fleet repo; having no deployment, it carries no `vercel.json`. This repo is two things: the org's GitHub profile page (`README.md`) and the fleet's standards home — `FLEET.md` (the composite fleet standard), `scripts/fleet-conformance.sh` (its deterministic enforcement), and `.github/workflows/claude-review.yml` (the fleet-reusable review workflow, `workflow_call`-only). Pull requests run `.github/workflows/ci.yml` (`verify` runs every `gate:` line below and `checker` runs the `release:` line, both on macOS because `bootstrap-repo.sh` pins Homebrew paths), `.github/workflows/security.yml` (Semgrep CE and Secret scan, also weekly), and the advisory review through `.github/workflows/claude-review-caller.yml`, the fleet caller under another name and by local path, so a pull request that edits the reusable is reviewed by its own edit. `.github/workflows/dependabot-auto-merge.yml` is the fleet lane. `verify`, `checker`, `Semgrep CE`, `Secret scan` and `Review finished` are required. Two scheduled workflows also run here. `.github/workflows/fleet-credential-canary.yml`, a daily 08:07 UTC cron (plus `workflow_dispatch`), mints an App installation token through the same pinned action the auto-merge lane uses, so a broken credential surfaces on a schedule instead of on whichever random Monday Dependabot happens to pick — the 2026-08-17 malformed `FLEET_AUTOMERGE_APP_ID` passed every check the fleet had, because the conformance checker asserts the secrets are present and presence is not validity. `.github/workflows/fleet-osv-remediation.yml`, a daily 14:07 UTC cron (plus `workflow_dispatch`), runs `scripts/osv-remediate.sh` against every repo with a lockfile and leaves each one clean, with one lockfile-only pull request, or with an issue for a finding no lockfile change can fix. Neither gates anything here, and neither is a required check.

## Laws

- Merge with `gh pr merge --squash --auto --delete-branch`; the ruleset lands it when the five required checks are green: `verify`, `checker`, `Semgrep CE`, `Secret scan` and `Review finished`. Arm it after reading the review. The review is advisory, and the canary and the sweeper gate nothing here.
- `FLEET.md` and `scripts/fleet-conformance.sh` change together, in the same change set — the document defines the standard, the script enforces it, and drift between them is a defect.
- The reusable review workflow is inherited by every fleet repo at `@main` — a merge here lands fleet-wide on the next PR. Treat edits to it with production care.
- Every line of `README.md` is a manual claim about other repos. Verify test counts, the product count, and casing against the source repos before editing — nothing here catches drift.
- Product names are spec-cased ("Levelflow Cloud"). The fleet table follows the launch registry: a launch or retirement lands here in the same change set as labs and the portfolio.
- Contact addresses follow `FLEET.md`, "Contact addresses". Both are canonical, each in its place: mlp@windwardline.com in this `README.md` and on the portfolio, hello@ on windwardline.com only. Only the owner changes the rule, by a pull request that says so.

## Declared gates

The machine-readable gate set. `scripts/fleet-conformance.sh` requires this block
and the workspace done-gate hook runs every `gate:` line before a session may
finish, so what runs is what is written here rather than what a hook guessed from
`package.json`. Each key states its own boundary: `gate:` runs at session end and
must be local and quick; `release:` runs before a pull request and may be slow;
`cadence:` is scheduled or needs the live machine and is run by neither.

```fleet-gates
gate: bash tests/bootstrap-repo-test.sh
gate: ruby tests/actions-yaml-inspector-test.rb
gate: ruby tests/github-app-key-verifier-test.rb
gate: bash tests/dependabot-auto-merge-test.sh
gate: bash tests/verify-action-pins-test.sh
gate: bash tests/secret-scan-test.sh
gate: bash tests/verify-live-headers-test.sh
gate: bash tests/preview-telemetry-check-test.sh
gate: ruby tests/media-provenance-test.rb
gate: ruby tests/supabase-grants-test.rb
gate: ruby tests/contact-addresses-test.rb
gate: bash tests/strip-ai-provenance-test.sh
gate: bash tests/scratch-clone-test.sh
gate: bash tests/lockfiles-jq-test.sh
gate: bash tests/osv-remediate-test.sh
gate: ruby tests/osv-node-major-test.rb
gate: ruby tests/osv-lockfile-diff-test.rb
gate: ruby tests/claude-review-gate-test.rb
gate: bash tests/permission-audit-matcher-test.sh
gate: bash tests/sandbox-audit-test.sh
gate: bash tests/weekly-evals-test.sh
gate: git diff --check
release: bash tests/fleet-conformance-test.sh
cadence: bash scripts/fleet-conformance.sh
cadence: bash scripts/preview-telemetry-check.sh
cadence: bash scripts/weekly-evals.sh
```
