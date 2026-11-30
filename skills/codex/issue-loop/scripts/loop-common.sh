# shellcheck shell=bash
# ──────────────────────────────────────────────────────────────
# Shared by build-loop.sh, merge-loop.sh and review-loop.sh (sourced, never run).
# This file is identical in the Claude and Codex trees; everything that differs
# between the two agents lives in loop-agent.sh next to it.
#
# issue-loop.sh does NOT source this file. Its copies of the same functions stay
# where they are, so the fallback runner cannot change when this file changes.
# Definitions and defaults only: sourcing it has no side effects (the queue tests
# source it on its own).
# ──────────────────────────────────────────────────────────────

# ---- config shared by both runners ----------------------------------------
CYCLE_MINUTES="${CYCLE_MINUTES:-30}"      # build loop: wait when nothing is startable; both: wait after a skipped cycle
MAIN_BRANCH="${MAIN_BRANCH:-main}"        # integration branch: PRs target it, merges land here
BASE_BRANCH="${BASE_BRANCH:-}"            # this worktree's own branch; empty = auto-detect HEAD
# Same LOG_DIR as issue-loop.sh on purpose: the worktree lock lives in it, and a shared
# lock path is what makes issue-loop.sh and these runners refuse each other in one worktree.
LOG_DIR="${LOG_DIR:-./issue-loop-logs}"
STOP_FILE="${STOP_FILE:-.issue-loop-stop}"  # touch it to stop THIS loop only
MAX_FAILS="${MAX_FAILS:-3}"               # build: consecutive failed cycles; review + merge: inconclusive runs per PR (both stages together) before parking
NET_MAX_CYCLES="${NET_MAX_CYCLES:-6}"     # cycles in a row with GitHub unreachable → stop (~3h at 30m)
GH_RETRIES="${GH_RETRIES:-5}"             # git fetch / gh attempts before declaring GitHub unreachable
GH_RETRY_BASE="${GH_RETRY_BASE:-15}"      # linear backoff seed: 15s, 30s, 45s, 60s → ~2.5min
AUTO_MIGRATE="${AUTO_MIGRATE:-1}"         # 1 = apply ledger-pending migrations; 0 = always stop for a human
PRETTY_OUTPUT="${PRETTY_OUTPUT:-1}"       # 1 = condensed trace on screen; 0 = raw agent stream
# One state directory per machine, shared by every build and merge loop. Tests point it at a
# temporary directory; nothing else should need to move it.
LOOP_STATE_DIR="${LOOP_STATE_DIR:-$HOME/.local/state/agcore}"
# queued_at  pr  branch  tracker  ticket(s)  worktree  state  claimed_by  claimed_from  attempts
PR_QUEUE="$LOOP_STATE_DIR/pr-queue.tsv"
PR_PARKED="$LOOP_STATE_DIR/pr-parked.tsv"      # the first six queue columns + parked_at + reason
PR_STAMPS="$LOOP_STATE_DIR/pr-stamps.tsv"      # pr  reviewed_sha  tier  findings  fixed  time
LOOP_METRICS="$LOOP_STATE_DIR/loop-metrics.tsv" # time  loop  worktree  event  pr/ticket  seconds
QUEUE_LOCK="$LOOP_STATE_DIR/.pr-queue.lock"     # guards pr-queue.tsv, pr-parked.tsv AND pr-stamps.tsv together
METRICS_LOCK="$LOOP_STATE_DIR/.loop-metrics.lock"
LOCK_HOME="${XDG_CACHE_HOME:-$HOME/.cache}/issue-loop"   # tracker + machine locks, same dir as issue-loop.sh
# The one entry signal for a complete PR (phase 2). Any agent adds the label; discovery queues it.
MERGE_QUEUE_LABEL="${MERGE_QUEUE_LABEL:-merge-queue}"
MERGE_QUEUE_LABEL_COLOR="0e8a16"
MERGE_QUEUE_LABEL_TEXT="Complete PR: the review and merge loops take it in order"
# Branch lanes of the pipelines that merge their own PRs. Discovery never queues them, even
# when they carry the label: docs-loop.sh only takes `documentation/` heads, and AgCore's
# scripts/admin-loop.sh has BRANCH_PREFIX `admin-panel/`. The Codex maintenance loop
# (issue-loop.sh --once) has no lane: issue-loop.sh tells do-issue not to add the label.
QUEUE_SKIP_PREFIXES="${QUEUE_SKIP_PREFIXES-documentation/ admin-panel/}"

# ---- terminal messaging (same helpers and banners as issue-loop.sh) --------
if [ -t 1 ]; then
  R='\033[0m'; D='\033[2m'; B='\033[1m'
  BLU='\033[34m'; GRN='\033[32m'; YEL='\033[33m'; RED='\033[31m'; CYN='\033[36m'
else R=''; D=''; B=''; BLU=''; GRN=''; YEL=''; RED=''; CYN=''; fi
ts()     { date '+%Y-%m-%d %H:%M:%S'; }
utc_now() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
log()    { printf "${D}[%s]${R} %b\n" "$(ts)" "$1"; }
banner() { printf "\n${B}${BLU}════════════════════════════════════════════════${R}\n${B}${BLU}  %b${R}\n${B}${BLU}════════════════════════════════════════════════${R}\n" "$1"; }
ok()   { printf "${GRN}✓ %b${R}\n" "$1"; }
warn() { printf "${YEL}⚠ %b${R}\n" "$1"; }
err()  { printf "${RED}✗ %b${R}\n" "$1"; }
step() { printf "${CYN}▸ %b${R}\n" "$1"; }

check_stop() {
  if [ -f "$STOP_FILE" ]; then
    rm -f "$STOP_FILE"
    banner "STOP REQUESTED (touch $STOP_FILE) — exiting gracefully"
    exit 0
  fi
}
stop_loop() { banner "$1"; exit "${2:-0}"; }

countdown() {
  local secs="$1" label="$2"
  while [ "$secs" -gt 0 ]; do
    if [ -f "$STOP_FILE" ]; then printf "\r%*s\r" 60 ""; check_stop; fi
    printf "\r${D}[%s]${R} ${YEL}⏳ %s — %02d:%02d left${R}   " "$(ts)" "$label" $((secs/60)) $((secs%60))
    sleep 1; secs=$((secs-1))
  done
  printf "\r%*s\r" 60 ""
}

