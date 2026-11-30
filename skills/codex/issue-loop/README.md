# issue-loop — drive one tracker folder to done

The runner starts fresh Codex sessions for `$triage`, `$do-issue` and `$do-pr auto`.
The existing skills own their git, implementation, verification and merge steps.
The shell owns scheduling, PR ownership, progress checks and stopping.

## Start

```bash
cd ~/Projects/agcore-wt2
MAIN_MODEL=gpt-6-astra MAIN_EFFORT=high \
PR_MODEL=gpt-6-astra PR_EFFORT=high CYCLE_MINUTES=30 \
  ~/.codex/skills/issue-loop/scripts/issue-loop.sh \
  memory/AgCore/planning/issues/<feature-slug>
```

Choose any model available to your Codex account and an effort that model and CLI
support. The example selects Astra/high. Omit any model or effort override to use
your current Codex configuration. No global configuration is changed. An invalid
choice fails; it is never replaced with another model.

Run in a persistent **herdr** terminal (`memory/_cheat-sheets/herdr.md`) so the loop
survives closing the client. Use one loop per worktree and per tracker folder.

Before starting:

- The worktree must be clean and on its own base branch that can fast-forward to
  `origin/main`. Preserve unfinished feature work on its branch.
- Its Docker stack must be running, with a separate DB volume.
- `gh` and `codex` must be on PATH and authenticated (`codex login status`).
- The tracker must contain Markdown tickets with `**Triage:**` lines.

## Settings

| Environment variable | Default | Meaning |
|---|---|---|
| `MAIN_MODEL` | Codex configuration | Build and triage model |
| `MAIN_EFFORT` | Codex configuration | Build and triage reasoning effort |
| `PR_MODEL` | Codex configuration | Review and merge model |
| `PR_EFFORT` | Codex configuration | Review and merge reasoning effort |
| `CYCLE_MINUTES` | `30` | Wait between cycles |
| `MAX_FAILS` | `3` | Consecutive failures or stalls before stopping |
| `NET_MAX_CYCLES` | `6` | Cycles in a row where `git fetch` fails (after `GH_RETRIES` tries, ~2.5 min) before stopping; one failure only skips that cycle |
| `MAIN_BRANCH` | `main` | Integration branch |
| `BASE_BRANCH` | Current branch | This worktree's base branch |
| `AUTO_MIGRATE` | `1` | Apply eligible ledger-pending migrations; `0` hands pending work to a human |
| `LOG_DIR` | `./issue-loop-logs` | Streams, command logs and PR state |
| `STOP_FILE` | `.issue-loop-stop` | Graceful stop flag |
| `PRETTY_OUTPUT` | `1` | Condensed terminal trace; `0` shows raw events |

The current Codex login/configuration is used. `MAIN_CONFIG_DIR`, `PR_CONFIG_DIR`
and `CLAUDE_CONFIG_DIR` belonged to the Claude runner and do not select Codex
accounts. The runner uses `--sandbox danger-full-access -c approval_policy=never`
for the existing unattended Docker/vault workflow. It keeps normal user/project
configuration, tools and exec rules loaded.

The handoff is **build → local CI → draft PR → review and fixes → mark ready →
full CI → merge**. `$do-issue` completes the local gate and opens the draft;
`$do-pr` completes review and fixes before marking it ready and waiting for full CI.

## Cycle and git workflow

1. Fast-forward the base branch to `origin/main`. Dirty or diverged work stops
   for a human; the loop does not discard it.
2. Check the migration ledger. Apply eligible pending migrations through
   `npm run db:migrate`, then recheck. Never execute SQL files directly. Missing
   baseline, unknown orphans, destructive SQL or a failed check stops the loop.
   Orphans traced to this loop's pending branches retain the existing treatment.
3. Drain this loop's recorded PRs through `$do-pr auto #N`. GitHub confirms
   whether each merged. Review-blocked PRs are parked; unknown results are retried.
   A PR targeting an unmerged parent stays queued. New builds wait while the
   ledger has pending PRs.
