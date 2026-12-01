#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────
# issue loop (ralph loop over ONE tracker folder):
#   each cycle: ff worktree to main → MERGE this loop's open PR → TRIAGE needs-triage →
#   BUILD next ready-for-agent ticket (do-issue) → wait
# all agents are claude; build, triage and merge coordinators always use Opus.
# only branches this loop created are merged — parallel pipelines' PRs are never touched.
# stops on: folder finished (all done, or only human-owned tickets left → NEEDS-HUMAN.md),
#           a blocked PR, an unexpected state, touch .issue-loop-stop, Ctrl-C.
# usage: ~/.claude/skills/issue-loop/scripts/issue-loop.sh <tracker-folder>
# ──────────────────────────────────────────────────────────────
set -uo pipefail   # NOT -e: the loop decides what is fatal, line by line

TRACKER_DIR="${1:-}"

# All relative paths belong to the worktree root. Resolve it before LOG_DIR,
# Docker paths, locks, or tracker state are created so starting the loop from a
# subdirectory cannot silently create a second state directory or break Docker.
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
  printf 'issue-loop: not inside a git worktree\n' >&2
  exit 1
}
cd "$REPO_ROOT" || exit 1

# ---- config --------------------------------------------------------------
CYCLE_MINUTES="${CYCLE_MINUTES:-30}"      # wait between cycles (also CI settle time)
MAIN_BRANCH="${MAIN_BRANCH:-main}"        # integration branch: PRs target it, merges land here
BASE_BRANCH="${BASE_BRANCH:-}"            # this worktree's own branch; empty = auto-detect HEAD
LOG_DIR="${LOG_DIR:-./issue-loop-logs}"
STOP_FILE="${STOP_FILE:-.issue-loop-stop}"  # touch it to stop THIS loop only
MAX_FAILS="${MAX_FAILS:-3}"               # consecutive failed cycles → stop
NET_MAX_CYCLES="${NET_MAX_CYCLES:-6}"     # cycles in a row with GitHub unreachable → stop (~3h at 30m)
GH_RETRIES="${GH_RETRIES:-5}"             # gh attempts before declaring GitHub unreachable
GH_RETRY_BASE="${GH_RETRY_BASE:-15}"      # linear backoff seed: 15s, 30s, 45s, 60s → ~2.5min
AUTO_MIGRATE="${AUTO_MIGRATE:-1}"         # 1 = apply ledger-pending migrations; 0 = always stop for a human
# Coordinator model per phase: any `claude --model` value (opus, fable, sonnet, a full model ID).
# Helpers keep the model in their own agent file, whatever the coordinator runs on.
MAIN_MODEL="${MAIN_MODEL:-opus}"          # build + triage coordinator
PR_MODEL="${PR_MODEL:-opus}"              # merge coordinator
# Per-phase thinking level: low|medium|high|xhigh|max. Default high for both phases (owner,
# 2026-11-28). An explicit empty value (MAIN_EFFORT=) leaves --effort off, so settings.json decides.
MAIN_EFFORT="${MAIN_EFFORT-high}"         # --effort for build + triage
PR_EFFORT="${PR_EFFORT-high}"             # --effort for merge
# Compact a session when its context reaches this size (owner, 2026-11-28: 400k). Every turn
# re-sends the whole context, and builds ran at 200–500k per turn. Empty = the CLI's own window.
AGENT_COMPACT_WINDOW="${AGENT_COMPACT_WINDOW-400000}"
[ -n "$AGENT_COMPACT_WINDOW" ] && export CLAUDE_CODE_AUTO_COMPACT_WINDOW="$AGENT_COMPACT_WINDOW"
# Both phases run on the primary Claude account (~/.claude) by default; point a phase at another
# profile to move it, e.g. PR_CONFIG_DIR=~/.claude-max-2 issue-loop.sh <folder>
MAIN_CONFIG_DIR="${MAIN_CONFIG_DIR-$HOME/.claude}"  # CLAUDE_CONFIG_DIR for build/triage
PR_CONFIG_DIR="${PR_CONFIG_DIR-$HOME/.claude}"      # CLAUDE_CONFIG_DIR for merge
# Under --print the CLI waits only 10 min after the agent's last turn for background subagents, then
# kills them. A build that hands a slice to a background subagent and ends its turn "until it
# reports" lost that subagent and left the tree dirty (wt2, time-rounding ticket 03, 2026-11-09).
# 60 min covers a long storage or review slice; a hung task still cannot stall the loop forever.
export CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS="${CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS:-3600000}"
STATE_FILE="$LOG_DIR/pending-branches"    # branches this loop built, awaiting merge
PARKED_FILE="$LOG_DIR/parked-prs"         # PRs blocked at a gate: surfaced, not retried
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRETTY_SCRIPT="$SCRIPT_DIR/pretty-stream.py"
PRETTY_OUTPUT="${PRETTY_OUTPUT:-1}"       # 1 = condensed trace on screen; 0 = raw agent stream
WORKTREE_LOCK="$LOG_DIR/loop.lock"        # one loop per worktree
LOCK_HOME="${XDG_CACHE_HOME:-$HOME/.cache}/issue-loop"
TRACKER_LOCK="$LOCK_HOME/$(printf '%s' "${TRACKER_DIR:-none}" | tr '/ ' '__').lock"  # one loop per tracker
mkdir -p "$LOG_DIR"; touch "$STATE_FILE" "$PARKED_FILE"
rm -f "$STOP_FILE"

# ---- terminal messaging --------------------------------------------------
if [ -t 1 ]; then
  R='\033[0m'; D='\033[2m'; B='\033[1m'
  BLU='\033[34m'; GRN='\033[32m'; YEL='\033[33m'; RED='\033[31m'; CYN='\033[36m'
else R=''; D=''; B=''; BLU=''; GRN=''; YEL=''; RED=''; CYN=''; fi
ts()     { date '+%Y-%m-%d %H:%M:%S'; }
log()    { printf "${D}[%s]${R} %b\n" "$(ts)" "$1"; }
banner() { printf "\n${B}${BLU}════════════════════════════════════════════════${R}\n${B}${BLU}  %b${R}\n${B}${BLU}════════════════════════════════════════════════${R}\n" "$1"; }
ok()   { printf "${GRN}✓ %b${R}\n" "$1"; }
warn() { printf "${YEL}⚠ %b${R}\n" "$1"; }
err()  { printf "${RED}✗ %b${R}\n" "$1"; }
step() { printf "${CYN}▸ %b${R}\n" "$1"; }

trap 'printf "\n"; warn "Ctrl-C — hard stop."; exit 130' INT
# Locks must not outlive the loop, however it ends (banner, Ctrl-C, crash).
trap 'release_lock "${WORKTREE_LOCK:-}"; release_lock "${TRACKER_LOCK:-}"' EXIT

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