# Screen view: one line per action. The RAW stream still goes to the log file.
render() {
  if [ "$PRETTY_OUTPUT" = "1" ] && [ -f "$PRETTY_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$PRETTY_SCRIPT"
  else
    cat
  fi
}

# ---- collision locks (shared with issue-loop.sh) ----------------------------
# The lock files are the SAME paths issue-loop.sh uses, so the runners refuse each other:
#   worktree lock — $LOG_DIR/loop.lock: two loops in one worktree fight over git, Docker and the DB
#   tracker  lock — one loop per ticket folder, whichever runner it is
# issue-loop.sh treats a lock as live only when its owner's command line contains
# "issue-loop.sh". Each new runner re-executes itself with that string in argv[0]
# (see the top of build-loop.sh), which is how issue-loop.sh refuses them without a change.
acquire_lock() {  # acquire_lock <lockfile> <description>
  local lock="$1" what="$2" owner
  mkdir -p "$(dirname "$lock")" 2>/dev/null
  if [ -f "$lock" ]; then
    owner=$(head -1 "$lock" 2>/dev/null)
    if [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null \
       && tr '\0' ' ' < "/proc/$owner/cmdline" 2>/dev/null | grep -q "issue-loop.sh"; then
      err "another issue-loop (pid ${owner}) is already running ${what}:"
      sed 's/^/    /' "$lock"
      err "stop it first, or delete the lock if you know it is stale: ${lock}"
      return 1
    fi
    [ -n "$owner" ] && warn "clearing stale lock ${what} (pid ${owner} is gone)"
  fi
  printf '%s\n%s\n%s\n' "$$" "worktree: $(pwd)" "started: $(ts)" > "$lock"
  return 0
}
# Only the owner may release: a REFUSED start must never delete the running loop's lock.
release_lock() {
  local lock="${1:-}"
  [ -n "$lock" ] && [ -f "$lock" ] || return 0
  [ "$(head -1 "$lock" 2>/dev/null)" = "$$" ] && rm -f "$lock"
  return 0
}

# ---- GitHub ------------------------------------------------------------------
# A failed API call and a query that matched nothing both print nothing. Callers MUST tell
# the two apart: reading an outage as "no PR" or "not merged" is how a ledger loses work.
gh_retry() {
  local attempt=1 out rc
  while :; do
    # </dev/null: callers run this inside `while read` loops, and gh must not eat their input.
    out=$(gh "$@" </dev/null 2>>"$LOG_DIR/gh.log"); rc=$?
    if [ "$rc" -eq 0 ]; then printf '%s' "$out"; return 0; fi
    if [ "$attempt" -ge "$GH_RETRIES" ]; then
      err "gh $1 $2 failed ${attempt}x (rc=$rc) — GitHub unreachable; see $LOG_DIR/gh.log"
      return "$rc"
    fi
    warn "gh $1 $2 failed (rc=$rc), attempt ${attempt}/${GH_RETRIES} — retrying in $((attempt*GH_RETRY_BASE))s"
    sleep $((attempt * GH_RETRY_BASE))
    attempt=$((attempt+1))
  done
}

# ---- git prep (same contract as issue-loop.sh) ------------------------------
# git fetch with a linear backoff (~2.5 min over GH_RETRIES attempts). One DNS blip used to
# stop a loop with GIT STATE NEEDS A HUMAN although nothing needed a human (wt3, 2026-11-27).
fetch_retry() {
  local attempt=1
  while :; do
    git fetch origin 2>>"$LOG_DIR/git.log" && return 0
    if [ "$attempt" -ge "$GH_RETRIES" ]; then
      err "git fetch failed ${attempt}x — GitHub unreachable; see $LOG_DIR/git.log"
      return 1
    fi
    warn "git fetch failed, attempt ${attempt}/${GH_RETRIES} — retrying in $((attempt*GH_RETRY_BASE))s"
    sleep $((attempt * GH_RETRY_BASE))
    attempt=$((attempt+1))
  done
}

tree_is_clean() { git diff --quiet && git diff --cached --quiet; }

# returns 1 = fatal (dirty / diverged / git failure); 2 = GitHub unreachable (skip the cycle)
prep_worktree() {
  step "Syncing worktree branch '${BASE_BRANCH}' with origin/${MAIN_BRANCH}…"
  if ! tree_is_clean; then
    err "working tree has uncommitted changes — refusing to touch it (no auto-discard)"
    return 1
  fi
  git switch "$BASE_BRANCH"  2>>"$LOG_DIR/git.log" || { err "switch to $BASE_BRANCH failed"; return 1; }
  fetch_retry || return 2
  git merge --ff-only "origin/${MAIN_BRANCH}" 2>>"$LOG_DIR/git.log" \
    || { err "cannot fast-forward ${BASE_BRANCH} to origin/${MAIN_BRANCH} (diverged?) — needs a human"; return 1; }
  ok "'${BASE_BRANCH}' up to date with origin/${MAIN_BRANCH}."
  return 0
}

# ---- migrations (copied from issue-loop.sh; same stop rules) ----------------
# The tracked runner is the sole authority for pending files, advisory locking, transactions
# and ledger writes. The loop only protects local dev data by handing a pending migration with
# destructive SQL to a human instead of auto-applying it.
DESTRUCTIVE_SQL='\bDROP[[:space:]]+(TABLE|COLUMN|SCHEMA|DATABASE|SEQUENCE|VIEW|TYPE|EXTENSION|ROLE|USER)\b|\bTRUNCATE\b|\bDELETE[[:space:]]+FROM\b|\bALTER[[:space:]]+COLUMN\b[^;]*\bTYPE\b|\bRENAME\b'
# Only the SQL that runs when the file is applied — comments and CREATE FUNCTION bodies
# removed (a function body runs when called, not at apply time). A DO block executes at once
# and stays in scope. Unbalanced dollar quoting exits 3, so the caller fails closed.
migration_executable_sql() {
  sed -e 's/--.*$//' "$1" | awk '
    {
      line = $0
      if (inbody) {
        i = index(line, tag)
        if (i == 0) next
        line = substr(line, i + length(tag)); inbody = 0
      }
      if (!pending && toupper(line) ~ /CREATE[ \t]+(OR[ \t]+REPLACE[ \t]+)?FUNCTION/) pending = 1
      if (pending && match(line, /\$[A-Za-z_0-9]*\$/)) {
        tag  = substr(line, RSTART, RLENGTH)
        head = substr(line, 1, RSTART - 1)
        rest = substr(line, RSTART + RLENGTH)
        pending = 0
        i = index(rest, tag)
        # a one-line body: keep whatever follows its closing tag
        if (i > 0) { print head " " substr(rest, i + length(tag)); next }
        inbody = 1; print head; next
      }
      if (pending && line ~ /;[ \t]*$/) pending = 0
      print line
    }
    END { if (inbody) exit 3 }
  '
}

migration_is_additive() {
  local sql
  sql=$(migration_executable_sql "$1") || return 1   # unbalanced $$ — cannot judge it
  ! printf '%s' "$sql" | tr '\n' ' ' | grep -qiE "$DESTRUCTIVE_SQL"
}

# An orphan is a migration the DB has applied but this checkout does not carry. Mid-flight
# that is normal: an agent applies a branch's migration, and the base branch lacks the file
# until the PR merges. Only an orphan no in-flight branch explains is real drift.
# inflight_branches is defined by each runner: the build loop's own queued and parked PRs,
# or, for the merge loop, every queued and parked PR (it checks all of them out).
# $1 = db:status output.  returns 0 = every orphan is explained
orphans_are_ours() {
  local orphans=() branches=() name branch found
  mapfile -t orphans < <(printf '%s\n' "$1" | sed -n 's/^  orphaned //p')
  [ "${#orphans[@]}" -gt 0 ] || return 0
  mapfile -t branches < <(inflight_branches | grep -v '^[[:space:]]*$' | sort -u)
  [ "${#branches[@]}" -gt 0 ] || {
    err "orphaned migration(s) with no queued or parked PR — nothing in flight explains them"
    return 1
  }
  for name in "${orphans[@]}"; do
    found=0
    for branch in "${branches[@]}"; do
      if git cat-file -e "origin/${branch}:db/migrations/${name}" 2>/dev/null \
        || git cat-file -e "${branch}:db/migrations/${name}" 2>/dev/null; then
        found=1; break
      fi
    done
    [ "$found" = 1 ] || {
      err "orphaned migration belongs to no queued or parked branch: $name"
      return 1
    }
  done
  return 0
}

# returns 0 = current/applied, 2 = needs a human
sync_database() {
  step "Checking this worktree's migration ledger…"
  if npm run db:check >>"$LOG_DIR/db.log" 2>&1; then
    ok "database migration ledger is current"
    return 0
  fi

  local status_output
  status_output=$(npm run db:status 2>&1)
  local status_rc=$?
  printf '%s\n' "$status_output" | tee -a "$LOG_DIR/db.log"
  [ "$status_rc" -eq 0 ] || {
    err "cannot read database migration status — see $LOG_DIR/db.log"
    return 2
  }

  if printf '%s\n' "$status_output" | grep -q '^Baseline launch-v1: missing$'; then
    warn "launch-v1 baseline is missing — reconcile drift, then run: npm run db:baseline"
    return 2
  fi

  local orphan_count
  orphan_count=$(printf '%s\n' "$status_output" | grep -c '^  orphaned ')
  if [ "$orphan_count" -gt 0 ]; then
    orphans_are_ours "$status_output" || {
      err "the database records migrations absent from this checkout and from every queued branch — needs a human"
      return 2
    }
    warn "${orphan_count} orphaned migration(s) belong to queued branch(es) — expected until those PRs merge"
  fi

  local pending_migrations=() migration_name migration_path
  mapfile -t pending_migrations < <(printf '%s\n' "$status_output" | sed -n 's/^  pending  //p')
  if [ "${#pending_migrations[@]}" -eq 0 ]; then
    [ "$orphan_count" -gt 0 ] && {
      ok "no pending migrations; only queued branches' orphans remain"
      return 0
    }
    err "migration check failed but status listed no pending migrations — see $LOG_DIR/db.log"
    return 2
  fi

  [ "$AUTO_MIGRATE" = "1" ] || {
    warn "AUTO_MIGRATE=0 — run npm run db:migrate, then npm run db:check"
    return 2
  }
  for migration_name in "${pending_migrations[@]}"; do
    [[ "$migration_name" =~ ^[0-9]{8}_[a-z0-9_]+\.sql$ ]] || {
      err "unexpected pending migration name: $migration_name"
      return 2
    }
    migration_path="db/migrations/$migration_name"
    [ -f "$migration_path" ] || {
      err "pending migration is not a top-level file: $migration_path"
      return 2
    }
    migration_is_additive "$migration_path" || {
      warn "pending migration may alter local dev data: $migration_path"
      return 2
    }
  done

  step "Applying ledger-pending migrations to this worktree's DB…"
  # db:migrate refuses to write while the DB holds an orphan unless told; orphans_are_ours
  # already traced each one to an in-flight branch, which is what the flag stands for.
  local tolerate_orphans=0
  [ "$orphan_count" -gt 0 ] && tolerate_orphans=1
  if ! AGCORE_TOLERATE_ORPHANED_MIGRATIONS="$tolerate_orphans" \
       npm run db:migrate >>"$LOG_DIR/db.log" 2>&1; then
    err "ledger migration failed — see $LOG_DIR/db.log"
    return 2
  fi
  if ! npm run db:check >>"$LOG_DIR/db.log" 2>&1; then
    status_output=$(npm run db:status 2>&1)
    printf '%s\n' "$status_output" | tee -a "$LOG_DIR/db.log"
    if printf '%s\n' "$status_output" | grep -q '^  pending  ' || ! orphans_are_ours "$status_output"; then
      err "database ledger is still not current after migration — see $LOG_DIR/db.log"
      return 2
    fi
  fi
  ok "ledger-pending migrations applied and verified"
  return 0
}

# ---- shared state: PR queue, parked PRs, metrics -----------------------------
# Several loops write these files at once (two builders append, the merge loop removes), so
# every write takes the file's flock and replaces the file with a temp file + mv. Readers
# never lock: mv is atomic, so a reader sees the old file or the new one, never half of one.
# An in-place append (>>) from two processes can interleave or, with a rewrite in between,
# vanish — test_build_merge_loops.py runs two writers at once to prove no line is lost.
state_init() {
  mkdir -p "$LOOP_STATE_DIR" || return 1
  touch "$PR_QUEUE" "$PR_PARKED" "$PR_STAMPS" "$LOOP_METRICS"
}

with_lock() {  # with_lock <lockfile> <command...>   (runs the command in a subshell)
  local lock="$1"; shift
  (
    flock -w 120 9 || { err "could not take ${lock} within 120s"; exit 1; }
    "$@"
  ) 9>>"$lock"
}

# Replace <file> with: its non-blank lines through <awk-program>, then optional extra lines.
# awk also restores a final newline a hand edit may have dropped.
_rewrite() {  # _rewrite <file> <awk-program> [awk -v assignment...] -- [extra line...]
  local file="$1" prog="$2" tmp; shift 2
  local -a vars=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do vars+=(-v "$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  tmp=$(mktemp "$(dirname "$file")/.$(basename "$file").XXXXXX") || return 1
  if { awk -F'\t' -v OFS='\t' "${vars[@]}" "NF { $prog }" "$file" 2>/dev/null; [ "$#" -gt 0 ] && printf '%s\n' "$@"; true; } > "$tmp" \
     && mv -f "$tmp" "$file"; then
    return 0
  fi
  rm -f "$tmp"; return 1
}

_clean_field() { printf '%s' "$1" | tr '\t\n' '  '; }

# ---- queue states (phase 2) ----
# Each PR in the queue has one state: queued → reviewing → reviewed → merging, and leaves the
# file when it is merged, closed or parked (pr-parked.tsv). A loop moves a PR into reviewing or
# merging only with queue_claim, which also writes claimed_by (<pid>@<worktree>) and
# claimed_from (the state to go back to), so two agents never work on one PR.
# A phase-1 row has only the first six columns; it reads as queued, unclaimed, 0 attempts, and
# the next rewrite fills the missing columns in. No migration step for the live file.
QUEUE_NORM='if ($7 == "") $7 = "queued"; if ($8 == "") $8 = "-"; if ($9 == "") $9 = "-"; if ($10 == "") $10 = 0;'

# returns 0 = appended, 3 = that PR is already queued, 4 = it is parked (a person decides),
#         6 = discovery had queued it first with no tracker: this append filled in the tracker,
#             ticket(s) and worktree, so the build loop sees its own PR (do-issue adds the label
#             before its run ends, so this is the common case)
_queue_append_unlocked() {
  local pr="$1" line="$2" tracker tickets worktree
  if awk -F'\t' -v pr="$pr" '$2 == pr { found = 1 } END { exit !found }' "$PR_QUEUE" 2>/dev/null; then
    IFS=$'\t' read -r _ _ _ tracker tickets worktree _ <<< "$line"
    if [ "$tracker" != "-" ] \
       && awk -F'\t' -v pr="$pr" '$2 == pr && $4 == "-" { f = 1 } END { exit !f }' "$PR_QUEUE"; then
      _rewrite "$PR_QUEUE" "$QUEUE_NORM"' if ($2 == pr && $4 == "-") { $4 = t; $5 = k; $6 = w } print' \
        "pr=$pr" "t=$tracker" "k=$tickets" "w=$worktree" || return 1
      return 6
    fi
    return 3
  fi
  awk -F'\t' -v pr="$pr" '$2 == pr { found = 1 } END { exit !found }' "$PR_PARKED" 2>/dev/null && return 4
  _rewrite "$PR_QUEUE" 'print' -- "$line"
}
queue_append() {  # queue_append <pr> <branch> <tracker|-> <ticket(s)|-> <worktree|->
  local line
  line="$(utc_now)	$1	$(_clean_field "$2")	$(_clean_field "${3:--}")	$(_clean_field "${4:--}")	$(_clean_field "${5:--}")	queued	-	-	0"
  with_lock "$QUEUE_LOCK" _queue_append_unlocked "$1" "$line"
}

# Merged or closed: the row and its stamp go together.
_queue_remove_unlocked() {
  _rewrite "$PR_QUEUE" 'if ($2 != pr) print' "pr=$1" || return 1
  _rewrite "$PR_STAMPS" 'if ($1 != pr) print' "pr=$1"
}
queue_remove() {  # queue_remove <pr>
  with_lock "$QUEUE_LOCK" _queue_remove_unlocked "$1"
}

# Park = append the queue line (plus when and why) to pr-parked.tsv, then drop it from the
# queue, under one lock. Parked first: a crash in between leaves the PR in both files, which
# is visible; the other order could leave it in neither. Only the first six columns are parked:
# pr-parked.tsv keeps its phase-1 layout, and a parked line moved back reads as queued.
# The stamp stays: the merge stage trusts it only while the branch is still at its commit.
_queue_park_unlocked() {
  local pr="$1" reason="$2" line
  line=$(awk -F'\t' -v OFS='\t' -v pr="$pr" 'NF && $2 == pr { print $1, $2, $3, $4, $5, $6; exit }' "$PR_QUEUE")
  [ -n "$line" ] || return 1
  _rewrite "$PR_PARKED" 'print' -- "${line}	$(utc_now)	${reason}" || return 1
  _rewrite "$PR_QUEUE" 'if ($2 != pr) print' "pr=$pr"
}
queue_park() {  # queue_park <pr> <reason>
  with_lock "$QUEUE_LOCK" _queue_park_unlocked "$1" "$(_clean_field "$2")"
}

_parked_remove_unlocked() {
  _rewrite "$PR_PARKED" 'if ($2 != pr) print' "pr=$1" || return 1
  _rewrite "$PR_STAMPS" 'if ($1 != pr) print' "pr=$1"
}
parked_remove() {  # parked_remove <pr>   (a parked PR merged or closed: its stamp goes too)
  with_lock "$QUEUE_LOCK" _parked_remove_unlocked "$1"
}

# Readers never lock. queue_lines prints every row with all ten columns (old rows filled in).
queue_lines()  { awk -F'\t' -v OFS='\t' "NF >= 6 { $QUEUE_NORM print }" "$PR_QUEUE" 2>/dev/null; }
parked_lines() { awk -F'\t' 'NF >= 6' "$PR_PARKED" 2>/dev/null; }

# Pipeline count = PRs queued, reviewing, reviewed or merging. Parked PRs are in another file.
queue_pipeline_count() {
  queue_lines | awk -F'\t' '$7 ~ /^(queued|reviewing|reviewed|merging)$/ { n++ } END { print n + 0 }'
}

# ---- claims ----
# A claim belongs to a live process. A loop that is killed while it holds a PR must never block
# it, so every claim and every discovery first sends each claim whose PID is dead back to the
# state it was claimed from. A reviewing/merging row with no claimer (a hand edit) goes back too.
_queue_release_dead_unlocked() {
  local owner pid dead=$'\n'
  while IFS= read -r owner; do
    [ -n "$owner" ] || continue
    pid=${owner%%@*}
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && continue
    dead+="${owner}"$'\n'
  done <<< "$(queue_lines | awk -F'\t' '$8 != "-" { print $8 }' | sort -u)"
  if [ "$dead" = $'\n' ] && ! queue_lines | awk -F'\t' '$7 ~ /^(reviewing|merging)$/ && $8 == "-" { f = 1 } END { exit !f }'; then
    return 0
  fi
  export QUEUE_DEAD_CLAIMS="$dead"   # with_lock runs this in a subshell: the export ends with it
  _rewrite "$PR_QUEUE" "$QUEUE_NORM"' dead = ($8 != "-" && index(ENVIRON["QUEUE_DEAD_CLAIMS"], "\n" $8 "\n"))
    if (dead || ($7 ~ /^(reviewing|merging)$/ && $8 == "-")) { $7 = ($9 != "-" ? $9 : "queued"); $8 = "-"; $9 = "-" }
    print'
}
queue_release_dead() { with_lock "$QUEUE_LOCK" _queue_release_dead_unlocked; }

_queue_state_ok() {
  case "$1" in queued|reviewing|reviewed|merging) return 0 ;; esac
  err "unknown queue state: $1"; return 1
}

# returns 0 = claimed (the row on stdout), 3 = no unclaimed PR in <from-state>, other = failure
_queue_claim_unlocked() {
  local from="$1" to="$2" owner="$3" skip=" ${4:-} " pick
  _queue_release_dead_unlocked || return 1
  pick=$(queue_lines | awk -F'\t' -v s="$from" -v skip="$skip" \
           -v no="$([ "$from>$to" = "queued>merging" ] && echo "$REVIEW_ONLY_PREFIX")" \
           '$7 == s && $8 == "-" && !index(skip, " " $2 " ") && !(no != "" && index($3, no) == 1) { print $10 "\t" $1 "\t" $2 }' \
           | sort -s -t$'\t' -k1,1n -k2,2 | head -1 | cut -f3)
  [ -n "$pick" ] || return 3
  _rewrite "$PR_QUEUE" "$QUEUE_NORM"' if ($2 == pr) { $7 = to; $8 = owner; $9 = from } print' \
    "pr=$pick" "to=$to" "owner=$owner" "from=$from" || return 1
  queue_lines | awk -F'\t' -v pr="$pick" '$2 == pr { print; exit }'
}
# Takes the PR in <from-state> with the fewest attempts, then the oldest queued_at, then file
# order, and moves it to <to-state> for this process. [skip-prs] (space-separated) are passed
# over: a loop that gave a PR back this cycle (stacked, checked out elsewhere) takes the next one.
# Read the row with:
#   IFS=$'\t' read -r queued_at pr branch tracker tickets worktree state claimed_by claimed_from attempts
queue_claim() {  # queue_claim <from-state> <to-state> [skip-prs]
  _queue_state_ok "$1" && _queue_state_ok "$2" || return 1
  with_lock "$QUEUE_LOCK" _queue_claim_unlocked "$1" "$2" "$$@$(_clean_field "$REPO_ROOT")" "${3:-}"
}

# returns 0 = released, 5 = this process does not hold that PR (nothing changed)
_queue_release_unlocked() {
  local pr="$1" state="$2" count="$3" owner="$4"
  queue_lines | awk -F'\t' -v pr="$pr" -v o="$owner" '$2 == pr && $8 == o { f = 1 } END { exit !f }' || return 5
  _rewrite "$PR_QUEUE" "$QUEUE_NORM"' if ($2 == pr) { $7 = st; $8 = "-"; $9 = "-"; if (inc == "attempt") $10 = $10 + 1 } print' \
    "pr=$pr" "st=$state" "inc=$count"
}
# Ends this process's claim: the PR goes to <state> (reviewed after a review, back to queued or
# reviewed after an inconclusive run). "attempt" counts one more attempt, so the PRs behind it
# get their turn before it is retried.
queue_release() {  # queue_release <pr> <state> [attempt]
  _queue_state_ok "$2" || return 1
  with_lock "$QUEUE_LOCK" _queue_release_unlocked "$1" "$2" "${3:-}" "$$@$(_clean_field "$REPO_ROOT")"
}

# ---- stamps ----
# A stamp records what the review stage covered. The merge stage trusts it only while the
# branch is at reviewed_sha; commits after it get a review of only the new part.
stamp_write() {  # stamp_write <pr> <reviewed_sha> <tier> <findings> <fixed>
  local line
  line="$1	$(_clean_field "$2")	$(_clean_field "$3")	$(_clean_field "$4")	$(_clean_field "$5")	$(utc_now)"
  with_lock "$QUEUE_LOCK" _rewrite "$PR_STAMPS" 'if ($1 != pr) print' "pr=$1" -- "$line"
}
stamp_get() {  # stamp_get <pr>   → the stamp line; returns 1 when the PR has none
  awk -F'\t' -v pr="$1" 'NF >= 6 && $1 == pr { line = $0 } END { if (line == "") exit 1; print line }' "$PR_STAMPS" 2>/dev/null
}
stamp_remove() {  # stamp_remove <pr>
  with_lock "$QUEUE_LOCK" _rewrite "$PR_STAMPS" 'if ($1 != pr) print' "pr=$1"
}

# ---- discovery: the merge-queue label ----
# One gh call lists every open PR with the label. New ones are queued (queued_at = now, the
# time a loop first saw the label). An unclaimed row whose PR is no longer open with the label
# (merged, closed, or the owner took the label off to merge it himself) leaves the queue with
# its stamp. A claimed row stays: the loop that holds it reads GitHub when its run ends.
# Prints "queued <pr> <branch>" and "gone <pr> <queued_at> <ticket(s)>" lines, tab-separated.
_queue_discover_unlocked() {
  local listing="$1" pr branch rc
  _queue_release_dead_unlocked || return 1
  while IFS=$'\t' read -r pr branch; do
    [ -n "$pr" ] || continue
    _queue_append_unlocked "$pr" "$(utc_now)	${pr}	$(_clean_field "$branch")	-	-	-	queued	-	-	0"; rc=$?
    case "$rc" in
      0) printf 'queued\t%s\t%s\n' "$pr" "$branch" ;;
      3|4) ;;
      *) return 1 ;;
    esac
  done <<< "$listing"
  local gone
  gone=$(queue_lines | awk -F'\t' -v open="$(cut -f1 <<< "$listing" | tr '\n' ' ')" '
    BEGIN { n = split(open, o, " "); for (i = 1; i <= n; i++) keep[o[i]] = 1 }
    $8 == "-" && !($2 in keep) { print $2 "\t" $1 "\t" $5 }')
  [ -n "$gone" ] || return 0
  while IFS=$'\t' read -r pr _; do
    _queue_remove_unlocked "$pr" || return 1
  done <<< "$gone"
  sed 's/^/gone\t/' <<< "$gone"
}
# returns 0 = the queue matches GitHub, 1 = GitHub did not answer (nothing changed), 2 = write failed
# A removed row's metric names why it left: GitHub is asked once per removed PR, outside the
# lock. A PR merged by hand counts as merged in loop-report; one GitHub does not answer about,
# or one that is still open without the label (the owner took it off), is "gone".
queue_discover() {
  local raw listing="" pr branch prefix skip out kind ref extra tickets epoch why
  raw=$(gh_retry pr list --label "$MERGE_QUEUE_LABEL" --state open --limit 200 \
          --json number,headRefName --jq '.[] | "\(.number)\t\(.headRefName)"') || {
    warn "discovery: could not list the ${MERGE_QUEUE_LABEL} PRs — the queue stays as it is"
    return 1
  }
  while IFS=$'\t' read -r pr branch; do
    [[ "$pr" =~ ^[0-9]+$ ]] || continue
    skip=""
    for prefix in $QUEUE_SKIP_PREFIXES; do
      case "$branch" in "$prefix"*) skip="$prefix" ;; esac
    done
    if [ -n "$skip" ]; then
      log "discovery: not queuing #${pr} (${branch}) — the ${skip} pipeline merges its own PRs"
      continue
    fi
    listing+="${pr}	${branch}"$'\n'
  done <<< "$raw"
  out=$(with_lock "$QUEUE_LOCK" _queue_discover_unlocked "$listing") || {
    err "discovery: could not write $PR_QUEUE"
    return 2
  }
  while IFS=$'\t' read -r kind ref extra tickets; do
    case "$kind" in
      queued) log "discovery: queued #${ref} (${extra})"; metric queued "#${ref}" ;;
      gone)   case "$(gh_retry pr view "$ref" --json state --jq .state 2>/dev/null)" in
                MERGED) why=merged ;;
                CLOSED) why=closed ;;
                *)      why=gone ;;
              esac
              log "discovery: #${ref} is no longer open with the ${MERGE_QUEUE_LABEL} label (${why}) — removed"
              [ "$why" = merged ] && warn_unclosed_tickets "$ref" "$tickets"
              epoch=$(date -u -d "$extra" +%s 2>/dev/null) || epoch=""
              metric "dequeued:${why}" "#${ref}" "${epoch:+$(( $(date +%s) - epoch ))}" ;;
    esac
  done <<< "$out"
  return 0
}