4. If no ticket is ready, triage this folder's `needs-triage` tickets. Build-ready
   work takes priority over triage. Requirements that need a person become
   `ready-for-human` or `needs-info`, with a dated reason.
5. Build one eligible ticket through `$do-issue`, including checks, PR creation
   and tracker update. Follow blocker chains only within the selected folder.
   Every run handles its findings through the Filing gate in
   `docs/agents/issue-tracker.md`.
6. Update `NEEDS-HUMAN.md`, wait, and repeat.

Progress means a new recorded PR branch or a ticket leaving `ready-for-agent`.
The existing `<<<NO_OPEN_ISSUES>>>` final answer takes the final-drain path. Other
runs without measurable progress count toward `MAX_FAILS`.

PR ownership comes from the branch left checked out, with this worktree's HEAD
reflog as the fallback when the agent switches back. The final sweep covers only
branches visited during this run. Other worktrees' PRs are not adopted. Preserve
`pending-branches` across restarts: deleting it loses the ownership record.

The last QA ticket checks the whole feature. It fixes in its PR what a recorded
decision or a best practice settles, files the strong follow-ups (architecture, syntax errors, bugs) as tickets in the folder, and writes its
implementation report into its own Comments; the QA ticket stays `ready-for-human`,
so `NEEDS-HUMAN.md` lists it.

## Logs and recovery

| File under `LOG_DIR` | Meaning |
|---|---|
| `build-*.log`, `triage-*.log`, `merge-*.log` | Raw Codex JSONL plus stderr |
| `<phase-log>.final.txt` | That session's final answer only |
| `pending-branches` | Branches owned by this loop and awaiting merge |
| `parked-prs` | PRs blocked at a review gate |
| `merge-attempts-<pr>` | Retry count for one PR |
| `git.log`, `gh.log`, `db.log` | Git, GitHub and migration command output |
| `loop.lock` | Worktree loop owner |

A tracker lock also lives under `${XDG_CACHE_HOME:-$HOME/.cache}/issue-loop`.
A refused duplicate start must leave the running owner's locks intact.

The terminal renderer already supports Codex `thread.*`, `turn.*` and `item.*`
events. It condenses tool actions and messages; raw streams retain command output
and diffs. Codex token usage is not a Claude subscription cost estimate.

Read the `.final.txt` file for the verdict. A missing final answer is inconclusive:
inspect the error events, process and exit status. Do not infer a crash from the
absence of a Claude `result` event. Intermediate mentions of a completion marker
are not final verdicts.

A parked PR stays open with its branch intact. Resolve the gate, then requeue it:

```bash
printf '%s\n' 'feature/example-branch' >> issue-loop-logs/pending-branches
```

## Stop and restart

From the worktree:

```bash
touch .issue-loop-stop
```

The loop finishes the current phase and exits at the next stop check. Ctrl-C is
a hard stop. Before restarting, verify its process ended, inspect any unfinished
work, return to the base branch, and keep the same tracker, settings and state.

| Result/banner | Exit | Action |
|---|---|---|
| `ALL ISSUES DONE` | 0 | Feature and follow-ups finished |
| `FOLDER FINISHED FOR AGENTS` | 2 | Read human tickets and parked PRs in `NEEDS-HUMAN.md` |
| `STOP REQUESTED` | 0 | Requested graceful stop |
| Migration state needs a human | 0 | Read `db.log`; use the repository ledger procedure, then restart |
| `PRE-FLIGHT FAILED` | 1 | Fix the reported folder, login or lock problem |
| `GIT STATE NEEDS A HUMAN` | 1 | Resolve dirty or diverged work without discarding it |
| `GITHUB UNREACHABLE for N cycles in a row` | 1 | `git fetch` failed `NET_MAX_CYCLES` cycles running; check the network and `git.log` |
| Repeated failures, inconclusive merges, stuck/unmerged PRs | 1 | Read phase logs and GitHub state before restarting |

## Verify the runner

