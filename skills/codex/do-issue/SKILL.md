---
name: do-issue
description: Execute one ready-for-agent ticket end-to-end to a draft PR in the merge queue (the agent that merges it marks it done). Use when the user wants to work the next ticket from the issue tracker, or build a specific ticket they name. The executor end of the to-prd → to-issues → triage pipeline.
---

# Do Issue

Build one `ready-for-agent` ticket to an open PR in review — the executor end of `to-prd` → `to-issues` → `triage`. **One ticket per run**, the same lifecycle every time. The ticket ends at `in-review`; the agent that merges its PR sets `done`. End the run only at step 8 *done* or an explicit stop condition (non-AFK ticket, open blocker, `<<<NO_OPEN_ISSUES>>>`, or a person-only decision handed back per step 2) — a failed gate means fix and re-run, not stop.

> **Never end the run while work is in flight.** A backgrounded test run, a rebuilding
> container, a CI job, a delegated sub-agent — none of these is a place to stop and report
> status. Wait for it, read its result, and carry on to the end of the lifecycle. "I'll push
> once the suite reports" is a failed run: the work is uncommitted, no PR exists, and in an
> autonomous loop the whole ticket is redone from scratch at full cost — while the dirty tree
> you left behind stops the loop's next sync entirely. If a job genuinely cannot be waited on,
> that is a blocker to state as one, not a reason to end mid-lifecycle. (Observed twice on
> 2026-08-02: two agents spent $18 between them and shipped nothing.)

> **Arming a background watcher, or delegating and ending the turn, is the same failure — and it
> is the one that keeps happening.** The runner spawns you with `codex exec`: single-shot. Your
> final message ends the process, and any watcher, background shell task, wake-on-event or
> still-running sub-agent dies with it. There is no next turn to wake into. That escape hatch is
> real in an interactive session and does not exist here. On 2026-08-05 a build agent finished
> map-evolution ticket 09 — 816 verified lines, backend e2e 14/14, backend units 1887/1887 — then
> wrote "the only outstanding item is the browser verification agent; I'll commit and PR as soon
> as it reports" and ended the turn. $37.84 spent, nothing committed, no PR, and the loop's ledger
> held a branch that did not exist on the remote. **When a wait outlives one shell call, make the
> call again.** Never hand the waiting to anything outside your own turn.

> **Commit as soon as the gate is green — never hold a verified slice uncommitted while waiting on
> anything.** That one habit turns every failure above into a recoverable one. What made ticket 09
> worse than a lost turn was its migration: already applied to the worktree's database, but absent
> from the base branch once the abandoned unit branch was left behind — an *orphaned* migration,
> which `db:check` fails on. The loop could then not restart to merge the very PR that would have
> cleared it, and a human had to break the deadlock by hand.

