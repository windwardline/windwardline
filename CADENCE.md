# Weekly fleet-health cadence

Fires every Monday 06:00 ET as a Claude Code scheduled task. This file is the
checklist the task executes; the task is only the trigger. Changing the cadence
is a PR here. Results are reported in-chat as tables — drift first,
owner-decision items last. Its eight steps are the complete pathway named by
`FLEET.md`; neither document maintains a shorter substitute list.

## Every week

1. **Conformance** — run `scripts/fleet-conformance.sh` (this repo). Mechanical
   drift is fixed same-day by the standing flow; anything requiring judgment
   goes to the owner with a proposed fix.
2. **Actions failure sweep** — for every non-archived repository under the
   account, templates and checker exceptions included, two views over runs with
   `event != pull_request`.
   **Fetch the corpus with `--paginate`, and prove it covers the window.**
   `per_page=100` sets a page size, not a result set: without `--paginate`
   `gh api .../actions/runs` returns one page and stops. Run nine fetched
   626 runs that way instead of 2,183 — pathfinder alone went from 95 to 915 —
   and the window view showed 4 failures where there were 12. Nothing errored
   and no list was empty; the busiest repos, which are the likeliest to be
   broken, simply lost the most history. `--paginate` alone is still not
   enough: the Actions API caps at 1,000 runs however you page it, and both
   levelflow-cloud and pathfinder hit that ceiling, leaving levelflow's window
   starting 08-18 when it needed 08-17. Re-fetch any repo that lands on a round
   cap in day-sliced `created=` ranges (URL-encode the comparison —
   `created=%3E%3D2026-08-17`), union, and dedupe by run `id`. Report the corpus
   size and per-repo counts, and assert the oldest `created_at` returned
   actually predates the window start — that is the only direct evidence the
   window is covered. Every rule below reasons over whatever this fetch
   returned, so all of them stay internally consistent on a truncated
   population and produce a confident clean report. The action
   list is the **latest run per workflow job**: group by
   `(workflow_id, job identity)`, take the newest, report the ones not green —
   that is what is broken now. The window
   view (runs since the previous Monday with `conclusion == failure`) is
   context only, and any entry a later green run of the same workflow job
   supersedes is reported as resolved, not as a finding.
   **Group by job, never by `workflow_id` alone.** A later green run
   supersedes a red one only if it re-did the same work, and fan-out
   workflows break that assumption: Dependabot's `dynamic` workflow emits
   one run *per ecosystem* under a single `workflow_id`, and matrix and
   per-directory workflows fan out the same way. For Dependabot the job
   identity is the leading token of `display_title` (`npm_and_yarn in /.`
   vs `github_actions in /.`). Run five swept 49 workflows, reported
   0 not-green, and both views hid the run's only real finding —
   pathfinder's `npm_and_yarn` failure at 13:12 was masked by its
   `github_actions` success at 13:36. It surfaced only because the window
   list was read by eye. This failure mode turns a real red into a
   confident clean report, so it costs more than a missed check.
   **A workflow with more than one cron fans out the same way, and job
   identity is then the set of jobs that did not skip.** A conformant
   `security.yml` carries two schedules. The exact weekly path at
   `17 9 * * 1` admits Semgrep and Secret scan. The daily path at
   `17 13 * * *` admits `Dependency scan` plus `Headers live` where present.
   Semgrep and Secret scan skip only the daily trigger. Dependency scan has no
   schedule guard, so it also runs in the weekly invocation; its required paths
   are pull request, push, and daily because its advisory input changes without
   a commit. `Headers live` runs after merge on push and on the daily schedule;
   it is never a pull-request ruleset requirement.
   The checker proves a daily cron reaches live work. No repo is held
   since 2026-12-07. While `craft` was, its dependency job ran weekly, and run
   seven found that scan failing at 09:56Z with a Headers-only success at 13:51Z the same
   day. Two runs that executed different job sets are not comparable, and the
   later cannot supersede the earlier. Read the jobs, not the run conclusion: a
   green run is evidence only for the jobs it executed. Push and cron failures
   (weekly Semgrep and Secret scan; push and daily Headers live) surface nowhere
   else. Report
   workflows examined alongside failures found, so a clean sweep is visibly
   "looked at 44, found 1". Run two swept window-only and produced 10
   findings of which 9 were already fixed hours earlier the same day.
   For event-driven workflows and error-table entries, supersession by a
   later green run is unavailable — a `dynamic` workflow fires only when
   its trigger matches again, and an error-table row is not a run at all.
   For those, establish resolution from state — the config, the alert
   count, the merged commit — before reporting the item as broken. Run
   four's two cases: mimic `Dependabot Updates` (Aug 8, `pdfjs-dist`) had
   no later run to supersede it, but `dependabot.yml` on main carried no
   ignore blocks and open alerts were 0 — resolved in state; pathfinder
   health `CONNECT_TIMEOUT` was an error-table entry whose last occurrence
   predated the merged `HEALTH_RETRY_DELAY_MS` retry, with the next 8
   scheduled `Production health` runs green — resolved in state.
   **A daily check now backstops this step, and it exists because this step is
   weekly.** Run ten found three repos whose daily `Security analysis` had been
   red for five consecutive days on two live High advisories — js-yaml and
   sharp, both fixable, both unfixed. The gates were never wrong: they went red
   and said so on every run. Nothing read them, and **a weekly review cannot
   catch a five-day fault, because its interval is the fault's whole lifetime**.
   An alert issue does not close it either — pathfinder#15 was opened by a
   working alert lane and sat unread sixteen days; anything reviewed weekly
   inherits the weekly blind spot. `fleet-red-check.sh` in `windwardline/ops`
   (private) now runs from the daily LaunchAgent, reports the latest non-PR run
   per workflow job with the same job-identity grouping this step uses, and
   writes `~/.claude/hooks/.state/fleet-status`, which the SessionStart hook
   surfaces. So a red repo reaches a person within a day. This step stays the
   authority — it reasons about supersession, resolution-in-state and holds,
   which a status line cannot — but it should now rarely be the *first* to know.
   If this sweep finds a red the daily check did not report, that is itself the
   finding: the daily check is broken or blind, and it is fixed before the red.
   **Read the OSV sweeper's last seven runs** (`fleet-osv-remediation.yml` in
   this repo) leg by leg in each step summary; any leg whose outcome is
   `error: ...` is a finding, whatever the run concluded.
