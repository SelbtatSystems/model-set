#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# merge loop (the merge stage of the shared PR queue, merges only):
#   discover merge-queue PRs → claim the oldest REVIEWED PR → do-pr merge #N sha=<stamp>;
#   none reviewed → claim the oldest QUEUED PR → do-pr auto #N (the full flow) → read GitHub →
#   merged: drop it and its stamp, sync base + DB · blocked: park it · inconclusive: back to
#   its state after the others, park after MAX_FAILS attempts · closed: drop it → next PR AT ONCE
# One PR at a time, one merge loop per machine. Only PRs in the queue are touched: the ones a
# build loop queued and the open PRs with the merge-queue label. A PR the review loop holds
# (reviewing) is never taken. With no review loop running nothing is ever reviewed, so every
# PR gets the full flow, oldest first — phase 1's behaviour.
# Nothing to merge: one discovery call every MERGE_POLL_MINUTES.
# stops on: touch .issue-loop-stop, usage limit, dirty tree, GitHub unreachable for
#           NET_MAX_CYCLES cycles, a migration that needs a human, Ctrl-C.
# usage: ~/.claude/skills/issue-loop/scripts/merge-loop.sh        (no arguments)
# ──────────────────────────────────────────────────────────────
set -uo pipefail   # NOT -e: the loop decides what is fatal, line by line

# Carry "issue-loop.sh" in argv[0] so issue-loop.sh's lock check sees this loop as live
# (see build-loop.sh). exec keeps the pid, which is how the second pass knows it happened.
if [ "${ISSUE_LOOP_ARGV0:-}" != "$$" ]; then
  export ISSUE_LOOP_ARGV0=$$
  exec -a "merge-loop.sh[issue-loop.sh]" "$BASH" "${BASH_SOURCE[0]}" "$@"
fi
unset ISSUE_LOOP_ARGV0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
  printf 'merge-loop: not inside a git worktree\n' >&2
  exit 1
}
cd "$REPO_ROOT" || exit 1

PRETTY_SCRIPT="$SCRIPT_DIR/pretty-stream.py"
# shellcheck source=loop-common.sh
. "$SCRIPT_DIR/loop-common.sh"
# shellcheck source=loop-agent.sh
. "$SCRIPT_DIR/loop-agent.sh"

MERGE_POLL_MINUTES="${MERGE_POLL_MINUTES:-2}"   # nothing to merge: how often to look again
LOOP_NAME="merge"
WORKTREE_LOCK="$LOG_DIR/loop.lock"            # one loop per worktree (same file as issue-loop.sh)
MERGE_LOCK="$LOCK_HOME/merge-loop.lock"       # one merge loop per machine (phase 1)
mkdir -p "$LOG_DIR"
rm -f "$STOP_FILE"

trap 'printf "\n"; warn "Ctrl-C — hard stop."; exit 130' INT
trap 'claim_release_on_exit; leave_pr_branch "${WORKTREE_LOCK:-}"; idle_finish; release_lock "${WORKTREE_LOCK:-}"; release_lock "${MERGE_LOCK:-}"' EXIT

# This loop checks out every queued PR's branch, so any of them can explain an orphaned
# migration in this worktree's DB.
inflight_branches() { { queue_lines; parked_lines; } | awk -F'\t' '{ print $3 }'; }

