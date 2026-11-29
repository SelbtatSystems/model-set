#!/usr/bin/env bash
# fleet-watch.sh <parent loop PID>... — polls every WATCH_SECONDS (default 600); on the first
# change prints the time and the diff, then exits. Run it in the background; re-arm after each event.
cd /home/sven/Projects/agcore-wt3 || exit 1     # any AgCore worktree: gh needs the repo
here=$(dirname "$(readlink -f "$0")")
S=${LOOP_STATE_DIR:-$HOME/.local/state/agcore}
PIDS="$*"
state() {
  for p in $PIDS; do kill -0 "$p" 2>/dev/null && echo "alive $p" || echo "EXITED $p"; done
  awk -F'\t' 'NF >= 6 { print "queued #" $2 " " ($7 == "" ? "queued" : $7) }' "$S/pr-queue.tsv" 2>/dev/null
  awk -F'\t' 'NF >= 6 { print "parked #" $2 " " $8 }' "$S/pr-parked.tsv" 2>/dev/null
  counts=$("$here/waiting-prs.sh"); pipeline=${counts#*pipeline=}
  [ "$pipeline" -gt 4 ] && echo "PIPELINE OVER 4: $pipeline PRs (build loops skip their turn)"
  # Newest agent log per worktree, and whether it holds its final result: a change means an
  # agent session ended (retro it) or a new one started.
  for w in /home/sven/Projects/agcore-wt{1,2,3,4}; do
    f=$(ls -t "$w"/issue-loop-logs/{build,review,merge,triage}-*.log 2>/dev/null | head -1)
    [ -n "$f" ] || continue
    if tail -c 200000 "$f" | grep -q '"type":"result"'; then echo "session $f finished"
    else echo "session $f running"; fi
  done
  gh pr list --state open --limit 100 --json number --jq '.[] | "open #\(.number)"' 2>/dev/null \
    || echo "gh unreachable"
  ssh -o BatchMode=yes -o ConnectTimeout=10 vps 'pgrep -fc "loop\.sh"' 2>/dev/null | sed 's/^/vps loops: /'
}
before=$(state)
while sleep "${WATCH_SECONDS:-600}"; do
  now=$(state)
  [ "$now" != "$before" ] && { date '+%F %T'; diff <(echo "$before") <(echo "$now"); break; }
done
