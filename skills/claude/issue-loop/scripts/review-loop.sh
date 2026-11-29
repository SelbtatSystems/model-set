#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# review loop (the review stage of the shared PR queue, reviews only):
#   discover merge-queue PRs → claim the oldest QUEUED PR → sync base + DB → do-pr review #N →
#   REVIEWED: write the stamp, state reviewed · blocked: park it · inconclusive: back to
#   queued after the others, park after MAX_FAILS attempts · merged/closed: drop it →
#   switch back to the base branch → next PR AT ONCE
# It never pushes, never marks a PR ready and never merges: merge-loop.sh takes the reviewed
# PRs. A PR the merge loop holds (merging) is never taken. One review loop per machine (wt4).
# Nothing to review: one discovery call every REVIEW_POLL_MINUTES.
# Stop it and the merge loop does the full do-pr on every PR again (phase 1).
# stops on: touch .issue-loop-stop, usage limit, dirty tree, GitHub unreachable for
#           NET_MAX_CYCLES cycles, a migration that needs a human, Ctrl-C.
# usage: ~/.claude/skills/issue-loop/scripts/review-loop.sh        (no arguments)
# ──────────────────────────────────────────────────────────────
set -uo pipefail   # NOT -e: the loop decides what is fatal, line by line

# Carry "issue-loop.sh" in argv[0] so issue-loop.sh's lock check sees this loop as live
# (see build-loop.sh). exec keeps the pid, which is how the second pass knows it happened.
if [ "${ISSUE_LOOP_ARGV0:-}" != "$$" ]; then
  export ISSUE_LOOP_ARGV0=$$
  exec -a "review-loop.sh[issue-loop.sh]" "$BASH" "${BASH_SOURCE[0]}" "$@"
fi
unset ISSUE_LOOP_ARGV0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
  printf 'review-loop: not inside a git worktree\n' >&2
  exit 1
}
cd "$REPO_ROOT" || exit 1

PRETTY_SCRIPT="$SCRIPT_DIR/pretty-stream.py"
# shellcheck source=loop-common.sh
. "$SCRIPT_DIR/loop-common.sh"
# shellcheck source=loop-agent.sh
. "$SCRIPT_DIR/loop-agent.sh"

REVIEW_POLL_MINUTES="${REVIEW_POLL_MINUTES:-2}"  # nothing to review: how often to look again
LOOP_NAME="review"
WORKTREE_LOCK="$LOG_DIR/loop.lock"             # one loop per worktree (same file as issue-loop.sh)
REVIEW_LOCK="$LOCK_HOME/review-loop.lock"      # one review loop per machine
mkdir -p "$LOG_DIR"
rm -f "$STOP_FILE"

trap 'printf "\n"; warn "Ctrl-C — hard stop."; exit 130' INT
trap 'claim_release_on_exit; leave_pr_branch "${WORKTREE_LOCK:-}"; idle_finish; release_lock "${WORKTREE_LOCK:-}"; release_lock "${REVIEW_LOCK:-}"' EXIT

# This loop checks out every queued PR's branch, so any of them can explain an orphaned
# migration in this worktree's DB.
inflight_branches() { { queue_lines; parked_lines; } | awk -F'\t' '{ print $3 }'; }

