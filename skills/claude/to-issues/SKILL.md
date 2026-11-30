---
name: to-issues
description: Break a plan, spec, or PRD into independently-grabbable issues on the project issue tracker using tracer-bullet vertical slices. Use when user wants to convert a plan into issues, create implementation tickets, or break down work into issues.
metadata:
  upstream: mattpocock/skills@9e2abf8 skills/engineering/to-tickets
---

# To Issues

Break a plan into independently-grabbable issues using vertical slices (tracer bullets).

The issue tracker and triage label vocabulary should have been provided to you — if not, stop and ask the user where the tracker config lives; do not guess.

## Process

### 1. Gather context

Work from whatever is already in the conversation context. If the user passes an issue reference (issue number, URL, or path) as an argument, fetch it from the issue tracker and read its full body and comments.

### 2. Explore the codebase (optional)

If you have not already explored the codebase, do so to understand the current state of the code. Issue titles and descriptions should use the project's domain glossary vocabulary, and respect ADRs in the area you're touching.

### 3. Draft vertical slices

Break the plan into **tracer bullet** issues. Each issue is a thin vertical slice that cuts through ALL integration layers end-to-end, NOT a horizontal slice of one layer.

Slices may be 'HITL' or 'AFK'. HITL slices require human interaction, such as an architectural decision or a design review. AFK slices can be implemented and merged without human interaction. Prefer AFK over HITL where possible.

<vertical-slice-rules>
- Each slice delivers a narrow but COMPLETE path through every layer (schema, API, UI, tests)
- A completed slice is demoable or verifiable on its own
- Prefer many thin slices over few thick ones
- Each slice is sized to fit in a single fresh context window: **at most 6 acceptance criteria and about 15 changed files**. A slice above that, or one that mixes separate concerns (code, a skill, docs), splits in two (ticket 48, 2026-11-28: 7 criteria, 15 files, 3 concerns — 126 min and $19.91 to build, against ~34 min and $2–4 for its siblings)
- Any prefactoring goes first — "make the change easy, then make the easy change"
</vertical-slice-rules>

**Wide refactors are the exception to vertical slicing.** A **wide refactor** is one mechanical change — rename a column, retype a shared symbol — whose **blast radius** fans across the whole codebase, so a single edit breaks thousands of call sites at once and no vertical slice can land green. Don't force it into a tracer bullet; sequence it as **expand–contract**:

1. **Expand** — add the new form beside the old so nothing breaks. Its own issue, blocking everything below.
2. **Migrate** — move the call sites over in batches sized by blast radius (per app, per package, per directory), each batch its own issue blocked by the expand. CI stays green batch to batch because the old form still exists.
3. **Contract** — delete the old form once no caller remains, in an issue blocked by every migrate batch.

When even the batches can't stay green alone, keep the sequence but let them share an integration branch that all block a final integrate-and-verify issue — green is promised only there.

