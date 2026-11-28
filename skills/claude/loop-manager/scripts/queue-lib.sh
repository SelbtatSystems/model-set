# Sourced by the loop-manager queue scripts. Same file format and locks as loop-common.sh:
# flock on .pr-queue.lock / .loop-metrics.lock, write a temp file, mv it over.
S=${LOOP_STATE_DIR:-$HOME/.local/state/agcore}

# metric_queued <tracker> <worktree> <pr> — the `queued` line build-loop.sh writes.
metric_queued() {
  ( flock -w 120 8 || exit 1
    m=$(mktemp "$S/.loop-metrics.tsv.XXXXXX") && {
      cat "$S/loop-metrics.tsv" 2>/dev/null
      printf '%s\tbuild:%s\t%s\tqueued\t#%s\t-\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3"
    } > "$m" && mv -f "$m" "$S/loop-metrics.tsv"
  ) 8>>"$S/.loop-metrics.lock"
}

# in_state <pr> — true when the PR is in the queue or the parked file.
in_state() {
  awk -F'\t' -v pr="$1" '$2 == pr { f = 1 } END { exit !f }' "$S/pr-queue.tsv" "$S/pr-parked.tsv" 2>/dev/null
}