```bash
bash -n ~/.codex/skills/issue-loop/scripts/issue-loop.sh
python3 ~/.codex/skills/issue-loop/scripts/test_issue_loop.py
```

The integration tests use temporary repositories and fake external commands.
They do not build tickets, contact GitHub or mutate the real database.

## Split runners: build loops, one review loop, one merge loop

`issue-loop.sh` builds, waits and merges in one row, so the builder is idle while
its PR is reviewed. The split runners take the same skills and divide the work
into a pipeline:

```
build loops (wt1, wt2) → queue → review loop (wt4) → reviewed → merge loop (wt3) → merged
```

Each **build loop** only builds. The **review loop** runs `$do-pr review` on the
oldest queued PR and stamps it `reviewed`; it never pushes. The **merge loop** runs
`$do-pr merge` on the oldest reviewed PR, or, when none is reviewed, the full
`$do-pr auto` on the oldest queued PR. One PR at a time per loop. `issue-loop.sh`
stays the fallback.

```bash
# wt1 and wt2: one build loop per worktree, one tracker each
cd ~/Projects/agcore-wt1
~/.codex/skills/issue-loop/scripts/build-loop.sh memory/AgCore/planning/issues/<feature-slug>

# wt4: the one review loop of this machine (no arguments)
cd ~/Projects/agcore-wt4
~/.codex/skills/issue-loop/scripts/review-loop.sh

# wt3: the one merge loop of this machine (no arguments)
cd ~/Projects/agcore-wt3
~/.codex/skills/issue-loop/scripts/merge-loop.sh
```

Run each in its own herdr tab. Stop each one with `touch .issue-loop-stop` in its
worktree. The before-starting checks above apply to every worktree.

**Turn the review stage off** by stopping the review loop. Nothing is then
`reviewed`, so the merge loop does the full `$do-pr auto` on every PR, oldest
first — the phase-1 behaviour. Start the review loop again to turn it back on.

### Build loop cycle

1. **Gate:** more than `MAX_PIPELINE` (4) PRs in the pipeline (queued, reviewing,
   reviewed, merging; parked PRs do not count) → log `skip: N PRs in the pipeline`,
   wait `CYCLE_MINUTES`, look again. No sync, no agent.
2. Fast-forward the base branch to `origin/main` and check the migration ledger,
   with the same fetch retry and migration rules as `issue-loop.sh`.
3. Count startable tickets. Triage runs only when nothing is startable.
4. Build one ticket with the `issue-loop.sh` build prompt. When the build opens a
   PR, add the `merge-queue` label (`do-issue` adds it too) and append the PR to the
   queue at once, so the gate counts it. Switch back to the base branch, so the
   review and merge loops can check the PR branch out. Then wait
   `BUILD_WAIT_MINUTES` (default `0`: the next cycle starts at once).
5. Nothing startable: rewrite `NEEDS-HUMAN.md`, wait `CYCLE_MINUTES`, look again.

The loop never calls `$do-pr` and never waits for a PR of its own.

**Merged-blocker rule.** A blocker counts as done only when its `**Triage:**` is
`done`/`wontfix` and it has no PR in `pr-queue.tsv` or `pr-parked.tsv`, or that PR
is `MERGED` on GitHub. The build prompt then gets one more sentence:
`Treat these tickets as NOT done, their PR has not merged: 03-x.md.`
A blocker that merges while the loop waits makes its ticket startable.
An `in-review` blocker (`do-issue` sets it when it opens the PR; the merging
`do-pr` replaces it with `done`) is not done either, in every runner:
`issue-loop.sh`, the build loop, and `do-issue` itself. A ticket behind it waits;
every other startable ticket still builds.

**Folder finished** only when nothing is startable, nothing needs triage, and the
queue holds no PR of this tracker. Before it finishes, the loop queues any open PR
that this run built but did not queue.

### Review loop cycle

1. Run discovery (the `merge-queue` label, below). No unclaimed `queued` PR: wait
   `REVIEW_POLL_MINUTES` (2) and look again. No git fetch, no agent.