# do-pr sets a PR's tickets done after it merges the PR. A PR merged outside the loops had no
# such agent, so its tickets may still read in-review, and the tickets they block never start.
warn_unclosed_tickets() {  # warn_unclosed_tickets <pr> <ticket(s)|->
  [ -n "${2:-}" ] && [ "$2" != "-" ] || return 0
  warn "#$1 was merged outside the loops — check that ticket(s) $2 read **Triage:** done, or the tickets they block never start"
}

# The label is created once per repository, the first time a loop needs it.
queue_label_ensure() {
  local names
  names=$(gh_retry label list --search "$MERGE_QUEUE_LABEL" --limit 100 --json name --jq '.[].name') || return 1
  grep -qFx -- "$MERGE_QUEUE_LABEL" <<< "$names" && return 0
  gh_retry label create "$MERGE_QUEUE_LABEL" --color "$MERGE_QUEUE_LABEL_COLOR" \
    --description "$MERGE_QUEUE_LABEL_TEXT" >/dev/null || return 1
  ok "created the GitHub label ${MERGE_QUEUE_LABEL}"
}
queue_label_pr() {  # queue_label_pr <pr>   (the build loop labels its PR if do-issue did not)
  # REST, not `gh pr edit --add-label`: gh 2.46 reads the retired Projects (classic) field there and fails.
  gh_retry api -X POST "repos/{owner}/{repo}/issues/$1/labels" -f "labels[]=$MERGE_QUEUE_LABEL" >/dev/null
}