# ---- pre-flight ------------------------------------------------------------
preflight() {
  step "Pre-flight checks…"
  [ "$#" -eq 0 ] || { err "usage: merge-loop.sh   (no arguments: it serves $PR_QUEUE)"; return 1; }
  acquire_lock "$WORKTREE_LOCK" "in this worktree" || return 1
  acquire_lock "$MERGE_LOCK"    "on this machine (one merge loop per machine)" || { release_lock "$WORKTREE_LOCK"; return 1; }
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { err "not inside a git repo"; return 1; }
  if [ -z "$BASE_BRANCH" ]; then
    BASE_BRANCH=$(git symbolic-ref --short -q HEAD) \
      || { err "detached HEAD — checkout a branch for this worktree first"; return 1; }
  fi
  [ "$BASE_BRANCH" = "$MAIN_BRANCH" ] \
    && warn "BASE_BRANCH == ${MAIN_BRANCH}: running on main itself (OK only in the worktree that owns main)."
  command -v python3 >/dev/null 2>&1 || { err "python3 not on PATH"; return 1; }
  [ -r "$SCRIPT_DIR/agent-result.py" ] || { err "agent-result.py is missing"; return 1; }
  command -v flock  >/dev/null 2>&1 || { err "flock not on PATH (util-linux) — the shared PR queue needs it"; return 1; }
  command -v gh     >/dev/null 2>&1 || { err "gh not on PATH";     return 1; }
  agent_preflight || return 1
  gh auth status >/dev/null 2>&1 || { err "gh not authenticated (run: gh auth login)"; return 1; }
  state_init || { err "cannot create the shared state dir: $LOOP_STATE_DIR"; return 1; }
  queue_label_ensure || { err "cannot find or create the GitHub label ${MERGE_QUEUE_LABEL}"; return 1; }
  ok "Pre-flight passed."
}

# Parked PRs that a person merged or closed since. GitHub must answer MERGED or CLOSED
# positively: an empty answer is an outage, and dropping on it would lose a parked PR.
prune_parked() {
  local pr state
  while IFS= read -r pr; do
    [ -n "$pr" ] || continue
    state=$(gh_retry pr view "$pr" --json state --jq .state) || continue
    case "$state" in
      MERGED|CLOSED) log "parked #${pr} is ${state} — unparking"; parked_remove "$pr" ;;
    esac
  done <<< "$(parked_lines | cut -f2)"
}

