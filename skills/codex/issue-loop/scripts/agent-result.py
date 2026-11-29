#!/usr/bin/env python3
"""Classify terminal Claude/Codex output: 0 complete, 1 failed, 75 usage limit.

Only terminal result/error events count. Quoted tool output and intermediate
assistant text cannot turn a failed run into success or trigger a limit stop.

`agent-result.py --reviewed <pr>` reads an agent's FINAL message on stdin and
prints the stamp of its `/do-pr review` sentinel, tab-separated:
`sha  tier  findings  fixed`. Exit 1 when the message has no well-formed
sentinel for that PR on a line of its own.
"""

import json
import re
import sys


LIMIT = re.compile(
    r"(?:hit|reached|exceeded).{0,60}(?:session|usage|rate|spending|budget).{0,20}limit"
    r"|(?:usage|rate|spending|budget)[_ -]limit(?:[_ -]exceeded)?"
    r"|hit your limit|insufficient[_ -]quota|error_max_budget_usd|too many requests",
    re.IGNORECASE,
)


def classify(events):
    terminal = None
    for event in events:
        if not isinstance(event, dict):
            continue
        kind = event.get("type")
        if kind == "result":
            failed = event.get("is_error", False) or event.get("subtype", "success") != "success"
            terminal = (failed, json.dumps(event.get("result", "")) + " "
                        + str(event.get("subtype", "")) + " " + json.dumps(event.get("errors", [])))
        elif kind in ("turn.failed", "error") or (kind == "system" and event.get("subtype") == "error"):
            terminal = (True, json.dumps(event))
        elif kind == "turn.completed":
            terminal = (False, "")
    if terminal is None:
        return 1
    failed, message = terminal
    if failed and LIMIT.search(message):
        return 75
    return 1 if failed else 0


# do-pr review's verdict: <<<REVIEWED #N sha=<head> tier=<t> findings=<n> fixed=<n>>>>
# On a line of its own, so a sentinel an agent only quotes in prose never counts. The skills
# name the tiers Low/Medium/High, so the tier is matched in any case and stored in lower case.
REVIEWED = re.compile(
    r"^[ \t]*<<<REVIEWED #(\d+) sha=([0-9a-f]{7,40}) tier=((?i:low|medium|high))"
    r" findings=(\d+) fixed=(\d+)>>>[ \t]*$",
    re.MULTILINE,
)


def reviewed(text, pr):
    """The last REVIEWED sentinel for <pr> as (sha, tier, findings, fixed), or None."""
    stamp = None
    for match in REVIEWED.finditer(text):
        if int(match.group(1)) == pr:
            sha, tier, findings, fixed = match.groups()[1:]
            stamp = (sha, tier.lower(), findings, fixed)
    return stamp


def read_events(path):
    with open(path, errors="replace") as stream:
        for line in stream:
            try:
                yield json.loads(line)
            except ValueError:
                continue


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--reviewed":
        stamp = reviewed(sys.stdin.read(), int(sys.argv[2]))
        if stamp is None:
            sys.exit(1)
        print("\t".join(stamp))
        sys.exit(0)
    sys.exit(classify(read_events(sys.argv[1])))