# ---- adoption: Dependabot PRs enter the queue like every other PR ----
# Dependabot opens its PRs ready and without the label. Each one is turned into a draft (full
# CI then starts only in the merge stage, one PR at a time) and labelled, ONCE: the ledger keeps
# its number, so a label the owner takes off and a PR the merge stage marked ready stay as they
# are. A PR whose calls fail is not in the ledger and is tried again at the next look.
# Their review belongs to the review loop alone: the merge loop never claims one that is not
# reviewed, and gives back one whose stamp does not cover its branch (merge_one).
REVIEW_ONLY_PREFIX="${REVIEW_ONLY_PREFIX-dependabot/}"
DEPENDABOT_POLL_MINUTES="${DEPENDABOT_POLL_MINUTES:-10}"   # 0 = never adopt
DEPENDABOT_LEDGER="$LOOP_STATE_DIR/dependabot-adopted.tsv" # pr  adopted_at
_adopt_dependabot_locked() {
  local stamp="$LOOP_STATE_DIR/.dependabot-looked" listing pr draft
  [ -n "$(find "$stamp" -mmin "-${DEPENDABOT_POLL_MINUTES}" 2>/dev/null)" ] && return 0
  listing=$(gh_retry pr list --app dependabot --state open --limit 100 \
              --json number,isDraft --jq '.[] | "\(.number)\t\(.isDraft)"') || {
    warn "adoption: could not list the Dependabot PRs — trying again at the next look"
    return 0
  }
  touch "$stamp"
  while IFS=$'\t' read -r pr draft <&3; do
    [[ "$pr" =~ ^[0-9]+$ ]] || continue
    awk -F'\t' -v pr="$pr" '$1 == pr { f = 1 } END { exit !f }' "$DEPENDABOT_LEDGER" 2>/dev/null && continue
    if [ "$draft" != true ] && ! gh_retry pr ready "$pr" --undo >/dev/null; then
      warn "adoption: could not turn Dependabot PR #${pr} into a draft — trying again"
      rm -f "$stamp"; continue
    fi
    if ! queue_label_pr "$pr"; then
      warn "adoption: could not label Dependabot PR #${pr} — trying again"
      rm -f "$stamp"; continue
    fi
    printf '%s\t%s\n' "$pr" "$(utc_now)" >> "$DEPENDABOT_LEDGER"
    log "adoption: Dependabot PR #${pr} is a draft with the ${MERGE_QUEUE_LABEL} label now"
  done 3<<< "$listing"
  return 0
}
queue_adopt_dependabot() {
  [ "$DEPENDABOT_POLL_MINUTES" = 0 ] && return 0
  with_lock "$LOOP_STATE_DIR/.dependabot.lock" _adopt_dependabot_locked || true
}