# Screen view: one line per action (tool + file, thinking, text). The RAW stream still goes to
# the log file, so nothing is lost. PRETTY_OUTPUT=0 (or no python3) falls back to the raw stream.
render() {
  if [ "$PRETTY_OUTPUT" = "1" ] && [ -f "$PRETTY_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$PRETTY_SCRIPT"
  else
    cat
  fi
}

# The agent's FINAL message, extracted from the stream-json log. Sentinels are matched against
# THIS, never the raw stream: an agent that merely *narrates* the contract mid-run ("...else
# report <<<MERGE_BLOCKED #N reason>>>") would otherwise read as having emitted it. That false
# positive parked a healthy PR and stopped the docs loop on 2026-08-03. Missing or failed
# terminal results produce no verdict. Python is required by preflight.
final_message() {  # final_message <stream-json-logfile>
  python3 - "$1" <<'PY' 2>/dev/null
import json, sys
out = ""
for line in open(sys.argv[1], errors="replace"):
    try:
        d = json.loads(line)
    except Exception:
        continue
    if not isinstance(d, dict):
        continue
    if d.get("type") == "result":
        out = d.get("result", "") if not d.get("is_error") and d.get("subtype", "success") == "success" else ""
        if not isinstance(out, str):
            out = ""
print(out)
PY
}

# claude spawn with per-phase model + optional per-phase account.
# stream-json gives structured events to render; --verbose is required for it under --print.
run_claude() {  # run_claude <model> <config-dir-or-empty> <effort-or-empty> <logfile> <prompt>
  local model="$1" cfg="$2" effort="$3" logfile="$4" prompt="$5"
  # An empty effort leaves --effort off the command line entirely, so the account's settings.json
  # decides. Passing an unknown value does not fail: the CLI warns and uses its default, which is a
  # silent downgrade — so the level is echoed in the startup banner where a typo is visible.
  local -a eff=()
  [ -n "$effort" ] && eff=(--effort "$effort")
  if [ -n "$cfg" ]; then
    CLAUDE_CONFIG_DIR="$cfg" env -u CLAUDE_CODE_SUBAGENT_MODEL claude --model "$model" "${eff[@]}" --permission-mode bypassPermissions \
      --output-format stream-json --verbose \
      --print "$prompt" </dev/null 2>&1 | tee "$logfile" | render
  else
    env -u CLAUDE_CODE_SUBAGENT_MODEL claude --model "$model" "${eff[@]}" --permission-mode bypassPermissions \
      --output-format stream-json --verbose \
      --print "$prompt" </dev/null 2>&1 | tee "$logfile" | render
  fi
  local rc=${PIPESTATUS[0]} result_rc
  python3 "$SCRIPT_DIR/agent-result.py" "$logfile"; result_rc=$?
  if [ "$result_rc" -eq 75 ]; then
    stop_loop "USAGE LIMIT — review incomplete; pending PR retained. Resume after capacity returns." 75
  fi
  [ "$rc" -ne 0 ] && return "$rc"
  return "$result_rc"
}

# ---- tracker-folder state (deterministic, script-side) --------------------
# grep, not rg: `rg` is often a shell-level alias and is NOT on a bash script's PATH.
# NEEDS-HUMAN.md is excluded so the loop never counts its own summary as a ticket.
# Tickets ONLY — the tracker's issues/ dir, never the folder root. PRD.md carries a
# `**Triage:**` line of its own (15 of 17 trackers say ready-for-agent), and counting it
# as a ticket kept n_ready at 1 forever: the triage branch below runs only when n_ready
# is 0, so a folder whose real queue ran dry never triaged — it built, got
# <<<NO_OPEN_ISSUES>>> from the agent, and retired itself with needs-triage tickets
# still sitting there. checkbox-unification did exactly that twice on 2026-09-12.
list_role()  { grep -rlE "^\*\*Triage:\*\*[[:space:]]*$1" --include='*.md' \
                 --exclude='NEEDS-HUMAN.md' "$TRACKER_DIR/issues" 2>/dev/null; }
count_role() { list_role "$1" | wc -l | tr -d ' '; }

# A ready-for-agent ticket is startable only when every ticket its `**Blocked by:**` line names is
# done or wontfix; a named file that no longer exists counts as satisfied (renamed or archived).
# Gating triage on count_role instead left a folder whose last ready tickets all waited on a
# ready-for-human ticket stuck: n_ready never reached 0, so triage never ran, the build agent
# answered <<<NO_OPEN_ISSUES>>>, and the folder retired with needs-triage tickets untouched.
count_startable() {
  local f b blockers open n=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    blockers=$(grep -m1 -E '^\*\*Blocked by:\*\*' "$f" 2>/dev/null \
      | grep -oE '[0-9]+-[A-Za-z0-9._-]+\.md' || true)
    open=0
    for b in $blockers; do
      [ -f "$TRACKER_DIR/issues/$b" ] || continue
      grep -qE '^\*\*Triage:\*\*[[:space:]]*(done|wontfix)' "$TRACKER_DIR/issues/$b" \
        || { open=1; break; }
    done
    [ "$open" -eq 0 ] && n=$((n+1))
  done <<< "$(list_role 'ready-for-agent')"
  echo "$n"
}

# agent-browser Chromes outlive a run that ends without `agent-browser close` (killed,
# timed out, or it just forgot). Their driver is gone, so they hang under systemd and keep
# whatever the last page does — on 2026-09-27 one sat on a PDF at 100% of a core for 17.5 h,
# holding 2.8 GB, and SIGTERM could not stop it (Chrome's shutdown waits on the busy tab).
# A browser a live run owns always has its agent-browser driver as parent, so it is never
# touched. Machine-wide on purpose: an orphan from any loop or session is equally dead.
REAP_BROWSER_MIN_AGE="${REAP_BROWSER_MIN_AGE:-7200}"   # seconds; younger orphans are left alone
reap_orphan_browsers() {
  local pid parent age reaped=0
  for pid in $(pgrep -f "$HOME/.agent-browser/browsers/[^ ]*/chrome --remote-debugging-port" 2>/dev/null); do
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -n "$parent" ] || continue
    [ "$(ps -o comm= -p "$parent" 2>/dev/null)" = systemd ] || continue   # PID 1 or a user subreaper
    age=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
    [ "${age:-0}" -ge "$REAP_BROWSER_MIN_AGE" ] || continue
    # Chrome leads its own process group; killing the group takes the zygote and tabs with it.
    [ "$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')" = "$pid" ] || continue
    kill -KILL -- "-$pid" 2>/dev/null && reaped=$((reaped+1)) \
      && warn "reaped orphaned agent-browser Chrome $pid (running $((age/3600))h, no driver)"
  done
  return 0
}

# A parked PR is a decision for a person, but park_blocked_pr only ever appends — nothing ever
# removed an entry once the PR was merged or closed by hand. #1688 merged on 2026-09-13 and was
# still listed a day later; because write_needs_human rebuilds NEEDS-HUMAN.md from this list
# every cycle, that one dead entry had stamped itself into three separate trackers, each telling
# a human to go read a gate comment on an already-merged PR.
# Drop an entry only when GitHub positively answers MERGED or CLOSED. A network failure and a
# deleted PR both come back as an empty string, and dropping on that would silently erase a
# genuinely parked PR the first time the API blinked — the one error here that costs real work.
prune_parked() {
  [ -s "$PARKED_FILE" ] || return 0
  local line pr state tmp="${PARKED_FILE}.tmp" dropped=0 kept=0
  : > "$tmp"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    pr=$(printf '%s\n' "$line" | sed -n 's/^- #\([0-9]\{1,\}\) .*/\1/p')
    # A line we cannot parse is a human's own note, not ours to delete.
    if [ -z "$pr" ]; then printf '%s\n' "$line" >> "$tmp"; continue; fi
    state=$(gh pr view "$pr" --json state --jq .state 2>>"$LOG_DIR/gh.log")
    case "$state" in
      MERGED|CLOSED) log "parked #${pr} is ${state} — unparking"; dropped=$((dropped+1)) ;;
      *)             printf '%s\n' "$line" >> "$tmp"; kept=$((kept+1)) ;;
    esac
  done < "$PARKED_FILE"
  mv "$tmp" "$PARKED_FILE"
  [ "$dropped" -gt 0 ] && log "unparked ${dropped} PR(s); ${kept} still parked"
  return 0
}