The tracker spec — where tickets live, the issue file format, the find-work command, and the triage roles — is defined in `docs/agents/issue-tracker.md` + `docs/agents/triage-labels.md` (reached via the repo's `## Agent skills` block). Read them; this skill does not restate them. If that config is missing, stop and ask the user where the tracker config lives — do not guess a tracker layout.

## Process

- Scratch folders: make them with `d=$(mktemp -d)` and leave them; `/tmp` is cleared
  at reboot. Never chain `rm -rf` into a longer command: when a permission check blocks
  it, the whole command line is lost.

### 1. Select the ticket

If the user named a ticket, use it. Otherwise grep the `ready-for-agent` queue. A ticket with a `**Priority:** next` line whose `**Blocked by:**` is `None` or already `done` comes first (the lowest-numbered of them). Otherwise take the **lowest-numbered `NN-*.md`** whose `**Blocked by:**` is `None` or a ticket already marked `done`. The PRD is not a ticket — skip it. A blocker at `in-review` is **not** done: its PR is open and has not merged, so its code is not on `main`. Skip that ticket and take the next startable one.

Stop and surface to the user — build nothing — if the ticket is not AFK (`**Triage:** ready-for-human`) or a blocker is still open. If **nothing qualifies** (no `ready-for-agent` ticket with all blockers satisfied), print exactly `<<<NO_OPEN_ISSUES>>>` and stop — nothing else (an autonomous merge loop reads this token to know the backlog is empty).

State the chosen ticket's number and title before going on.

**A QA ticket** (file `NN-qa-*.md`): work it as `docs/agents/qa.md` says, in place of steps 2–6. It changes no product code and opens no PR.

✓ **Done when:** one AFK issue file is chosen, its number and title are stated, and every blocker it names is `done`.

### 2. Read the contract

The ticket's **Agent Brief** (or its *What to build* + *Acceptance criteria*) is **the contract** — the spec you build against. Read it in full. From the parent PRD read the *Problem Statement*, *Solution*, *Implementation Decisions* and *Testing Decisions* (the seams step 4 tests at): list its headings first (`rg -n "^## " <PRD>`) and skip the *User Stories* list unless the ticket cites a story, because a PRD can be 5–25k tokens. Then load the owning context the way `docs/agents/domain.md` says: the Core terms of the `**App:**`'s `CONTEXT.md`, a search for any other term, and the ADRs its index names for that area. Never read a whole glossary or ADR folder. Work in glossary vocabulary. If the contract contradicts an ADR, stop and surface it instead of overriding.

**Stopping on a decision — hand the ticket back.** First run the tracker's *Filing gate* (`docs/agents/issue-tracker.md`). A recorded answer or a general best practice is not a stop: build to it and cite it in the PR body. Stop only for: contract vs ADR conflict, provider docs that disprove the brief, or gate rule 3 (no recorded answer and no best practice). A ticket left `ready-for-agent` is re-picked every loop cycle and stops the loop after `MAX_FAILS` (pay-adjustments 18, 2026-09-26: three identical stops; ticket 22 never ran). Required, in order:
1. Append a dated `## Comments` entry: evidence (symbols, command + result, doc links), the searches you ran for a recorded answer, and the decision as 2–3 lettered options, recommendation first.
2. Set `**Triage:**` to `ready-for-human` (product/scope decision) or `needs-info` (waits on an outside fact).
3. No stray branch: delete an empty one you created; push real work as `wip/<slug>` and name it in the comment.
4. End with a short summary. Do not print `<<<NO_OPEN_ISSUES>>>`.

Not a decision: a failed gate, a flaky test, hard code. Fix those.

✓ **Done when:** you can restate the acceptance criteria as a checklist, you know the owning context, and you know the PRD's test seams.

### 3. Branch

Create a fresh `<type>/<desc>` branch **sourced from the latest `origin/main`** — never check out, pull, or commit on `main`/`master` itself. This is the **worktree-safe** rule: a git worktree refuses to check out a branch another worktree already holds, so branch *off* `main` (a ref you read) instead of *switching to* it (a branch you'd occupy). The same flow then runs identically in the primary checkout and in any worktree.

**Always create a new branch — never build on the branch HEAD already sits on.** A run that starts inside a worktree finds that worktree's own long-lived branch checked out, and that branch is usually behind `main`. It is not yours and it is not fresh. Branch anyway, every run, before touching a single file.

**`git fetch` is not optional.** `origin/main` is a *local cache* of the remote, and a stale cache is exactly this bug: branching off an unfetched `origin/main` silently sources week-old code, the build goes green against the wrong base, and the regression only appears after merge. Fetch, then **prove** you are fresh — don't assume it:

```bash
git fetch origin main
git switch --no-track -c <type>/<desc> origin/main

# Prove it: the cached ref matches the real remote AND your HEAD contains it.
[ "$(git rev-parse origin/main)" = "$(git ls-remote origin main | cut -f1)" ] \
  && git merge-base --is-ancestor origin/main HEAD \
  && echo "FRESH — branched from origin/main $(git rev-parse --short origin/main)" \
  || echo "STALE — stop, re-fetch, re-branch. Do not build."
```

The `ls-remote` comparison is the part that matters: an ancestor check *alone* passes trivially when the fetch was skipped, because a stale `origin/main` is trivially an ancestor of itself. Only the remote comparison catches a skipped fetch.

- **Never** run `git switch main` / `git checkout main` / `git pull` on `main` — it collides the instant another worktree has `main` checked out (an intermittent, hard-to-debug failure) and is unnecessary here.
- `--no-track` stops the new branch adopting `main` as its upstream, so a later bare `git push` can't target `main`.
- **Stacked PR** — only when this ticket genuinely needs an unmerged prior slice's code: source off that slice instead (`git switch --no-track -c <type>/<desc> origin/<slice-branch>`), note the dependency, and never let that base branch be deleted while this PR is open. Run the same proof against that slice's branch.

✓ **Done when:** the freshness check printed `FRESH`, on a branch you created in this run — not one you inherited, and never `main` itself.

### 4. Build the tracer bullet

Implement the slice end-to-end through every layer it touches. Hold to the contract's *Out of scope*; do not gold-plate. Before you write code, read the build skill's file and follow it:

1. Feature: read `skills/tdd/SKILL.md`. The PRD's *Testing Decisions* are the pre-agreed seams. If the slice needs a seam the PRD does not name, use the highest existing seam that reaches the behaviour, and name the new seam in the PR body.
2. Bug: read `skills/diagnosing-bugs/SKILL.md`.
3. Domain work: also read `skills/<name>/SKILL.md` for each stack skill the ticket or PRD names (`nodejs-backend-patterns`, `react-best-practices`, …).

Test while you build: after each change, run the affected workspace's typecheck and lint first, then the one test file you are changing, the same way step 5 runs tests. Fast checks go first: a lint or typecheck error found after a long test run costs a second test run. The full gate runs once, in step 5 — the full local suite, not a subset: the merge agent runs only the tests of the changed code and relies on this run, so a break you find here is yours to fix.

**Tidy pass — product PRs over 300 lines (trial from 2026-11-30, 10 PRs).** Commit the slice first, then count its product lines (`<base>` = `origin/main`, or the slice branch of a stacked PR):

```bash
git diff --numstat <base>...HEAD -- apps backend packages ':!**/*.spec.*' ':!**/*.test.*' ':!**/*.stories.*' ':!**/test/**' ':!**/__tests__/**' ':!**/package-lock.json' ':!**/*.md' | awk '{ n += $1 + $2 } END { print n + 0 }'
```

300 or less: skip it and write `Tidy: skipped (N lines)` in the PR body. Over 300: make **one** pass over your own diff, yourself, with no helper. Read `skills/code-review/SKILL.md` (its smell baseline), then remove from the code **this PR adds or changes**: dead code and unused exports, duplicated logic, a helper the repo already has, speculative options, names and comments that no longer match. Keep the behaviour: tests keep their assertions, and contracts, DTOs, migrations and shared components keep their shape. Run the affected test files, then commit it alone as `refactor: tidy pass`. One pass only; what stays goes to review. Write in the PR body: `Tidy: N product lines, +A/-D in <sha> — <what you changed, or "nothing to change">`.

✓ **Done when:** every acceptance criterion is satisfied by something you built, and the tidy pass ran or was skipped with its count.

### 5. Go green — verify by running, not reading

**Re-sync first — `main` moved while you were building.** Branching fresh in step 3 only guarantees freshness *at step 3*; a build that takes an hour is testing against an hour-old base. Verifying against a stale base is how a green local run turns into a red CI run, and how an already-fixed bug appears to come back (the running container serves your branch's behind-`main` code):

```bash
git fetch origin main
git merge-base --is-ancestor origin/main HEAD && echo "UP TO DATE" || echo "BEHIND — sync before verifying"
```

If it reports `BEHIND`, sync before running the gate — and re-run the gate afterwards, because the merge can break it:

- **Branch not pushed yet** → `git rebase origin/main` (clean history, safe while the branch is local-only).
- **Branch already pushed** → `git merge origin/main`. Do **not** rebase a pushed branch: it needs a force-push, which is hook-blocked.
- Conflicts → read `skills/resolving-merge-conflicts/SKILL.md` and follow it; never `--abort` back to the stale base.

After syncing, rebuild and restart the affected Docker services before testing — the containers are still serving pre-merge code.

Discover the repo's quality gate first (`cat package.json`, `ls .github/workflows`), then run the full local check — typecheck · lint · unit tests · build · the E2E specs the change affects. Note the commit SHA it ran on and the commands: the PR body records them (step 6), and the review stage trusts them instead of running the full suite again. Check **each acceptance criterion by executing the actual check** (`agent-browser`, `design-review`, a query, a request, a test run) — never by inspecting code or diffs. A criterion you cannot execute stays unchecked: report it as such, do not claim it.

**Run the local suites the way CI runs them, each with a bound.** When one test command runs several suites in one process (AgCore: `apps/agcore-web` `npm test` = the `unit` and `browser` vitest projects together), run them as separate commands as CI's lanes do, cap workers, and wrap each in `timeout`: for example `VITEST_MAX_WORKERS=6 timeout 25m npx vitest run --project unit` and `VITEST_MAX_WORKERS=4 timeout 25m npx vitest run --project browser --retry=1`. A run with no new output for ~5 minutes is a hang, not slowness: stop it and run it once more, then report it — never wait on a silent run. A build that fails with `EACCES` / "permission denied" on `dist/` or other build output is root-owned output from a container build, not a code error: give the files back (`docker run --rm --user 0 --entrypoint chown -v "$PWD:/w" <this stack's web image> -R "$(id -u):$(id -g)" /w/<path>`) and build again. (Tracked fixes in AgCore: `ci-self-hosted-runner` tickets 29–31; once they merge, `scripts/ci-local.sh` does both for you.)

If this ticket adds a DB migration, apply it to **the current worktree's own database** before testing — each worktree runs a separate DB volume, so tests and runtime exercise that stack, not main's.

**Findings (build, gate, frontend review) → tracker *Filing gate*.** On the screens and in the code this PR touches, fix what a recorded decision or a best practice settles; cite the source or the practice in the PR body. Surface what stays open (rule 3). What is left outside this PR is recorded and listed under "Found outside this PR". Before you record anything, apply rule 4: an older or outside fault that meets its limits is fixed here and listed in the PR body under "Fixed on the way" (`none` when there is none). Everything else is one line in the folder's `FINDINGS.md` (rule 5); QA turns the lines into tickets. File a ticket yourself only in rule 6's emergencies. Leave QA's `**Blocked by:**` as it is. A contract line "file a follow-up ticket" means: run the Filing gate. Give `frontend-review` the base SHA and this PR's changed files, so it marks each finding `in scope` or `outside`.

✓ **Done when:** the branch contains `origin/main`, the gate is green, and every acceptance criterion was confirmed by a command you ran — in that order, on that base.

### 6. Open the draft PR

Only after the full local CI gate in step 5 passes, push the branch explicitly
(it has no upstream after step 3's `--no-track`) and open a draft PR:

```bash
git push -u origin HEAD
gh pr create --draft --base main   # use --base <slice-branch> only for a stacked PR
```

Keep the PR in draft throughout review and fixes. The repository runs Static and
Build on drafts and defers its full test/E2E jobs until the PR is ready. Do not
mark it ready, and **do not wait for GitHub CI on the draft**: the full local
check in step 5 is the gate. `$do-pr` owns the ready transition after review and
fixes, followed by one full CI run and the merge (wt1 waited ~52 min on the draft
of #3185 for checks the merge stage runs again). A draft does not replace the
full local gate before PR creation.

Write the PR body with exactly these three sections, in the glossary's words:

```markdown
## Summary

<what the slice does, in 1–3 lines. Add a call tree, file tree, component tree or
diff sketch only when the change has structure worth showing.>

Ticket: <path to the ticket file>

## Evidence

Local checks green at <sha>: <each command you ran in step 5>
Tidy: <the line from step 4>

- **Before:** <failing test run, output, or screenshot>
  **After:** <passing test run, output, or screenshot>
- <each acceptance criterion> — <the check you ran in step 5, and its result>

## Merge danger

**Door:** <one-way or two-way>
**Blast radius:** <one word>

<optional: what could break, and for whom>
```

Rules for the sections:

1. Local checks green at: the commit SHA of step 5's full local check and its commands. The review stage runs only lint, typecheck and the tests of the files it changes, because of this line; leave it out and it runs your tests again.
2. Evidence: name the exact test that failed before and passes after, with its command, or show the output. Add a screenshot when the change is visual and you have one.
3. Door: write `two-way` when a revert and redeploy undo the change completely. Write `one-way` for a migration that drops or rewrites data, a message or email already sent, a side effect in an external system, or a contract other code now depends on.
4. Blast radius: name who or what breaks if it goes wrong (one screen, one app, every tenant, payroll). `$do-pr` reads this section and may only raise its risk tier from it.

✓ **Done when:** local CI passed, the PR exists as a draft, names the ticket and
has all three body sections, including `Local checks green at <sha>`. Remote CI,
conflicts with `main` and the ready transition belong to `$do-pr`.

### 7. Close the loop in the tracker

In the ticket file: flip `**Triage:**` to `in-review` and append a dated `## Comments` line linking the PR. **Never modify the parent PRD.** Not `done`: a ticket is done only after its PR merged, and the agent that merges it (`$do-pr`) sets `done`. Until then the loops do not build a ticket it blocks. Then name the tickets this unblocks once it merges, and go on to step 8 — the next run takes the next ticket. (Write the tracker file only; do not commit it or run its scripts if the tracker lives in an externally-managed store — follow the repo's tracker config.)

✓ **Done when:** the ticket's `**Triage:**` reads `in-review` and a `## Comments` entry links the PR.

### 8. Hand the PR to the merge queue

Add the label `merge-queue`. It is the one signal that the PR is complete: the
review loop and the merge loop take labelled PRs in order. Do not merge it
yourself.

```bash
gh api -X POST "repos/{owner}/{repo}/issues/<#>/labels" -f "labels[]=merge-queue"
```

Leave the label off only when one of these holds — those pipelines merge their
own PRs:

1. Your instructions say your loop merges its own PR (`issue-loop.sh` and the
   maintenance loop say so).
2. The branch is on another pipeline's lane: `admin-panel/` (admin loop) or
   `documentation/` (docs loop).

**Offer the owner an immediate merge — interactive sessions only, never in a
loop run.** After the change summary, below *Concerns*, end your answer with
this line:

> Should I merge this myself? Say `merge`.

When the owner answers `merge`:

1. Read the PR's queue state:
   `awk -F'\t' -v pr=<#> '$2 == pr { print $7 }' ~/.local/state/agcore/pr-queue.tsv`
   (empty = not queued yet; a line with no 7th column = `queued`). `reviewing`
   or `merging` → a loop already holds it and will merge it: say so and stop.
   Leave the label on.
2. Remove the label: `gh api -X DELETE "repos/{owner}/{repo}/issues/<#>/labels/merge-queue"`. Read the queue
   state again. If a loop claimed it in between, put the label back, say so and
   stop.
3. Run `$do-pr auto #<#>` in a fresh agent session if this host supports one,
   else in this session. Wait for it and report its sentinel (`MERGED` or
   `MERGE_BLOCKED` with the reason).

✓ **Done when:** the PR carries `merge-queue` (or one of the exceptions holds),
and an interactive answer ends with the merge offer.

## Bounded delegation

Do routine work in the main session. If this host supports delegation, use at most
two implementation helpers and one frontend reviewer per ticket, with distinct
scopes and no nested delegation. Reuse helpers for follow-up work. Preserve this
host’s configured models; Claude-specific Sonnet/Opus routing belongs to Claude.