# ---- taking one PR to work on (review loop and merge loop) ----
# Discovery runs in every loop that claims, right before its claim: the review loop is busy
# for ~20 min per PR, and a label added meanwhile must still reach an idle merge loop. It is
# one gh call under the queue lock and changes nothing when run twice, so two callers are safe.
# returns 0 = the queue matches GitHub, 1 = GitHub did not answer (the file stays as it is).
# A failed write stops the loop: a queue that cannot be written cannot be claimed from safely.
discover_or_stop() {
  queue_adopt_dependabot
  queue_discover; local rc=$?
  [ "$rc" -eq 2 ] && stop_loop "PR QUEUE WRITE FAILED — fix $PR_QUEUE, then restart" 1
  return "$rc"
}

# Unclaimed PRs in any of the given states (the cheap look before a cycle).
queue_has_merge_work() {  # reviewed, or queued and not for the review loop alone
  queue_lines | awk -F'\t' -v no="$REVIEW_ONLY_PREFIX" \
    '$8 == "-" && ($7 == "reviewed" || ($7 == "queued" && !(no != "" && index($3, no) == 1))) { f = 1 } END { exit !f }'
}
queue_has_work() {  # queue_has_work <state>...
  queue_lines | awk -F'\t' -v want=" $* " '$8 == "-" && index(want, " " $7 " ") { f = 1 } END { exit !f }'
}