# ---- one merge attempt (issue-loop.sh's drain_pending, for one PR) --------------
# A reviewed PR whose stamp is still in the branch history gets the merge stage
# (/do-pr merge #N sha=<stamp>); every other PR gets the full flow (/do-pr auto #N), which
# is also all that runs while no review loop is running — phase 1's behaviour.
# Sets LAST_RESULT: merged | closed | blocked | inconclusive | parked (inconclusive, MAX_FAILS hit)
LAST_RESULT=""
MERGED_ANY=0
merge_one() {  # merge_one <pr> <branch> <claimed-from> <earlier attempts>
  local pr="$1" branch="$2" from="$3" attempt=$(( $4 + 1 )) logfile started rc prstate secs reason
  local mode=full sha="" stamp after back=queued prompt call
  logfile="$LOG_DIR/merge-$(date +%Y%m%d-%H%M%S).log"
  if [ "$from" = "reviewed" ]; then
    if stamp=$(stamp_get "$pr"); then
      sha=$(cut -f2 <<< "$stamp")
      if git merge-base --is-ancestor "$sha" HEAD 2>/dev/null; then
        mode=merge; back=reviewed
        after=$(git rev-list --count "${sha}..HEAD" 2>/dev/null || echo 0)
        [ "${after:-0}" -gt 0 ] && log "#${pr} has ${after} commit(s) after the review stamp ${sha:0:7} — do-pr reviews only those"
      else
        warn "the review stamp ${sha:0:7} of #${pr} is not in the history of ${branch} — the full do-pr runs"
        stamp_remove "$pr" || warn "could not remove the stale stamp of #${pr}"
      fi
    else
      warn "#${pr} is reviewed but has no stamp — the full do-pr runs"
    fi
  fi
  # The review loop alone reviews a PR of this lane: an uncovered commit sends it back there.
  if [ -n "$REVIEW_ONLY_PREFIX" ] && [[ "$branch" == "$REVIEW_ONLY_PREFIX"* ]] \
     && { [ "$mode" = full ] || [ "${after:-0}" -gt 0 ]; }; then
    warn "#${pr} has commits its review does not cover — back to the review loop"
    metric "merge_end:to_review" "#${pr}" 0
    queue_release "$pr" queued && CLAIM_PR="" || warn "could not give #${pr} back to the queue"
    LAST_RESULT="to_review"
    return
  fi
  [ "$attempt" -gt 1 ] && warn "retrying #${pr} (attempt ${attempt}) — ${RETRY_WARN}"
  if [ "$mode" = "merge" ]; then
    prompt=$(merge_stage_prompt "$pr" "$sha" "$attempt"); call="merge #${pr} sha=${sha:0:7}"
  else
    prompt=$(merge_prompt "$pr" "$attempt"); call="auto #${pr}"
  fi
  step "Launching $(agent_label pr) → $(skill_call do-pr) ${call} (branch ${branch}, attempt ${attempt}) …"
  log "streaming below + → ${D}$logfile${R}"
  started=$(date +%s)
  metric "merge_start:${mode}" "#${pr}"
  run_agent pr "$logfile" "$prompt"
  rc=$?
  # Ground truth first: GitHub cannot lie about whether the PR merged; sentinels are only
  # consulted for the not-merged outcomes (models decorate or omit them). An outage reads as
  # "not merged", which is safe: the PR goes back to the queue and the next look asks again.
  prstate=$(gh_retry pr view "$pr" --json state --jq .state) || prstate=""
  secs=$(( $(date +%s) - started ))
  if [ "$prstate" = "MERGED" ]; then
    ok "Merged PR #${pr} (verified on GitHub)."
    metric merge_end:merged "#${pr}" "$secs"
    dequeue "$pr" merged
    MERGED_ANY=1; LAST_RESULT="merged"
  elif [ "$prstate" = "CLOSED" ]; then
    warn "PR #${pr} was closed during the run — removing it from the queue"
    metric merge_end:closed "#${pr}" "$secs"
    dequeue "$pr" closed
    LAST_RESULT="closed"
  elif final_message "$logfile" | grep -qF "<<<MERGE_BLOCKED"; then
    reason=$(final_message "$logfile" \
      | sed -nE 's/.*<<<MERGE_BLOCKED[[:space:]]*(#[0-9]+)?[[:space:]]*([^>]*)>>>.*/\2/p' | head -1)
    err "do-pr blocked PR #${pr} — see its PR comment."
    metric merge_end:blocked "#${pr}" "$secs"
    dequeue "$pr" parked "blocked: ${reason:-at a gate}"
    warn "PR #${pr} parked (blocked at a gate) — continuing with the rest of the queue"
    LAST_RESULT="blocked"
  else
    err "do-pr ended with no sentinel for #${pr} (rc=$rc) — unknown state; the other queued PRs go first"
    metric merge_end:inconclusive "#${pr}" "$secs"
    LAST_RESULT="inconclusive"
    if [ "$attempt" -ge "$MAX_FAILS" ]; then
      dequeue "$pr" parked "inconclusive after ${attempt} attempts"
      warn "PR #${pr} parked after ${attempt} inconclusive attempts — a person has to look"
      LAST_RESULT="parked"
    else
      # One attempt more puts it behind every PR that has fewer: they all get their turn first.
      queue_release "$pr" "$back" attempt || warn "could not give #${pr} back to the queue"
      CLAIM_PR=""
    fi
  fi
}

# ──────────────────────────────────────────────────────────────
preflight "$@" || stop_loop "PRE-FLIGHT FAILED — fix the above and restart" 1

cycle=0
net_fails=0
# Inconclusive runs in a row, and on which PRs. One PR failing again and again is that PR's
# problem: it is parked after MAX_FAILS attempts. Several different PRs failing in a row is
# the agent's or the machine's problem; parking them all would empty the queue into
# pr-parked.tsv within minutes, so the loop stops for a person instead.
inc_streak=0
inc_prs=""
banner "MERGE LOOP STARTING — ${PR_QUEUE}"
log "worktree: ${B}$(pwd)${R}"   # printed loudly: starting in the wrong worktree is easy to miss
log "poll=${MERGE_POLL_MINUTES}m (nothing to merge)  skip-wait=${CYCLE_MINUTES}m  base=${BASE_BRANCH}  main=${MAIN_BRANCH}"
log "order: reviewed PRs first (merge stage), else the oldest queued PR (full do-pr)"
log "parked PRs: ${PR_PARKED}   metrics: ${LOOP_METRICS}"
agent_banner_lines
log "stop gracefully: ${B}touch ${STOP_FILE}${R}"