3. **Open-issue and open-PR sweep** — enumerate open issues across every
   non-archived repository under the account, templates included. Automated alert issues
   (`production-alert.yml` and kin) are acted on, not just counted: an
   alert nobody sweeps is a log line — pathfinder#15 sat unread 16 days
   before the first cadence run closed it.
   Then open PRs across that same derived population and flag anything older
   than seven days. Every repo has CI and auto-merge since
   2026-12-07, so an open PR is red, held or never armed; say which.
   Nothing else watches that gap: run three found the guardrail-drift pair
   stalled since 2026-08-08 while the daily log recorded it as shipped.
   Authored is not landed — a `.remember/` daily saying work is done is not
   evidence it merged; verify against the default branch. A branch pushed with
   no PR at all is invisible to this sweep, so step 1's checker reports it as
   `unlanded-branch` (FLEET.md, Unlanded branches). Distinguish
   deliberately parked drafts (craft#5, the Lighthouse gate held until two
   studies clear 95) from stalled work. Report PRs examined alongside
   stalled found, so a clean sweep is visibly "looked at N, found 0".
   **Dependabot PRs changed shape on 2026-08-11.** In every
   repo, green patch and minor updates now land themselves, so an
   open Dependabot PR is no longer a backlog item — it is a **hold**, and the
   hold is the finding. Read the
   auto-merge run's step summary for the reason: a maintainer change on the
   released package, a pre-1.0 version, a major (labelled `deferred-major`),
   an unrecognised update type, or the `no-automerge` label. A maintainer
   change in particular is the signature the lane exists to stop at, so it is
   read the week it appears, not counted. Every repo is in the lane. Levelflow-cloud joined when the GitHub
   App landed the same evening. Run six's nine-PR pile-up is what closed this
   gap — none of them was stale enough to trip the seven-day flag.
   **A repaired credential does not retroactively unblock the PRs held behind
   it.** The lane fires on pull_request events; a secret corrected afterwards
   changes nothing until something re-runs. Run eight found three levelflow-cloud
   PRs still red on lane runs that predated the owner's fix by two hours — a
   `gh run rerun` merged the first on the spot. When a lane failure traces to a
   credential, check the secret's `updated_at` against the run, and re-run
   rather than report the hold.