seconds_since_queued() {  # seconds_since_queued <pr>  (empty when the line or date is unknown)
  local at epoch
  at=$(queue_lines | awk -F'\t' -v pr="$1" '$2 == pr { print $1; exit }')
  [ -n "$at" ] || return 0
  epoch=$(date -u -d "$at" +%s 2>/dev/null) || return 0
  echo $(( $(date +%s) - epoch ))
}

# The PR this loop holds. The EXIT trap gives it back (claim_release_on_exit), so a loop that
# stops on a usage limit or a git problem leaves the PR for the next loop at once.
CLAIM_PR=""; CLAIM_FROM=""
claim_drop() {  # give the held PR back to the state it was claimed from, attempts unchanged
  [ -n "$CLAIM_PR" ] || return 0
  queue_release "$CLAIM_PR" "$CLAIM_FROM" \
    || warn "could not give #${CLAIM_PR} back — the next claim after this loop ends releases it"
  CLAIM_PR=""
}
claim_release_on_exit() {
  [ -n "$CLAIM_PR" ] && queue_release "$CLAIM_PR" "$CLAIM_FROM" >/dev/null 2>&1
  CLAIM_PR=""
  return 0
}

# Every removal from the queue goes through here, so the metrics see each one exactly once.
dequeue() {  # dequeue <pr> <merged|closed|parked> [park-reason]
  local pr="$1" why="$2" waited
  waited=$(seconds_since_queued "$pr")
  if [ "$why" = "parked" ]; then
    queue_park "$pr" "$3" || { err "could not park #${pr} in $PR_PARKED — it stays queued"; return 1; }
  else
    queue_remove "$pr" || { err "could not remove #${pr} from $PR_QUEUE — it stays queued"; return 1; }
  fi
  [ "$pr" = "$CLAIM_PR" ] && CLAIM_PR=""
  metric "dequeued:${why}" "#${pr}" "${waited:--}"
}