# NEEDS-HUMAN.md is the standing surface for tickets waiting on a person.
# It also lists PRs parked at a review gate (see park_blocked_pr), so a blocked PR
# is visible without having to halt the whole folder for it.
write_needs_human() {
  local files parked=""
  prune_parked
  files=$( { list_role "ready-for-human"; list_role "needs-info"; } | sort -u )
  [ -s "$PARKED_FILE" ] && parked=$(cat "$PARKED_FILE")
  if [ -z "$files" ] && [ -z "$parked" ]; then rm -f "$TRACKER_DIR/NEEDS-HUMAN.md"; return 0; fi
  {
    printf '# Needs a human\n\n'
    printf 'Written by issue-loop on %s — work the loop cannot take further.\n\n' "$(ts)"
    if [ -n "$parked" ]; then
      printf '## PRs parked at a review gate\n\n'
      printf 'The loop kept building other tickets. Each PR is still open with its branch intact;\n'
      printf 'read the gate comment on the PR, fix or close it, then re-add the branch to\n'
      printf '`%s` for the loop to merge.\n\n' "$STATE_FILE"
      printf '%s\n\n' "$parked"
    fi
    if [ -n "$files" ]; then
      printf '## Tickets waiting on a person\n\n'
      local f
      while IFS= read -r f; do
        printf -- '- **%s** — `%s`\n' "$(basename "$f")" \
          "$(grep -m1 -E '^\*\*Triage:\*\*' "$f" 2>/dev/null | head -1)"
      done <<< "$files"
    fi
  } > "$TRACKER_DIR/NEEDS-HUMAN.md"
  warn "needs a human: $(printf '%s' "$files" | grep -c .) ticket(s), $(printf '%s' "$parked" | grep -c .) parked PR(s) — $TRACKER_DIR/NEEDS-HUMAN.md"
}

# A PR blocked at a review gate is a decision for a person, but it is NOT a reason to
# stop building the other tickets in the folder. Park it: drop it from the merge ledger
# so the loop stops retrying it, record it for NEEDS-HUMAN.md, and carry on. The branch
# and the PR are left untouched — nothing is closed or discarded on an agent's say-so.
park_blocked_pr() {
  local pr="$1" branch="$2"
  rm -f "$LOG_DIR/merge-attempts-${pr}"
  forget_branch "$branch"
  grep -qF "#${pr} " "$PARKED_FILE" 2>/dev/null \
    || printf -- '- #%s `%s` — blocked at a gate on %s\n' "$pr" "$branch" "$(ts)" >> "$PARKED_FILE"
  warn "PR #${pr} parked (blocked at a gate) — continuing with the rest of the folder"
}

# ---- collision locks -------------------------------------------------------
# Two locks, because two different collisions hurt:
#   worktree lock — two loops in one worktree fight over git, Docker and the DB
#   tracker  lock — two loops on one ticket folder build the same tickets twice
# A lock whose owning pid is dead (or is no longer an issue-loop) is stale and gets taken over.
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
# Only the owner may release: a REFUSED start must never delete the running loop's lock
# (its exit trap fires too), and a lock taken over after ours went stale is not ours to remove.
release_lock() {
  local lock="${1:-}"
  [ -n "$lock" ] && [ -f "$lock" ] || return 0
  [ "$(head -1 "$lock" 2>/dev/null)" = "$$" ] && rm -f "$lock"
  return 0
}

# ---- pre-flight ------------------------------------------------------------
preflight() {
  step "Pre-flight checks…"
  [ -n "$TRACKER_DIR" ] || { err "usage: issue-loop.sh <tracker-folder>"; return 1; }
  [ -d "$TRACKER_DIR" ] || { err "tracker folder not found: $TRACKER_DIR"; return 1; }
  grep -rqE "^\*\*Triage:\*\*" --include='*.md' "$TRACKER_DIR" 2>/dev/null \
    || { err "no '**Triage:**' lines in $TRACKER_DIR — is this a tracker folder?"; return 1; }
  # Collision guards are LOCK FILES, not process scanning: pgrep both misses duplicates that
  # share a process group and false-positives on any shell whose command line mentions the path.
  acquire_lock "$WORKTREE_LOCK" "in this worktree" || return 1
  acquire_lock "$TRACKER_LOCK"  "on this tracker"  || { release_lock "$WORKTREE_LOCK"; return 1; }
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { err "not inside a git repo"; return 1; }
  if [ -z "$BASE_BRANCH" ]; then
    BASE_BRANCH=$(git symbolic-ref --short -q HEAD) \
      || { err "detached HEAD — checkout a branch for this worktree first"; return 1; }
  fi
  [ "$BASE_BRANCH" = "$MAIN_BRANCH" ] \
    && warn "BASE_BRANCH == ${MAIN_BRANCH}: running on main itself (OK only in the worktree that owns main)."
  command -v python3 >/dev/null 2>&1 || { err "python3 not on PATH"; return 1; }
  [ -r "$SCRIPT_DIR/agent-result.py" ] || { err "agent-result.py is missing"; return 1; }
  command -v gh     >/dev/null 2>&1 || { err "gh not on PATH";     return 1; }
  command -v claude >/dev/null 2>&1 || { err "claude not on PATH"; return 1; }
  gh auth status >/dev/null 2>&1 || { err "gh not authenticated (run: gh auth login)"; return 1; }
  ok "Pre-flight passed."
}

# ---- git prep (same contract as the other loops) ---------------------------
# git fetch with the same backoff as gh_retry (~2.5 min over GH_RETRIES attempts).
# One DNS blip ("Could not resolve host: github.com") used to stop the loop with
# GIT STATE NEEDS A HUMAN although nothing needed a human (wt3, 2026-11-27).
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