# ---- pre-flight ------------------------------------------------------------
preflight() {
  step "Pre-flight checks…"
  [ "$#" -eq 0 ] || { err "usage: review-loop.sh   (no arguments: it serves $PR_QUEUE)"; return 1; }
  acquire_lock "$WORKTREE_LOCK" "in this worktree" || return 1
  acquire_lock "$REVIEW_LOCK"   "on this machine (one review loop per machine)" || { release_lock "$WORKTREE_LOCK"; return 1; }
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

# ---- one review (do-pr review #N) -------------------------------------------------
# Sets LAST_RESULT: reviewed | blocked | inconclusive | parked (inconclusive, MAX_FAILS hit)
#                   | merged | closed (someone else finished the PR during the review)
LAST_RESULT=""
review_one() {  # review_one <pr> <branch> <earlier attempts>
  local pr="$1" branch="$2" attempt=$(( $3 + 1 )) logfile started rc prstate secs final stamp
  local sha tier findings fixed full reason
  logfile="$LOG_DIR/review-$(date +%Y%m%d-%H%M%S).log"
  [ "$attempt" -gt 1 ] && warn "retrying the review of #${pr} (attempt ${attempt}) — ${RETRY_WARN}"
  step "Launching $(agent_label pr) → $(skill_call do-pr) review #${pr} (branch ${branch}, attempt ${attempt}) …"
  log "streaming below + → ${D}$logfile${R}"
  started=$(date +%s)
  metric review_start "#${pr}"
  run_agent pr "$logfile" "$(review_prompt "$pr" "$attempt")"
  rc=$?
  final=$(final_message "$logfile")
  prstate=$(gh_retry pr view "$pr" --json state --jq .state) || prstate=""
  secs=$(( $(date +%s) - started ))
  if [ "$prstate" = "MERGED" ]; then
    ok "PR #${pr} was merged during the review (outside the loops) — removing it from the queue"
    metric review_end:merged "#${pr}" "$secs"
    warn_unclosed_tickets "$pr" "$(queue_lines | awk -F'\t' -v pr="$pr" '$2 == pr { print $5; exit }')"
    dequeue "$pr" merged
    LAST_RESULT="merged"; return
  elif [ "$prstate" = "CLOSED" ]; then
    warn "PR #${pr} was closed during the review — removing it from the queue"
    metric review_end:closed "#${pr}" "$secs"
    dequeue "$pr" closed
    LAST_RESULT="closed"; return
  fi
  if stamp=$(printf '%s\n' "$final" | python3 "$SCRIPT_DIR/agent-result.py" --reviewed "$pr"); then
    IFS=$'\t' read -r sha tier findings fixed <<< "$stamp"
    # The merge stage trusts the stamp only up to this commit, so it must be on the PR branch.
    full=$(git rev-parse -q --verify "${sha}^{commit}" 2>/dev/null)
    if [ -n "$full" ] && git merge-base --is-ancestor "$full" "refs/heads/${branch}" 2>/dev/null; then
      if stamp_write "$pr" "$full" "$tier" "$findings" "$fixed" && queue_release "$pr" reviewed; then
        CLAIM_PR=""
        ok "Reviewed PR #${pr} at ${full:0:7} (tier ${tier}, ${findings} finding(s), ${fixed} fixed) — the merge loop takes it next"
        metric review_end:reviewed "#${pr}" "$secs"
        LAST_RESULT="reviewed"; return
      fi
      err "could not write the stamp of #${pr} — counting the review as inconclusive"
    else
      err "the stamp of #${pr} names ${sha}, which is not on ${branch} — counting the review as inconclusive"
    fi
  elif grep -qF "<<<MERGE_BLOCKED" <<< "$final"; then
    reason=$(sed -nE 's/.*<<<MERGE_BLOCKED[[:space:]]*(#[0-9]+)?[[:space:]]*([^>]*)>>>.*/\2/p' <<< "$final" | head -1)
    err "do-pr review blocked PR #${pr} — see its PR comment."
    metric review_end:blocked "#${pr}" "$secs"
    dequeue "$pr" parked "blocked: ${reason:-at review}"
    warn "PR #${pr} parked (blocked at review) — continuing with the rest of the queue"
    LAST_RESULT="blocked"; return
  else
    err "do-pr review ended with no sentinel for #${pr} (rc=$rc) — unknown state; the other queued PRs go first"
  fi
  metric review_end:inconclusive "#${pr}" "$secs"
  LAST_RESULT="inconclusive"
  if [ "$attempt" -ge "$MAX_FAILS" ]; then
    dequeue "$pr" parked "inconclusive after ${attempt} attempts"
    warn "PR #${pr} parked after ${attempt} inconclusive attempts — a person has to look"
    LAST_RESULT="parked"
  else
    queue_release "$pr" queued attempt || warn "could not give #${pr} back to the queue"
    CLAIM_PR=""
  fi
}

# ──────────────────────────────────────────────────────────────
preflight "$@" || stop_loop "PRE-FLIGHT FAILED — fix the above and restart" 1

cycle=0
net_fails=0
# Inconclusive runs in a row, and on which PRs (as in merge-loop.sh): several different PRs
# failing in a row is the agent's or the machine's problem, so the loop stops for a person.
inc_streak=0
inc_prs=""
banner "REVIEW LOOP STARTING — ${PR_QUEUE}"
log "worktree: ${B}$(pwd)${R}"   # printed loudly: starting in the wrong worktree is easy to miss
log "poll=${REVIEW_POLL_MINUTES}m (nothing to review)  skip-wait=${CYCLE_MINUTES}m  base=${BASE_BRANCH}  main=${MAIN_BRANCH}"
log "takes queued PRs → reviewed (stamps: ${PR_STAMPS}); merge-loop.sh merges them; this loop never pushes"
agent_banner_lines
log "stop gracefully: ${B}touch ${STOP_FILE}${R}"

while :; do
  check_stop
  discover_or_stop
  if ! queue_has_work queued; then
    idle_begin
    countdown $((REVIEW_POLL_MINUTES*60)) "nothing to review — next look"
    continue
  fi

  cycle=$((cycle+1))
  banner "REVIEW CYCLE $cycle  —  $(ts)  ($(queue_lines | awk -F'\t' '$7 == "queued"' | grep -c .) queued)"
  agent_cycle_housekeeping

  prep_worktree; prc=$?
  if [ "$prc" -eq 2 ]; then
    net_fails=$((net_fails+1))
    [ "$net_fails" -ge "$NET_MAX_CYCLES" ] \
      && stop_loop "GITHUB UNREACHABLE for ${net_fails} cycles in a row — check the network and $LOG_DIR/git.log, then restart" 1
    warn "GitHub unreachable — skipping this cycle (${net_fails}/${NET_MAX_CYCLES} in a row)"
    banner "REVIEW CYCLE $cycle DONE — waiting ${CYCLE_MINUTES}m"
    countdown $((CYCLE_MINUTES*60)) "until the next look"
    continue
  fi
  [ "$prc" -eq 0 ] || stop_loop "GIT STATE NEEDS A HUMAN — stopping" 1
  net_fails=0
  sync_database \
    || stop_loop "DATABASE MIGRATION STATE NEEDS A HUMAN — see $LOG_DIR/db.log, then restart the loop" 0

  LAST_RESULT=""; ran=""
  claim_runnable reviewing queued; crc=$?
  if [ "$crc" -eq 0 ]; then
    idle_finish
    ran="$CLAIM_PR"
    review_one "$CLAIM_PR" "$CLAIM_BRANCH" "$CLAIM_ATTEMPTS"
  fi
  claim_drop            # only when a failed queue write left the claim held
  # Never hold a PR branch: the merge loop must check it out in its own worktree.
  return_to_base

  if [ -z "$ran" ]; then
    [ "$crc" -eq 2 ] && continue           # merged outside the loops: the next cycle syncs main
    idle_begin
    log "no queued PR can be reviewed right now (stacked, checked out elsewhere, or GitHub silent)"
    banner "REVIEW CYCLE $cycle DONE — waiting ${REVIEW_POLL_MINUTES}m"
    countdown $((REVIEW_POLL_MINUTES*60)) "until the next look"
    continue
  fi

  case "$LAST_RESULT" in
    inconclusive|parked)
      inc_streak=$((inc_streak+1))
      grep -qFx "$ran" <<< "$inc_prs" || inc_prs+="${ran}"$'\n'
      n_inc_prs=$(grep -c . <<< "$inc_prs")
      if [ "$inc_streak" -ge "$MAX_FAILS" ] && [ "$n_inc_prs" -gt 1 ]; then
        stop_loop "REPEATED INCONCLUSIVE REVIEWS — ${inc_streak} runs in a row on ${n_inc_prs} PRs ended without a verdict; see $LOG_DIR. Human review." 1
      fi ;;
    *) inc_streak=0; inc_prs="" ;;
  esac

  check_stop
  banner "REVIEW CYCLE $cycle DONE — next PR starts now"
done
