#!/usr/bin/env bash
# queue-ledger.sh <worktree> <tracker> <ledger-file> — queue every branch of an old issue-loop
# ledger that has an open PR. queued_at = the PR's creation time. Prints one line per branch.
# <tracker> must be the exact string the build loop gets (memory/AgCore/planning/issues/<slug>).
set -u
W=${1:?usage: queue-ledger.sh <worktree> <tracker> <ledger-file>}; T=${2:?tracker}; L=${3:?ledger}
. "$(dirname "$(readlink -f "$0")")/queue-lib.sh"
mkdir -p "$S"; touch "$S/pr-queue.tsv" "$S/pr-parked.tsv"
cd "$W" || exit 1
while IFS= read -r b; do
  [ -n "$b" ] || continue
  row=$(gh pr list --state open --head "$b" --json number,createdAt \
        --jq '.[0] | select(.) | "\(.createdAt)\t\(.number)"' </dev/null)
  [ -n "$row" ] || { echo "no open PR for $b — not queued"; continue; }
  at=${row%%$'\t'*}; pr=${row#*$'\t'}
  in_state "$pr" && { echo "#$pr is already queued or parked"; continue; }
  (
    flock -w 120 9 || exit 1
    q=$(mktemp "$S/.pr-queue.tsv.XXXXXX") && \
      { cat "$S/pr-queue.tsv"; printf '%s\t%s\t%s\t%s\t-\t%s\n' "$at" "$pr" "$b" "$T" "$W"; } > "$q" \
      && mv -f "$q" "$S/pr-queue.tsv"
  ) 9>>"$S/.pr-queue.lock" && metric_queued "$T" "$W" "$pr" && echo "queued #$pr $b"
  # Phase 2: discovery drops an unlabelled row, so the queued PR needs the label too.
  gh api -X POST "repos/{owner}/{repo}/issues/$pr/labels" -f "labels[]=merge-queue" >/dev/null </dev/null \
    || echo "could not add the merge-queue label to #$pr — add it by hand, or discovery drops the row"
done < "$L"
cat "$S/pr-queue.tsv"
