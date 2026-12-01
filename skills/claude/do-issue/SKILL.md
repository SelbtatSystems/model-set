---
name: do-issue
description: Execute one ready-for-agent ticket end-to-end to a draft PR in the merge queue (the agent that merges it marks it done). Use when the user wants to work the next ticket from the issue tracker, or build a specific ticket they name. The executor end of the to-prd → to-issues → triage pipeline.
---

# Do Issue

Build one `ready-for-agent` ticket to an open PR in review — the executor end of `to-prd` → `to-issues` → `triage`. **One ticket per run**, the same lifecycle every time. The ticket ends at `in-review`; the agent that merges its PR sets `done`. End the run only at step 8 *done* or an explicit stop condition (non-AFK ticket, open blocker, `<<<NO_OPEN_ISSUES>>>`, or a decision only a person can make — which you hand back per step 2's *Stopping on a decision*) — a failed gate means fix and re-run, not stop.

## Never end with work in flight

The autonomous runner starts you with `claude --print`: single-shot. Your final message ends the process, and every background Bash task, Monitor, wake-on-event and still-running subagent dies with it. There is no next turn to wake into.

- **Wait for everything you start** — a test run, a rebuilding container, a CI job, a subagent. Read its result and carry on to the end of the lifecycle. "I'll push once the suite reports" leaves nothing committed and no PR, and the loop redoes the whole ticket at full cost.
- **When a wait outlives one Bash call, make the call again.** Never hand the waiting to a Monitor, a background task, or the end of your turn.
- **Commit as soon as the gate is green.** A committed slice survives any later failure; a verified slice held uncommitted can leave an orphaned migration that blocks the loop until a person repairs it.
- **Leave the tree clean.** A dirty tree stops the loop's next sync.
- **Scratch folders: `mktemp -d`, never `rm -rf`.** Make a scratch folder with `d=$(mktemp -d)` and leave it; `/tmp` is cleared at reboot. The permission check blocks `rm -rf`, and a blocked part blocks the whole command line, so `rm -rf /tmp/x && git status && gh pr checks N` loses all three (4 builds on 2026-11-28).

If a job genuinely cannot be waited on, state it as a blocker. The runs behind these rules: [references/incidents.md](references/incidents.md).

Keep delegation bounded: at most two implementation helpers plus one frontend reviewer per ticket. **Start independent helpers at the same time** — several Agent calls in one message, each in the foreground — when their scopes do not depend on each other (code and its docs/skill text; backend and frontend against an agreed contract). Starting them one after the other makes you wait for the sum, not the longest (ticket 48: the docs helper waited 55 min for the code helper it did not need). Implementation helpers use Opus (`model: "opus"`) at high effort, work on distinct scopes, and do not launch agents of their own. Reuse an existing helper for follow-up work instead of spawning per file or per finding.

**Three jobs always go to a cheaper helper, never to you.** Every turn of yours re-sends your whole context, so a job you do yourself costs far more than the same job in a small helper:

- **Code research** — a question that needs more than ~3 searches or file reads (where something lives, how a flow works, which callers a change touches): `code-researcher` (Sonnet 5.5, xhigh). Ask one question; you get a deep report — moving parts, flow, blast radius, guards, tests, risks — with `file:line` evidence. Read a file yourself only when you are about to edit it.
- **Browser work** — every `agent-browser` step and every screenshot: `browser-check` (Sonnet 5.5, high) for pass/fail checks, `frontend-review` (Sonnet 5.5, high) for the ticket's browser critique. Never run `agent-browser` or read a screenshot yourself.
- **Waiting on GitHub** — any CI run or PR check you must wait for: `ci-waiter` (Haiku). Give it the repo path, the PR or run ID and the HEAD SHA; you stay blocked on it, and it answers green, or red with the failed job's log tail. You diagnose and fix. One-shot `gh` commands (`gh pr create`, `gh pr view`) stay with you.

Start these helpers in the foreground (`run_in_background: false`) and wait for their answer — that is the "wait for everything you start" rule above. Do not read the same files yourself while a researcher works: you pay for the reads twice (build of #3169: 2.5 min of duplicate reads).

The tracker spec — where tickets live, the issue file format, the find-work command, and the triage roles — is defined in `docs/agents/issue-tracker.md` + `docs/agents/triage-labels.md` (reached via the repo's `## Agent skills` block). Read them; this skill does not restate them. If that config is missing, stop and ask the user where the tracker config lives — do not guess a tracker layout.

## Process

### 1. Select the ticket

If the user named a ticket, use it. Otherwise grep the `ready-for-agent` queue. A ticket with a `**Priority:** next` line whose `**Blocked by:**` is `None` or already `done` comes first (the lowest-numbered of them). Otherwise take the **lowest-numbered `NN-*.md`** whose `**Blocked by:**` is `None` or a ticket already marked `done`. The PRD is not a ticket — skip it. A blocker at `in-review` is **not** done: its PR is open and has not merged, so its code is not on `main`. Skip that ticket and take the next startable one.

Stop and surface to the user — build nothing — if the ticket is not AFK (`**Triage:** ready-for-human`) or a blocker is still open. If **nothing qualifies** (no `ready-for-agent` ticket with all blockers satisfied), print exactly `<<<NO_OPEN_ISSUES>>>` and stop — nothing else (an autonomous merge loop reads this token to know the backlog is empty).

State the chosen ticket's number and title before going on.

**A QA ticket** (file `NN-qa-*.md`): work it as `docs/agents/qa.md` says, in place of steps 2–6. It changes no product code and opens no PR.

✓ **Done when:** one AFK issue file is chosen, its number and title are stated, and every blocker it names is `done`.

### 2. Read the contract

The ticket's **Agent Brief** (or its *What to build* + *Acceptance criteria*) is **the contract** — the spec you build against. Read it in full. From the parent PRD read the *Problem Statement*, *Solution*, *Implementation Decisions* and *Testing Decisions* (the seams step 4 tests at): list its headings first (`rg -n "^## " <PRD>`) and skip the *User Stories* list unless the ticket cites a story, because a PRD can be 5–25k tokens. Then load the owning context the way `docs/agents/domain.md` says: the Core terms of the `**App:**`'s `CONTEXT.md`, a search for any other term, and the ADRs its index names for that area. Never read a whole glossary or ADR folder. Work in glossary vocabulary. If the contract contradicts an ADR, stop and surface it instead of overriding.

**Stopping on a decision.** First run the tracker's *Filing gate* (`docs/agents/issue-tracker.md`). A recorded answer or a general best practice is not a stop: build to it and cite it in the PR body. Stop only when the contract contradicts an ADR, a provider's docs disprove the brief, or the gate's rule 3 applies (no recorded answer and no best practice). When that happens, hand the ticket back before you end the run. Otherwise it stays `ready-for-agent`, the autonomous issue-loop picks the same lowest-numbered ticket every cycle, and it stops after `MAX_FAILS` identical failures while tickets it could build wait behind it. To hand it back:
- Append a dated `## Comments` entry with the evidence (file and symbol names, the command you ran and its result, doc links), the searches you ran for a recorded answer, and the decision as **2–3 lettered options**, with your recommendation first.
- Flip `**Triage:**` to `ready-for-human` for a product or scope decision, or to `needs-info` when the ticket waits on an outside fact (provider docs, a sandbox result).
- Leave no stray branch: delete an empty local branch you created; push a branch that has real work as `wip/<slug>` and name it in the comment.
- End the run with a short summary. Do not emit `<<<NO_OPEN_ISSUES>>>` — other tickets may still be ready.

A failed gate, a flaky test, or code that is hard to write is **not** a decision. Fix it.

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

Implement the slice end-to-end through every layer it touches. Hold to the contract's *Out of scope*; do not gold-plate. Load the build skill with the Skill tool — a skill named only in prose does not load:

- **Feature** → call the Skill tool with "tdd". Hand it the PRD's *Testing Decisions* as the pre-agreed seams. If the slice needs a seam the PRD does not name, use the highest existing seam that reaches the behaviour, and name the new seam in the PR body so review can judge it.
- **Bug** → call the Skill tool with "diagnosing-bugs".
- **Domain work** → also call the Skill tool for each stack skill the ticket or PRD names (`nodejs-backend-patterns`, `react-best-practices`, …).

Test while you build: after each change, run the affected workspace's typecheck and lint first, then the one test file you are changing, the same way step 5 runs tests. Fast checks go first: a lint or typecheck error found after a long test run costs a second test run. The full gate runs once, in step 5 — the full local suite, not a subset: the merge agent runs only the tests of the changed code and relies on this run, so a break you find here is yours to fix.

**Tidy pass — product PRs over 300 lines (trial from 2026-11-30, 10 PRs).** Commit the slice first, then count its product lines (`<base>` = `origin/main`, or the slice branch of a stacked PR):

```bash
git diff --numstat <base>...HEAD -- apps backend packages ':!**/*.spec.*' ':!**/*.test.*' ':!**/*.stories.*' ':!**/test/**' ':!**/__tests__/**' ':!**/package-lock.json' ':!**/*.md' | awk '{ n += $1 + $2 } END { print n + 0 }'
```

300 or less: skip it and write `Tidy: skipped (N lines)` in the PR body. Over 300: make **one** pass over your own diff, yourself, with no helper. Read `~/.claude/skills/two-axis-review/smells.md`, then remove from the code **this PR adds or changes**: dead code and unused exports, duplicated logic, a helper the repo already has, speculative options, names and comments that no longer match. Keep the behaviour: tests keep their assertions, and contracts, DTOs, migrations and shared components keep their shape. Run the affected test files, then commit it alone as `refactor: tidy pass`. One pass only; what stays goes to review. Write in the PR body: `Tidy: N product lines, +A/-D in <sha> — <what you changed, or "nothing to change">`.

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
- Conflicts → call the Skill tool with "resolving-merge-conflicts"; never `--abort` back to the stale base.

After syncing, rebuild and restart the affected Docker services before testing — the containers are still serving pre-merge code.

Discover the repo's quality gate first (`cat package.json`, `ls .github/workflows`), then run the full local check — typecheck · lint · unit tests · build · the E2E specs the change affects. Note the commit SHA it ran on and the commands: the PR body records them (step 6), and the review stage trusts them instead of running the full suite again. Check **each acceptance criterion by executing the actual check** (a `browser-check` or `frontend-review` helper for UI, a query, a request, a test run) — never by inspecting code or diffs. A criterion you cannot execute stays unchecked: report it as such, do not claim it.

**Run the local suites the way CI runs them, each with a bound.** When one test command runs several suites in one process (AgCore: `apps/agcore-web` `npm test` = the `unit` and `browser` vitest projects together), run them as separate commands as CI's lanes do, cap workers, and wrap each in `timeout`: for example `VITEST_MAX_WORKERS=6 timeout 25m npx vitest run --project unit` and `VITEST_MAX_WORKERS=4 timeout 25m npx vitest run --project browser --retry=1`. A run with no new output for ~5 minutes is a hang, not slowness: stop it and run it once more, then report it — never wait on a silent run. A build that fails with `EACCES` / "permission denied" on `dist/` or other build output is root-owned output from a container build, not a code error: give the files back (`docker run --rm --user 0 --entrypoint chown -v "$PWD:/w" <this stack's web image> -R "$(id -u):$(id -g)" /w/<path>`) and build again. (Tracked fixes in AgCore: `ci-self-hosted-runner` tickets 29–31; once they merge, `scripts/ci-local.sh` does both for you.)

If this ticket adds a DB migration, apply it to **the current worktree's own database** before testing — each worktree runs a separate DB volume, so tests and runtime exercise that stack, not main's.

**Findings from the build, the gate and the frontend review** go through the tracker's *Filing gate*. Fix in this PR what a recorded decision or a best practice settles, on the screens and in the code this PR touches, and cite the source or the practice in the PR body. Surface what stays open (rule 3). What is left outside this PR is recorded and listed under "Found outside this PR". Before you record anything, apply rule 4: an older or outside fault that meets its limits is fixed here and listed in the PR body under "Fixed on the way" (`none` when there is none). Everything else is one line in the folder's `FINDINGS.md` (rule 5); QA turns the lines into tickets. File a ticket yourself only in rule 6's emergencies. Leave QA's `**Blocked by:**` as it is. A contract line that says "file a follow-up ticket" means: run the Filing gate. Give `frontend-review` the base SHA and this PR's changed files, so it marks each finding `in scope` or `outside`.

✓ **Done when:** the branch contains `origin/main`, the gate is green, and every acceptance criterion was confirmed by a command you ran — in that order, on that base.

### 6. Open the PR

Push the branch explicitly (it has no upstream after step 3's `--no-track`), then open the PR:

```bash
git push -u origin HEAD
gh pr create --draft --base main   # use --base <slice-branch> only for a stacked PR
```

**Open it as a draft.** `ci.yml` gates its two expensive jobs — Tests (~14 min) and E2E (~47 min), 61 of the 65 billed minutes per run — on the PR being marked ready for review. Static and Build still run on a draft, so you keep fast typecheck/lint/build feedback. This matters because the merge agent pushes review patches: measured on recent branches, one PR triggered 3 full runs typically and 7 at worst. As a draft that is **one** full run, taken once at the end.

`/do-pr` marks the PR ready before it merges — that is what fires the gated jobs. Never mark it ready yourself here; a PR that is ready before review has been done pays for CI on code the review is about to change.

Write the body in this shape — short prose, in the glossary's words:

```markdown
## Summary

<what the slice does, in 1–3 lines. Add the smallest picture that makes it clear —
a call tree, file tree, component tree or diff sketch — only when the change has structure worth showing.>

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

- **Local checks green at** — the commit SHA of step 5's full local check and its commands. The review stage runs only lint, typecheck and the tests of the files it changes, because of this line; leave it out and it runs your tests again.
- **Evidence** — show the exact test that failed before and passes after (its name and command), or the output; a screenshot when the change is visual and you have one.
- **Door** — two-way when a revert and redeploy undo it completely; one-way when they cannot: a migration that drops or rewrites data, a message or email already sent, a side effect in an external system, a contract other code now depends on.
- **Blast radius** — who or what breaks if it goes wrong: one screen, one app, every tenant, payroll. `do-pr` reads this section and may only raise its risk tier from it.

**Do not wait for GitHub CI on the draft.** Your full local check in step 5 is the gate; the merge stage merges `main`, fixes conflicts on the spot, marks the PR ready and waits for the full CI run once (wt1 waited ~52 min on the draft of #3185 for checks the merge stage runs again).

✓ **Done when:** the draft PR exists, names the ticket, and its body has all three sections, including `Local checks green at <sha>`.

### 7. Close the loop in the tracker

In the ticket file: **tick each `## Acceptance criteria` box you confirmed in step 5** (`- [ ]` → `- [x]`), flip `**Triage:**` to `in-review`, and append a dated `## Comments` line linking the PR. **Never modify the parent PRD.** Not `done`: a ticket is done only after its PR merged, and the agent that merges it (`/do-pr`) sets `done`. Until then the loops do not build a ticket it blocks. Then name the tickets this unblocks once it merges, and go on to step 8 — the next run takes the next ticket. (Write the tracker file only; do not commit it or run its scripts if the tracker lives in an externally-managed store — follow the repo's tracker config.)

**The ticket file is the record, not the PR body.** Step 5 says a criterion you could not execute stays unchecked — that only means something if this step writes the checked ones back. A ticket closed with every box still `[ ]` reads, months later, as work nobody verified; the proof lives in a PR body no one will reopen. Tick only what you actually executed. Any box still `[ ]` at close gets a `## Comments` line saying which one and why.

✓ **Done when:** the ticket's `**Triage:**` reads `in-review`, every verified acceptance criterion is `- [x]`, any unverified one is named in `## Comments`, and a `## Comments` entry links the PR.

### 8. Hand the PR to the merge queue

**Add the label `merge-queue`** — the one signal that the PR is complete. The review loop and the merge loop take labelled PRs in order; you do not merge it yourself.

```bash
gh api -X POST "repos/{owner}/{repo}/issues/<#>/labels" -f "labels[]=merge-queue"
```

Leave the label off only when one of these holds — those pipelines merge their own PRs:
- your instructions say your loop merges its own PR (`issue-loop.sh` and the maintenance loop say so);
- the branch is on another pipeline's lane: `admin-panel/` (admin loop) or `documentation/` (docs loop).

**Offer the owner an immediate merge — interactive sessions only, never in a loop run.** After the change summary, below *Concerns*, end your answer with this line:

> Should I merge this myself? Say `merge`.

When the owner answers `merge`:
1. Read the PR's queue state: `awk -F'\t' -v pr=<#> '$2 == pr { print $7 }' ~/.local/state/agcore/pr-queue.tsv` (empty = not queued yet; a line with no 7th column = `queued`). `reviewing` or `merging` → a loop already holds it and will merge it: say so and stop. Leave the label on.
2. Remove the label: `gh api -X DELETE "repos/{owner}/{repo}/issues/<#>/labels/merge-queue"`. Read the queue state again; if a loop claimed it in between, put the label back, say so and stop.
3. Start one subagent in the foreground that runs `/do-pr auto #<#>` in this worktree, wait for it, and report its sentinel (`MERGED` or `MERGE_BLOCKED` with the reason).

✓ **Done when:** the PR carries `merge-queue` (or one of the exceptions holds), and an interactive answer ends with the merge offer.
