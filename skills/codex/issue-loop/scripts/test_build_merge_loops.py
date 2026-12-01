#!/usr/bin/env python3
"""Exercise build-loop.sh, review-loop.sh, merge-loop.sh and loop-report offline; never launch an agent.

Run: python3 test_build_merge_loops.py
Only the Python standard library, Bash, Git and flock are required. Every test gets its own
temporary directory: a bare "origin", two clones standing in for the build worktree (wt1)
and the merge worktree (wt3), a shared state dir, and fake gh / codex / claude / npm / sleep.
The review loop's wt4 is a `git worktree` of wt3, so the two share one git store as the
AgCore worktrees do: the merge loop sees the review loop's local commits without a push.

The Codex runners are the primary target. Every test class runs a second time against the
Claude twin with the same fake installed as `claude` on PATH.
"""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest


HERE = Path(__file__).resolve().parent
HOSTS = {"codex": HERE, "claude": HERE.parents[2] / "claude" / "issue-loop" / "scripts"}

MOCK = r'''#!/usr/bin/env python3
import json, os, pathlib, re, subprocess, sys, time
root = pathlib.Path(os.environ["LOOP_TEST_ROOT"])
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
state_path = root / "mock-state.json"
state = json.loads(state_path.read_text())
def save():
    state_path.write_text(json.dumps(state))
def record(**fields):
    with (root / "calls.jsonl").open("a") as stream:
        stream.write(json.dumps(dict(tool=name, args=args, cwd=os.getcwd(), **fields)) + "\n")
def git(*a):
    return subprocess.run(["git", *a], check=True, capture_output=True, text=True).stdout.strip()
FIELD = dict(number="number", headRefName="branch", baseRefName="base", headRefOid="headRefOid", state="state")
if (root / "waited").exists():
    # A PR "merges" on GitHub while the loop waits: this is how a blocker becomes startable.
    for p in state["prs"]:
        if p["number"] in state.get("merge_on_wait", []):
            p["state"] = "MERGED"
if name == "npm":
    record()
    if args == ["run", "db:check"]:
        merged = any(p["state"] == "MERGED" for p in state["prs"])
        sys.exit(1 if state.get("db") == "destructive_after_merge" and merged else 0)
    if args == ["run", "db:status"]:
        print("Baseline launch-v1: ok")
        print("  pending  20260101_drop_things.sql")
        sys.exit(0)
    raise AssertionError("Unexpected npm call: " + repr(args))
if name == "gh":
    record()
    if args == ["auth", "status"]:
        sys.exit(0)
    fields = args[args.index("--json") + 1].split(",") if "--json" in args else []
    jq = args[args.index("--jq") + 1] if "--jq" in args else ""
    def row(p):
        return "\t".join(str(p.get(FIELD[f], "")) for f in fields)
    if args[:2] == ["label", "list"]:
        print("\n".join(state.setdefault("labels", [])))
        sys.exit(0)
    if args[:2] == ["label", "create"]:
        state.setdefault("labels", []).append(args[2])
        save()
        sys.exit(0)
    if args[:3] == ["api", "-X", "POST"] and args[3].endswith("/labels"):
        if state.get("label_fail", 0) > 0:      # GitHub does not answer this many label calls
            state["label_fail"] -= 1
            save()
            sys.exit(1)
        target = next(p for p in state["prs"] if p["number"] == int(args[3].split("/")[-2]))
        labels = target.setdefault("labels", [])
        label = args[args.index("-f") + 1].split("=", 1)[1]
        if label not in labels:
            labels.append(label)
        save()
        sys.exit(0)
    if args[:2] == ["pr", "ready"] and args[3:] == ["--undo"]:
        if state.get("ready_fail", 0) > 0:
            state["ready_fail"] -= 1
            save()
            sys.exit(1)
        next(p for p in state["prs"] if p["number"] == int(args[2]))["draft"] = True
        save()
        sys.exit(0)
    if args[:2] == ["pr", "edit"]:
        if state.get("label_fail", 0) > 0:      # GitHub does not answer this many label calls
            state["label_fail"] -= 1
            save()
            sys.exit(1)
        target = next(p for p in state["prs"] if p["number"] == int(args[2]))
        labels = target.setdefault("labels", [])
        if "--add-label" in args and args[args.index("--add-label") + 1] not in labels:
            labels.append(args[args.index("--add-label") + 1])
        if "--remove-label" in args:
            labels.remove(args[args.index("--remove-label") + 1])
        save()
        sys.exit(0)
    if args[:2] == ["pr", "list"]:
        if state.get("gh_down"):
            sys.exit(1)
        prs = [p for p in state["prs"] if p["state"] == "OPEN"]
        if "--app" in args:
            prs = [p for p in prs if p.get("app") == args[args.index("--app") + 1]]
            print("\n".join("%s\t%s" % (p["number"], str(p.get("draft", False)).lower()) for p in prs))
            sys.exit(0)
        if "--label" in args:
            prs = [p for p in prs if args[args.index("--label") + 1] in p.get("labels", [])]
        if "--head" in args:
            prs = [p for p in prs if p["branch"] == args[args.index("--head") + 1]]
        if "select(.headRefOid" in jq:
            wanted = jq.split('"')[1]
            print("\n".join(p["branch"] for p in prs if p.get("headRefOid") == wanted))
        elif jq.startswith(".[0]"):
            if prs:
                print(row(prs[0]))
        else:
            print("\n".join(row(p) for p in prs))
        sys.exit(0)
    if args[:2] == ["pr", "view"]:
        match = [p for p in state["prs"] if p["number"] == int(args[2])]
        if not match:
            print("no pull requests found", file=sys.stderr)
            sys.exit(1)
        print(row(match[0]))
        sys.exit(0)
    raise AssertionError("Unexpected gh call: " + repr(args))
if name not in ("codex", "claude"):
    raise AssertionError("Unexpected tool: " + name)
if name == "codex" and args == ["login", "status"]:
    record()
    sys.exit(0)
if name == "codex":
    assert args[0] == "exec" and "--json" in args and "--output-last-message" in args, args
    prompt = args[-1]
else:
    assert "--print" in args and "stream-json" in args, args
    prompt = args[args.index("--print") + 1]
phase = ("review" if re.match(r"[/$]do-pr review ", prompt) else "merge" if "do-pr" in prompt[:8]
         else "build" if "do-issue" in prompt[:10] else "triage" if "triage" in prompt[:8] else "unknown")
branch_now = subprocess.run(["git", "symbolic-ref", "--short", "-q", "HEAD"], capture_output=True, text=True).stdout.strip()
record(prompt=prompt, phase=phase, branch=branch_now,
       compact_window=os.environ.get("CLAUDE_CODE_AUTO_COMPACT_WINDOW"))
assert phase != "unknown", prompt
if state.get("hold_once"):
    (root / "agent-started").touch()
    while not (root / "release").exists():
        time.sleep(0.05)
    state = json.loads(state_path.read_text())
    state["hold_once"] = False
final, rc, limit = "Work complete.", 0, False
def blockers(text):
    line = next((l for l in text.splitlines() if l.startswith("**Blocked by:**")), "")
    return re.findall(r"[0-9]+-[A-Za-z0-9._-]+\.md", line)
if phase == "build":
    mode = state.get("build", "normal")
    issues = pathlib.Path(os.getcwd()) / "tracker" / "issues"
    if mode == "usage_limit":
        limit = True
    elif mode == "fail":
        rc = 17
    else:
        hit = re.search(r"Treat these tickets as NOT done, their PR has not merged: (.*)\.$", prompt)
        not_done = set(hit.group(1).split(", ")) if hit else set()
        def done(n):
            f = issues / n
            return (not f.exists()) or ("**Triage:** done" in f.read_text() and n not in not_done)
        pick = None
        for t in sorted(issues.glob("*.md")):
            text = t.read_text()
            if "**Triage:** ready-for-agent" in text and all(done(b) for b in blockers(text)):
                pick = t
                break
        if pick is None:
            final = "<<<NO_OPEN_ISSUES>>>"
        else:
            pick.write_text(pick.read_text().replace("**Triage:** ready-for-agent",
                                                     "**Triage:** " + state.get("build_role", "done")))
            branch = "feature/" + pick.stem
            git("switch", "-C", branch)
            pathlib.Path(pick.stem + ".txt").write_text(pick.stem + "\n")
            git("add", pick.stem + ".txt")
            git("commit", "-q", "-m", "Build " + pick.stem)
            git("push", "-q", "-f", "origin", branch)
            state["prs"].append(dict(number=state["next_pr"], branch=branch, base="main",
                                     state="OPEN", headRefOid=git("rev-parse", "HEAD"), ticket=str(pick)))
            state["next_pr"] += 1
elif phase == "triage":
    for t in (pathlib.Path(os.getcwd()) / "tracker" / "issues").glob("*.md"):
        t.write_text(t.read_text().replace("**Triage:** needs-triage", "**Triage:** ready-for-agent"))
elif phase == "review":
    pr = int(re.search(r"#([0-9]+)", prompt).group(1))
    calls = state.setdefault("review_calls", {})
    calls[str(pr)] = calls.get(str(pr), 0) + 1
    plan = state.get("review", {}).get(str(pr), ["reviewed"])
    outcome = plan[min(calls[str(pr)], len(plan)) - 1]
    target = next(p for p in state["prs"] if p["number"] == pr)
    stamp = "<<<REVIEWED #%d sha=%s tier=medium findings=2 fixed=%d>>>"
    if outcome == "fix":                 # a review fix, committed locally and never pushed
        pathlib.Path("review-fix-%d.txt" % pr).write_text("fixed\n")
        git("add", "review-fix-%d.txt" % pr)
        git("commit", "-q", "-m", "Review fix for #%d" % pr)
        final = "Review done.\n" + stamp % (pr, git("rev-parse", "HEAD"), 1)
    elif outcome == "reviewed":
        final = "Review done.\n" + stamp % (pr, git("rev-parse", "--short", "HEAD"), 0)
    elif outcome == "bad_sha":
        final = stamp % (pr, "deadbeef" * 5, 0)
    elif outcome == "blocked":
        final = "<<<MERGE_BLOCKED #%d needs the owner>>>" % pr
    elif outcome == "inconclusive":
        final = "Review incomplete."
    elif outcome == "merged":
        target["state"] = "MERGED"
    elif outcome == "usage_limit":
        limit = True
elif phase == "merge":
    pr = int(re.search(r"#([0-9]+)", prompt).group(1))
    calls = state.setdefault("merge_calls", {})
    calls[str(pr)] = calls.get(str(pr), 0) + 1
    plan = state.get("merge", {}).get(str(pr), ["merge"])
    outcome = plan[min(calls[str(pr)], len(plan)) - 1]
    target = next(p for p in state["prs"] if p["number"] == pr)
    if outcome == "merge":
        target["state"] = "MERGED"
        final = "Finished."              # GitHub state must win even without a sentinel
        if target.get("ticket"):         # do-pr: the merging agent sets the ticket done
            t = pathlib.Path(target["ticket"])
            t.write_text(t.read_text().replace("**Triage:** in-review", "**Triage:** done"))
    elif outcome == "close":
        target["state"] = "CLOSED"
    elif outcome == "blocked":
        final = "<<<MERGE_BLOCKED #%d approval needed>>>" % pr
    elif outcome == "inconclusive":
        final = "Review incomplete; checks still running."
    elif outcome == "usage_limit":
        limit = True
save()
if name == "codex":
    if limit:
        print(json.dumps(dict(type="turn.failed", error=dict(message="You've hit your usage limit. Try again later."))))
        sys.exit(0)
    pathlib.Path(args[args.index("--output-last-message") + 1]).write_text(final + "\n")
    print(json.dumps(dict(type="turn.completed", usage={})))
else:
    if limit:
        print(json.dumps(dict(type="result", subtype="success", is_error=True,
                              result="You've hit your session limit · resets 5pm")))
        sys.exit(0)
    print(json.dumps(dict(type="result", subtype="success", is_error=False, result=final)))
sys.exit(rc)
'''

NO_LABEL_LINE = ("This loop merges its own PR: do not add the merge-queue label "
                 "(it would hand the PR to the review and merge loops as well).")

# sleep is called once per countdown second, so it is a shell script, not Python.
SLEEP = r'''#!/bin/sh
printf '{"tool":"sleep","args":["%s"]}\n' "$1" >> "$LOOP_TEST_ROOT/calls.jsonl"
touch "$LOOP_TEST_ROOT/waited"
if [ -n "${STOP_AFTER_SLEEPS:-}" ]; then
  n=$(grep -c '"tool":"sleep"' "$LOOP_TEST_ROOT/calls.jsonl")
  [ "$n" -ge "$STOP_AFTER_SLEEPS" ] && touch "$STOP_TARGET"
fi
exit 0
'''


def label_call(pr):
    return ["api", "-X", "POST", f"repos/{{owner}}/{{repo}}/issues/{pr}/labels", "-f", "labels[]=merge-queue"]


