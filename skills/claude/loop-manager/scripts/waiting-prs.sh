#!/usr/bin/env bash
# waiting-prs.sh — prints waiting=N: queued PRs minus the one the merge loop works on now.
S=${LOOP_STATE_DIR:-$HOME/.local/state/agcore}
queued=$(awk -F'\t' 'NF >= 6' "$S/pr-queue.tsv" 2>/dev/null | wc -l)
merging=$(awk -F'\t' '$2 == "merge" && ($4 == "merge_start" || $4 ~ /^merge_end:/) { e = $4 } END { print (e == "merge_start") }' "$S/loop-metrics.tsv" 2>/dev/null || echo 0)
echo "waiting=$(( queued > merging ? queued - merging : 0 ))"
