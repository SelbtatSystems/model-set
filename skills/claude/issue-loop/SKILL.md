---
name: issue-loop
description: Ralph loop that drives one tracker folder to done — triage needs-triage tickets, build every ready-for-agent ticket via do-issue, merge each resulting PR via do-pr, and surface ready-for-human tickets in NEEDS-HUMAN.md. Use when the user wants a folder of issues worked autonomously ("run the issue loop on <folder>").
disable-model-invocation: true
---

# Issue Loop

A runner script, not an agent playbook: `scripts/issue-loop.sh` orchestrates the existing
`triage`, `do-issue`, and `do-pr` skills over **one tracker folder** until nothing in it is left
for an agent. Start it from the repo root of the worktree that should do the work:

```bash
~/.claude/skills/issue-loop/scripts/issue-loop.sh memory/AgCore/planning/issues/<feature-slug>
```

## Model knobs (per loop instance, nothing global)

| Env | Default | Meaning |
|---|---|---|
| `MAIN_MODEL` | `opus` | build coordinator (`do-issue`) and triage coordinator; any `claude --model` value, e.g. `fable` |
| `PR_MODEL` | `opus` | merge coordinator (`do-pr`) |
| `MAIN_EFFORT` / `PR_EFFORT` | `high` | `--effort` per phase; set it empty to let `settings.json` decide |
| `AGENT_COMPACT_WINDOW` | `400000` | context size at which a session compacts (`CLAUDE_CODE_AUTO_COMPACT_WINDOW`); empty = CLI default |
| `MAIN_CONFIG_DIR` / `PR_CONFIG_DIR` | `$HOME/.claude` | `CLAUDE_CONFIG_DIR` per phase, e.g. `$HOME/.claude-max-2` |
| `CYCLE_MINUTES` | `30` | wait between cycles |

Coordinators run on `MAIN_MODEL` / `PR_MODEL` (default Opus; `fable` works too). Helpers keep
the model in their agent file, whatever the coordinator runs on: code research on Sonnet 5.5
xhigh (`code-researcher`), browser checks on Sonnet 5.5 high (`frontend-review`), CI waits on
Haiku (`ci-waiter`). `do-pr` picks the code reviewer by risk tier — low: Sonnet high, medium:
Opus medium, high: Opus high — and always runs the Opus high security reviewer. Reviewers do
not delegate. The runner clears the blanket subagent-model environment override so each role
keeps its model.

A usage-limit result stops the runner immediately with pending work retained.
Restart after capacity returns. Retry reuses only completed reports matching
both current base and head SHAs; it never assumes a previous review passed.

## What one cycle does

1. Resolve the worktree root, sync its branch ff-only to origin/main, then run the repository's
   migration-ledger check. Ledger-pending migrations are safety-scanned and non-destructive ones
   are applied through `npm run db:migrate`; destructive SQL, a missing one-time baseline, or a
   failed ledger check stops for a human. The loop never executes SQL files directly and ignores
   inert `db/migrations/pre-launch/` history.
2. Merge any open PR this loop previously created (`do-pr auto`, tracked by branch in a state
   file — other pipelines' PRs are never touched).
3. Count the folder's `**Triage:**` lines:
   - `needs-triage` present → run the `triage` skill over the folder (requirements met →
     `ready-for-agent`; not met → `ready-for-human` / `needs-info` with a reason).
   - `ready-for-agent` present → `do-issue` builds the lowest-numbered ticket whose blockers are
     satisfied, from this folder only, and opens a PR. Every run handles its findings through the
     Filing gate in `docs/agents/issue-tracker.md`.
   - neither → drain remaining PRs and stop: **all-done** (exit 0), or **NEEDS HUMAN** (exit 2)
     when `ready-for-human`/`needs-info` tickets remain.

   Progress is *measured* (a new PR branch, or a ticket leaving `ready-for-agent`), not taken on
   the agent's word — so a refusal ("every remaining ticket is blocked") counts as a stalled cycle
   and stops the loop after `MAX_FAILS` rather than spinning.
4. Every cycle rewrites `<folder>/NEEDS-HUMAN.md` — the standing list of tickets waiting on a
   person (deleted when empty).

## The QA slice closes the folder

`to-issues` publishes every set with a final **QA — full implementation review** ticket, blocked by
all the others, so it runs last. It drives the finished feature in the browser, checks every
acceptance criterion of every ticket in the folder, fixes in its PR what a recorded decision or a
best practice settles, files the strong follow-ups (architecture, syntax errors, bugs) as tickets in the folder, and writes its **implementation report** into its own
Comments; the QA ticket stays `ready-for-human`, so `NEEDS-HUMAN.md` lists it.

The loop needs no special handling for that: once the QA ticket leaves `ready-for-agent`, the loop
builds the follow-up tickets QA filed (no QA ticket of their own), merges their PRs and stops — leaving the report and any open decisions
listed in `NEEDS-HUMAN.md`.

Run one loop per worktree (each has its own Docker stack + DB). Safe next to the docs loop:
this loop merges only branches it recorded; the docs loop merges only `documentation/*`.

## Split runners

`scripts/build-loop.sh <tracker-folder>` only builds: it runs the same `/do-issue`
prompt, labels each opened PR `merge-queue`, appends it to the shared queue
`~/.local/state/agcore/pr-queue.tsv` and starts the next ticket at once; it skips a turn
while more than 4 PRs are in the pipeline. `scripts/review-loop.sh` (no arguments, one per
machine, wt4) runs `/do-pr review #N` on the oldest queued PR and stamps it `reviewed`;
it never pushes. `scripts/merge-loop.sh` (no arguments, one per machine, wt3) runs
`/do-pr merge #N sha=<stamp>` on the oldest reviewed PR, else the full `/do-pr auto #N`
on the oldest queued PR; with the review loop stopped it does the full flow on every PR.
A blocker counts as done only after its PR merged. Knobs, safety stops and locks are the ones
above; `scripts/loop-report --since 7d` prints the throughput report. See the
README's "Split runners" section for the queue format and banners.