class LoopHarness:
    HOST = "codex"
    LABELS = ()        # labels self.pr() gives a PR by default (the review/merge tests: merge-queue)

    def setUp(self):
        self.scripts = HOSTS[self.HOST]
        if not (self.scripts / "build-loop.sh").exists():
            self.skipTest("no %s twin at %s" % (self.HOST, self.scripts))
        self.sigil = "$" if self.HOST == "codex" else "/"
        self.tmp = tempfile.TemporaryDirectory(prefix="build-merge-loop-test-")
        self.addCleanup(self.tmp.cleanup)
        self.top = Path(self.tmp.name)
        self.bin = self.top / "bin"
        self.bin.mkdir()
        for tool in ("codex", "claude", "gh", "npm"):
            (self.bin / tool).write_text(MOCK)
            (self.bin / tool).chmod(0o755)
        (self.bin / "sleep").write_text(SLEEP)
        (self.bin / "sleep").chmod(0o755)
        self.state_dir = self.top / "state"
        (self.top / "home").mkdir()
        self.env = os.environ.copy()
        for key in ("MAIN_MODEL", "PR_MODEL", "MAIN_EFFORT", "PR_EFFORT", "BASE_BRANCH", "MAIN_BRANCH",
                    "BUILD_WAIT_MINUTES", "MAX_PIPELINE", "REVIEW_POLL_MINUTES",
                    "MAIN_CONFIG_DIR", "PR_CONFIG_DIR", "STOP_AFTER_SLEEPS", "ISSUE_LOOP_ARGV0",
                    "AGENT_COMPACT_WINDOW", "CLAUDE_CODE_AUTO_COMPACT_WINDOW"):
            self.env.pop(key, None)
        self.env.update(PATH=f"{self.bin}:{os.environ['PATH']}", LOOP_TEST_ROOT=str(self.top),
                        HOME=str(self.top / "home"), LOOP_STATE_DIR=str(self.state_dir),
                        XDG_CACHE_HOME=str(self.top / "cache"),
                        CYCLE_MINUTES="1", MERGE_POLL_MINUTES="1", REVIEW_POLL_MINUTES="1", MAX_FAILS="2", PRETTY_OUTPUT="0",
                        GH_RETRIES="2", GH_RETRY_BASE="0", AUTO_MIGRATE="1", DEPENDABOT_POLL_MINUTES="0",
                        LOG_DIR="./issue-loop-logs", STOP_FILE=".issue-loop-stop",
                        GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                        GIT_AUTHOR_NAME="Loop fixture", GIT_AUTHOR_EMAIL="fixture@example.invalid",
                        GIT_COMMITTER_NAME="Loop fixture", GIT_COMMITTER_EMAIL="fixture@example.invalid")
        self.origin = self.top / "origin.git"
        self.git(self.top, "init", "-q", "--bare", "--initial-branch=main", str(self.origin))
        self.seed = self.top / "seed"
        self.git(self.top, "clone", "-q", str(self.origin), str(self.seed))
        self.git(self.seed, "switch", "-q", "-c", "main")
        (self.seed / ".gitignore").write_text("tracker/\nissue-loop-logs/\n.issue-loop-stop\ndb/\n")
        self.git(self.seed, "add", ".gitignore")
        self.git(self.seed, "commit", "-q", "-m", "Fixture")
        self.git(self.seed, "push", "-q", "-u", "origin", "main")
        self.wt1 = self.clone("wt1")
        self.wt3 = self.clone("wt3")
        (self.wt1 / "tracker" / "issues").mkdir(parents=True)
        self.state = dict(prs=[dict(number=99, branch="documentation/unrelated", base="main", state="OPEN")],
                          next_pr=10)

    # ---- fixture helpers ----------------------------------------------------
    def git(self, cwd, *args):
        return subprocess.run(["git", *args], cwd=cwd, env=self.env, text=True,
                              capture_output=True, check=True).stdout.strip()

    def clone(self, name):
        path = self.top / name
        self.git(self.top, "clone", "-q", str(self.origin), str(path))
        self.git(path, "switch", "-q", "-c", f"chore/{name}-base")
        return path

    def ticket(self, name, role, blocked_by=(), wt=None):
        lines = [f"# {name}", "", f"**Triage:** {role}"]
        if blocked_by:
            lines.append("**Blocked by:** " + ", ".join(blocked_by))
        ((wt or self.wt1) / "tracker" / "issues" / name).write_text("\n".join(lines) + "\n")

    def role(self, name, wt=None):
        text = ((wt or self.wt1) / "tracker" / "issues" / name).read_text()
        return next(l for l in text.splitlines() if l.startswith("**Triage:**")).split()[-1]

    def pr(self, number, branch, state="OPEN", base="main", push=True, labels=None):
        if push:
            self.git(self.seed, "switch", "-q", "-c", branch, "origin/main")
            (self.seed / (branch.replace("/", "_") + ".txt")).write_text(branch + "\n")
            self.git(self.seed, "add", ".")
            self.git(self.seed, "commit", "-q", "-m", branch)
            self.git(self.seed, "push", "-q", "origin", branch)
            self.git(self.seed, "switch", "-q", "main")
        self.state["prs"].append(dict(number=number, branch=branch, base=base, state=state,
                                      labels=list(self.LABELS if labels is None else labels)))

    def queue(self, *rows):
        """rows: (queued_at, pr, branch, tracker, ticket, worktree)"""
        self.state_dir.mkdir(exist_ok=True)
        with (self.state_dir / "pr-queue.tsv").open("a") as stream:
            for row in rows:
                stream.write("\t".join(str(cell) for cell in row) + "\n")

    def rows(self, name):
        path = self.state_dir / name
        if not path.exists():
            return []
        return [line.split("\t") for line in path.read_text().splitlines() if line.strip()]

    def write_state(self):
        (self.top / "mock-state.json").write_text(json.dumps(self.state))

    def mock_state(self):
        return json.loads((self.top / "mock-state.json").read_text())

    def command(self, runner, wt, args):
        return ["bash", str(self.scripts / runner), *args]

    def run_loop(self, runner, wt, *args, stop_after=None, **env):
        if not (self.top / "mock-state.json").exists():
            self.write_state()
        extra = dict(env, STOP_TARGET=str(wt / ".issue-loop-stop"))
        if stop_after is not None:
            extra["STOP_AFTER_SLEEPS"] = str(stop_after)
        result = subprocess.run(self.command(runner, wt, args), cwd=wt, env=dict(self.env, **extra),
                                text=True, capture_output=True, timeout=120)
        self.output = result.stdout + result.stderr
        self.load_calls()
        self.assertFalse((wt / "issue-loop-logs" / "loop.lock").exists(), self.output)
        self.assertFalse(list((self.top / "cache").rglob("*.lock")), self.output)
        return result.returncode

    def load_calls(self):
        calls = self.top / "calls.jsonl"
        self.calls = [json.loads(l) for l in calls.read_text().splitlines()] if calls.exists() else []
        self.agents = [c for c in self.calls if c["tool"] in ("codex", "claude") and c.get("phase")]
        self.gh = [c["args"] for c in self.calls if c["tool"] == "gh"]

    def sleeps_before(self, index):
        """sleep calls between the start of the run and agent call number <index>."""
        n = 0
        seen = 0
        for call in self.calls:
            if call["tool"] in ("codex", "claude") and call.get("phase"):
                if seen == index:
                    return n
                seen += 1
            elif call["tool"] == "sleep":
                n += 1
        raise AssertionError("fewer than %d agent calls" % (index + 1))

    def metrics(self):
        return self.rows("loop-metrics.tsv")

    def start_holding(self, runner, wt, *args, **env):
        self.state["hold_once"] = True
        self.write_state()
        extra = dict(env, STOP_TARGET=str(wt / ".issue-loop-stop"), STOP_AFTER_SLEEPS="1")
        proc = subprocess.Popen(self.command(runner, wt, args), cwd=wt, env=dict(self.env, **extra),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        deadline = time.time() + 30
        while not (self.top / "agent-started").exists():
            if proc.poll() is not None or time.time() > deadline:
                proc.kill()
                self.fail("holder never reached its agent: " + (proc.stdout.read() or ""))
            time.sleep(0.05)
        return proc

    def release(self, proc):
        (self.top / "release").touch()
        out, _ = proc.communicate(timeout=120)
        return proc.returncode, out


# ---------------------------------------------------------------------------
class BuildLoopTests(LoopHarness, unittest.TestCase):
    def test_build_queues_its_pr_and_next_cycle_builds_without_waiting_by_default(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.ticket("02-beta.md", "ready-for-agent")
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1)   # BUILD_WAIT_MINUTES unset
        self.assertEqual(rc, 0, self.output)
        self.assertEqual([c["phase"] for c in self.agents], ["build", "build"], self.output)
        self.assertEqual(self.sleeps_before(1), 0, "second build waited")
        self.assertIn("wait after a build=0m", self.output)
        # the label is the entry signal: the runner adds it before it appends the row
        self.assertEqual([p.get("labels") for p in self.mock_state()["prs"] if p["number"] in (10, 11)],
                         [["merge-queue"], ["merge-queue"]])
        self.assertIn(label_call(10), self.gh)
        self.assertEqual(self.mock_state()["labels"], ["merge-queue"])   # created once at the start
        self.assertEqual(self.git(self.wt1, "branch", "--show-current"), "chore/wt1-base", self.output)
        queue = self.rows("pr-queue.tsv")
        self.assertEqual([(r[1], r[2], r[3], r[4], r[5]) for r in queue],
                         [("10", "feature/01-alpha", "tracker", "01-alpha.md", str(self.wt1)),
                          ("11", "feature/02-beta", "tracker", "02-beta.md", str(self.wt1))])
        self.assertRegex(queue[0][0], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        self.assertIn("no merge wait", self.output)
        self.assertIn("waiting for 2 queued PR(s) of this tracker to merge", self.output)
        self.assertIn("STOP REQUESTED", self.output)
        self.assertNotIn("ALL ISSUES DONE", self.output)
        self.assertFalse(any("do-pr" in c["prompt"] for c in self.agents))
        self.assertFalse(any(a[:2] == ["pr", "merge"] for a in self.gh))

    def test_build_waits_build_wait_minutes_after_a_build_when_set(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.ticket("02-beta.md", "ready-for-agent")
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1, BUILD_WAIT_MINUTES="1")
        self.assertEqual(rc, 0, self.output)
        # The stop file lands during the post-build wait, so the second ticket is not built.
        self.assertEqual([c["phase"] for c in self.agents], ["build"], self.output)
        self.assertEqual([r[1] for r in self.rows("pr-queue.tsv")], ["10"])
        self.assertIn("waiting 1m so the merge loop keeps up", self.output)
        self.assertIn("STOP REQUESTED", self.output)
        # The wait must not hold the PR branch: the merge loop checks it out in another worktree.
        self.assertEqual(self.git(self.wt1, "branch", "--show-current"), "chore/wt1-base", self.output)

    def test_build_wait_minutes_rejects_a_non_number(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", BUILD_WAIT_MINUTES="soon")
        self.assertEqual(rc, 1, self.output)
        self.assertIn("BUILD_WAIT_MINUTES must be a whole number", self.output)
        self.assertEqual(self.agents, [], self.output)

    def test_build_prompt_is_issue_loop_prompt_plus_one_not_done_line(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.assertEqual(self.run_loop("issue-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        issue_prompt = next(c["prompt"] for c in self.agents if c["phase"] == "build")
        (self.top / "calls.jsonl").unlink()
        self.ticket("01-alpha.md", "ready-for-agent")
        self.git(self.wt1, "switch", "-q", "chore/wt1-base")
        self.state["next_pr"] = 20
        self.write_state()
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        # issue-loop.sh merges its own PR, so it alone tells do-issue to leave the label off.
        self.assertEqual(self.agents[0]["prompt"] + " " + NO_LABEL_LINE, issue_prompt)
        self.assertTrue(issue_prompt.startswith(self.sigil + "do-issue Work tracker"))

    def test_ticket_blocked_by_open_pr_is_skipped_and_named_in_prompt(self):
        self.ticket("01-alpha.md", "done")
        self.ticket("02-beta.md", "ready-for-agent", ["01-alpha.md"])
        self.ticket("03-gamma.md", "ready-for-agent")
        self.pr(5, "feature/01-alpha")
        self.queue(("2026-11-27T09:00:00Z", 5, "feature/01-alpha", "tracker", "01-alpha.md", self.wt1))
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1, BUILD_WAIT_MINUTES="0")
        self.assertEqual(rc, 0, self.output)
        first = self.agents[0]["prompt"]
        self.assertTrue(first.endswith(" Treat these tickets as NOT done, their PR has not merged: 01-alpha.md."), first)
        self.assertEqual(self.role("02-beta.md"), "ready-for-agent")
        self.assertEqual(self.role("03-gamma.md"), "done")
        self.assertEqual([r[1] for r in self.rows("pr-queue.tsv")], ["5", "10"])
        self.assertIn("waiting for 2 queued PR(s)", self.output)
        self.assertIn(["pr", "view", "5", "--json", "state", "--jq", ".state"], self.gh)

    def test_blocked_ticket_becomes_startable_once_its_pr_merged(self):
        self.ticket("01-alpha.md", "done")
        self.ticket("02-beta.md", "ready-for-agent", ["01-alpha.md"])
        self.pr(5, "feature/01-alpha")
        self.queue(("2026-11-27T09:00:00Z", 5, "feature/01-alpha", "tracker", "01-alpha.md", self.wt1))
        self.state["merge_on_wait"] = [5]       # merges on GitHub while the loop waits
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=61)
        self.assertEqual(rc, 0, self.output)
        builds = [c for c in self.agents if c["phase"] == "build"]
        self.assertEqual(len(builds), 1, self.output)
        self.assertNotIn("NOT done", builds[0]["prompt"])
        self.assertEqual(self.sleeps_before(0), 60, "it should wait one full cycle, then build")
        self.assertEqual(self.role("02-beta.md"), "done")
        self.assertIn("nothing startable — waiting for 1 queued PR(s)", self.output)

    def test_in_review_blocker_keeps_its_dependent_unstartable_until_done(self):
        self.ticket("01-alpha.md", "in-review")
        self.ticket("02-beta.md", "ready-for-agent", ["01-alpha.md"])
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 2, self.output)
        self.assertEqual(self.agents, [], "built behind an in-review blocker\n" + self.output)
        self.assertIn("1 ready ticket(s) still blocked", self.output)
        (self.top / "calls.jsonl").unlink()
        self.ticket("01-alpha.md", "done")
        self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1, BUILD_WAIT_MINUTES="0")
        self.assertEqual([c["phase"] for c in self.agents][:1], ["build"], self.output)
        self.assertEqual(self.role("02-beta.md"), "done")

    def test_issue_loop_counts_an_in_review_blocker_as_not_done(self):
        # issue-loop.sh triages first only when nothing is startable: an in-review blocker
        # leaves nothing startable, a done one makes the dependent startable at once.
        for blocker, first in (("in-review", "triage"), ("done", "build")):
            (self.top / "calls.jsonl").unlink(missing_ok=True)
            self.ticket("01-alpha.md", blocker)
            self.ticket("02-beta.md", "ready-for-agent", ["01-alpha.md"])
            self.ticket("03-gamma.md", "needs-triage")
            self.write_state()
            self.git(self.wt1, "switch", "-q", "chore/wt1-base")
            self.run_loop("issue-loop.sh", self.wt1, "tracker", stop_after=1)
            self.assertEqual(self.agents[0]["phase"], first, blocker + "\n" + self.output)

    def test_ticket_the_build_set_in_review_is_the_one_queued(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.state["build_role"] = "in-review"
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        self.assertEqual(self.role("01-alpha.md"), "in-review")
        self.assertEqual([(r[1], r[4]) for r in self.rows("pr-queue.tsv")], [("10", "01-alpha.md")])

    def test_parked_blocker_pr_also_holds_the_ticket_back(self):
        self.ticket("01-alpha.md", "done")
        self.ticket("02-beta.md", "ready-for-agent", ["01-alpha.md"])
        self.pr(5, "feature/01-alpha")
        self.state_dir.mkdir()
        (self.state_dir / "pr-parked.tsv").write_text(
            "\t".join(["2026-11-27T09:00:00Z", "5", "feature/01-alpha", "tracker", "01-alpha.md",
                       str(self.wt1), "2026-11-27T09:30:00Z", "blocked: approval needed"]) + "\n")
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker")
        self.assertEqual(rc, 2, self.output)
        self.assertEqual(self.agents, [], self.output)
        self.assertIn("FOLDER FINISHED FOR AGENTS — 0 ticket(s) need a human, 1 PR(s) parked", self.output)
        needs = (self.wt1 / "tracker" / "NEEDS-HUMAN.md").read_text()
        self.assertIn("#5 `feature/01-alpha` — blocked: approval needed", needs)

    def test_nothing_startable_keeps_waiting_while_tracker_prs_are_queued(self):
        self.ticket("01-alpha.md", "done")
        self.pr(5, "feature/01-alpha")
        self.queue(("2026-11-27T09:00:00Z", 5, "feature/01-alpha", "tracker", "01-alpha.md", self.wt1))
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=150)
        self.assertEqual(rc, 0, self.output)
        self.assertEqual(self.agents, [], self.output)
        self.assertGreaterEqual(self.output.count("waiting for 1 queued PR(s)"), 3, self.output)
        self.assertIn("STOP REQUESTED", self.output)
        self.assertNotIn("TOO MANY CONSECUTIVE FAILURES", self.output)

    def test_folder_finishes_when_only_other_trackers_prs_are_queued(self):
        self.ticket("01-alpha.md", "done")
        self.pr(5, "feature/elsewhere")
        self.queue(("2026-11-27T09:00:00Z", 5, "feature/elsewhere", "other/tracker", "01-alpha.md", self.wt3))
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker")
        self.assertEqual(rc, 0, self.output)
        self.assertIn("ALL ISSUES DONE", self.output)
        self.assertEqual([r[1] for r in self.rows("pr-queue.tsv")], ["5"])

    def test_triage_runs_only_when_nothing_is_startable(self):
        self.ticket("01-alpha.md", "needs-triage")
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1)
        self.assertEqual(rc, 0, self.output)
        self.assertEqual([c["phase"] for c in self.agents], ["triage", "build"], self.output)
        self.assertTrue(self.agents[0]["prompt"].startswith(self.sigil + "triage "))

    def test_usage_limit_stops(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.state["build"] = "usage_limit"
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker"), 75, self.output)
        self.assertEqual(len(self.agents), 1)
        self.assertIn("USAGE LIMIT", self.output)

    def test_dirty_tree_stops_before_any_agent(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        (self.wt1 / ".gitignore").write_text("changed\n")
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker"), 1, self.output)
        self.assertEqual(self.agents, [])
        self.assertIn("GIT STATE NEEDS A HUMAN", self.output)

    def test_unreachable_github_skips_cycles_then_stops(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.git(self.wt1, "remote", "set-url", "origin", str(self.top / "missing.git"))
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", NET_MAX_CYCLES="2"), 1, self.output)
        self.assertEqual(self.agents, [])
        self.assertIn("git fetch failed, attempt 1/2", self.output)
        self.assertIn("skipping this cycle (1/2 in a row)", self.output)
        self.assertIn("GITHUB UNREACHABLE for 2 cycles in a row", self.output)
        self.assertNotIn("GIT STATE NEEDS A HUMAN", self.output)

    def test_build_failure_stops_at_failure_limit(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.state["build"] = "fail"
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker"), 1, self.output)
        self.assertEqual(len(self.agents), 2, self.output)
        self.assertIn("build agent exited rc=17", self.output)
        self.assertIn("TOO MANY CONSECUTIVE FAILURES", self.output)

    def test_issue_loop_and_build_loop_refuse_each_other_on_one_tracker(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        wt2 = self.clone("wt2")
        (wt2 / "tracker" / "issues").mkdir(parents=True)
        self.ticket("01-alpha.md", "ready-for-agent", wt=wt2)
        for holder, refused in (("build-loop.sh", "issue-loop.sh"), ("issue-loop.sh", "build-loop.sh")):
            for leftover in ("agent-started", "release", "calls.jsonl"):
                (self.top / leftover).unlink(missing_ok=True)
            self.ticket("01-alpha.md", "ready-for-agent")
            self.git(self.wt1, "switch", "-q", "chore/wt1-base")
            proc = self.start_holding(holder, self.wt1, "tracker")
            try:
                result = subprocess.run(self.command(refused, wt2, ["tracker"]), cwd=wt2, env=self.env,
                                        text=True, capture_output=True, timeout=60)
                out = result.stdout + result.stderr
                self.assertEqual(result.returncode, 1, out)
                self.assertIn("is already running on this tracker", out)
                self.assertIn("PRE-FLIGHT FAILED", out)
                lock = list((self.top / "cache").rglob("tracker.lock"))
                self.assertEqual(len(lock), 1, "the refused start removed the owner's lock")
            finally:
                rc, out = self.release(proc)
            self.assertIn(rc, (0, 2), out)

    # ---- phase 2: the pipeline gate, no build wait, in-review blockers ----------------
    def pipeline(self, n, parked=0):
        """n rows of another tracker in every pipeline state, plus <parked> parked PRs."""
        live = os.getpid()
        states = [("queued", "-", "-"), ("reviewing", f"{live}@/wt4", "queued"), ("reviewed", "-", "-"),
                  ("merging", f"{live}@/wt3", "reviewed")]
        for i in range(n):
            st, by, frm = states[i % len(states)]
            self.queue((f"2026-11-29T01:0{i}:00Z", 60 + i, f"feature/other-{i}", "other/tracker", "-", "/wt9", st, by, frm, "0"))
        with (self.state_dir / "pr-parked.tsv").open("a") as stream:
            for i in range(parked):
                stream.write("\t".join(["2026-11-29T00:00:00Z", str(80 + i), f"feature/parked-{i}", "other/tracker",
                                        "-", "/wt9", "2026-11-29T00:30:00Z", "blocked: x"]) + "\n")

    def test_gate_skips_the_turn_above_max_pipeline(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.pipeline(5)
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1)
        self.assertEqual(rc, 0, self.output)
        self.assertEqual(self.agents, [], self.output)
        self.assertIn("skip: 5 PRs in the pipeline (more than 4) — no build this turn", self.output)
        self.assertEqual(self.role("01-alpha.md"), "ready-for-agent")
        self.assertFalse(any(c["tool"] == "npm" for c in self.calls), "a gated turn still synced")
        self.assertEqual([(r[3], r[4]) for r in self.metrics()], [("idle_start", "-"), ("idle_end", "-")])

    def test_gate_builds_at_four_and_leaves_parked_prs_out(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.ticket("02-beta.md", "ready-for-agent")
        self.pipeline(4, parked=3)
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1)
        self.assertEqual(rc, 0, self.output)
        # 4 in the pipeline → one build; its PR makes 5 → the next turn is skipped
        self.assertEqual([c["phase"] for c in self.agents], ["build"], self.output)
        self.assertIn("skip: 5 PRs in the pipeline", self.output)
        self.assertEqual(self.role("02-beta.md"), "ready-for-agent")

    def test_max_pipeline_can_be_chosen_and_must_be_a_number(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.pipeline(5)
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1, MAX_PIPELINE="5"), 0, self.output)
        self.assertEqual([c["phase"] for c in self.agents], ["build"], self.output)
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", MAX_PIPELINE="four"), 1, self.output)
        self.assertIn("MAX_PIPELINE must be a whole number", self.output)

    def test_ticket_behind_an_in_review_blocker_waits_and_another_one_builds(self):
        self.ticket("01-alpha.md", "in-review")
        self.ticket("02-beta.md", "ready-for-agent", ["01-alpha.md"])
        self.ticket("03-gamma.md", "ready-for-agent")
        self.state["build_role"] = "in-review"
        rc = self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1)
        self.assertEqual(rc, 0, self.output)
        self.assertEqual([c["phase"] for c in self.agents], ["build"], self.output)
        self.assertEqual(self.role("02-beta.md"), "ready-for-agent")
        self.assertEqual(self.role("03-gamma.md"), "in-review")
        self.assertEqual([(r[1], r[4]) for r in self.rows("pr-queue.tsv")], [("10", "03-gamma.md")])
        self.assertIn("waiting for 1 queued PR(s) of this tracker to merge", self.output)

    def test_a_label_that_could_not_be_added_is_added_next_cycle(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.state["label_fail"] = 2       # both gh attempts of the first label call fail
        # stop_after=2: gh_retry's pause between the two attempts is a sleep call too
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=2), 0, self.output)
        self.assertIn("could not add the merge-queue label to #10 — trying again every cycle", self.output)
        self.assertEqual(next(p for p in self.mock_state()["prs"] if p["number"] == 10).get("labels"), ["merge-queue"], self.output)
        self.assertEqual(self.gh.count(label_call(10)), 3, self.gh)
        self.assertEqual((self.wt1 / "issue-loop-logs" / "label-pending").read_text(), "")
        self.assertEqual([(r[1], r[3]) for r in self.rows("pr-queue.tsv")], [("10", "tracker")])
        self.assertEqual([r[3] for r in self.metrics()].count("queued"), 1)

    def test_a_pr_merged_before_its_label_retry_leaves_the_list(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.ticket("02-beta.md", "ready-for-agent", blocked_by=("01-alpha.md",))
        self.state["label_fail"] = 2         # both gh attempts of the build's label call fail
        self.state["merge_on_wait"] = [10]   # #10 merges on GitHub before the next cycle
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=2), 0, self.output)
        self.assertIn("#10 is MERGED — its label is no longer needed", self.output)
        self.assertEqual(self.gh.count(label_call(10)), 2, self.gh)
        self.assertEqual((self.wt1 / "issue-loop-logs" / "label-pending").read_text(), "")
        self.assertEqual([c["phase"] for c in self.agents], ["build", "build"], self.output)

    def test_a_pr_discovery_queued_first_gets_its_tracker_and_a_tracked_metric(self):
        # do-issue labels its PR before its run ends, so discovery may queue it first
        self.ticket("01-alpha.md", "ready-for-agent")
        self.queue(("2026-11-29T10:00:00Z", 10, "feature/01-alpha", "-", "-", "-", "queued", "-", "-", "0"))
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        self.assertIn("PR #10 was already queued by discovery — recorded its tracker", self.output)
        self.assertEqual(self.rows("pr-queue.tsv"),
                         [["2026-11-29T10:00:00Z", "10", "feature/01-alpha", "tracker", "01-alpha.md", str(self.wt1),
                           "queued", "-", "-", "0"]])
        events = [(r[1], r[3], r[4]) for r in self.metrics()]
        self.assertIn(("build:tracker", "tracked", "#10"), events)
        self.assertNotIn(("build:tracker", "queued", "#10"), events)   # the queue length counts it once
        self.assertIn("waiting for 1 queued PR(s) of this tracker to merge", self.output)

    def test_metrics_lines_for_build_queue_and_idle(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1, BUILD_WAIT_MINUTES="0"), 0, self.output)
        rows = self.metrics()
        self.assertTrue(all(len(r) == 6 for r in rows), rows)
        self.assertTrue(all(r[1] == "build:tracker" and r[2] == str(self.wt1) for r in rows), rows)
        events = [(r[3], r[4]) for r in rows]
        self.assertEqual(events[:3], [("build_start", "-"), ("queued", "#10"), ("build_end:ok", "01-alpha.md")])
        self.assertEqual([e for e, _ in events[-2:]], ["idle_start", "idle_end"])
        self.assertRegex(rows[-1][5], r"^\d+$")


# ---------------------------------------------------------------------------
class MergeLoopTests(LoopHarness, unittest.TestCase):
    LABELS = ("merge-queue",)    # discovery drops a queued row whose PR has no label

    def merges(self):
        return [int(c["prompt"].split("#")[1].split()[0]) for c in self.agents if c["phase"] == "merge"]

    def test_oldest_first_across_two_trackers_and_no_wait_between_merges(self):
        for number in (11, 12, 13):
            self.pr(number, f"feature/pr-{number}")
        self.queue(("2026-11-27T10:05:00Z", 12, "feature/pr-12", "trackers/b", "01-b.md", self.top / "wt2"),
                   ("2026-11-27T10:10:00Z", 13, "feature/pr-13", "trackers/a", "02-a.md", self.wt1),
                   ("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        rc = self.run_loop("merge-loop.sh", self.wt3, stop_after=1)
        self.assertEqual(rc, 0, self.output)
        self.assertEqual(self.merges(), [11, 12, 13], self.output)
        self.assertEqual([self.sleeps_before(i) for i in range(3)], [0, 0, 0])
        self.assertEqual(self.rows("pr-queue.tsv"), [])
        self.assertEqual(self.agents[0]["prompt"], self.sigil + "do-pr auto #11")
        self.assertIn("STOP REQUESTED", self.output)

    def test_runner_checks_out_a_branch_this_worktree_never_had(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.agents[0]["branch"], "feature/pr-11")
        self.assertEqual(self.git(self.wt3, "symbolic-ref", "--short", "HEAD"), "chore/wt3-base")

    def test_branch_checked_out_in_another_worktree_is_left_queued(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        shared = self.top / "wt3-shared"
        self.git(self.wt3, "fetch", "-q", "origin")
        self.git(self.wt3, "worktree", "add", "-q", str(shared), "-b", "feature/pr-11", "origin/feature/pr-11")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", shared),
                   ("2026-11-27T10:01:00Z", 12, "feature/pr-12", "trackers/a", "02-a.md", shared))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.merges(), [12], self.output)
        self.assertIn(f"feature/pr-11 is checked out in {shared}", self.output)
        self.assertEqual([r[1] for r in self.rows("pr-queue.tsv")], ["11"])

    def test_blocked_is_parked_with_reason_and_next_pr_runs(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1),
                   ("2026-11-27T10:05:00Z", 12, "feature/pr-12", "trackers/b", "01-b.md", self.wt1))
        self.state["merge"] = {"11": ["blocked"]}
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.merges(), [11, 12])
        parked = self.rows("pr-parked.tsv")
        self.assertEqual(len(parked), 1)
        self.assertEqual(parked[0][1:6], ["11", "feature/pr-11", "trackers/a", "01-a.md", str(self.wt1)])
        self.assertEqual(parked[0][7], "blocked: approval needed")
        self.assertEqual(self.rows("pr-queue.tsv"), [])
        self.assertEqual(self.mock_state()["prs"][1]["state"], "OPEN")   # parked, never closed

    def test_inconclusive_is_retried_after_the_others_then_parked(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1),
                   ("2026-11-27T10:05:00Z", 12, "feature/pr-12", "trackers/b", "01-b.md", self.wt1))
        self.state["merge"] = {"11": ["inconclusive"]}
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.merges(), [11, 12, 11], self.output)
        self.assertIn("RETRY (attempt 2)", self.agents[2]["prompt"])
        self.assertNotIn("RETRY", self.agents[0]["prompt"])
        parked = self.rows("pr-parked.tsv")
        self.assertEqual([(r[1], r[7]) for r in parked], [("11", "inconclusive after 2 attempts")])
        self.assertFalse((self.wt3 / "issue-loop-logs" / "merge-attempts-11").exists())
        self.assertNotIn("REPEATED INCONCLUSIVE", self.output)

    def test_inconclusive_runs_on_several_prs_stop_the_loop(self):
        for number in (11, 12, 13):
            self.pr(number, f"feature/pr-{number}")
            self.queue((f"2026-11-27T10:{number}:00Z", number, f"feature/pr-{number}", "trackers/a", "-", self.wt1))
        self.state["merge"] = {str(n): ["inconclusive"] for n in (11, 12, 13)}
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, MAX_FAILS="3"), 1, self.output)
        self.assertEqual(self.merges(), [11, 12, 13], self.output)
        self.assertIn("REPEATED INCONCLUSIVE MERGES", self.output)
        self.assertEqual(self.rows("pr-parked.tsv"), [])
        self.assertEqual(len(self.rows("pr-queue.tsv")), 3)

    def test_closed_pr_is_removed_without_an_agent(self):
        self.pr(11, "feature/pr-11", state="CLOSED")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1),
                   ("2026-11-27T10:05:00Z", 12, "feature/pr-12", "trackers/a", "02-a.md", self.wt1))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.merges(), [12])
        self.assertIn("#11 is no longer open with the merge-queue label (closed) — removed", self.output)
        self.assertEqual(self.rows("pr-queue.tsv"), [])
        self.assertEqual(self.rows("pr-parked.tsv"), [])

    def test_pr_merged_by_hand_is_removed_without_an_agent(self):
        # discovery cannot answer, so the queue file stays as it is and the claim check finds it
        self.pr(11, "feature/pr-11", state="MERGED")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        self.state["gh_down"] = True
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.agents, [])
        self.assertIn("discovery: could not list the merge-queue PRs", self.output)
        self.assertIn("#11 is already merged", self.output)
        self.assertIn("#11 was merged outside the loops — check that ticket(s) 01-a.md read **Triage:** done", self.output)
        self.assertEqual(self.rows("pr-queue.tsv"), [])

    def test_branch_mismatch_and_stacked_pr_are_never_run(self):
        self.pr(11, "feature/real-head")
        self.pr(12, "feature/pr-12", base="feature/parent")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/queued-name", "trackers/a", "01-a.md", self.wt1),
                   ("2026-11-27T10:05:00Z", 12, "feature/pr-12", "trackers/a", "02-a.md", self.wt1))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.agents, [])
        self.assertEqual([(r[1], r[7]) for r in self.rows("pr-parked.tsv")],
                         [("11", "branch mismatch: PR head is feature/real-head, queue says feature/queued-name")])
        self.assertEqual([r[1] for r in self.rows("pr-queue.tsv")], ["12"])
        self.assertIn("targets feature/parent", self.output)

    def test_empty_queue_polls_with_one_discovery_call_and_no_git(self):
        rc = self.run_loop("merge-loop.sh", self.wt3, stop_after=150)
        self.assertEqual(rc, 0, self.output)
        self.assertEqual([a[:2] for a in self.gh[:3]], [["auth", "status"], ["label", "list"], ["label", "create"]])
        self.assertEqual(len(self.gh), 3 + 3, self.gh)           # 150 s at a 1-minute poll: 3 looks
        self.assertTrue(all(a[:4] == ["pr", "list", "--label", "merge-queue"] for a in self.gh[3:]), self.gh)
        self.assertEqual(self.agents, [])
        self.assertGreaterEqual(self.output.count("nothing to merge — next look"), 1)
        self.assertNotIn("MERGE CYCLE", self.output)
        self.assertFalse(any(c["tool"] == "npm" for c in self.calls))

    def test_pr_not_in_the_queue_is_never_touched(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.merges(), [11])
        self.assertFalse(any("99" in a for a in self.gh), self.gh)
        self.assertFalse(any("#99" in c["prompt"] for c in self.agents))
        self.assertEqual(self.mock_state()["prs"][0]["state"], "OPEN")

    def test_usage_limit_stops_and_keeps_the_pr_queued(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        self.state["merge"] = {"11": ["usage_limit"]}
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3), 75, self.output)
        self.assertIn("USAGE LIMIT", self.output)
        self.assertEqual([r[1] for r in self.rows("pr-queue.tsv")], ["11"])
        self.assertEqual(self.rows("pr-queue.tsv")[0][6:], ["queued", "-", "-", "0"])   # the claim went back
        self.assertEqual(self.git(self.wt3, "branch", "--show-current"), "chore/wt3-base")
        self.assertEqual(self.rows("pr-parked.tsv"), [])

    def test_dirty_tree_stops_before_any_agent(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        (self.wt3 / ".gitignore").write_text("changed\n")
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3), 1, self.output)
        self.assertEqual(self.agents, [])
        self.assertIn("GIT STATE NEEDS A HUMAN", self.output)

    def test_unreachable_github_skips_cycles_then_stops(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        self.git(self.wt3, "remote", "set-url", "origin", str(self.top / "missing.git"))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, NET_MAX_CYCLES="2"), 1, self.output)
        self.assertEqual(self.agents, [])
        self.assertIn("skipping this cycle (1/2 in a row)", self.output)
        self.assertIn("GITHUB UNREACHABLE for 2 cycles in a row", self.output)
        self.assertEqual([r[1] for r in self.rows("pr-queue.tsv")], ["11"])

    def test_destructive_migration_after_a_merge_stops_for_a_human(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1),
                   ("2026-11-27T10:05:00Z", 12, "feature/pr-12", "trackers/a", "02-a.md", self.wt1))
        (self.wt3 / "db" / "migrations").mkdir(parents=True)
        (self.wt3 / "db" / "migrations" / "20260101_drop_things.sql").write_text("DROP TABLE things;\n")
        self.state["db"] = "destructive_after_merge"
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3), 0, self.output)
        self.assertEqual(self.merges(), [11])
        self.assertIn("MIGRATION MERGED", self.output)
        self.assertFalse(any(c["tool"] == "npm" and c["args"] == ["run", "db:migrate"] for c in self.calls))

    def test_one_merge_loop_per_machine_and_per_worktree(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-27T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        proc = self.start_holding("merge-loop.sh", self.wt3)
        try:
            other = subprocess.run(self.command("merge-loop.sh", self.wt1, []), cwd=self.wt1, env=self.env,
                                   text=True, capture_output=True, timeout=60)
            self.assertEqual(other.returncode, 1, other.stdout)
            self.assertIn("on this machine (one merge loop per machine)", other.stdout + other.stderr)
            (self.wt3 / "tracker" / "issues").mkdir(parents=True, exist_ok=True)
            self.ticket("01-alpha.md", "ready-for-agent", wt=self.wt3)
            same = subprocess.run(self.command("issue-loop.sh", self.wt3, ["tracker"]), cwd=self.wt3,
                                  env=self.env, text=True, capture_output=True, timeout=60)
            self.assertEqual(same.returncode, 1, same.stdout)
            self.assertIn("is already running in this worktree", same.stdout + same.stderr)
        finally:
            rc, out = self.release(proc)
        self.assertEqual(rc, 0, out)
        self.assertIn("Merged PR #11", out)

    # ---- phase 2: reviewed first, else the oldest queued in full -------------------------
    def tip(self, branch):
        return self.git(self.seed, "rev-parse", "origin/" + branch)

    def test_reviewed_pr_goes_before_an_older_queued_one_with_its_stamp(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-29T09:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1),
                   ("2026-11-29T10:00:00Z", 12, "feature/pr-12", "trackers/a", "02-a.md", self.wt1, "reviewed", "-", "-", "0"))
        sha = self.tip("feature/pr-12")
        (self.state_dir / "pr-stamps.tsv").write_text("\t".join(["12", sha, "medium", "2", "1", "2026-11-29T10:30:00Z"]) + "\n")
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.merges(), [12, 11], self.output)
        self.assertEqual(self.agents[0]["prompt"], self.sigil + "do-pr merge #12 sha=" + sha)
        self.assertEqual(self.agents[1]["prompt"], self.sigil + "do-pr auto #11")
        self.assertEqual([self.sleeps_before(i) for i in range(2)], [0, 0])
        self.assertEqual(self.rows("pr-queue.tsv"), [])
        self.assertEqual(self.rows("pr-stamps.tsv"), [])           # merged: row and stamp leave together
        starts = [(r[3], r[4]) for r in self.metrics() if r[3].startswith("merge_start")]
        self.assertEqual(starts, [("merge_start:merge", "#12"), ("merge_start:full", "#11")])
        self.assertEqual(self.git(self.wt3, "branch", "--show-current"), "chore/wt3-base")

    def test_stamp_that_is_not_in_the_branch_gets_the_full_flow(self):
        for n in (12, 13, 14):
            self.pr(n, f"feature/pr-{n}")
            self.queue((f"2026-11-29T10:{n}:00Z", n, f"feature/pr-{n}", "trackers/a", "-", self.wt1, "reviewed", "-", "-", "0"))
        main = self.git(self.seed, "rev-parse", "origin/main")
        (self.state_dir / "pr-stamps.tsv").write_text(
            "\t".join(["12", "deadbeef" * 5, "low", "0", "0", "2026-11-29T10:30:00Z"]) + "\n"
            + "\t".join(["13", main, "low", "0", "0", "2026-11-29T10:30:00Z"]) + "\n")   # 14 has none
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual([c["prompt"] for c in self.agents],
                         [self.sigil + "do-pr auto #12", self.sigil + "do-pr merge #13 sha=" + main,
                          self.sigil + "do-pr auto #14"])
        self.assertIn("the review stamp deadbee of #12 is not in the history of feature/pr-12", self.output)
        self.assertIn("#13 has 1 commit(s) after the review stamp", self.output)
        self.assertIn("#14 is reviewed but has no stamp", self.output)

    def test_inconclusive_merge_stage_goes_back_to_reviewed_with_its_stamp(self):
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-29T10:00:00Z", 12, "feature/pr-12", "trackers/a", "-", self.wt1, "reviewed", "-", "-", "0"))
        sha = self.tip("feature/pr-12")
        (self.state_dir / "pr-stamps.tsv").write_text("\t".join(["12", sha, "low", "0", "0", "2026-11-29T10:30:00Z"]) + "\n")
        self.state["merge"] = {"12": ["inconclusive", "merge"]}
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1, MAX_FAILS="3"), 0, self.output)
        prompts = [c["prompt"] for c in self.agents]
        self.assertEqual(len(prompts), 2, self.output)
        self.assertTrue(all(p.startswith(self.sigil + "do-pr merge #12 sha=" + sha) for p in prompts), prompts)
        self.assertIn("RETRY (attempt 2)", prompts[1])
        self.assertEqual(self.rows("pr-queue.tsv"), [])

    def test_a_pr_in_review_is_never_taken(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        held = ("2026-11-29T09:00:00Z", 11, "feature/pr-11", "trackers/a", "-", self.wt1, "reviewing", f"{os.getpid()}@/wt4", "queued", "0")
        self.queue(held, ("2026-11-29T10:00:00Z", 12, "feature/pr-12", "trackers/a", "-", self.wt1))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual(self.merges(), [12], self.output)
        self.assertEqual(self.rows("pr-queue.tsv"), [[str(c) for c in held]])
        self.assertFalse(any(a[:3] == ["pr", "view", "11"] for a in self.gh), self.gh)

    def test_a_dead_claim_is_released_and_the_pr_is_merged(self):
        dead = subprocess.Popen(["true"])
        dead.wait()
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T09:00:00Z", 11, "feature/pr-11", "trackers/a", "-", self.wt1, "merging", f"{dead.pid}@/wt3", "queued", "1"))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1, MAX_FAILS="3"), 0, self.output)
        self.assertEqual(self.merges(), [11], self.output)
        self.assertIn("RETRY (attempt 2)", self.agents[0]["prompt"])
        self.assertEqual(self.rows("pr-queue.tsv"), [])

    def test_with_no_review_loop_a_labelled_pr_is_discovered_and_merged_in_full(self):
        self.pr(21, "feature/interactive")                         # labelled by an interactive session
        self.pr(22, "feature/no-label", labels=())
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual([c["prompt"] for c in self.agents], [self.sigil + "do-pr auto #21"])
        self.assertIn("discovery: queued #21 (feature/interactive)", self.output)
        self.assertEqual(next(p for p in self.mock_state()["prs"] if p["number"] == 22)["state"], "OPEN")
        self.assertEqual([(r[3], r[4]) for r in self.metrics()][:3],
                         [("queued", "#21"), ("merge_start:full", "#21"), ("merge_end:merged", "#21")])

    def test_a_dependabot_pr_is_reviewed_by_the_review_loop_only(self):
        self.pr(11, "dependabot/npm/a")                            # never reviewed
        self.pr(12, "dependabot/npm/b")                            # covered by its stamp
        self.pr(13, "dependabot/npm/c")                            # one commit after the stamp
        self.pr(14, "dependabot/npm/d")                            # stamp not in the branch
        self.pr(15, "feature/pr-15")                               # not of this lane: full flow
        at = "2026-11-29T10:00:0%dZ"
        for n, branch in ((12, "b"), (13, "c"), (14, "d")):
            self.queue((at % (n - 10), n, "dependabot/npm/" + branch, "-", "-", "-", "reviewed", "-", "-", "0"))
        self.queue((at % 1, 11, "dependabot/npm/a", "-", "-", "-"), (at % 5, 15, "feature/pr-15", "-", "-", "-"))
        main = self.git(self.seed, "rev-parse", "origin/main")
        (self.state_dir / "pr-stamps.tsv").write_text("".join(
            "\t".join([n, sha, "low", "0", "0", "2026-11-29T10:30:00Z"]) + "\n"
            for n, sha in (("12", self.tip("dependabot/npm/b")), ("13", main), ("14", "deadbeef" * 5))))
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual([c["prompt"] for c in self.agents],
                         [self.sigil + "do-pr merge #12 sha=" + self.tip("dependabot/npm/b"), self.sigil + "do-pr auto #15"])
        self.assertEqual({r[1]: (r + ["queued"])[6] for r in self.rows("pr-queue.tsv")}, {"11": "queued", "13": "queued", "14": "queued"})
        self.assertEqual([r[9] for r in self.rows("pr-queue.tsv") if len(r) > 9 and r[1] in ("13", "14")], ["0", "0"])
        self.assertEqual(self.git(self.wt3, "branch", "--show-current"), "chore/wt3-base")

    def test_merge_poll_minutes_defaults_to_two(self):
        env = dict(self.env)
        env.pop("MERGE_POLL_MINUTES")
        self.env = env
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertIn("poll=2m (nothing to merge)", self.output)
        self.assertIn("nothing to merge — next look — 02:00 left", self.output)

    def test_metrics_lines_for_merges(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-01-01T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1),
                   ("2026-01-01T10:05:00Z", 12, "feature/pr-12", "trackers/a", "02-a.md", self.wt1))
        self.state["merge"] = {"12": ["blocked"]}
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        rows = self.metrics()
        self.assertTrue(all(len(r) == 6 and r[1] == "merge" and r[2] == str(self.wt3) for r in rows), rows)
        self.assertEqual([(r[3], r[4]) for r in rows],
                         [("merge_start:full", "#11"), ("merge_end:merged", "#11"), ("dequeued:merged", "#11"),
                          ("merge_start:full", "#12"), ("merge_end:blocked", "#12"), ("dequeued:parked", "#12"),
                          ("idle_start", "-"), ("idle_end", "-")])
        # queued long ago: the wait from queued_at to the merge is in the dequeued line
        self.assertGreater(int(rows[2][5]), 3600)