4. **Runtime error sweep, environment-aware** — for each live app, pull the
   week's Vercel runtime errors (Vercel MCP or CLI); report new signatures
   and counts. The errors table mixes production and preview in one view
   and `get_runtime_errors` takes no environment parameter, so attribute
   every signature to an environment before counting it — from the row's
   branch/deployment metadata, or via `get_runtime_logs`, which does take
   `environment` (`production` | `preview`). Report the two environments
   separately: production errors are the primary finding; preview errors
   are still findings — lower severity, own table row, never dropped and
   never mixed in. Both are swept because a production-only reading is
   exactly how the breakage run four found stayed invisible —
   every preview deployment 500ed on `/` (missing Preview-scope env vars)
   while builds reported Ready and production read clean. A green build is not a
   rendering page, and "N projects clean" claimed off a mixed or
   production-only view is not a clean sweep.
   In-stack observability, deliberately: no third-party error service
   (owner decision 2026-08-04). A zero is only reportable with a probe
   showing the pipeline returns rows — read request records on at least one
   live app, in the environment being cleared — or "no errors" and "no
   telemetry" read alike. **Request records are the `requests` source**:
   `vercel logs requests --project <app> --environment production --json`.
   From CLI 64.7 the default `runtime` source, and the MCP
   `get_runtime_logs` that reads it, carry only what a function prints, so an
   app that logs nothing reads empty there while serving 200s. Run fifteen
   found four apps UNPROVEN that way.
   Runtime-log retention is one day on Pro; the errors table holds seven.
   **The preview verdict is derived, not judged:** run
   `scripts/preview-telemetry-check.sh --since <previous Monday>` (this repo).
   `n/a` when no preview could have rendered or erred: none was built in the
   window, every one was CANCELED, or the newest READY one is a static build
   with no function output (levelflow-cloud's Vite build; its runtime lives in
   Supabase). `proven` when preview log rows exist. Logs keep one day, so when
   none do, the script requests the newest READY preview once with
   `vercel curl` and reads again, and the row it caused is the proof. SSO is
   passed with each project's automation bypass, which `vercel curl` retrieves
   or generates through the CLI login and Vercel holds. Nothing is stored
   locally, and no per-app secret is ever added to Keychain (owner ruling,
   2026-09-27). `UNPROVEN` when a probe yields no row, `FAILING` when the
   preview answers 5xx (run four's case: builds Ready, every page 500): exit 1.
   A failed read is exit 2, never a pass. Run thirteen found five apps with no
   preview rows. Four were proven by the probe; levelflow is static.
5. **Guardrail drift** — every check below. A check with no script names the
   read it makes instead. First run `updater-idle-wait.sh` in
   `windwardline/ops` (private) and start only on exit 0. The daily
   toolchain updater fires near login, as this run does, and a check that reads
   tooling mid-reinstall reports a fault the next minute cannot reproduce: run
   nineteen's `mcp-health.sh` read a half-written mcp-remote that way. Exit 1
   means the updater is still running after 15 minutes or is wedged; report it
   and do not read step 5 as clean.
   - Permission surface: `scripts/permission-audit.sh` (this repo) exits
     clean — no interpreter, shell (`bash -c *`) or task-runner wildcards on standing allow,
     credential reads ask-gated, no fence-defeating local wildcards, no
     connection-string material in any settings file, house skills present,
     and — since 2026-08-11 — `~/.claude/settings.local.json` in scope. That
     file overrides the global settings for every session in every directory
     and was scanned by nothing until then; it was dated 15 July and held ten
     forbidden grants, a keychain read among them, defeating the very ask
     fence this audit asserts two checks earlier. Depth is 5 so a
     settings.local.json inside a git worktree is not invisible either,
     the machine guard hooks registered (repo-location, json-interpreter and
     connector-write PreToolUse, settings-hygiene SessionStart — the last strips forbidden
     local grants same-day; this audit is its weekly backstop). The guard's
     patterns and this audit's `LOCAL_BAD` must forbid the same set, and ops
     `tests/test_permission_patterns_in_sync.py` asserts it rather than a
     comment asking for it.
     Absolute rules: it asks whether the surface is safe, not whether it moved.
   - Change detection: `guardrail-drift.sh` in `windwardline/ops` (private)
     exits 0. It diffs the permission sets, registered hooks, and
     Codex project trust against the last committed snapshot. Exit 1 is an
     invariant violation or a missing baseline; 2 is drift to report. It
     catches the widening the audit cannot — a rule nobody has named as
     forbidden, a removed `deny`, a disarmed hook. **Run it here, at step 5.**
     After step 8 the snapshot has overwritten the baseline with the current
     state, and the check compares the live config against itself.
   - Agent exit status: `agent-exit-status.sh` in `windwardline/ops` (private)
     exits 0. launchd records a job's exit code and tells nobody, so a failing
     background job stays invisible until someone asks. On 2026-08-17 six
     non-Apple agents carried a non-zero last exit and none had produced a
     signal — `homebrew-autoupdate` among them, whose `&&` chain broke at a
     cask needing sudo, so `brew cleanup` never ran and its cache reached
     3.3 GB. It separates FAILING (ran, exited non-zero) from ORPHAN (a plist
     whose program does not exist, which cannot run and therefore never looks
     broken), and checks scheduled-job freshness and the updater lock. Exit 1 a
     job is failing, 2 orphans or staleness only. Since 2026-09-21 two more
     things are FAILING: a **live** lock holder older than the updater's
     two-hour maximum, and a logged-out `claude` CLI. A hung fleet-red call
     held the lock alive for 47 hours from 2026-09-19 while this line read
     "ok", and the CLI had been logged out since 2026-09-14 while every
     `.remember` rollup failed. The updater now terminates a wedged run of its
     own (never a reused PID) and runs each daily check under a time limit;
     a timeout logs `FAIL(142)`. It runs daily from
     `windwardline-toolchain-update` and writes the status line the SessionStart
     hook surfaces; this is the weekly backstop.
     Since 2026-09-14 it also reports **which version of each scheduled script
     would run**. An exit code says whether a job ran, never which code ran, and
     every scheduled job here points into a shared `~/Projects` checkout that
     concurrent agents move onto feature branches. A new script absent on an old
     branch exits 127 and was already visible; an OLD script present but STALE
     runs a superseded version and exits 0, and nothing saw that — a backup in
     that state produces archives built by code someone already replaced. The
     orphan section could see neither for these jobs, because it reads
     `ProgramArguments:0` and every LevelFlow job spells that `/bin/zsh`. STALE
     is its own label, not ORPHAN: the program exists and the job runs, it is
     the wrong version. A job invoked through `wl-repo-script` reports PINNED,
     resolved from `origin/<default-branch>`, and is still checked that origin
     carries the file. It follows NESTED
     invocations too, not just the plist's first hop: the toolchain updater
     lives in `~/.local/bin`, outside any repository, and invokes
     `agent-exit-status.sh`, `mcp-health.sh` and `fleet-red-check.sh` by
     absolute path from inside itself — three scripts with the full exposure
     that a plist-only check could not see, one of them this checker itself.
     Only paths under `~/Projects` are followed, depth is capped, and cycles
     terminate. A reference built from a variable cannot be resolved without
     running the script and is REPORTED as not followable rather than skipped;
     `levelflow-minute-bank-backup` carries exactly one.
     **This detects rather than prevents** — the three older
     LevelFlow jobs still resolve from the working tree and must NOT be naively
     rewired, because `backup-minute-bank.sh` derives its repo root from
     `BASH_SOURCE` and would resolve it to a temp directory, find no bank, and
     exit 0 having backed up nothing. Migrate each the next time it is edited.
   - MCP health: `mcp-health.sh` in `windwardline/ops` (private) exits 0. It
     asserts that MCP **works**, where drift detection only asserts it is
     unchanged — a config that is broken and stable passes a sameness check
     every week, which is exactly how every prior MCP repair decayed unseen
     (diagnosed 2026-08-16: an Antigravity bundle patch erased by an app
     update, five servers unpinned to `http-only` and hanging 60s+, a shadow
     registry no client reads, and a daily updater wedged on a stale lock while
     reporting exit 0). It checks transport pinning, that every stdio command
     resolves under the **GUI PATH** rather than the shell's, that no registry
     carries a literal auth header, and that no vendor app bundle has been
     patched. It never launches a server: doing so would write to the OAuth
     stores it exists to protect. Exit 1 invariant, 2 drift. It also runs daily
     from `windwardline-toolchain-update`, so detection does not depend on this
     cadence being executed.
   - Deferred ephemeral triggers: `ephemeral-trigger-check.sh` in
     `windwardline/ops` (private) exits 0, run as
     `wl-secret supabase-access-token=SUPABASE_ACCESS_TOKEN -- ./ephemeral-trigger-check.sh`.
     FLEET.md's Ephemeral resource register carries rows whose reaper is
     deferred — the provider creates nothing today and a reaper is required
     before the thing that would create it is switched on. The register records
     that obligation but cannot notice the switch being flipped: the row still
     reads "nothing yet" the day after, and `fleet-conformance.sh` still passes,
     because the credential and the row both still exist. The conformance
     checker catches a NEW vendor being adopted; this catches an ADOPTED vendor
     starting to create things. One deferred row exists today — Supabase
     branching, whose branches bill about $10 per branch-month, seven times
     Neon's, and sit outside the Spend Cap. Exit 1 means a trigger fired: write
     the reaper, then move the register row off deferred. Exit 2 is missing or
     unreadable evidence; an empty project list is 2, never a pass.
   - Cost ceilings: `cost-ceiling-check.sh` in `windwardline/ops` (private)
     exits 0, run as
     `wl-secret neon-api-key=NEON_API_KEY supabase-access-token=SUPABASE_ACCESS_TOKEN cloudflare-r2-backup=R2_TOKEN -- ./cost-ceiling-check.sh`.
     Since ops#125 it also reads Supabase add-ons, R2 storage and Vercel spend;
     given the Neon key alone it exits 2, which run twelve first read as a
     finding. A reaper bounds how MANY billable things exist; nothing bounded what each
     one is free to cost. The Neon reaper works — 93 orphaned preview branches
     and $79.60 became 4 branches and $0 — yet every surviving branch carried an
     endpoint free to autoscale to 8 CU, about $27/day each, against a Neon
     spending limit that only emails. Measured usage has never left the 0.25 CU
     floor. Capped to 2 CU on 2026-09-14; this asserts the cap is still there,
     because a fix with no assertion decays silently. It reads three things: the
     project's `default_endpoint_settings`, which the Vercel integration stamps
     onto every preview endpoint it creates; every existing endpoint, because
     defaults are not retroactive; and the branch count, because a reaper that
     stopped running looks exactly like a reaper with nothing to do. Tunables
     are FLAGS — `wl-secret` execs through `env -i`, so an env-var tunable reads
     as accepted and does nothing here. Exit 1 a ceiling is breached; 2 the
     check could not complete — a missing field, an empty population and a
     non-numeric limit all land there, because "I could not find a number above
     the ceiling" is not "every number is below it".
   - Off-box restore proof: `verify-postgres-restore.sh` in
     `windwardline/levelflow-cloud` exits 0, run from `origin/main` rather than
     the shared checkout's branch, as
     `~/.local/bin/wl-secret supabase-db-levelflow=PGPASSWORD cloudflare-r2-backup=R2_TOKEN -- ~/.local/bin/wl-repo-script /Users/peacock/Projects/levelflow-cloud scripts/ops/verify-postgres-restore.sh`.
     The daily job proves an archive EXISTS, is structurally readable, accounts
     for every table the server names, and matches its remote checksum. None of
     that is recoverability — an archive can satisfy all four and restore to an
     empty database. This pulls the newest archive back out of R2, restores it
     into a throwaway cluster on port 55432 and counts rows against live, then
     destroys the cluster. **Run it here, weekly**; the daily job deliberately
     does not, because the restore costs minutes rather than seconds. A backup
     nobody has restored from is a hope. First proof 2026-09-14: 21 populated
     tables recovered, plus three extension-owned tables asserted present in
     the archive but unrestorable into a bare cluster (pg_cron needs
     shared_preload_libraries; supabase_vault is not distributed) — those are
     checked for archive presence rather than skipped, so the data silently
     ceasing to be dumped still fires. First pinned run 2026-09-25: 21 populated
     tables from `postgres-20260924`. Exit 1 the archive does not recover;
     2 it could not be checked, and an empty bucket is the finding, not a pass.
   - Minute-bank restore proof: `verify-minute-bank-restore.sh` in
     `windwardline/levelflow-cloud` exits 0, run from `origin/main` against the
     checkout's live bank, as
     `~/.local/bin/wl-secret cloudflare-r2-backup=R2_TOKEN -- env LEVELFLOW_CHECKOUT=/Users/peacock/Projects/levelflow-cloud ~/.local/bin/wl-repo-script /Users/peacock/Projects/levelflow-cloud scripts/ops/verify-minute-bank-restore.sh`.
     `wl-secret` starts its child under `env -i`, so the checkout is named inside
     its command; unset, the script reads the extracted tree, finds no bank and
     refuses. Both proofs take `wl-secret` outermost because neither re-execs
     through it itself.
     The daily push matches the remote md5 and the parity check matches names;
     neither unpacks anything. This pulls the newest `minute-bank-<YYYYMMDD>`
     archive out of R2, tests and extracts it, and requires every restored
     data file to be the head of the live one, every sidecar's count to match
     its lines, and every live symbol the archive lacks to have started after
     the snapshot. An archive stamped more than three days before today fails:
     the daily push has stopped. First proof 2026-09-22: `minute-bank-20260922`,
     100 data files, 3,516,278 bars restored, equal to live. First pinned run
     2026-09-25: `minute-bank-20260925`, 4,615,702 bars. Exit 1 names every
     reason it does not restore.
   - R2 retention rules, then the archive objects: `r2-rules-check.sh` in
     `windwardline/ops` (private) exits 0, run as
     `wl-secret cloudflare-r2-backup=R2_TOKEN -- ./r2-rules-check.sh --levelflow-checkout ~/Projects/levelflow-cloud`.
     It replaced a hand read through the Cloudflare MCP, whose session lapsed
     on run twenty, and asserts everything below: both buckets'
     `/accounts/{account_id}/r2/buckets/{bucket}/lifecycle` and `.../lock`.
     Each answers `result.rules`. An absent `rules`, or `success: false`, is
     incomplete, not clean; an empty list is a real answer and backups must
     give exactly that from `/lock`.
     **Read `enabled` on every rule.** A rule switched off keeps its id,
     prefix and condition and enforces nothing, so a disabled rule is a
     removed rule — the likeliest silent way the archives stop being
     write-once, and the case this check exists for.
     `windwardline-backups` carries `expire-backups-after-365-days`,
     `enabled: true`, age 31536000 s, over every object — its
     `conditions.prefix` reads empty or absent, and both mean all objects —
     plus `Default Multipart Abort Rule`, `enabled: true`, age 604800 s, and no
     lock rule.
     `windwardline-archives` carries no rule that expires or transitions an
     object, only that multipart abort, and one lock rule: `enabled: true`,
     `condition.type` `Indefinite`, and no prefix — `wrangler r2 bucket lock
     add` omits the key entirely for an all-object rule rather than sending
     `""`, so absent and empty both read as all objects here too. Its
     multipart rule is the same `Default Multipart Abort Rule` at 604800 s,
     recorded by run thirteen; any other id or age is drift.
     Then the objects, because rules are not objects: list
     `windwardline-archives` and match every key and byte size against
     levelflow-cloud `docs/offbox-archives.md`. A lock dropped, an object
     deleted and the lock restored inside seven days reads clean on the rules
     alone. The monthly section streams each archive back for its md5.
     Any other rule set, or a missing or resized archive, fails the week.
     A lifecycle rule that changes deletes data with nothing to say so: a
     shorter age removes objects on R2's clock, and the restore proof above
     reads only the newest dump. An expiry rule on the archive bucket is
     drift even while the lock stands, because it deletes the moment the lock
     lapses. A removed backups rule fails too; it is the backstop for a
     writer whose prune stops. A removed lock lets a delete or an overwrite
     through, and the read is detection — any account-scoped R2 credential
     can drop that lock. The `cloudflare` row of FLEET.md's Ephemeral
     resource register says why the buckets differ; if a prefix-scoped lock
     turns out to outrank a catch-all lifecycle rule, record it there.
   - Probe evidence: `renew-probe-evidence.py` in `windwardline/ops` (private)
     exits 0, run before the two checks that read it, with the `wl-secret` line
     in its header. Seven evidence rows record a probe rather than a look at a
     console, and they used to expire waiting for a person. It runs each probe
     and dates only what passed. Commit its diff; a date that never lands still
     expires. Exit 1 a credential or control answered wrongly; 2 a probe could
     not run. It never dates a console, inventory or UI row.
   - Expiry health: `expiry-health.py` in `windwardline/ops` (private) exits 0,
     run as
     `wl-secret cloudflare-zone-admin=CLOUDFLARE_ZONE_ADMIN supabase-access-token=SUPABASE_ACCESS_TOKEN -- ./expiry-health.py`.
     It reads every domain's registry expiry, every production certificate and
     every Supabase project's completed backups. These were a monthly request
     that the owner open three dashboards. Anthropic Console spend was the
     fourth and needs no check: read 2026-12-07, the API is capped at $100 a
     month with auto-reload off.
   - Exact service baseline: `service-baseline-check.py` in `windwardline/ops`
     (private) exits 0. It verifies that all six supported client surfaces
     expose exactly Zapier, Stripe, FMP, Vercel, GitHub, Supabase, Neon through
     Vercel, Cloudflare, Groq, and Resend: no missing route, duplicate route,
     or extra business integration. Plugin registration surface — every
     `plugin.json`, `.mcp.json` and, since 2026-09-21, `hooks.json` — is
     pinned: stripe 0.8.2 added session hooks that a re-pin accepted as
     version metadata while hooks sat outside the surface. Plugin telemetry
     opt-outs in `~/.claude/settings.json` env are asserted. Static registries,
     read-only CLI status, and Keychain attribute checks are collected live;
     UI-only client inventories require complete attestations no older than 14
     days. Exit 1 is an invariant violation; 2 is missing or stale evidence.
     The checker never launches an MCP server, starts OAuth, or reads a secret.
   - Email deliverability: `wl-secret resend-api-key=RESEND_API_KEY --
     ./resend-health.py` in `windwardline/ops` (private) exits 0. Resend is the
     fleet's only outbound provider and the baseline step above asks one thing
     of it — does the credential resolve. A reachable key is not a delivered
     email. This reads the live domain, suppression and delivery populations.
     **Any suppression is exit 1**: Resend accepts a send to a suppressed
     address, marks it `suppressed`, delivers nothing and returns success, so
     the application reports a link sent and the reader waits for mail that
     cannot arrive — one address sat that way from 2026-07-28 to 2026-09-15 and
     was found by someone reading a dashboard. An unverified domain and a
     bounce or complaint rate over ceiling fail the same way. Exit 2 is
     incomplete: an unreachable endpoint, a missing `data` key (a shape change
     is not an empty list), an empty domain population, or a metrics window the
     API silently narrowed — it answers 200 with a shorter range past the
     30-day retention, and grading a window you did not receive is the defect
     the check exists to prevent. Clear a suppression only after the address is
     understood; removing one puts the address back in the send path.
   - The three AGENTS.md paths resolve to one inode (`ls -laiL`); restore the
     symlinks if not. It was four until 2026-09-01, when Gemini Code Assist was
     removed and `~/.gemini/GEMINI.md` went with it; the canonical table in
     `~/AGENTS.md` is what sets the count, and a path leaves it only when its
     client leaves the machine.
   - **Live-model evals** — run `scripts/weekly-evals.sh` once. It finds every
     repo whose `package.json` carries a model SDK, fails one that declares no
     eval, and runs each declared suite from `origin/main`. A round spends about
     nine of the account's 100 daily Groq requests, which production shares, so
     never repeat it the same day. Exit 1 is a finding: read the raw output
     before changing a prompt, since the grader can be the fault. Exit 2 is
     incomplete and never a pass.
   - **Instruction evals** — run `agent-evals.py --if-changed` in `windwardline/ops`
     (private). Nine headless sessions get the live instructions and a throwaway
     repository, and are graded on what they did. It runs only when `~/AGENTS.md`, the
     settings, a skill, an agent or a hook changed since the last full pass. Exit 1
     names a rule that no longer holds: read that case before editing the rule, since
     the grader can be the fault. Exit 2 is incomplete and never a pass.
   - `gh auth status` healthy.
6. **Stray-repo sweep** — `.git` directories under `$HOME` outside
   `~/Projects` and client-internal zones; propose a safe move for any found.
7. **Trajectory review** — read the week's dailies plus `recent.md`, and memory
   `MEMORY.md`: repeated failures, permission friction, guardrail near-misses,
   workflow inefficiencies. Durable lessons are written to memory; improvement
   candidates go to the owner as a short list.
   **The record is per project, not one directory.** `remember` writes into
   `<PROJECT_DIR>/.remember`, so a session in `~/Projects/levelflow-cloud`
   rolls up there and never touches `~/Projects/.remember`. Reading only the
   workspace root is how run nine reviewed a week in which levelflow-cloud
   logged 643 non-PR workflow runs and pathfinder 915, off a root whose newest
   daily was five days old — the evidence existed, in directories the review
   did not open. Enumerate `~/Projects/.remember` **and**
   `~/Projects/*/.remember`, and read whichever have moved this week. A quiet
   root is not a quiet week.
   **Then read three raw sessions.** `trajectory-sample.py` in `windwardline/ops`
   names the one with the most failed calls, the one with the largest context and one
   at random, with the line of each failure. A summary omits what the agent did not
   notice, so open them at those lines. Exit 2 means there was nothing to read.
8. **Meta-snapshot** — run `snapshot.sh` in `windwardline/ops` (private):
   versions the canonical standards file, global and workspace agent config,
   hooks, and agent memory. Lands by PR; aborts on key-shaped content.
   Deliberately last: the review's own memory writes belong in the same
   week's snapshot (the first run had to snapshot twice to achieve this), and
   step 5's drift check reads the baseline this step replaces.
   Once the snapshot PR merges, stamp the run complete:
   `mkdir -p ~/.local/share/windwardline && date -u +%FT%TZ > ~/.local/share/windwardline/cadence-complete`.
   `agent-exit-status.sh` in `windwardline/ops` reads that stamp daily and
   reports it stale after eight days. A scheduled run that stops at a session
   limit still reports "succeeded": 2026-10-12's ran 22 seconds and did
   nothing, and three weeks of service-baseline evidence expired before run
   fifteen found it. The stamp is written last, so only a finished run can
   write it.

## Expected absences

Runs that are *supposed* not to exist. Their absence is not drift, and a sweep
that reports it as a finding is misreading the fleet.

- ~~No `on: push` run after an auto-merged Dependabot commit.~~ **Retired
  2026-08-11.** True only while the lane ran on `GITHUB_TOKEN`. It now mints a
  GitHub App installation token, whose merges fire push workflows normally —
  verified on pathfinder#61, whose merge produced `CI` and `Security analysis`
  runs on `main` three seconds later. A missing push run after an auto-merge is
  now a **real finding**: check the lane run's summary, which names the
  credential it used, and treat `credential: GITHUB_TOKEN` as the drift.
- **`dependabot-auto-merge` reporting `skipping` on human PRs.** That is the
  job guard working. It succeeds only on Dependabot PRs, which is also why
  the conformance checker excludes it from the required-checks audit.

## Known-benign reds

Failures that recur by design. Confirm the stated condition still holds, then
move on — do not re-investigate from scratch each week.

- **pathfinder Dependabot security updates for `postcss` and `brace-expansion`**
  fail `security_update_not_possible`. Dependabot resolves declared ranges and
  cannot see pnpm `overrides`; `pnpm-workspace.yaml` already forces the whole
  tree to the non-vulnerable releases. The check that it is still benign is
  open Dependabot alerts = 0.

## First cadence of each month, additionally

- Off-box archive re-proof: stream every object in `windwardline-archives`
  back and match its md5 against levelflow-cloud `docs/offbox-archives.md`,
  then stamp that register's Last proven date. Use the restore recipe in
  that document; R2 egress is free and no extraction is needed for the hash.
  The weekly read matches key and size, which a truncated or re-uploaded
  object can survive — only the md5 answers the bytes. These archives exist
  so their sources can be deleted, and an archive nobody reads back is a
  backup that reports nothing.
- Dependabot alert counts per fleet repo (`gh api`), open items reported.
  Code-scanning has no data by design — the security workflows set
  `upload: never` — so don't query it.