# returns 1 = fatal (dirty / diverged / git failure); 2 = GitHub unreachable (skip the cycle)
prep_worktree() {
  step "Syncing worktree branch '${BASE_BRANCH}' with origin/${MAIN_BRANCH}…"
  if ! git diff --quiet || ! git diff --cached --quiet; then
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

# ---- migrations ------------------------------------------------------------
# Git path diffs are not migration state: pre-launch history is inert, and a
# directly executed SQL file would bypass the checksum ledger. The tracked
# runner is the sole authority for pending files, advisory locking, transactions,
# and ledger writes. The loop still protects local dev data by handing a pending
# migration with destructive SQL to a human instead of auto-applying it.
DESTRUCTIVE_SQL='\bDROP[[:space:]]+(TABLE|COLUMN|SCHEMA|DATABASE|SEQUENCE|VIEW|TYPE|EXTENSION|ROLE|USER)\b|\bTRUNCATE\b|\bDELETE[[:space:]]+FROM\b|\bALTER[[:space:]]+COLUMN\b[^;]*\bTYPE\b|\bRENAME\b'
# Only the SQL that runs when the file is applied — comments and CREATE FUNCTION
# bodies removed. A function body is a definition: its DELETE runs when something
# calls the function, never at apply time, so a migration that merely defines a
# retention function deletes nothing. A DO block is the opposite — it executes
# immediately — and deliberately stays in scope, as does everything after a body
# closes. Unbalanced dollar quoting exits 3 rather than silently swallowing the
# rest of the file, so the caller fails closed.
# (Stopped wt3 on 2026-08-06: app_purge_usage_events' DELETE FROM, in a migration
# whose executable half is five CREATE TABLEs.)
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

# Every branch whose migration is legitimately mid-flight: the merge ledger, plus the
# branches of PRs parked at a review gate. A parked PR is dropped from the ledger on
# purpose (park_blocked_pr — surfaced, not retried), but its branch still exists and its
# migration is still applied to this worktree's DB, so the ledger alone is not the whole
# set. Reading only the ledger reported a parked PR's own migration as drift and stopped
# the loop for a human on the next cycle — wt2, 2026-08-17: #1127
# `feat/29-draw-the-dam-outline` parked at 12:58, loop refused to start at 13:28. Any
# parked PR carrying a migration reproduced it.
inflight_branches() {
  cat "$STATE_FILE" 2>/dev/null
  sed -n 's/^- #[0-9]\+ `\([^`]\+\)`.*/\1/p' "$PARKED_FILE" 2>/dev/null
}

# An orphan is a migration the DB has applied but this checkout does not carry.
# Mid-flight that is normal rather than drift: the build agent applies its
# migration while on a unit branch, and the next cycle switches back to the base
# branch, where that file does not exist until the PR merges. Only an orphan we
# cannot trace to a branch this loop is still waiting on is real drift.
# $1 = db:status output.  returns 0 = every orphan is this loop's own work
orphans_are_ours() {
  local orphans=() branches=() name branch found
  mapfile -t orphans < <(printf '%s\n' "$1" | sed -n 's/^  orphaned //p')
  [ "${#orphans[@]}" -gt 0 ] || return 0
  mapfile -t branches < <(inflight_branches | grep -v '^[[:space:]]*$' | sort -u)
  [ "${#branches[@]}" -gt 0 ] || {
    err "orphaned migration(s) with an empty ledger — nothing this loop built explains them"
    return 1
  }
  for name in "${orphans[@]}"; do
    found=0
    for branch in "${branches[@]}"; do
      # The unit branch is pushed before it reaches the ledger, so origin/ is the
      # reliable copy; the local ref is checked too in case a push is still pending.
      if git cat-file -e "origin/${branch}:db/migrations/${name}" 2>/dev/null \
        || git cat-file -e "${branch}:db/migrations/${name}" 2>/dev/null; then
        found=1; break
      fi
    done
    [ "$found" = 1 ] || {
      err "orphaned migration belongs to no branch this loop is waiting on or has parked: $name"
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

  # Classify orphans before anything else. db:check fails on them, but this
  # loop's own unmerged migration is not a reason to stop: it is the state the
  # loop puts itself in every time it builds one, and the merge phase below is
  # what clears it.
  local orphan_count
  orphan_count=$(printf '%s\n' "$status_output" | grep -c '^  orphaned ')
  if [ "$orphan_count" -gt 0 ]; then
    orphans_are_ours "$status_output" || {
      err "the database records migrations absent from this checkout and from every branch in the ledger — needs a human"
      return 2
    }
    warn "${orphan_count} orphaned migration(s) belong to this loop's unmerged branch(es) — expected until those PRs merge"
  fi

  local pending_migrations=() migration_name migration_path
  mapfile -t pending_migrations < <(printf '%s\n' "$status_output" | sed -n 's/^  pending  //p')
  if [ "${#pending_migrations[@]}" -eq 0 ]; then
    [ "$orphan_count" -gt 0 ] && {
      ok "no pending migrations; only this loop's own unmerged orphans remain"
      return 0
    }
    err "migration check failed but status listed no pending migrations — see $LOG_DIR/db.log"
    return 2
  fi

  # Nothing pending leaves AUTO_MIGRATE nothing to gate, so this sits below the
  # early return above rather than in front of it.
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
  # db:migrate refuses to write while the DB holds any orphan, so tolerating one above is not
  # enough on its own — it has to be told. orphans_are_ours already traced every orphan to a
  # branch this loop is waiting on, and that proof is what the flag stands for; the tool prints
  # each one it applies over. Without it the loop cannot absorb a migration another pipeline
  # merged into main until its own PR lands, which it can never reach, because this function
  # gates the cycle that would merge it. That deadlock stopped wt3 on 2026-08-05.
  local tolerate_orphans=0
  [ "$orphan_count" -gt 0 ] && tolerate_orphans=1
  if ! AGCORE_TOLERATE_ORPHANED_MIGRATIONS="$tolerate_orphans" \
       npm run db:migrate >>"$LOG_DIR/db.log" 2>&1; then
    err "ledger migration failed — see $LOG_DIR/db.log"
    return 2
  fi
  if ! npm run db:check >>"$LOG_DIR/db.log" 2>&1; then
    # A tolerated orphan still fails db:check, so re-read status and prove
    # nothing new appeared rather than trusting the pre-migration classification.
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

# ---- PR ownership ledger ---------------------------------------------------
# This loop merges ONLY branches recorded here, so a concurrent pipeline's PR
# (docs loop, your own work, another worktree) is never touched.
# Every open PR's head branch, whatever it targets. Filtering these to --base main hid stacked
# PRs — a slice built on an unmerged parent targets that parent, not main — and the final sweep
# then walked past a PR this worktree had built.
# Every gh query the ledger depends on goes through here. A failed API call and a
# query that legitimately matched nothing both print nothing, and the ledger code
# used to read that empty string as "the PR is gone" — so a GitHub outage silently
# forgot branches and stranded their PRs forever. Observed 2026-08-17: two HTTP 503s
# from api.github.com/graphql emptied wt1's ledger and orphaned #1136/#1137/#1138.
# Returns 0 + output on success, non-zero on failure. Callers MUST tell the two apart.
gh_retry() {
  local attempt=1 out rc
  while :; do
    out=$(gh "$@" 2>>"$LOG_DIR/gh.log"); rc=$?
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

# Non-zero here means "could not ask GitHub", never "no PRs are open".
open_pr_branches() {
  gh_retry pr list --state open --limit 200 --json headRefName --jq '.[].headRefName' | sort
}
record_branch() {
  local b="$1"
  [ -n "$b" ] || return 0
  grep -qFx "$b" "$STATE_FILE" && return 0
  echo "$b" >> "$STATE_FILE"; log "recorded pending branch: $b"
}
# The branch an open PR carries this local branch's commits on. An agent that reworks an existing
# PR on a fresh local branch and pushes it with `git push origin HEAD:<pr-branch>` leaves a local
# name no PR carries. Recording that name dropped #2457 from the ledger as "merged or closed"
# (wt3, 2026-10-11): no merge ever ran on it, it stayed a draft, and two PRs were stacked on it.
# Prints the PR branch and returns 0; prints the local name and returns 1 when no open PR holds it.
pr_branch_for() {
  local b="$1" open up sha via_sha
  open=$(open_pr_branches) || { echo "$b"; return 1; }
  if printf '%s\n' "$open" | grep -qFx "$b"; then echo "$b"; return 0; fi
  up=$(git rev-parse --abbrev-ref --symbolic-full-name "${b}@{upstream}" 2>/dev/null)
  up=${up#origin/}
  if [ -n "$up" ] && printf '%s\n' "$open" | grep -qFx "$up"; then echo "$up"; return 0; fi
  sha=$(git rev-parse -q --verify "${b}^{commit}" 2>/dev/null)
  if [ -n "$sha" ]; then
    via_sha=$(gh_retry pr list --state open --limit 200 --json headRefName,headRefOid \
      --jq ".[] | select(.headRefOid == \"${sha}\") | .headRefName" | head -1)
    if [ -n "$via_sha" ]; then echo "$via_sha"; return 0; fi
  fi
  echo "$b"; return 1
}
# Branch names this worktree checked out, from line $1 of its private HEAD reflog onward
# (pass 0 for "the whole history"). Detached-HEAD hashes and the base branch are dropped.
visited_branches() {
  local from="${1:-0}" reflog
  reflog=$(git rev-parse --git-path logs/HEAD)
  [ -r "$reflog" ] || return 0
  tail -n "+$((from + 1))" "$reflog" 2>/dev/null \
    | sed -n 's/.*checkout: moving from .* to \(.*\)$/\1/p' \
    | grep -vFx "$BASE_BRANCH" | grep -Ev '^[0-9a-f]{7,40}$' | grep -Ev '^(origin|upstream)/' \
    | grep -v '^$' | sort -u
}
# Rewrite via temp + mv: never truncate the ledger in place, and leave no blank line behind
# (a stray newline would keep the file "non-empty" and re-enter the drain loop forever).
forget_branch() {
  local b="$1" tmp="${STATE_FILE}.tmp"
  grep -vFx "$b" "$STATE_FILE" > "$tmp" 2>/dev/null
  mv "$tmp" "$STATE_FILE"
}

# ---- merge phase: drain PRs on branches THIS loop built --------------------
# returns 0 = nothing left pending, 1 = agent failure, 3 = migration needs a human.
# A PR blocked at a gate is NOT an outcome here: it gets parked and the loop continues.
# How many PRs the last drain actually merged. The main loop reads it to tell "the ledger is
# still full because nothing moved" from "still full because a stack unwinds one slice a cycle".
DRAIN_MERGED=0
drain_pending() {
  DRAIN_MERGED=0
  [ -s "$STATE_FILE" ] || return 0
  # Snapshot the ledger into an array first: the body rewrites $STATE_FILE, and reading a file
  # through an open fd while truncating it skips or garbles later lines.
  local branches=() branch pr pr_base had_unknown=0 deferred=0
  mapfile -t branches < "$STATE_FILE"
  for branch in "${branches[@]}"; do
    [ -n "$branch" ] || continue
    # No --base filter: a slice built on an unmerged parent targets that parent. Filtering to
    # main returned nothing for it, so the branch was dropped from the ledger as if it had
    # merged — which emptied the ledger and let the loop start another ticket with an open PR
    # still outstanding. That is how five stacked PRs piled up on 2026-08-06.
    # One call, both fields: number and base arrive on one tab-separated line.
    local prline
    if ! prline=$(gh_retry pr list --state open --head "$branch" \
      --json number,baseRefName --jq '.[0] | "\(.number)\t\(.baseRefName)"'); then
      # GitHub is down, not the PR. Dropping the branch here is unrecoverable — the PR
      # stays open and nothing ever merges it — so keep it and re-check next cycle.
      warn "could not reach GitHub for ${branch} — keeping it in the ledger, retrying next cycle"
      deferred=$((deferred+1))
      continue
    fi
    IFS=$'\t' read -r pr pr_base <<< "$prline"
    local pb
    if { [ -z "$pr" ] || [ "$pr" = "null" ]; } && pb=$(pr_branch_for "$branch") && [ "$pb" != "$branch" ]; then
      warn "branch ${branch} has no PR of its own; its commits are on ${pb} — queuing that instead"
      forget_branch "$branch"; record_branch "$pb"; branch="$pb"
      prline=$(gh_retry pr list --state open --head "$branch" \
        --json number,baseRefName --jq '.[0] | "\(.number)\t\(.baseRefName)"') || prline=""
      IFS=$'\t' read -r pr pr_base <<< "$prline"
    fi
    if [ -z "$pr" ] || [ "$pr" = "null" ]; then
      # "No open PR" also fits a branch whose build committed and never pushed. Dropping that one
      # hid its work and left its applied migration orphaned, so the next cycle stopped on
      # "orphaned migration(s) with an empty ledger" (wt2, ticket 40, 2026-11-23). Keep it while
      # it holds commits that are on neither main nor its remote branch.
      local unpushed=0
      if git rev-parse -q --verify "refs/heads/${branch}" >/dev/null 2>&1 \
        && [ "$(git rev-list --count "origin/${MAIN_BRANCH}..${branch}" 2>/dev/null || echo 0)" -gt 0 ]; then
        git fetch -q origin "$branch" >>"$LOG_DIR/git.log" 2>&1 || true
        if ! git rev-parse -q --verify "refs/remotes/origin/${branch}" >/dev/null 2>&1 \
          || [ "$(git rev-list --count "origin/${branch}..${branch}" 2>/dev/null || echo 0)" -gt 0 ]; then
          unpushed=1
        fi
      fi
      if [ "$unpushed" = 1 ]; then
        warn "branch ${branch}: no PR, but it holds unpushed commits — keeping it; resume its build or push it and open the PR"
        continue
      fi
      log "branch ${branch}: no open PR (merged or closed) — dropping from state"
      forget_branch "$branch"
      continue
    fi
    # A PR targeting anything but main is waiting on its parent: CI does not even run on it
    # (workflows trigger on PRs to main), so there is nothing to merge yet. Keep it in the
    # ledger — that is what stops the loop starting a new ticket — and try again next cycle,
    # once the parent has merged and retarget-dependents has moved this one to main.
    if [ "$pr_base" != "$MAIN_BRANCH" ]; then
      warn "#${pr} (${branch}) targets ${pr_base}, not ${MAIN_BRANCH} — its parent has not merged; leaving it queued"
      deferred=$((deferred+1))
      continue
    fi
    local logfile="$LOG_DIR/merge-$(date +%Y%m%d-%H%M%S).log"
    # Attempt count per PR. A first attempt runs the full workflow; a retry means a previous
    # agent already reviewed this PR and stopped without merging (its usual failure is treating
    # /security-review's report as the deliverable). Re-running the whole review costs $1.50-$3
    # and re-derives what is already on record, so the retry prompt says so explicitly.
    local attempts_file="$LOG_DIR/merge-attempts-${pr}"
    local attempt=$(( $(cat "$attempts_file" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$attempt" > "$attempts_file"

    local prompt="/do-pr auto #${pr}"
    if [ "$attempt" -gt 1 ]; then
      prompt="/do-pr auto #${pr} — RETRY (attempt ${attempt}). A previous run attempted \
this PR and ended without merging it and without a sentinel. Read completed review reports, \
compare both base and head SHAs, and reuse only complete layers with resolved findings. An \
interrupted or usage-limited review is incomplete. Finish missing or invalidated do-pr gates. \
Confirm gh pr view; wait for CI with ci-waiter; merge only after every gate passes. If you find \
a real blocker, comment it on the PR and emit <<<MERGE_BLOCKED #${pr} reason>>>. End with exactly \
one sentinel — a summary without one is a failed run."
      warn "retrying #${pr} (attempt ${attempt}) — checking completed review evidence"
    fi
    step "Launching claude (${PR_MODEL}) → /do-pr auto #${pr} (branch ${branch}, attempt ${attempt}) …"
    log "streaming below + → ${D}$logfile${R}"
    run_claude "$PR_MODEL" "$PR_CONFIG_DIR" "$PR_EFFORT" "$logfile" "$prompt"
    local rc=$?
    # Ground truth first: GitHub cannot lie about whether the PR merged; sentinels are only
    # consulted for the not-merged outcomes (models decorate or omit them).
    # gh_retry, not a bare call: an outage here reads as "not merged" and re-runs the whole
    # merge agent next cycle at full cost. Still fails safe (the branch stays in the ledger).
    local prstate; prstate=$(gh_retry pr view "$pr" --json state --jq .state)
    if [ "$prstate" = "MERGED" ]; then
      ok "Merged PR #${pr} (verified on GitHub)."
      DRAIN_MERGED=$((DRAIN_MERGED+1))
      rm -f "$attempts_file"
      forget_branch "$branch"
      prep_worktree || return 1
      sync_database || return 3
    elif final_message "$logfile" | grep -qF "<<<MERGE_BLOCKED"; then
      err "do-pr blocked PR #${pr} — see its PR comment."
      park_blocked_pr "$pr" "$branch"
    else
      # One PR in an unknown state must NOT strand the ones queued behind it: the branch
      # stays in the ledger and is retried next cycle, but the rest of the queue still
      # drains now. Returning here let a single early-exiting agent block every other
      # merge this loop had ready (observed 2026-08-01: three PRs stacked up behind one).
      err "do-pr ended with no sentinel for #${pr} (rc=$rc) — unknown state; continuing with the rest"
      had_unknown=1
      continue
    fi
  done
  [ "$deferred" -gt 0 ] && log "${deferred} queued PR(s) still target an unmerged parent — they stay in the ledger"
  # Report the unknown outcome only after the whole queue has drained, so the caller's
  # retry accounting is unchanged while the other merges still got their chance.
  [ "$had_unknown" -eq 1 ] && return 1
  return 0
}

# ---- triage phase -----------------------------------------------------------
run_triage() {
  local logfile="$LOG_DIR/triage-$(date +%Y%m%d-%H%M%S).log"
  step "Launching claude (${MAIN_MODEL}) → /triage over ${TRACKER_DIR} …"
  log "streaming below + → ${D}$logfile${R}"
  run_claude "$MAIN_MODEL" "$MAIN_CONFIG_DIR" "$MAIN_EFFORT" "$logfile" \
    "/triage Triage every needs-triage ticket in ${TRACKER_DIR} — that folder only. \
Autonomous run, never prompt: when a ticket's requirements are met and it is buildable by an \
agent, flip it to ready-for-agent; when they are not, first run Filing gate rules 1, 2 \
and 5 in docs/agents/issue-tracker.md: a recorded answer or a best practice → write it into the \
brief, cite it, set ready-for-agent; an open ticket on the same component → fold it in \
('wontfix — folded into NN-…'). Set ready-for-human (or needs-info) only when rule 3 applies. \
Append to the ticket's Comments a one-line dated reason that names the cited source or the \
files you searched. Change nothing outside that folder."
  local rc=$?
  [ "$rc" -ne 0 ] && { err "triage agent exited rc=$rc"; return 1; }
  ok "triage pass finished."
  return 0
}

# One triage pass, scored. A pass that moves no ticket out of needs-triage counts as a failure,
# so a folder triage cannot resolve stops on MAX_FAILS instead of re-triaging every cycle.
triage_pass() {
  local before
  before=$(count_role "needs-triage")
  run_triage || { fails=$((fails+1)); warn "triage failure ${fails}/${MAX_FAILS}"; return; }
  if [ "$(count_role 'needs-triage')" -ge "$before" ]; then
    fails=$((fails+1))
    warn "triage moved no ticket ${fails}/${MAX_FAILS}"
  fi
}

# A build agent that dies mid-response (dropped connection, killed process, spent usage) usually
# dies AFTER committing and BEFORE pushing. The cycle is a failure either way — the ticket is not
# done — but the commits are real work on a local branch that nothing will ever push: the next
# cycle checks the base branch back out and builds a different ticket. wt2 lost a 21-minute cycle
# that way on 2026-08-07, and the commit it stranded was the conflict resolution that would have
# unblocked that loop's own PR. So push what is committed, then still score the cycle a failure.
# CI judges the code; the loop's job here is only to stop finished work from being invisible.
rescue_unpushed_work() {  # rescue_unpushed_work <branch>
  local branch="$1" ahead pr
  [ -n "$branch" ] || return 0
  [ "$branch" = "$BASE_BRANCH" ] && return 0
  [ "$branch" = "$MAIN_BRANCH" ] && return 0
  # A dirty tree means the agent died mid-edit. Its last commit may be half a change, and pushing
  # a snapshot of a half-finished thought is worse than leaving it here for a person to read.
  if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    warn "${branch} has uncommitted changes — not pushing a half-finished tree; inspect this worktree"
    return 0
  fi
  # Refresh the remote-tracking ref first: the loop may not have fetched this branch since the
  # agent created it, and a stale ref both mis-counts the commits and hides a remote that moved.
  git fetch -q origin "$branch" >>"$LOG_DIR/git.log" 2>&1 || true
  if git rev-parse --quiet --verify "refs/remotes/origin/${branch}" >/dev/null 2>&1; then
    ahead=$(git rev-list --count "origin/${branch}..${branch}" 2>/dev/null || echo 0)
    [ "${ahead:-0}" -gt 0 ] || return 0
    log "rescuing ${ahead} unpushed commit(s) on ${branch} from the failed build"
  else
    log "rescuing ${branch} — the agent never pushed it at all"
  fi
  # Plain push, never forced: if the remote moved, something else owns this branch and a person
  # has to look. Losing the rescue is acceptable; overwriting someone else's commits is not.
  if ! git push origin "$branch" >>"$LOG_DIR/git.log" 2>&1; then
    err "could not push ${branch} — see $LOG_DIR/git.log; the commits are safe in this worktree"
    return 0
  fi
  if ! pr=$(gh_retry pr list --state open --head "$branch" --json number --jq '.[0].number'); then
    warn "pushed ${branch} — could not reach GitHub to see whether a PR points at it"
  elif [ -n "$pr" ] && [ "$pr" != "null" ]; then
    ok "pushed ${branch} — PR #${pr} now points at it; CI decides from here"
  else
    warn "pushed ${branch} — no PR is open for it, so nothing reviews it until someone opens one"
  fi
}

# ---- build phase --------------------------------------------------------------
# returns 0 = progress (PR opened or a ticket closed), 1 = agent failure, 4 = no progress
run_build() {
  local logfile="$LOG_DIR/build-$(date +%Y%m%d-%H%M%S).log"
  local before_ready before_pending REFLOG reflog_before head_before sha_before
  before_ready=$(count_role "ready-for-agent")
  before_pending=$(grep -c . "$STATE_FILE" 2>/dev/null || true)
  head_before=$(git symbolic-ref --short -q HEAD)
  sha_before=$(git rev-parse -q --verify HEAD)
  # This worktree's private HEAD reflog. No other loop can write to it, so it is proof of what
  # THIS worktree checked out — unlike a time window over `gh pr list`, which is contaminated by
  # every concurrent loop in the repo. See the ownership fallback below.
  REFLOG=$(git rev-parse --git-path logs/HEAD)
  reflog_before=$(wc -l < "$REFLOG" 2>/dev/null || echo 0)
  step "Launching claude (${MAIN_MODEL}) → /do-issue in ${TRACKER_DIR} …"
  log "streaming below + → ${D}$logfile${R}"
  # "lowest-numbered with satisfied blockers" keeps the QA slice (blocked by everything) last,
  # and lets follow-up issues filed by QA be picked up on later cycles.
  run_claude "$MAIN_MODEL" "$MAIN_CONFIG_DIR" "$MAIN_EFFORT" "$logfile" \
    "/do-issue Work ${TRACKER_DIR} — that folder ONLY, ignore every other tracker. \
Its tickets are ${TRACKER_DIR}/issues/NN-*.md; list them with \
rg -H -m3 '^\\*\\*(Triage|Priority|Blocked by):' ${TRACKER_DIR}/issues/ . Run every git command from the \
worktree root (git -C <worktree> when your cwd is elsewhere). \
Pick the ticket yourself: a ready-for-agent ticket with a '**Priority:** next' line whose '**Blocked by:**' \
entries are all done comes first (the lowest-numbered of them); otherwise the lowest-numbered \
ready-for-agent ticket whose '**Blocked by:**' \
entries are all done. If the ticket you would otherwise pick is blocked, do NOT stop — follow its \
blocker chain and build the BLOCKING ticket instead (the deepest one that is itself unblocked and \
ready-for-agent), so the chain clears from the bottom up. Build it end-to-end, opening a PR \
against ${MAIN_BRANCH} when the local gate is green. Handle every finding through the Filing gate in \
docs/agents/issue-tracker.md: fix in this PR what a recorded decision or a best practice \
settles, and write what stays open or lies outside this PR as a FINDINGS.md line in that same folder \
(rule 5); file a ticket only in rule 6's emergencies. A QA ticket (NN-qa-*.md) is worked as docs/agents/qa.md says. Only if EVERY ready-for-agent ticket is blocked by something unfinished: change \
nothing and say so. This loop merges its own PR: do not add the merge-queue label (it would hand \
the PR to the review and merge loops as well)."
  local rc=$?
  # Every branch this build checked out. The final sweep adopts only these (see BUILT_BRANCHES).
  local visited; visited=$(visited_branches "$reflog_before")
  [ -n "$visited" ] && BUILT_BRANCHES+="${visited}"$'\n'
  # Ownership ledger. Primary signal: the branch the agent left HEAD on.
  local cur; cur=$(git symbolic-ref --short -q HEAD)
  if [ -n "$cur" ] && [ "$cur" != "$BASE_BRANCH" ]; then
    # A build that neither switched branch nor committed built nothing here: HEAD is where the
    # merge agent left it. Queuing it re-queued parked #2465 every cycle (wt3, 2026-10-12), each
    # time for a merge run that blocked again on the same gate.
    if [ "$cur" = "$head_before" ] && [ "$(git rev-parse -q --verify HEAD)" = "$sha_before" ]; then
      log "build left HEAD on ${cur}, untouched since before the build — not queuing it"
    else
      record_branch "$(pr_branch_for "$cur")"
    fi
  else
    # Fallback: the agent pushed and switched back, so HEAD tells us nothing. Ask this worktree's
    # own reflog which branches IT visited during the build and adopt every one that still has an
    # open PR. A concurrent loop's PR can never appear here, so unlike the old "exactly one new PR
    # in the time window" rule this neither swallows another loop's work nor strands our own when
    # two loops happen to open a PR in the same window (that is how #802 and #806 were orphaned).
    local b pb adopted=0 gh_blind=0
    open_pr_branches >/dev/null || gh_blind=1
    while IFS= read -r b; do
      [ -n "$b" ] || continue
      # Blind means GitHub would not answer. Recording a branch that turns out to have no
      # PR is harmless — drain_pending drops it next cycle. NOT recording one that does is
      # permanent: the PR is orphaned. So when in doubt, remember.
      if [ "$gh_blind" = 1 ]; then
        record_branch "$b"; adopted=$((adopted+1))
        warn "GitHub unreachable; recorded ${b} from the reflog unverified — drain will confirm it"
      elif pb=$(pr_branch_for "$b"); then
        record_branch "$pb"; adopted=$((adopted+1))
        warn "agent left HEAD on ${BASE_BRANCH}; adopted ${pb} from this worktree's reflog"
      fi
    done <<< "$visited"
    if [ "$adopted" -eq 0 ] && [ -n "$visited" ]; then
      warn "agent visited branches with no open PR — nothing to merge: $(tr '\n' ' ' <<< "$visited")"
    fi
  fi
  if [ "$rc" -ne 0 ]; then
    err "build agent exited rc=$rc"
    rescue_unpushed_work "$cur"
    return 1
  fi
  # The agent says the queue is dry. Trust it over our own grep: the two disagree whenever a
  # ticket's Triage line moved during the run, and scoring that as a failure burns MAX_FAILS
  # cycles and then exits on the wrong banner instead of finishing the tracker cleanly.
  if final_message "$logfile" | grep -qF '<<<NO_OPEN_ISSUES>>>'; then
    log "agent reports no open issues it can take"
    return 5
  fi
  # Progress is measured, not claimed: either a new PR branch exists, or a ticket left
  # ready-for-agent. Without this, a refusal ("all blockers open") would cycle forever.
  local after_ready after_pending
  after_ready=$(count_role "ready-for-agent")
  after_pending=$(grep -c . "$STATE_FILE" 2>/dev/null || true)
  if [ "$after_ready" -lt "$before_ready" ]; then
    ok "build finished."
    return 0
  fi
  # A checked-out branch proves ownership, not completed work. A blocked agent
  # may create an empty branch; require an actual open PR before scoring it.
  if [ "${after_pending:-0}" -gt "${before_pending:-0}" ]; then
    local pending_branch pending_pr
    while IFS= read -r pending_branch; do
      [ -n "$pending_branch" ] || continue
      if ! pending_pr=$(gh pr list --state open --head "$pending_branch" \
        --json number --jq '.[0].number' 2>>"$LOG_DIR/gh.log"); then
        err "could not verify build PR — see $LOG_DIR/gh.log"
        return 1
      fi
      if [ -n "$pending_pr" ] && [ "$pending_pr" != "null" ]; then
        ok "build finished."
        return 0
      fi
    done < "$STATE_FILE"
  fi
  warn "build opened no PR and closed no ticket"
  return 4
}

# ---- terminal path: the tracker has no agent-workable ticket left -------------
# Never exits while a PR this run's builds made is still open: the ledger is topped up from
# BUILT_BRANCHES first, so an ownership miss earlier in the run cannot strand a PR at the finish line.
finish_tracker() {
  local b pb swept=0 drc n_human n_parked
  # This path is terminal. Finishing while GitHub is unreachable would retire the folder
  # with PRs still open and no ledger entry to merge them from, so refuse to finish blind.
  open_pr_branches >/dev/null || {
    warn "GitHub unreachable at the finish line — not retiring the folder; retrying next cycle"
    return 0
  }
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    if pb=$(pr_branch_for "$b") && ! grep -qFx "$pb" "$STATE_FILE" 2>/dev/null; then
      record_branch "$pb"; swept=$((swept+1))
      warn "final sweep: ${pb} was built here and is still open — merging before we stop"
    fi
  done <<< "$(sort -u <<< "$BUILT_BRANCHES")"
  [ "$swept" -gt 0 ] && log "final sweep adopted ${swept} orphaned PR branch(es)"

  drain_pending; drc=$?
  [ "$drc" -eq 1 ] && stop_loop "FINAL MERGE IN UNKNOWN STATE — see $LOG_DIR." 1
  [ "$drc" -eq 3 ] && stop_loop "MIGRATION MERGED — apply it to this worktree's DB, then restart the loop" 0
  # drain_pending parks a blocked PR rather than merging it, so re-check: anything still pending
  # is a PR we own and could not land. Say so instead of claiming the folder is done.
  if [ -s "$STATE_FILE" ]; then
    stop_loop "FOLDER FINISHED BUT PR(S) UNMERGED — still pending: $(tr '\n' ' ' < "$STATE_FILE") — see $LOG_DIR" 1
  fi
  write_needs_human
  n_human=$(( $(count_role "ready-for-human") + $(count_role "needs-info") ))
  n_parked=$(grep -c . "$PARKED_FILE" 2>/dev/null || true)
  if [ "$n_human" -gt 0 ] || [ "${n_parked:-0}" -gt 0 ]; then
    stop_loop "FOLDER FINISHED FOR AGENTS — ${n_human} ticket(s) need a human, ${n_parked:-0} PR(s) parked at a gate: ${TRACKER_DIR}/NEEDS-HUMAN.md" 2
  fi
  stop_loop "ALL ISSUES DONE — ${TRACKER_DIR} fully worked, including follow-ups" 0
}

# ──────────────────────────────────────────────────────────────
preflight || stop_loop "PRE-FLIGHT FAILED — fix the above and restart" 1

cycle=0
fails=0
net_fails=0
# Branches this run's builds checked out; run_build appends them. The final sweep adopts only
# these. Not the whole HEAD reflog since the run started: that also holds branches a person or
# another agent checked out here during the cycle wait, and the sweep auto-merged one (wt1
# adopted payroll PR #2526 at the end of its camera tracker, 2026-10-14). Not the whole history
# either: that holds long-dead branches this worktree once checked out.
BUILT_BRANCHES=""
banner "ISSUE LOOP STARTING — ${TRACKER_DIR}"
log "worktree: ${B}$(pwd)${R}"   # printed loudly: starting in the wrong worktree is easy to miss
log "cycle=${CYCLE_MINUTES}m  base=${BASE_BRANCH}  main=${MAIN_BRANCH}"
log "models: build/triage=${MAIN_MODEL}  merge=${PR_MODEL}  helpers=per agent file (research/browser=Sonnet, CI wait=Haiku)"
log "effort: build/triage=${MAIN_EFFORT:-settings.json}  merge=${PR_EFFORT:-settings.json}  compact at=${AGENT_COMPACT_WINDOW:-CLI default}"
log "accounts: build/triage=${MAIN_CONFIG_DIR:-terminal default}  merge=${PR_CONFIG_DIR:-terminal default}"
log "stop gracefully: ${B}touch ${STOP_FILE}${R}"

while :; do
  check_stop
  cycle=$((cycle+1))
  banner "CYCLE $cycle  —  $(ts)"
  reap_orphan_browsers

  prep_worktree; prc=$?
  if [ "$prc" -eq 2 ]; then
    # Unreachable is not a git problem: nothing was touched, so wait a cycle and try again.
    net_fails=$((net_fails+1))
    [ "$net_fails" -ge "$NET_MAX_CYCLES" ] \
      && stop_loop "GITHUB UNREACHABLE for ${net_fails} cycles in a row — check the network and $LOG_DIR/git.log, then restart" 1
    warn "GitHub unreachable — skipping this cycle (${net_fails}/${NET_MAX_CYCLES} in a row)"
    banner "CYCLE $cycle DONE — waiting ${CYCLE_MINUTES}m"
    countdown $((CYCLE_MINUTES*60)) "until cycle $((cycle+1))"
    continue
  fi
  [ "$prc" -eq 0 ] || stop_loop "GIT STATE NEEDS A HUMAN — stopping" 1
  net_fails=0
  sync_database \
    || stop_loop "DATABASE MIGRATION STATE NEEDS A HUMAN — see $LOG_DIR/db.log, then restart the loop" 0

  # Phase 1: merge whatever this loop built earlier
  drain_pending; drc=$?
  [ "$drc" -eq 3 ] && stop_loop "MIGRATION MERGED — apply it to this worktree's DB, then restart the loop" 0
  if [ "$drc" -eq 1 ]; then
    # Inconclusive merge attempt (agent ended without merging or declaring blocked) —
    # the PR is still open on GitHub; retry next cycle instead of dying.
    fails=$((fails+1))
    warn "merge inconclusive — retry ${fails}/${MAX_FAILS} next cycle"
    [ "$fails" -ge "$MAX_FAILS" ] && stop_loop "REPEATED INCONCLUSIVE MERGES — see $LOG_DIR. Human review." 1
    banner "CYCLE $cycle DONE — waiting ${CYCLE_MINUTES}m"
    countdown $((CYCLE_MINUTES*60)) "until cycle $((cycle+1))"
    continue
  fi

  check_stop

  # Phase 2: folder state decides what happens.
  # Building comes FIRST — triage only runs when nothing is startable, so work starts immediately
  # and needs-triage tickets are converted when the startable queue actually runs dry. Startable,
  # not ready: a ready ticket still waiting on a ready-for-human blocker is not buildable work.
  n_ready=$(count_role "ready-for-agent")
  n_triage=$(count_role "needs-triage")
  if [ "$(count_startable)" -eq 0 ] && [ "$n_triage" -gt 0 ]; then
    log "nothing startable to build (${n_ready} ready, all blocked); ${n_triage} ticket(s) need triage"
    triage_pass
    n_ready=$(count_role "ready-for-agent")   # triage may have just released work
  fi
  write_needs_human

  # One open PR at a time, always ours first. Phase 1 already tried to merge the ledger; a branch
  # still in it merged neither now nor earlier and was not parked (park_blocked_pr forgets the
  # branch), so building a second unit would stack an unmerged PR behind an unmerged PR.
  if [ -s "$STATE_FILE" ]; then
    # A cycle that landed a PR made progress, even if the ledger is not empty: unwinding a stack
    # merges exactly one slice per cycle, because each child only becomes mergeable once its
    # parent has merged and been retargeted. Counting those cycles as failures would stop the
    # loop on any stack deeper than MAX_FAILS — the very shape this queue exists to hold.
    [ "$DRAIN_MERGED" -gt 0 ] && fails=0
    fails=$((fails+1))
    warn "not starting a new issue ${fails}/${MAX_FAILS} — our PR is still unmerged: $(tr '\n' ' ' < "$STATE_FILE")"
    [ "$fails" -ge "$MAX_FAILS" ] && stop_loop "PR STUCK — $(tr '\n' ' ' < "$STATE_FILE") would not merge over ${MAX_FAILS} cycles; see $LOG_DIR" 1
    banner "CYCLE $cycle DONE — waiting ${CYCLE_MINUTES}m"
    countdown $((CYCLE_MINUTES*60)) "until cycle $((cycle+1))"
    continue
  fi

  if [ "$n_ready" -gt 0 ]; then
    log "${n_ready} ticket(s) ready for an agent (incl. any follow-ups filed by QA)"
    run_build; brc=$?
    case "$brc" in
      0) fails=0 ;;
      5) if [ "$(count_role 'needs-triage')" -gt 0 ]; then
           # Never retire a folder with untriaged tickets: triage may release the next unit.
           log "nothing an agent can take, but $(count_role 'needs-triage') ticket(s) need triage — triaging"
           triage_pass
         else
           log "tracker has nothing left an agent can take — finishing up"
           finish_tracker
         fi ;;
      4) fails=$((fails+1))
         warn "no progress ${fails}/${MAX_FAILS} — every remaining ready-for-agent ticket may still have an open blocker" ;;
      *) fails=$((fails+1)); warn "build failure ${fails}/${MAX_FAILS} — continuing" ;;
    esac
  elif [ "$(count_role 'needs-triage')" -eq 0 ]; then
    finish_tracker
  fi

  [ "$fails" -ge "$MAX_FAILS" ] && stop_loop "TOO MANY CONSECUTIVE FAILURES — stopping" 1

  check_stop
  banner "CYCLE $cycle DONE — waiting ${CYCLE_MINUTES}m"
  countdown $((CYCLE_MINUTES*60)) "until cycle $((cycle+1))"
done