# ---------------------------------------------------------------------------
class ReviewLoopTests(LoopHarness, unittest.TestCase):
    LABELS = ("merge-queue",)

    def setUp(self):
        super().setUp()
        # wt4 shares wt3's git store, as every AgCore worktree shares AgCore/.git
        self.wt4 = self.top / "wt4"
        self.git(self.wt3, "worktree", "add", "-q", str(self.wt4), "-b", "chore/wt4-base")

    def reviews(self):
        return [int(c["prompt"].split("#")[1].split()[0]) for c in self.agents if c["phase"] == "review"]

    def states(self):
        """state, claimed_by, claimed_from, attempts per PR; a phase-1 row reads as queued."""
        return {int(r[1]): (r + ["queued", "-", "-", "0"][len(r) - 6:])[6:10] for r in self.rows("pr-queue.tsv")}

    def two_queued(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-29T10:05:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1),
                   ("2026-11-29T10:00:00Z", 12, "feature/pr-12", "trackers/a", "02-a.md", self.wt1))

    def test_claims_the_oldest_queued_pr_stamps_it_and_leaves_the_base_branch(self):
        self.two_queued()
        self.state["review"] = {"12": ["fix"]}
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        self.assertEqual(self.reviews(), [12, 11], self.output)
        self.assertEqual(self.agents[0]["prompt"], self.sigil + "do-pr review #12")
        self.assertEqual([c["branch"] for c in self.agents], ["feature/pr-12", "feature/pr-11"])
        self.assertEqual(self.sleeps_before(1), 0, "waited between two reviews")
        self.assertEqual(self.git(self.wt4, "branch", "--show-current"), "chore/wt4-base")
        self.assertEqual(self.states(), {11: ["reviewed", "-", "-", "0"], 12: ["reviewed", "-", "-", "0"]})
        stamps = {r[0]: r for r in self.rows("pr-stamps.tsv")}
        fix = self.git(self.wt4, "rev-parse", "feature/pr-12")
        self.assertEqual(stamps["12"][1:5], [fix, "medium", "2", "1"])
        # the agent stamped a short SHA; the stamp keeps the full one
        self.assertEqual(stamps["11"][1], self.git(self.wt4, "rev-parse", "feature/pr-11"))
        # never pushed, never ready, never merged: origin has only the builder's commit
        self.assertNotEqual(self.git(self.seed, "ls-remote", "origin", "refs/heads/feature/pr-12").split()[0], fix)
        self.assertFalse(any(a[:2] in (["pr", "merge"], ["pr", "ready"]) for a in self.gh), self.gh)
        rows = self.metrics()
        self.assertTrue(all(r[1] == "review" and r[2] == str(self.wt4) for r in rows), rows)
        self.assertEqual([(r[3], r[4]) for r in rows],
                         [("review_start", "#12"), ("review_end:reviewed", "#12"),
                          ("review_start", "#11"), ("review_end:reviewed", "#11"),
                          ("idle_start", "-"), ("idle_end", "-")])

    def test_a_pr_the_merge_loop_holds_is_never_taken(self):
        live = os.getpid()
        for n in (11, 12, 13):
            self.pr(n, f"feature/pr-{n}")
        self.queue(("2026-11-29T09:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1, "merging", f"{live}@/wt3", "reviewed", "0"),
                   ("2026-11-29T09:30:00Z", 12, "feature/pr-12", "t", "-", self.wt1, "reviewed", "-", "-", "0"),
                   ("2026-11-29T10:00:00Z", 13, "feature/pr-13", "t", "-", self.wt1))
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        self.assertEqual(self.reviews(), [13], self.output)
        self.assertEqual(self.states()[11], ["merging", f"{live}@/wt3", "reviewed", "0"])
        self.assertEqual(self.states()[12], ["reviewed", "-", "-", "0"])

    def test_blocked_is_parked_with_its_reason(self):
        self.two_queued()
        self.state["review"] = {"12": ["blocked"]}
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        self.assertEqual(self.reviews(), [12, 11], self.output)
        self.assertEqual([(r[1], r[7]) for r in self.rows("pr-parked.tsv")], [("12", "blocked: needs the owner")])
        self.assertEqual(self.states(), {11: ["reviewed", "-", "-", "0"]})
        self.assertIn(("review_end:blocked", "#12"), [(r[3], r[4]) for r in self.metrics()])
        self.assertIn(("dequeued:parked", "#12"), [(r[3], r[4]) for r in self.metrics()])

    def test_inconclusive_goes_back_to_queued_after_the_others_then_parked(self):
        self.pr(11, "feature/pr-11")
        self.pr(12, "feature/pr-12")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1),
                   ("2026-11-29T10:05:00Z", 12, "feature/pr-12", "t", "-", self.wt1))
        self.state["review"] = {"11": ["inconclusive"]}
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        self.assertEqual(self.reviews(), [11, 12, 11], self.output)
        self.assertIn("RETRY (attempt 2)", self.agents[2]["prompt"])
        self.assertEqual([(r[1], r[7]) for r in self.rows("pr-parked.tsv")], [("11", "inconclusive after 2 attempts")])
        self.assertNotIn("REPEATED INCONCLUSIVE", self.output)

    def test_a_stamp_that_is_not_on_the_branch_counts_as_inconclusive(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1))
        self.state["review"] = {"11": ["bad_sha", "reviewed"]}
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1, MAX_FAILS="3"), 0, self.output)
        self.assertEqual(self.reviews(), [11, 11], self.output)
        self.assertIn("which is not on feature/pr-11", self.output)
        self.assertEqual(self.states(), {11: ["reviewed", "-", "-", "1"]})
        self.assertEqual([r[0] for r in self.rows("pr-stamps.tsv")], ["11"])

    def test_a_dead_claim_is_released_and_the_pr_reviewed(self):
        dead = subprocess.Popen(["true"])
        dead.wait()
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1, "reviewing", f"{dead.pid}@/wt4", "queued", "0"))
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        self.assertEqual(self.reviews(), [11], self.output)
        self.assertEqual(self.states(), {11: ["reviewed", "-", "-", "0"]})

    def test_discovery_queues_a_labelled_pr_and_skips_the_docs_lane(self):
        self.pr(21, "feature/interactive")
        self.pr(22, "documentation/guide")
        self.pr(23, "feature/no-label", labels=())
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        self.assertEqual(self.reviews(), [21], self.output)
        self.assertIn("not queuing #22 (documentation/guide)", self.output)
        self.assertEqual(sorted(self.states()), [21])

    def test_usage_limit_stops_and_gives_the_pr_back(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1))
        self.state["review"] = {"11": ["usage_limit"]}
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4), 75, self.output)
        self.assertIn("USAGE LIMIT", self.output)
        self.assertEqual(self.states(), {11: ["queued", "-", "-", "0"]})
        self.assertEqual(self.git(self.wt4, "branch", "--show-current"), "chore/wt4-base")

    def test_dirty_tree_stops_before_any_agent(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1))
        (self.wt4 / ".gitignore").write_text("changed\n")
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4), 1, self.output)
        self.assertEqual(self.agents, [])
        self.assertIn("GIT STATE NEEDS A HUMAN", self.output)
        self.assertEqual(self.states(), {11: ["queued", "-", "-", "0"]})

    def test_unreachable_github_skips_cycles_then_stops(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1))
        self.git(self.wt4, "remote", "set-url", "origin", str(self.top / "missing.git"))
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, NET_MAX_CYCLES="2"), 1, self.output)
        self.assertEqual(self.agents, [])
        self.assertIn("skipping this cycle (1/2 in a row)", self.output)
        self.assertIn("GITHUB UNREACHABLE for 2 cycles in a row", self.output)
        self.assertEqual(self.states(), {11: ["queued", "-", "-", "0"]})

    def test_one_review_loop_per_machine_and_per_worktree(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "t", "-", self.wt1))
        proc = self.start_holding("review-loop.sh", self.wt4)
        try:
            other = subprocess.run(self.command("review-loop.sh", self.wt1, []), cwd=self.wt1, env=self.env,
                                   text=True, capture_output=True, timeout=60)
            self.assertEqual(other.returncode, 1, other.stdout)
            self.assertIn("on this machine (one review loop per machine)", other.stdout + other.stderr)
            same = subprocess.run(self.command("merge-loop.sh", self.wt4, []), cwd=self.wt4, env=self.env,
                                  text=True, capture_output=True, timeout=60)
            self.assertEqual(same.returncode, 1, same.stdout)
            self.assertIn("is already running in this worktree", same.stdout + same.stderr)
        finally:
            rc, out = self.release(proc)
        self.assertEqual(rc, 0, out)
        self.assertIn("Reviewed PR #11", out)

    def test_review_then_merge_uses_the_stamp_and_the_local_fix(self):
        self.pr(11, "feature/pr-11")
        self.queue(("2026-11-29T10:00:00Z", 11, "feature/pr-11", "trackers/a", "01-a.md", self.wt1))
        self.state["review"] = {"11": ["fix"]}
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        fix = self.git(self.wt4, "rev-parse", "feature/pr-11")
        (self.top / "calls.jsonl").unlink()
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        # merge mode means wt3 found the stamp in its branch: the unpushed review commit
        self.assertEqual([c["prompt"] for c in self.agents], [self.sigil + "do-pr merge #11 sha=" + fix])
        self.assertEqual(self.rows("pr-queue.tsv"), [])
        self.assertEqual(self.rows("pr-stamps.tsv"), [])
        report = subprocess.run(["python3", str(self.scripts / "loop-report"), "--since", "1d"],
                                env=self.env, text=True, capture_output=True, timeout=30).stdout
        self.assertIn("merges with a review stamp: 1 of 1 (100 %)", report)
        self.assertRegex(report, r"review time \(reviewed runs\)\s+1 ")


    def test_one_pr_end_to_end_build_review_merge(self):
        """build loop (wt1) → label + queue → review loop (wt4) → stamp → merge loop (wt3) → merged, ticket done."""
        self.ticket("01-a.md", "ready-for-agent")
        self.state["build_role"] = "in-review"        # do-issue sets in-review when it opens the PR
        self.state["review"] = {"10": ["fix"]}

        def events():
            return [(r[1], r[3], r[4]) for r in self.metrics() if not r[3].startswith("idle_")]

        # 1. build: a PR with the label, one queued row, the ticket in review, no stamp
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        self.assertEqual(next(p for p in self.mock_state()["prs"] if p["number"] == 10)["labels"], ["merge-queue"])
        self.assertEqual(self.role("01-a.md"), "in-review")
        self.assertEqual(self.states(), {10: ["queued", "-", "-", "0"]})
        self.assertEqual(self.rows("pr-queue.tsv")[0][2:6], ["feature/01-a", "tracker", "01-a.md", str(self.wt1)])
        self.assertEqual(self.rows("pr-stamps.tsv"), [])
        self.assertIn("waiting for 1 queued PR(s) of this tracker to merge", self.output)
        self.assertEqual(self.git(self.wt1, "branch", "--show-current"), "chore/wt1-base")
        self.assertEqual(events(), [("build:tracker", "build_start", "-"), ("build:tracker", "queued", "#10"),
                                    ("build:tracker", "build_end:ok", "01-a.md")])

        # 2. review: discovery keeps the row (the PR has the label), the stamp names the local fix
        (self.top / "calls.jsonl").unlink()
        self.assertEqual(self.run_loop("review-loop.sh", self.wt4, stop_after=1), 0, self.output)
        self.assertEqual(self.reviews(), [10], self.output)
        fix = self.git(self.wt4, "rev-parse", "feature/01-a")
        self.assertEqual(self.states(), {10: ["reviewed", "-", "-", "0"]})
        self.assertEqual([r[:5] for r in self.rows("pr-stamps.tsv")], [["10", fix, "medium", "2", "1"]])
        self.assertEqual(self.role("01-a.md"), "in-review")
        self.assertEqual(self.git(self.wt4, "branch", "--show-current"), "chore/wt4-base")
        self.assertEqual(events()[3:], [("review", "review_start", "#10"), ("review", "review_end:reviewed", "#10")])

        # 3. merge: the merge stage with the stamp, then row and stamp gone and the ticket done
        (self.top / "calls.jsonl").unlink()
        self.assertEqual(self.run_loop("merge-loop.sh", self.wt3, stop_after=1), 0, self.output)
        self.assertEqual([c["prompt"] for c in self.agents], [self.sigil + "do-pr merge #10 sha=" + fix])
        self.assertEqual(self.rows("pr-queue.tsv"), [])
        self.assertEqual(self.rows("pr-stamps.tsv"), [])
        self.assertEqual(self.role("01-a.md"), "done")
        self.assertEqual(self.git(self.wt3, "branch", "--show-current"), "chore/wt3-base")
        self.assertEqual(events()[5:], [("merge", "merge_start:merge", "#10"), ("merge", "merge_end:merged", "#10"),
                                        ("merge", "dequeued:merged", "#10")])

        report = subprocess.run(["python3", str(self.scripts / "loop-report"), "--since", "1d"],
                                env=self.env, text=True, capture_output=True, timeout=30).stdout
        self.assertRegex(report, r"\d{4}-\d\d-\d\d  tracker\s+1\s+1\n")
        self.assertIn("merges with a review stamp: 1 of 1 (100 %)", report)
        self.assertIn("now queued: 0", report)

