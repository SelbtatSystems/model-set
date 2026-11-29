#!/usr/bin/env bash
# waiting-prs.sh — prints `waiting=N pipeline=M`.
# waiting  = PRs in the queue that no loop holds now (queued or reviewed, unclaimed).
# pipeline = PRs queued, reviewing, reviewed or merging — the build loops skip a turn above 4.
# A six-column (phase-1) row reads as queued and unclaimed, as in loop-common.sh.
S=${LOOP_STATE_DIR:-$HOME/.local/state/agcore}
awk -F'\t' 'NF >= 6 {
    st = ($7 == "" ? "queued" : $7); by = ($8 == "" ? "-" : $8)
    if (st ~ /^(queued|reviewing|reviewed|merging)$/) pipe++
    if (by == "-" && st ~ /^(queued|reviewed)$/) wait++
  } END { printf "waiting=%d pipeline=%d\n", wait, pipe }' "$S/pr-queue.tsv" 2>/dev/null \
  || echo "waiting=0 pipeline=0"