**A slice that measures CI** (before/after run times, a runner trial) names its measurement plan in **What to build**, because the builder pays for every run in wall time (~20 min each; build of #3168 2026-11-28: 4 runs, 60 of its 91 min):

- the baseline from past runs, when one exists (`gh run list --workflow <name> --json databaseId,createdAt,updatedAt`), so it is not measured again;
- at most 2 runs the builder starts itself;
- the workflow's `concurrency:` group: a second run in the same group cancels the first, so runs that must overlap need different refs or inputs; runs that can overlap start together.

### 4. Quiz the user

Present the proposed breakdown as a numbered list. For each slice, show:

- **Title**: short descriptive name
- **Type**: HITL / AFK
- **Blocked by**: which other slices (if any) must complete first
- **User stories covered**: which user stories this addresses (if the source material has them)

Ask the user:

- Does the granularity feel right? (too coarse / too fine)
- Are the dependency relationships correct?
- Should any slices be merged or split further?
- Are the correct slices marked as HITL and AFK?

Iterate until the user approves the breakdown.

### 5. Publish the issues to the issue tracker

For each approved slice, publish a new issue to the issue tracker. Use the issue body template below. These issues are considered ready for AFK agents, so publish them with the correct triage label unless instructed otherwise.

Publish issues in dependency order (blockers first) so you can reference real issue identifiers in the "Blocked by" field.

<issue-template>
## Parent

A reference to the parent issue on the issue tracker (if the source was an existing issue, otherwise omit this section).

## What to build

A concise description of this vertical slice. Describe the end-to-end behavior, not layer-by-layer implementation.

Avoid specific file paths or code snippets — they go stale fast. Exception: if a prototype produced a snippet that encodes a decision more precisely than prose can (state machine, reducer, schema, type shape), inline it here and note briefly that it came from a prototype. Trim to the decision-rich parts — not a working demo, just the important bits.

## Acceptance criteria

- [ ] Criterion 1
- [ ] Criterion 2
- [ ] Criterion 3

## Blocked by

- A reference to the blocking ticket (if any)

Or "None - can start immediately" if no blockers.

</issue-template>

Do NOT close or modify any parent issue.

### 6. Close the set with a QA slice

Every published set ends with one more issue: **QA — full implementation review**, numbered last,
`**Triage:** ready-for-agent`, and **blocked by every other issue in the set** so it can only run
once the feature is built. Its *What to build* is the same each time:

> You are the QA coordinator (the build loop's Opus agent). Start these three helpers **in
> parallel**, each with the PRD, this tracker's tickets and the merged PRs of the set, then act on
> their reports:
>
> 1. **Architecture and defects — Fable, high effort** (`model: "fable"`, a `general-purpose`
>    agent). It runs `/improve-codebase-architecture` on the code this ticket line built:
>    step 1 (*Explore*) only, autonomous — no HTML report, no `xdg-open`, no questions, no grilling.
>    It files each **strong, worthwhile** finding as a follow-up ticket in this tracker: a
>    deepening opportunity with a clear payoff, a syntax or type error, or a bug. Each ticket is
>    `ready-for-agent` when the tracker's *Filing gate* settles it (else `ready-for-human`), with
>    the measured fact and `file:line`, and `**Blocked by:** None`. Before filing it joins an open
>    ticket on the same component. Not filed: taste, naming, speculative refactors, anything a
>    recorded ADR rejects. It returns the list of tickets it filed.
> 2. **Acceptance criteria — Opus, high effort** (`model: "opus"`). It checks every acceptance box
>    of every ticket in the set against the running app and the code: met, not met (measured fact),
>    or not checkable (why). It changes nothing.
> 3. **Frontend flow — Sonnet** (`frontend-review`). It drives the PRD's user stories end-to-end
>    in the browser as a real user would, at every display size, and reports where the flow is not
>    coherent: dead ends, wrong order, missing states, text that contradicts another screen.
>    Skip it when the set has no user interface, and say so.
>
> Handle every finding of helpers 2 and 3 through the tracker's *Filing gate*: fix in this PR what
> a recorded decision or a best practice settles, record what lies outside
> this PR by its rule 6 (ticket or `FINDINGS.md` line). Then turn the open `FINDINGS.md` lines into
> sweep tickets as the tracker's *When a line is done* says. Write one **implementation report** in this issue's `## Comments`: what shipped, what
> each story and box was checked against, the follow-up tickets filed (by whom), each defect left
> (component, measured fact, why it was not fixed here), and each open question with its options
> and a recommendation. At close, set this issue `ready-for-human`, not `done`: the report is how
> the open points are surfaced, and the owner closes it.

Follow-up tickets that QA files are built by the loop like any other ticket. They get **no QA
ticket of their own**, and QA does not run again on them, so the line ends after its follow-ups.

QA's `**Blocked by:**` is the planned set; it stays frozen when agents file tickets later
(tracker, *When a line is done*).