# ---------------------------------------------------------------------------
class QueueFileTests(LoopHarness, unittest.TestCase):
    def shell(self, script, root="/wt"):
        if not (self.top / "mock-state.json").exists():
            self.write_state()
        return subprocess.run(["bash", "-c", f'. "{self.scripts}/loop-common.sh"; REPO_ROOT={root}; LOOP_NAME=test; '
                               f'mkdir -p "$LOG_DIR"; state_init; {script}'],
                              cwd=self.top, env=self.env, text=True, capture_output=True, timeout=120)

    def ok(self, script, **kw):
        result = self.shell(script, **kw)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def states(self):
        return {int(r[1]): (r[6] if len(r) > 6 else "(6 columns)") for r in self.rows("pr-queue.tsv")}

    # ---- phase 2: states, claims, stamps, discovery ------------------------------
    def test_two_processes_claiming_at_once_never_get_the_same_pr(self):
        self.ok('for i in $(seq 1 30); do queue_append "$i" "feature/p$i" tracker - /wt || exit 1; done')
        # Each claimer stays alive until both are done: a finished claimer's claims are dead
        # and would rightly be released to the other one.
        claimer = ('. "%s/loop-common.sh"; REPO_ROOT=/wt%d; LOOP_NAME=test; '
                   'for i in $(seq 1 15); do queue_claim queued reviewing | cut -f2 >> "%s/claims-%d" || exit 1; done; '
                   'touch "%s/done-%d"; while [ ! -f "%s/done-1" ] || [ ! -f "%s/done-2" ]; do /bin/sleep 0.05; done')
        procs = [subprocess.Popen(["bash", "-c", claimer % (self.scripts, n, self.top, n, self.top, n, self.top, self.top)],
                                  cwd=self.top, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                 for n in (1, 2)]
        for proc in procs:
            out, _ = proc.communicate(timeout=120)
            self.assertEqual(proc.returncode, 0, out)
        one = (self.top / "claims-1").read_text().split()
        two = (self.top / "claims-2").read_text().split()
        self.assertEqual(len(one), 15)
        self.assertEqual(len(two), 15)
        self.assertEqual(set(one) & set(two), set())
        self.assertEqual(sorted(map(int, one + two)), list(range(1, 31)))
        rows = self.rows("pr-queue.tsv")
        self.assertTrue(all(r[6] == "reviewing" and r[8] == "queued" for r in rows), rows)
        self.assertEqual({r[7].split("@")[1] for r in rows}, {"/wt1", "/wt2"})

    def test_claim_takes_fewest_attempts_then_oldest_and_only_from_its_state(self):
        self.queue(("2026-11-29T01:00:00Z", 1, "feature/a", "t", "-", "/wt", "queued", "-", "-", "2"),
                   ("2026-11-29T03:00:00Z", 2, "feature/b", "t", "-", "/wt", "queued", "-", "-", "0"),
                   ("2026-11-29T02:00:00Z", 3, "feature/c", "t", "-", "/wt", "queued", "-", "-", "0"),
                   ("2026-11-29T00:00:00Z", 4, "feature/d", "t", "-", "/wt", "reviewed", "-", "-", "0"))
        out = self.ok('for i in 1 2 3 4; do queue_claim queued reviewing | cut -f2; echo "rc=${PIPESTATUS[0]}"; done; '
                      'queue_claim reviewed merging | cut -f2,7,9')
        self.assertEqual(out.split("\n")[:8], ["3", "rc=0", "2", "rc=0", "1", "rc=0", "rc=3", "4\tmerging\treviewed"])
        self.assertIn("4\tmerging\treviewed", out)
        self.assertNotEqual(self.shell('queue_claim queued bogus').returncode, 0)

    def test_dead_claim_is_released_to_its_previous_state_live_one_is_kept(self):
        dead = subprocess.Popen(["true"])
        dead.wait()
        live = os.getpid()
        self.queue(("2026-11-29T01:00:00Z", 1, "feature/a", "t", "-", "/wt", "reviewing", f"{dead.pid}@/wt4", "queued", "0"),
                   ("2026-11-29T01:00:00Z", 2, "feature/b", "t", "-", "/wt", "merging", f"{dead.pid}@/wt3", "reviewed", "1"),
                   ("2026-11-29T01:00:00Z", 3, "feature/c", "t", "-", "/wt", "reviewing", f"{live}@/wt4", "queued", "0"),
                   ("2026-11-29T01:00:00Z", 4, "feature/d", "t", "-", "/wt", "merging", "-", "-", "0"))
        self.ok('queue_release_dead')
        rows = {int(r[1]): r for r in self.rows("pr-queue.tsv")}
        self.assertEqual(rows[1][6:], ["queued", "-", "-", "0"])
        self.assertEqual(rows[2][6:], ["reviewed", "-", "-", "1"])
        self.assertEqual(rows[3][6:], ["reviewing", f"{live}@/wt4", "queued", "0"])
        self.assertEqual(rows[4][6:], ["queued", "-", "-", "0"])
        # the next claim sees the released PR at once
        self.assertEqual(self.ok('queue_claim reviewed merging | cut -f2').strip(), "2")

    def test_only_the_claimer_releases_and_an_attempt_is_counted(self):
        self.ok('queue_append 7 feature/a t - /wt; queue_claim queued reviewing >/dev/null')
        # each bash -c is another process: this one does not hold the claim
        self.assertIn("rc=5", self.ok('queue_release 7 queued attempt; echo "rc=$?"'))
        self.assertEqual(self.rows("pr-queue.tsv")[0][6], "reviewing")
        out = self.ok('queue_claim queued reviewing >/dev/null; queue_release 7 queued attempt; echo "rc=$?"; '
                      'queue_claim queued reviewing >/dev/null; queue_release 7 reviewed; echo "rc=$?"')
        self.assertEqual([l for l in out.splitlines() if l.startswith("rc=")], ["rc=0", "rc=0"])
        self.assertEqual(self.rows("pr-queue.tsv")[0][6:], ["reviewed", "-", "-", "1"])

    def test_six_column_rows_read_as_queued_and_count_in_the_pipeline(self):
        self.queue(("2026-11-28T01:00:00Z", 5, "feature/old", "tracker", "01-a.md", "/wt1"))
        self.queue(("2026-11-29T01:00:00Z", 6, "feature/new", "t", "-", "/wt", "reviewing", f"{os.getpid()}@/wt4", "queued", "0"))
        self.assertEqual(self.ok('queue_lines | cut -f2,7-10'), "5\tqueued\t-\t-\t0\n6\treviewing\t%d@/wt4\tqueued\t0\n" % os.getpid())
        self.assertEqual(self.ok('queue_pipeline_count').strip(), "2")
        self.assertEqual(self.ok('queue_claim queued reviewing | cut -f2,3').strip(), "5\tfeature/old")
        self.assertEqual(self.rows("pr-queue.tsv")[0][:6], ["2026-11-28T01:00:00Z", "5", "feature/old", "tracker", "01-a.md", "/wt1"])

    def test_pipeline_count_leaves_parked_prs_out(self):
        self.ok('for i in 1 2 3; do queue_append "$i" "feature/$i" t - /wt; done; queue_park 2 "blocked: x"')
        self.assertEqual(self.ok('queue_pipeline_count').strip(), "2")
        self.assertEqual(self.rows("pr-parked.tsv")[0][1:3], ["2", "feature/2"])
        self.assertEqual(len(self.rows("pr-parked.tsv")[0]), 8)   # six queue columns + parked_at + reason
        self.assertEqual(self.ok('rm -f "$PR_QUEUE"; queue_pipeline_count').strip(), "0")

    def test_stamp_is_replaced_and_leaves_with_its_pr(self):
        self.ok('queue_append 8 feature/a t - /wt; queue_append 9 feature/b t - /wt; '
                'stamp_write 8 aaaaaaa medium 3 2; stamp_write 8 bbbbbbb high 1 1; stamp_write 9 ccccccc low 0 0')
        self.assertEqual(self.ok('stamp_get 8 | cut -f1-5').strip(), "8\tbbbbbbb\thigh\t1\t1")
        self.assertEqual(len(self.rows("pr-stamps.tsv")), 2)
        self.assertRegex(self.rows("pr-stamps.tsv")[0][5], r"^\d{4}-\d\d-\d\dT")
        self.ok('queue_remove 8')
        self.assertEqual(self.shell('stamp_get 8').returncode, 1)
        self.ok('queue_park 9 "blocked: y"')
        self.assertEqual(self.ok('stamp_get 9 | cut -f2').strip(), "ccccccc")   # parked keeps its stamp
        self.ok('parked_remove 9')
        self.assertEqual(self.rows("pr-stamps.tsv"), [])

    def test_discovery_queues_labelled_prs_only_and_drops_gone_ones(self):
        self.pr(31, "feature/labelled", push=False, labels=["merge-queue"])
        self.pr(32, "feature/unlabelled", push=False)
        self.pr(33, "documentation/guide", push=False, labels=["merge-queue"])
        self.pr(34, "admin-panel/screen", push=False, labels=["merge-queue"])
        self.pr(35, "feature/merged", state="MERGED", push=False, labels=["merge-queue"])
        self.pr(36, "feature/closed", state="CLOSED", push=False, labels=["merge-queue"])
        self.pr(37, "feature/label-taken-off", push=False)
        self.pr(38, "feature/held", state="MERGED", push=False)
        live = os.getpid()
        self.queue(("2026-11-28T01:00:00Z", 35, "feature/merged", "t", "01-a.md", "/wt"),
                   ("2026-11-28T01:00:00Z", 36, "feature/closed", "t", "-", "/wt", "reviewed", "-", "-", "0"),
                   ("2026-11-28T01:00:00Z", 37, "feature/label-taken-off", "t", "-", "/wt"),
                   ("2026-11-28T01:00:00Z", 38, "feature/held", "t", "-", "/wt", "merging", f"{live}@/wt3", "reviewed", "0"))
        self.write_state()
        self.ok('stamp_write 36 aaaaaaa low 0 0')
        out = self.ok('queue_discover; echo "rc=$?"', root=str(self.top))
        self.assertIn("rc=0", out)
        self.assertEqual(self.states(), {31: "queued", 38: "merging"})
        held = next(r for r in self.rows("pr-queue.tsv") if r[1] == "38")
        self.assertEqual(held[6:], ["merging", f"{live}@/wt3", "reviewed", "0"])   # a claimed row stays
        self.assertEqual(self.rows("pr-stamps.tsv"), [])
        self.assertIn("not queuing #33 (documentation/guide)", out)
        self.assertIn("not queuing #34 (admin-panel/screen)", out)
        self.assertIn("queued #31 (feature/labelled)", out)
        self.assertEqual(self.ok("awk -F'\\t' '$2 == 31' \"$PR_QUEUE\" | cut -f3-10"),
                         "feature/labelled\t-\t-\t-\tqueued\t-\t-\t0\n")
        # GitHub names why each row left: merged by hand, closed, or open without the label
        events = sorted((r[3], r[4]) for r in self.metrics())
        self.assertEqual(events, [("dequeued:closed", "#36"), ("dequeued:gone", "#37"), ("dequeued:merged", "#35"), ("queued", "#31")])
        self.assertIn("#35 was merged outside the loops — check that ticket(s) 01-a.md read **Triage:** done", out)
        self.assertNotIn("#36 was merged", out)
        # one gh call per discovery, and a second run changes nothing
        self.load_calls()
        self.assertEqual(len([a for a in self.gh if a[:2] == ["pr", "list"]]), 1)
        self.ok('queue_discover')
        self.assertEqual(self.states(), {31: "queued", 38: "merging"})

    def test_a_dependabot_pr_is_adopted_once_as_a_labelled_draft(self):
        self.env["DEPENDABOT_POLL_MINUTES"] = "10"
        self.pr(51, "dependabot/npm/zod", push=False)
        self.pr(52, "feature/by-hand", push=False)
        self.state["prs"][-2]["app"] = "dependabot"
        self.write_state()
        out = self.ok('discover_or_stop; echo "rc=$?"')
        self.assertIn("rc=0", out)
        prs = {p["number"]: p for p in self.mock_state()["prs"]}
        self.assertTrue(prs[51]["draft"])
        self.assertEqual(prs[51]["labels"], ["merge-queue"])
        self.assertFalse(prs[52].get("labels"))
        self.assertEqual(self.states(), {51: "queued"})
        # the merge stage marks it ready and the owner takes the label off: neither is undone
        self.state = self.mock_state()
        row = next(p for p in self.state["prs"] if p["number"] == 51)
        row["draft"], row["labels"] = False, []
        self.write_state()
        self.ok('rm -f "$LOOP_STATE_DIR/.dependabot-looked"; discover_or_stop')
        row = next(p for p in self.mock_state()["prs"] if p["number"] == 51)
        self.assertEqual((row["draft"], row["labels"]), (False, []))
        self.assertEqual(self.states(), {})

    def test_adoption_looks_once_per_interval_and_retries_a_failed_pr(self):
        self.env["DEPENDABOT_POLL_MINUTES"] = "10"
        self.pr(51, "dependabot/npm/zod", push=False)
        self.state["prs"][-1]["app"] = "dependabot"
        self.state["ready_fail"] = 2
        self.write_state()
        self.assertIn("could not turn Dependabot PR #51", self.ok('queue_adopt_dependabot'))
        self.assertEqual(self.states(), {})
        self.ok('queue_adopt_dependabot')          # no wait after a failure
        row = next(p for p in self.mock_state()["prs"] if p["number"] == 51)
        self.assertEqual(row["labels"], ["merge-queue"])
        self.ok('queue_adopt_dependabot')          # inside the interval: no look
        self.load_calls()
        self.assertEqual(len([a for a in self.gh if "--app" in a]), 2)

    def test_discovery_changes_nothing_when_github_does_not_answer(self):
        self.pr(31, "feature/a", push=False, labels=["merge-queue"])
        self.queue(("2026-11-28T01:00:00Z", 30, "feature/z", "t", "-", "/wt"))
        self.state["gh_down"] = True
        self.write_state()
        out = self.ok('queue_discover; echo "rc=$?"')
        self.assertIn("rc=1", out)
        self.assertEqual(self.states(), {30: "(6 columns)"})

    def test_discovery_skips_a_parked_pr_and_the_build_loop_append_adopts_a_discovered_row(self):
        self.pr(41, "feature/built", push=False, labels=["merge-queue"])
        self.pr(42, "feature/parked", push=False, labels=["merge-queue"])
        self.write_state()
        self.ok('queue_append 42 feature/parked t - /wt; queue_park 42 "blocked: z"; queue_discover')
        self.assertEqual(self.states(), {41: "queued"})
        out = self.ok('queue_append 41 feature/built tracker 01-a.md /wt1; echo "rc=$?"')
        self.assertIn("rc=6", out)     # adopted: the build loop writes its `tracked` metric
        self.assertEqual(self.rows("pr-queue.tsv")[0][2:7], ["feature/built", "tracker", "01-a.md", "/wt1", "queued"])
        out = self.ok('queue_append 41 feature/built other 02-b.md /wt2; echo "rc=$?"')
        self.assertIn("rc=3", out)     # a row with a tracker is never taken over
        self.assertEqual(self.rows("pr-queue.tsv")[0][3:6], ["tracker", "01-a.md", "/wt1"])

    def test_skip_prefixes_match_the_docs_loop_lane(self):
        for host in HOSTS.values():
            docs = host.parent.parent / "docs-loop" / "scripts" / "docs-loop.sh"
            if docs.exists():
                self.assertIn('startswith("documentation/")', docs.read_text())
        self.assertEqual(self.ok('printf "%s" "$QUEUE_SKIP_PREFIXES"'), "documentation/ admin-panel/")

    def test_label_is_created_once_and_a_pr_can_be_labelled(self):
        self.pr(51, "feature/a", push=False)
        self.write_state()
        self.ok('queue_label_ensure && queue_label_ensure && queue_label_pr 51')
        state = self.mock_state()
        self.assertEqual(state["labels"], ["merge-queue"])
        self.assertEqual(next(p for p in state["prs"] if p["number"] == 51)["labels"], ["merge-queue"])
        self.load_calls()
        create = [a for a in self.gh if a[:2] == ["label", "create"]]
        self.assertEqual(len(create), 1)
        self.assertIn("--color", create[0])
        self.assertIn("--description", create[0])

    def test_two_concurrent_writers_never_lose_a_line(self):
        self.state_dir.mkdir()
        writer = 'state_init; for i in $(seq 1 40); do queue_append "$((%d + i))" "feature/w%d-$i" tracker - /wt || exit 1; done'
        procs = [subprocess.Popen(["bash", "-c", f'. "{self.scripts}/loop-common.sh"; ' + writer % (base, base)],
                                  env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                 for base in (1000, 2000)]
        for proc in procs:
            out, _ = proc.communicate(timeout=120)
            self.assertEqual(proc.returncode, 0, out)
        rows = self.rows("pr-queue.tsv")
        self.assertEqual(len(rows), 80)
        self.assertEqual(sorted(int(r[1]) for r in rows), sorted([1000 + i for i in range(1, 41)] + [2000 + i for i in range(1, 41)]))
        self.assertTrue(all(len(r) == 10 and r[6:] == ["queued", "-", "-", "0"] for r in rows), rows)
        self.assertEqual(sorted(p.name for p in self.state_dir.iterdir() if not p.name.startswith(".")),
                         ["loop-metrics.tsv", "pr-parked.tsv", "pr-queue.tsv", "pr-stamps.tsv"])   # no temp files left

    def test_append_refuses_duplicates_and_parked_prs_and_park_moves_the_line(self):
        result = self.shell('state_init; queue_append 5 feature/a tracker 01-a.md /wt; echo "rc=$?"; '
                            'queue_append 5 feature/a tracker 01-a.md /wt; echo "rc=$?"; '
                            'queue_park 5 "blocked: x"; echo "rc=$?"; '
                            'queue_append 5 feature/a tracker 01-a.md /wt; echo "rc=$?"')
        self.assertEqual([l for l in result.stdout.splitlines() if l.startswith("rc=")],
                         ["rc=0", "rc=3", "rc=0", "rc=4"], result.stdout + result.stderr)
        self.assertEqual(self.rows("pr-queue.tsv"), [])
        self.assertEqual(self.rows("pr-parked.tsv")[0][7], "blocked: x")

    def test_twin_libraries_are_identical(self):
        claude = HOSTS["claude"]
        if not (claude / "loop-common.sh").exists():
            self.skipTest("no Claude twin")
        for name in ("loop-common.sh", "loop-report", "agent-result.py"):
            self.assertEqual((HOSTS["codex"] / name).read_text(), (claude / name).read_text(), name)
        for name in ("build-loop.sh", "review-loop.sh", "merge-loop.sh"):
            codex = (HOSTS["codex"] / name).read_text().replace("~/.codex/", "~/.claude/")
            self.assertEqual(codex, (claude / name).read_text(), name)


# ---------------------------------------------------------------------------
class AgentResultTests(LoopHarness, unittest.TestCase):
    def reviewed(self, pr, text):
        return subprocess.run(["python3", str(self.scripts / "agent-result.py"), "--reviewed", str(pr)],
                              input=text, text=True, capture_output=True, timeout=30)

    def test_reviewed_sentinel_gives_the_stamp(self):
        result = self.reviewed(12, "Review done.\n<<<REVIEWED #12 sha=0123abcdef tier=medium findings=4 fixed=3>>>\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "0123abcdef\tmedium\t4\t3\n")

    def test_reviewed_sentinel_must_be_its_own_line_for_this_pr_and_well_formed(self):
        for text in ("I will end with `<<<REVIEWED #12 sha=0123abc tier=low findings=0 fixed=0>>>`.\n",
                     "<<<REVIEWED #13 sha=0123abc tier=low findings=0 fixed=0>>>\n",
                     "<<<REVIEWED #12 sha=nothex tier=low findings=0 fixed=0>>>\n",
                     "<<<REVIEWED #12 sha=0123abc tier=extreme findings=0 fixed=0>>>\n",
                     "<<<MERGE_BLOCKED #12 security:finding>>>\n",
                     ""):
            self.assertEqual(self.reviewed(12, text).returncode, 1, text)

    def test_reviewed_tier_is_read_in_any_case(self):
        result = self.reviewed(12, "<<<REVIEWED #12 sha=0123abc tier=High findings=1 fixed=1>>>\n")
        self.assertEqual(result.stdout, "0123abc\thigh\t1\t1\n")

    def test_last_reviewed_sentinel_wins(self):
        text = ("<<<REVIEWED #12 sha=aaaaaaa tier=low findings=0 fixed=0>>>\n"
                "<<<REVIEWED #12 sha=bbbbbbb tier=high findings=2 fixed=2>>>\n")
        self.assertEqual(self.reviewed(12, text).stdout, "bbbbbbb\thigh\t2\t2\n")

    def test_log_classification_is_unchanged(self):
        log = self.top / "run.jsonl"
        log.write_text(json.dumps(dict(type="turn.completed")) + "\n")
        self.assertEqual(subprocess.run(["python3", str(self.scripts / "agent-result.py"), str(log)]).returncode, 0)


# ---------------------------------------------------------------------------
class LoopReportTests(LoopHarness, unittest.TestCase):
    def test_report_prints_every_section_for_the_window(self):
        rows = [
            # an event outside the 7-day window must not count
            ("2026-11-10T08:00:00Z", "build:trackers/a", "/wt1", "build_end:ok", "00-old.md", "100"),
            ("2026-11-25T08:00:00Z", "build:trackers/a", "/wt1", "build_start", "-", "-"),
            ("2026-11-25T09:00:00Z", "build:trackers/a", "/wt1", "queued", "#11", "-"),
            ("2026-11-25T09:00:00Z", "build:trackers/a", "/wt1", "build_end:ok", "01-a.md", "3600"),
            ("2026-11-25T09:10:00Z", "build:trackers/b", "/wt2", "queued", "#12", "-"),
            ("2026-11-25T09:10:00Z", "build:trackers/b", "/wt2", "build_end:ok", "01-b.md", "7200"),
            ("2026-11-25T09:20:00Z", "build:trackers/a", "/wt1", "queued", "#13", "-"),
            ("2026-11-25T09:20:00Z", "build:trackers/a", "/wt1", "build_end:ok", "02-a.md", "1800"),
            ("2026-11-25T09:30:00Z", "merge", "/wt3", "merge_start", "#11", "-"),
            ("2026-11-25T10:00:00Z", "merge", "/wt3", "merge_end:merged", "#11", "1800"),
            ("2026-11-25T10:00:00Z", "merge", "/wt3", "dequeued:merged", "#11", "3600"),
            ("2026-11-25T10:00:00Z", "merge", "/wt3", "merge_start", "#12", "-"),
            ("2026-11-26T10:00:00Z", "merge", "/wt3", "merge_end:merged", "#12", "3000"),
            ("2026-11-26T10:00:00Z", "merge", "/wt3", "dequeued:merged", "#12", "89400"),
            ("2026-11-26T10:00:00Z", "merge", "/wt3", "merge_start", "#13", "-"),
            ("2026-11-26T10:30:00Z", "merge", "/wt3", "merge_end:blocked", "#13", "1800"),
            ("2026-11-26T10:30:00Z", "merge", "/wt3", "dequeued:parked", "#13", "90600"),
            ("2026-11-26T10:30:00Z", "merge", "/wt3", "idle_start", "-", "-"),
            ("2026-11-26T12:30:00Z", "merge", "/wt3", "idle_end", "-", "7200"),
            ("2026-11-25T09:20:00Z", "build:trackers/a", "/wt1", "idle_start", "-", "-"),
            ("2026-11-25T10:20:00Z", "build:trackers/a", "/wt1", "idle_end", "-", "3600"),
        ]
        metrics = self.top / "metrics.tsv"
        metrics.write_text("".join("\t".join(r) + "\n" for r in rows) + "garbage line\n")
        result = subprocess.run(["python3", str(self.scripts / "loop-report"), "--since", "7d",
                                 "--file", str(metrics), "--now", "2026-11-27T12:00:00Z"],
                                text=True, capture_output=True, timeout=30)
        out = result.stdout
        self.assertEqual(result.returncode, 0, out + result.stderr)
        for expected in ("Tickets built and merged per day per tracker",
                         "2026-11-25  trackers/a          2       1",
                         "2026-11-25  trackers/b          1       0",
                         "2026-11-26  trackers/b          0       1",
                         "build time (ok builds)          3    1.0 h    2.0 h",
                         "merge time (merged runs)        2   40.0 m   50.0 m",
                         "queued → merged                 2   12.9 h   24.8 h",
                         "Queue length",
                         "max waiting PRs: 3   time with > 2 waiting: 0.1 %",
                         "stay in phase 1",
                         "Idle time per loop",
                         "build:trackers/a",
                         "merge"):
            self.assertIn(expected, out)
        self.assertNotIn("00-old.md", out)
        self.assertNotIn("2026-11-10", out)

    def test_report_prints_the_review_lines_and_the_stamp_share(self):
        rows = [
            ("2026-11-29T01:00:00Z", "review", "/wt4", "review_start", "#21", "-"),
            ("2026-11-29T01:20:00Z", "review", "/wt4", "review_end:reviewed", "#21", "1200"),
            ("2026-11-29T01:20:00Z", "review", "/wt4", "review_start", "#22", "-"),
            ("2026-11-29T01:50:00Z", "review", "/wt4", "review_end:inconclusive", "#22", "1800"),
            ("2026-11-29T01:21:00Z", "merge", "/wt3", "merge_start:merge", "#21", "-"),
            ("2026-11-29T01:51:00Z", "merge", "/wt3", "merge_end:merged", "#21", "1800"),
            ("2026-11-29T02:00:00Z", "merge", "/wt3", "merge_start", "#23", "-"),         # a phase-1 line
            ("2026-11-29T02:40:00Z", "merge", "/wt3", "merge_end:merged", "#23", "2400"),
            ("2026-11-29T03:00:00Z", "merge", "/wt3", "merge_start:full", "#22", "-"),
            ("2026-11-29T03:45:00Z", "merge", "/wt3", "merge_end:merged", "#22", "2700"),
        ]
        metrics = self.top / "metrics.tsv"
        metrics.write_text("".join("\t".join(r) + "\n" for r in rows))
        out = subprocess.run(["python3", str(self.scripts / "loop-report"), "--since", "1d",
                              "--file", str(metrics), "--now", "2026-11-29T12:00:00Z"],
                             text=True, capture_output=True, timeout=30).stdout
        self.assertIn("review time (reviewed runs)     1   20.0 m   20.0 m", out)
        self.assertIn("review time (all runs)          2   25.0 m   30.0 m", out)
        self.assertIn("merge time (merged runs)        3   40.0 m   45.0 m", out)
        self.assertIn("merges with a review stamp: 1 of 3 (33 %)", out)
        self.assertIn("review", out.split("Idle time per loop")[1])

    def test_report_names_the_tracker_of_a_pr_discovery_queued_first(self):
        rows = [
            ("2026-11-29T01:00:00Z", "review", "/wt4", "queued", "#31", "-"),
            ("2026-11-29T01:05:00Z", "build:trackers/a", "/wt1", "tracked", "#31", "-"),
            ("2026-11-29T01:06:00Z", "merge", "/wt3", "queued", "#32", "-"),
            ("2026-11-29T01:07:00Z", "build:-", "/x", "queued", "#32", "-"),     # requeue of a discovered row
            ("2026-11-29T02:00:00Z", "merge", "/wt3", "dequeued:merged", "#31", "3600"),
            ("2026-11-29T02:10:00Z", "merge", "/wt3", "dequeued:merged", "#32", "3840"),
        ]
        metrics = self.top / "metrics.tsv"
        metrics.write_text("".join("\t".join(r) + "\n" for r in rows))
        out = subprocess.run(["python3", str(self.scripts / "loop-report"), "--since", "1d",
                              "--file", str(metrics), "--now", "2026-11-29T12:00:00Z"],
                             text=True, capture_output=True, timeout=30).stdout
        self.assertRegex(out, r"2026-11-29  trackers/a\s+0\s+1\n")
        self.assertRegex(out, r"2026-11-29  \?\s+0\s+1\n")
        self.assertNotRegex(out, r"2026-11-29  -\s")

    def test_report_on_missing_file_says_so(self):
        result = subprocess.run(["python3", str(self.scripts / "loop-report"), "--file", str(self.top / "none.tsv")],
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 1)
        self.assertIn("no metrics file", result.stderr)


class ClaudeBuildLoopTests(BuildLoopTests):
    HOST = "claude"

    def agent_args(self, phase):
        return next(c["args"] for c in self.agents if c["phase"] == phase)

    def test_claude_defaults_opus_high_and_400k_compaction(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        args = self.agent_args("build")
        self.assertEqual(args[args.index("--model") + 1], "opus")
        self.assertEqual(args[args.index("--effort") + 1], "high")
        self.assertEqual(self.agents[0]["compact_window"], "400000")

    def test_claude_model_effort_and_compaction_can_be_chosen(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.env.update(MAIN_MODEL="fable", MAIN_EFFORT="", AGENT_COMPACT_WINDOW="")
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        args = self.agent_args("build")
        self.assertEqual(args[args.index("--model") + 1], "fable")
        self.assertNotIn("--effort", args)
        self.assertIsNone(self.agents[0]["compact_window"])

    def test_qa_ticket_runs_on_its_own_model(self):
        self.ticket("02-qa-full-implementation-review.md", "ready-for-agent")
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        args = self.agent_args("build")
        self.assertEqual(args[args.index("--model") + 1], "fable")
        self.assertEqual(args[args.index("--effort") + 1], "high")
        self.assertIn("QA ticket 02-qa-full-implementation-review.md: take no other", self.agents[0]["prompt"])

    def test_a_ticket_about_a_qa_review_is_no_qa_ticket(self):
        self.ticket("49-small-fixes-from-the-qa-review.md", "ready-for-agent")
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        args = self.agent_args("build")
        self.assertEqual(args[args.index("--model") + 1], "opus")

    def test_a_lower_ticket_goes_before_qa_on_the_build_model(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.ticket("02-qa-full-implementation-review.md", "ready-for-agent")
        self.assertEqual(self.run_loop("build-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        args = self.agent_args("build")
        self.assertEqual(args[args.index("--model") + 1], "opus")
        self.assertNotIn("take no other", self.agents[0]["prompt"])

    def test_issue_loop_model_can_be_chosen(self):
        self.ticket("01-alpha.md", "ready-for-agent")
        self.env.update(MAIN_MODEL="fable", MAIN_EFFORT="medium")
        self.assertEqual(self.run_loop("issue-loop.sh", self.wt1, "tracker", stop_after=1), 0, self.output)
        args = self.agent_args("build")
        self.assertEqual(args[args.index("--model") + 1], "fable")
        self.assertEqual(args[args.index("--effort") + 1], "medium")
        self.assertEqual(self.agents[0]["compact_window"], "400000")


class ClaudeMergeLoopTests(MergeLoopTests):
    HOST = "claude"


class ClaudeReviewLoopTests(ReviewLoopTests):
    HOST = "claude"


class ClaudeQueueFileTests(QueueFileTests):
    HOST = "claude"


class ClaudeLoopReportTests(LoopReportTests):
    HOST = "claude"


class ClaudeAgentResultTests(AgentResultTests):
    HOST = "claude"


if __name__ == "__main__":
    unittest.main(verbosity=2)