while :; do
  check_stop
  # Nothing to merge: one discovery call, no git, no database.
  discover_or_stop
  if ! queue_has_merge_work; then
    idle_begin
    countdown $((MERGE_POLL_MINUTES*60)) "nothing to merge — next look"
    continue
  fi

  cycle=$((cycle+1))
  banner "MERGE CYCLE $cycle  —  $(ts)  ($(queue_lines | awk -F'\t' '$7 == "reviewed"' | grep -c .) reviewed, $(queue_lines | awk -F'\t' '$7 == "queued"' | grep -c .) queued)"
  agent_cycle_housekeeping

  prep_worktree; prc=$?
  if [ "$prc" -eq 2 ]; then
    net_fails=$((net_fails+1))
    [ "$net_fails" -ge "$NET_MAX_CYCLES" ] \
      && stop_loop "GITHUB UNREACHABLE for ${net_fails} cycles in a row — check the network and $LOG_DIR/git.log, then restart" 1
    warn "GitHub unreachable — skipping this cycle (${net_fails}/${NET_MAX_CYCLES} in a row)"
    banner "MERGE CYCLE $cycle DONE — waiting ${CYCLE_MINUTES}m"
    countdown $((CYCLE_MINUTES*60)) "until the next look"
    continue
  fi
  [ "$prc" -eq 0 ] || stop_loop "GIT STATE NEEDS A HUMAN — stopping" 1
  net_fails=0
  sync_database \
    || stop_loop "DATABASE MIGRATION STATE NEEDS A HUMAN — see $LOG_DIR/db.log, then restart the loop" 0
  [ -n "$(parked_lines)" ] && prune_parked

  MERGED_ANY=0; LAST_RESULT=""; ran=""
  claim_runnable merging reviewed queued; crc=$?
  if [ "$crc" -eq 0 ]; then
    idle_finish
    ran="$CLAIM_PR"
    merge_one "$CLAIM_PR" "$CLAIM_BRANCH" "$CLAIM_FROM" "$CLAIM_ATTEMPTS"
  elif [ "$crc" -eq 2 ]; then
    MERGED_ANY=1        # merged by hand: sync main + DB before the next PR runs on stale code
  fi
  claim_drop            # only when a failed queue write left the claim held

  if [ "$MERGED_ANY" -eq 1 ]; then
    # main moved: bring this worktree's base branch and DB along, same rules as issue-loop.sh.
    prep_worktree; prc=$?
    [ "$prc" -eq 1 ] && stop_loop "GIT STATE NEEDS A HUMAN — stopping" 1
    [ "$prc" -eq 2 ] && warn "GitHub unreachable right after a merge — the next cycle syncs again"
    [ "$prc" -eq 0 ] && { sync_database \
      || stop_loop "MIGRATION MERGED — apply it to this worktree's DB, then restart the loop" 0; }
  else
    return_to_base
  fi

  if [ -z "$ran" ]; then
    [ "$MERGED_ANY" -eq 1 ] && continue     # synced after a merge done elsewhere: look again now
    idle_begin
    log "no queued PR can be merged right now (stacked, checked out elsewhere, or GitHub silent)"
    banner "MERGE CYCLE $cycle DONE — waiting ${MERGE_POLL_MINUTES}m"
    countdown $((MERGE_POLL_MINUTES*60)) "until the next look"
    continue
  fi

  case "$LAST_RESULT" in
    inconclusive|parked)
      inc_streak=$((inc_streak+1))
      grep -qFx "$ran" <<< "$inc_prs" || inc_prs+="${ran}"$'\n'
      n_inc_prs=$(grep -c . <<< "$inc_prs")
      if [ "$inc_streak" -ge "$MAX_FAILS" ] && [ "$n_inc_prs" -gt 1 ]; then
        stop_loop "REPEATED INCONCLUSIVE MERGES — ${inc_streak} runs in a row on ${n_inc_prs} PRs ended without a verdict; see $LOG_DIR. Human review." 1
      fi ;;
    *) inc_streak=0; inc_prs="" ;;
  esac

  check_stop
  banner "MERGE CYCLE $cycle DONE — next PR starts now"
done