2. Sync the base branch and DB, then claim the `queued` PR with the **fewest
   attempts, then the oldest `queued_at`** (state `reviewing`). A PR the merge loop
   holds is never taken.
3. Check it on GitHub and check it out, as the merge loop does (step 3–4 below).
4. Run `$do-pr review #N` (retry prompt from attempt 2).
5. Read GitHub, then the final answer. **Merged or closed** meanwhile: drop the
   line. **`<<<REVIEWED #N sha=…>>>`**: the SHA must be on the PR branch; write the
   stamp and set `reviewed`. **Blocked:** park it with the reason. **Inconclusive**
   (no sentinel, or a stamp SHA that is not on the branch): back to `queued` with
   one attempt more; parked after `MAX_FAILS` attempts.
6. Switch back to the base branch (never hold a PR branch: the merge loop must
   check it out) and take the next PR at once.

The review loop never pushes: all worktrees share one git store (`AgCore/.git`),
so the merge loop sees the review commits on the local branch.
`REPEATED INCONCLUSIVE REVIEWS` stops it like the merge loop's rule below.

### Merge loop cycle

1. Run discovery. No unclaimed `reviewed` or `queued` PR: wait
   `MERGE_POLL_MINUTES` (2) and look again. No git fetch, no agent.
2. Otherwise sync the base branch and DB, then claim (state `merging`): first the
   `reviewed` PR, else the `queued` PR, each with the **fewest attempts, then the
   oldest `queued_at`**, across all trackers. A PR in `reviewing` is never taken.
3. Check it on GitHub. Already merged or closed: drop the line. Head branch
   differs from the queue: park it. Base is not `main` (stacked on an unmerged
   parent): give it back and take the next one.
4. Fetch the branch and check it out (see below). A reviewed PR whose stamp SHA is
   in the branch history gets `$do-pr merge #N sha=<stamp>` (do-pr reviews only the
   commits after the stamp). Every other PR — queued, no stamp, or a stamp the
   branch no longer contains (the stamp is then removed) — gets the full
   `$do-pr auto #N`. Retry prompts from attempt 2.
5. Read GitHub. **Merged:** drop the line and its stamp, sync base and DB.
   **Blocked** (final answer has `<<<MERGE_BLOCKED`): park it with the reason.
   **Inconclusive:** back to its state (`reviewed` after the merge stage, `queued`
   after the full flow) with one attempt more, so the other PRs go first. After
   `MAX_FAILS` attempts it is parked. **Closed:** drop the line.
6. Switch back to the base branch and take the next PR at once.

`$do-pr` runs `gh pr checkout` itself, and that works for a branch the worktree
never had. Git refuses a branch that **another worktree of the same repository** has
checked out, which is the state a build loop leaves when it stops right after a
build. The review and merge loops check that first and give such a PR back. They
also fetch and check out the branch before the agent starts; a local branch ahead of
origin (the review commits) is never reset.

Several **different** PRs that end inconclusive in a row (`MAX_FAILS` runs) stop the
loop with `REPEATED INCONCLUSIVE MERGES`. That is an agent or machine problem;
parking every PR would empty the queue.

A loop that stops while it holds a PR (usage limit, git problem, Ctrl-C) gives the
claim back on exit and switches back to its base branch when the tree is clean. A
killed loop's claim goes back on the next claim or discovery (dead PID).

### Shared state

One directory per machine: `LOOP_STATE_DIR` (default `~/.local/state/agcore`).
Every write takes a `flock` and replaces the file with a temp file + `mv`; two
writers at once never lose a line.

| File | Columns (tab-separated, no header) | Writers |
|---|---|---|
| `pr-queue.tsv` | `queued_at` (ISO UTC) · `pr` · `branch` · `tracker` · `ticket(s)` (comma-separated, `-` if unknown) · `worktree` · `state` · `claimed_by` · `claimed_from` · `attempts` | build loops and discovery append; the review and merge loops claim and release; the merge loop and discovery remove |
| `pr-parked.tsv` | the first six queue columns · `parked_at` · `reason` | review and merge loops |
| `pr-stamps.tsv` | `pr` · `reviewed_sha` · `tier` · `findings` · `fixed` · `time` | review loop; removed with its PR |
| `loop-metrics.tsv` | `time` · `loop` (`build:<tracker>`, `review` or `merge`) · `worktree` · `event` · `pr/ticket` · `seconds` | every split runner |

