#!/usr/bin/env bash
# requeue-parked.sh <pr> — move a parked PR back into the queue (first six columns, its first
# queued_at; it reads as queued) and write the `queued` metrics line. Only after Sven says the
# blocker is fixed. It also puts the merge-queue label back: discovery drops an unlabelled row.
set -u
pr=${1:?usage: requeue-parked.sh <pr>}
. "$(dirname "$(readlink -f "$0")")/queue-lib.sh"
(
  flock -w 120 9 || exit 1
  line=$(awk -F'\t' -v pr="$pr" '$2 == pr { print; exit }' "$S/pr-parked.tsv" | cut -f1-6)
  [ -n "$line" ] || { echo "#$pr is not parked"; exit 1; }
  q=$(mktemp "$S/.pr-queue.tsv.XXXXXX") && { cat "$S/pr-queue.tsv"; printf '%s\n' "$line"; } > "$q" && mv -f "$q" "$S/pr-queue.tsv"
  p=$(mktemp "$S/.pr-parked.tsv.XXXXXX") && awk -F'\t' -v pr="$pr" '$2 != pr' "$S/pr-parked.tsv" > "$p" && mv -f "$p" "$S/pr-parked.tsv"
  echo "re-queued: $line"
) 9>>"$S/.pr-queue.lock" || exit 1
gh api -X POST "repos/{owner}/{repo}/issues/$pr/labels" -f "labels[]=merge-queue" >/dev/null </dev/null \
  || echo "could not add the merge-queue label to #$pr — add it by hand, or discovery drops the row"
row=$(awk -F'\t' -v pr="$pr" '$2 == pr { print; exit }' "$S/pr-queue.tsv")
metric_queued "$(cut -f4 <<< "$row")" "$(cut -f6 <<< "$row")" "$pr"