# ---- checkout ----
# do-pr runs `gh pr checkout <#>` itself, and that fetches a branch this worktree never had,
# so a fresh worktree is fine. What git refuses is checking out a branch ANOTHER worktree of
# the same repository has checked out ("already used by worktree") — a build loop that stopped
# right after its build leaves its PR branch exactly like that. So the runner checks that
# first, then fetches the branch and switches to it before the agent starts, so the run never
# begins on stale or missing code. All worktrees share one git store: a local branch that is
# ahead of origin holds the review stage's commits, and it is never reset.
# returns 0 = on the branch, 1 = fetch failed (retry later), 2 = checked out elsewhere,
#         3 = git refused the switch (needs a human)
checkout_pr_branch() {  # checkout_pr_branch <branch>
  local branch="$1" other
  other=$(git worktree list --porcelain 2>/dev/null \
    | awk -v ref="branch refs/heads/${branch}" '/^worktree /{ wt = substr($0, 10) } $0 == ref { print wt }' \
    | grep -vFx "$REPO_ROOT" | head -1)
  if [ -n "$other" ]; then
    warn "${branch} is checked out in ${other} — git will not check it out here too; leaving it queued"
    return 2
  fi
  git fetch origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" 2>>"$LOG_DIR/git.log" || {
    warn "could not fetch ${branch} from origin — leaving it queued; see $LOG_DIR/git.log"
    return 1
  }
  if git show-ref --verify --quiet "refs/heads/${branch}"; then
    git switch "$branch" 2>>"$LOG_DIR/git.log" || { err "switch to ${branch} failed"; return 3; }
    # Never discard: a local branch ahead of origin holds someone's commits. do-pr decides.
    git merge --ff-only "origin/${branch}" >>"$LOG_DIR/git.log" 2>&1 \
      || warn "local ${branch} differs from origin/${branch} — leaving it as it is for do-pr"
  else
    git switch -c "$branch" --track "origin/${branch}" 2>>"$LOG_DIR/git.log" \
      || { err "could not create ${branch} from origin/${branch}"; return 3; }
  fi
  log "checked out ${branch} at $(git rev-parse --short HEAD)"
  return 0
}