To re-queue a parked PR after you fixed it, move its line back to `pr-queue.tsv`
with only the first six columns (it reads as `queued`) and make sure the PR still
has the `merge-queue` label, or discovery drops it again. The build loop lists its
tracker's parked PRs in `NEEDS-HUMAN.md`. The merge loop drops a parked line when
GitHub says the PR is merged or closed.

Metrics events: `build_start`, `build_end:<ok|failed|no_progress|no_work>`, `queued`,
`review_start`, `review_end:<reviewed|blocked|inconclusive|merged|closed>`,
`merge_start:<merge|full>` (phase 1 wrote `merge_start`),
`merge_end:<merged|blocked|inconclusive|closed>`,
`dequeued:<merged|closed|parked|gone>` (seconds = time since `queued_at`; discovery asks
GitHub why a row left, so a PR merged by hand counts as `merged`; `gone` = still open without
the label, or GitHub did not say), `tracked` (a build loop adopted a row that discovery queued
first; it names the PR's tracker for the report), `idle_start`,
`idle_end` (seconds idle; a build loop held by the gate is idle too). Print the report:

```bash
~/.codex/skills/issue-loop/scripts/loop-report --since 7d
```

It shows tickets built and merged per day per tracker, build, review and merge
time (median, p90), queued → merged time, the share of merges that had a review
stamp (`merge_start:merge`), the largest number of waiting PRs and the share of
time with more than 2 waiting (PRs in review or merge are not waiting), and idle
time per loop.

### States, claims and the `merge-queue` label

These are library functions in `loop-common.sh`; the build, review and merge loops
use them.

**The label is the one entry signal.** Any agent adds `merge-queue` to its PR
when the PR is complete (`gh api -X POST "repos/{owner}/{repo}/issues/<N>/labels" -f "labels[]=merge-queue"`; not `gh pr edit --add-label`, which fails on gh 2.46). `queue_discover`
lists the open PRs with the label in one `gh pr list` call, queues each new one as
`queued` (`queued_at` = the time a loop first saw the label), and removes every
unclaimed row whose PR is no longer open with the label — merged, closed, or the
owner took the label off to merge it himself. A claimed row stays: the loop that
holds it reads GitHub when its run ends. A GitHub outage changes nothing.
Discovery never queues a branch on another pipeline's lane, even with the label,
and logs why: `documentation/` (docs loop) and `admin-panel/` (admin loop),
`QUEUE_SKIP_PREFIXES`. The Codex maintenance loop has no lane: it runs
`issue-loop.sh`, which tells `do-issue` not to add the label. `queue_label_ensure`
creates the label once: colour `0e8a16`, description "Complete PR: the review and
merge loops take it in order". Every split runner calls it at start.

**Dependabot PRs** enter the same way: before discovery, at most every
`DEPENDABOT_POLL_MINUTES` (10; 0 = off), the loop turns each new open Dependabot PR into a
draft and adds the label. It does this once per PR (`dependabot-adopted.tsv`), so a label you
take off stays off. Only the review loop reviews them:
the merge loop takes one only with a stamp that covers its whole branch, and sends any other
back to `queued` (`merge_end:to_review`). How they are reviewed: do-pr, *Dependency update PRs*.

**Who runs discovery:** every loop that claims — the review loop and the merge
loop — right before each claim and on each idle look. It is one `gh pr list` call
under the queue lock and gives the same result when two loops run it, so neither
loop depends on the other: with the review loop off the merge loop still sees new
labelled PRs, and while the review loop is busy (~20 min per PR) an idle merge
loop still takes a PR that was labelled meanwhile. The build loops do not run it;
they label their PR and append the row themselves. Because discovery drops an
unclaimed row whose PR has no label, a build loop that cannot add the label says
so (`could not add the merge-queue label to #N — trying again every cycle`), keeps
the PR in `issue-loop-logs/label-pending`, and at the start of each cycle labels it
and queues it again (a PR that is no longer open leaves the list). A PR merged
outside the loops had no merging agent, so nobody set its tickets `done`: the loop
that sees it warns (`#N was merged outside the loops — check that ticket(s) … read
**Triage:** done`).

**States.** One per PR: `queued` → `reviewing` → `reviewed` → `merging`, then
the row leaves the queue (merged or closed), or goes to `pr-parked.tsv` from any
state. A phase-1 row (six columns) reads as `queued`, unclaimed, 0 attempts; the
next rewrite fills the columns in. The pipeline count (`queue_pipeline_count`) is
the number of rows in `queued`, `reviewing`, `reviewed` or `merging`; parked PRs
do not count.

**Claim rule.** An agent works only on a PR it claimed. `queue_claim <from> <to>`
takes, under the queue lock, the unclaimed PR in `<from>` with the fewest
attempts, then the oldest `queued_at` (passing over the PRs in an optional third
argument, a loop's give-backs of this cycle), moves it to `<to>` and writes
`claimed_by` (`<pid>@<worktree>`) and `claimed_from` (`<from>`). Two loops that
claim at the same time never get the same PR. `queue_release <pr> <state>
[attempt]` ends the claim (only the claimer can) and moves the PR to `<state>`;
`attempt` counts one more attempt. A claim whose PID is dead goes back to its
`claimed_from` state on the next claim or discovery, so a killed loop never
blocks a PR.

**Stamps.** `stamp_write <pr> <sha> <tier> <findings> <fixed>` records what the
review stage covered (`/do-pr review` ends with
`<<<REVIEWED #N sha=<head> tier=<t> findings=<n> fixed=<n>>>>`;
`agent-result.py --reviewed <pr>` reads it from the final message). The review loop
stores the full SHA and only when it is on the PR branch. The merge stage trusts a
stamp only while `reviewed_sha` is in the branch history; commits after it get a
review of only the new part. A stamp leaves with its PR (merged, closed, unparked).
`attempts` counts inconclusive runs of both stages together.

### Locks

| Lock | Path | Shared with |
|---|---|---|
| worktree | `$LOG_DIR/loop.lock` | `issue-loop.sh`, every split runner |
| tracker | `${XDG_CACHE_HOME:-~/.cache}/issue-loop/<tracker>.lock` | `issue-loop.sh`, build loop |
| machine | `${XDG_CACHE_HOME:-~/.cache}/issue-loop/merge-loop.lock` | merge loop only |
| machine | `${XDG_CACHE_HOME:-~/.cache}/issue-loop/review-loop.lock` | review loop only |

`issue-loop.sh` and the split runners refuse each other on one worktree or tracker.
`issue-loop.sh` treats a lock as live only when its owner's command line contains
`issue-loop.sh`, so each split runner restarts itself once with that text in its
process name (`build-loop.sh[issue-loop.sh]`, `review-loop.sh[issue-loop.sh]`,
`merge-loop.sh[issue-loop.sh]`).

### Settings

All `issue-loop.sh` settings above apply with the same defaults: `MAIN_MODEL`,
`MAIN_EFFORT` (build, triage), `PR_MODEL`, `PR_EFFORT` (merge), `MAX_FAILS`,
`NET_MAX_CYCLES`, `GH_RETRIES`, `GH_RETRY_BASE`, `AUTO_MIGRATE`, `MAIN_BRANCH`,
`BASE_BRANCH`, `LOG_DIR`, `STOP_FILE`, `PRETTY_OUTPUT`. Differences:

| Environment variable | Default | Meaning |
|---|---|---|
| `CYCLE_MINUTES` | `30` | Build loop: wait when nothing is startable or the pipeline is full. All: wait after a cycle skipped because GitHub was unreachable |
| `MAX_PIPELINE` | `4` | Build loop: skip a turn while more than this many PRs are queued, reviewing, reviewed or merging (parked PRs do not count) |
| `BUILD_WAIT_MINUTES` | `0` | Build loop: wait after each successful build. `0` = the next cycle starts at once; the gate holds the builders back |
| `MAX_FAILS` | `3` | Build loop: failed cycles in a row. Review and merge loops: inconclusive runs per PR (both stages together) before parking it |
| `REVIEW_POLL_MINUTES` | `2` | Review loop: how often it looks again when nothing is queued (one discovery call) |
| `MERGE_POLL_MINUTES` | `2` | Merge loop: how often it looks again when nothing is reviewed or queued (one discovery call) |
| `LOOP_STATE_DIR` | `~/.local/state/agcore` | Queue, parked and metrics files |
| `MERGE_QUEUE_LABEL` | `merge-queue` | The label discovery lists and the build loop adds |
| `QUEUE_SKIP_PREFIXES` | `documentation/ admin-panel/` | Branch lanes discovery never queues (space-separated; empty = none) |

The review loop is an agent run of the `pr` phase: `PR_MODEL`, `PR_EFFORT`
set in its own tab apply to it only.

Moving a worktree from `issue-loop.sh` to `build-loop.sh`: the merge loop does not
read `issue-loop-logs/pending-branches`. The build loop warns at start when that
ledger is not empty; merge or queue those PRs by hand.

### Banners

| Banner | Runner | Exit | Action |
|---|---|---|---|
| `BUILD LOOP STARTING — <tracker>` / `REVIEW LOOP STARTING — <queue>` / `MERGE LOOP STARTING — <queue>` | all | – | Start |
| `skip: N PRs in the pipeline (more than 4) — no build this turn` | build | – | The gate; the next look is in `CYCLE_MINUTES` |
| `CYCLE N DONE — waiting Nm so the merge loop keeps up` | build | – | A build finished; it waits `BUILD_WAIT_MINUTES` |
| `CYCLE N DONE — next cycle starts now (no merge wait)` | build | – | A build finished (`BUILD_WAIT_MINUTES=0`, the default) |
| `REVIEW CYCLE N DONE — next PR starts now` | review | – | One PR reviewed |
| `MERGE CYCLE N DONE — next PR starts now` | merge | – | One PR attempted |
| `ALL ISSUES DONE` | build | 0 | Folder worked and every PR of it merged |
| `FOLDER FINISHED FOR AGENTS — N ticket(s) need a human, M PR(s) parked at a gate, K ready ticket(s) still blocked` | build | 2 | Read `NEEDS-HUMAN.md` |
| `STOP REQUESTED` | all | 0 | Requested stop |
| `USAGE LIMIT` | all | 75 | Restart after capacity returns; the queue is kept and a held PR is given back |
| `DATABASE MIGRATION STATE NEEDS A HUMAN` / `MIGRATION MERGED` | all | 0 | Read `db.log`, apply, restart |
| `PRE-FLIGHT FAILED` | all | 1 | Folder, login, `flock`, lock or `merge-queue` label problem |
| `GIT STATE NEEDS A HUMAN` | all | 1 | Dirty or diverged tree; `$do-pr` left changes |
| `GITHUB UNREACHABLE for N cycles in a row` | all | 1 | Check the network and `git.log` |
| `TOO MANY CONSECUTIVE FAILURES` | build | 1 | Read the build logs |
| `REPEATED INCONCLUSIVE MERGES` / `REPEATED INCONCLUSIVE REVIEWS` | merge / review | 1 | Several PRs failed in a row; read the merge or review logs |
| `PR QUEUE WRITE FAILED` | all | 1 | Fix `pr-queue.tsv` permissions (build: queue the named PR), restart |

### Verify the split runners

```bash
python3 ~/.codex/skills/issue-loop/scripts/test_build_merge_loops.py
```

The tests run both twins (Codex, and Claude with the same fake as `claude`) against
temporary repositories, fake `gh`, agents, `npm` and `sleep`.