# do-pr leaves the worktree on the PR branch. Go back to the base branch after every run, so
# the next stage (another worktree) can check that branch out.
return_to_base() {
  tree_is_clean || stop_loop "GIT STATE NEEDS A HUMAN — do-pr left uncommitted changes in this worktree" 1
  git switch "$BASE_BRANCH" >/dev/null 2>>"$LOG_DIR/git.log" \
    || stop_loop "GIT STATE NEEDS A HUMAN — cannot switch back to ${BASE_BRANCH}" 1
}
# In the EXIT trap: a loop that stops mid-run (usage limit) still frees a clean PR branch.
# Only the owner of the worktree lock touches git: a refused start must not move the branch
# of the loop that runs here.
leave_pr_branch() {  # leave_pr_branch <worktree-lock>
  [ "$(head -1 "$1" 2>/dev/null)" = "$$" ] || return 0
  [ -n "${BASE_BRANCH:-}" ] || return 0
  [ "$(git symbolic-ref --short -q HEAD 2>/dev/null)" = "$BASE_BRANCH" ] && return 0
  tree_is_clean 2>/dev/null && git switch -q "$BASE_BRANCH" 2>/dev/null
  return 0
}

# Claims the next PR this loop can work on: the states in the order given, in each the fewest
# attempts, then the oldest. Each claim is checked on GitHub and checked out; a PR that cannot
# run now goes back and the next one is tried. On return 0 the loop holds CLAIM_PR (claimed
# from CLAIM_FROM) on branch CLAIM_BRANCH, with CLAIM_ATTEMPTS earlier inconclusive runs.
# returns 0 = holding a PR, 1 = nothing can run now, 2 = a PR was merged outside the loops
#         (main moved: sync the base branch before the next claim)
claim_runnable() {  # claim_runnable <to-state> <from-state>...
  local to="$1" from row rc info state head base crc skip=""
  local queued_at pr branch tracker tickets worktree st claimed_by claimed_from attempts
  shift
  for from in "$@"; do
    while :; do
      row=$(queue_claim "$from" "$to" "$skip"); rc=$?
      [ "$rc" -eq 3 ] && break
      [ "$rc" -eq 0 ] || { err "could not claim a PR in $PR_QUEUE"; return 1; }
      IFS=$'\t' read -r queued_at pr branch tracker tickets worktree st claimed_by claimed_from attempts <<< "$row"
      CLAIM_PR="$pr"; CLAIM_FROM="$from"; skip+=" $pr"
      if ! info=$(gh_retry pr view "$pr" --json state,headRefName,baseRefName \
           --jq '"\(.state)\t\(.headRefName)\t\(.baseRefName)"'); then
        warn "could not read #${pr} from GitHub — leaving it ${from}"
        claim_drop; continue
      fi
      IFS=$'\t' read -r state head base <<< "$info"
      case "$state" in
        MERGED) ok "#${pr} is already merged (outside this loop) — removing it from the queue"
                warn_unclosed_tickets "$pr" "$tickets"
                dequeue "$pr" merged; return 2 ;;
        CLOSED) warn "#${pr} was closed — removing it from the queue"
                dequeue "$pr" closed; continue ;;
        OPEN)   ;;
        *)      warn "#${pr} is in state '${state}' — leaving it ${from}"; claim_drop; continue ;;
      esac
      if [ "$head" != "$branch" ]; then
        warn "#${pr} carries ${head}, the queue says ${branch} — parking it instead of guessing"
        dequeue "$pr" parked "branch mismatch: PR head is ${head}, queue says ${branch}"
        continue
      fi
      # A PR targeting its unmerged parent is not ready for main: leave it, take the next.
      if [ "$base" != "$MAIN_BRANCH" ]; then
        warn "#${pr} (${branch}) targets ${base}, not ${MAIN_BRANCH} — its parent has not merged; leaving it ${from}"
        claim_drop; continue
      fi
      checkout_pr_branch "$branch"; crc=$?
      [ "$crc" -eq 3 ] && stop_loop "GIT STATE NEEDS A HUMAN — could not check out ${branch}" 1
      [ "$crc" -eq 0 ] || { claim_drop; continue; }
      CLAIM_BRANCH="$branch"; CLAIM_ATTEMPTS="${attempts:-0}"
      return 0
    done
  done
  return 1
}

# One metrics line per event: time  loop  worktree  event  pr/ticket  seconds.
# LOOP_NAME is set by each runner (build:<tracker>, review or merge). A failed metrics write never
# stops a loop: the numbers are for the weekly report, not for any decision the loop makes.
metric() {  # metric <event> <ref> [seconds]
  local line
  line="$(utc_now)	$(_clean_field "$LOOP_NAME")	$(_clean_field "$REPO_ROOT")	$1	$(_clean_field "${2:--}")	${3:--}"
  with_lock "$METRICS_LOCK" _rewrite "$LOOP_METRICS" 'print' -- "$line" 2>/dev/null \
    || warn "could not write metrics line: $1 ${2:-}"
  return 0
}

# Idle = the loop is waiting with nothing to do: no startable ticket, a full pipeline (build),
# or no PR to review or merge.
IDLE_SINCE=""
idle_begin() {
  [ -n "$IDLE_SINCE" ] && return 0
  IDLE_SINCE=$(date +%s)
  metric idle_start -
}
idle_finish() {
  [ -n "$IDLE_SINCE" ] || return 0
  metric idle_end - $(( $(date +%s) - IDLE_SINCE ))
  IDLE_SINCE=""
}
