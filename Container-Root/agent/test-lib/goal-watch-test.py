#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""goal-watch-test.py - offline test of the goal watcher (goal-watch.sh) and of loop-start.sh's "no open goal" answer
(G139). Stdlib only, `python3 -I`; runs the scripts through bash with GOAL_WATCH_ONCE=true in a temp directory with a
stub LOOP_START_BIN that records each call and removes STOP (as a real start does). Never touches the live loop dir.
Exit 0 = every check passed, 1 = a check failed.

    python3 -I test-lib/goal-watch-test.py [--agent-dir DIR]

Cases: (1) STOP written by the loop itself + one open goal -> start; (2) STOP written by loop-stop.sh (operator
Pause) + one open goal -> no start; (3) 0 open goals -> no start; (4) STOP absent, lock free, open goal already SEEN
-> start (the seen file no longer gates); (5) the start confirmed: the seen file holds the goal and the log says
START; (6) loop-start.sh with 0 open goals exits 3 with the "no open goal" message and starts nothing (no STOP removed,
no loop.stdout written); (7) bash -n on goal-watch.sh, loop-start.sh, loop-stop.sh, loop.sh; (8) loop-stop.sh writes
an "operator" STOP in a temp dir with no loop running.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

BASH = shutil.which("bash") or "/bin/bash"


def main(argv=None):
    ap = argparse.ArgumentParser(description="offline test of goal-watch.sh and loop-start.sh (no open goal)")
    here = os.path.dirname(os.path.abspath(__file__))
    ap.add_argument("--agent-dir", default=os.path.dirname(here))
    args = ap.parse_args(argv)
    agent = args.agent_dir
    watch = os.path.join(agent, "goal-watch.sh")
    start = os.path.join(agent, "loop-start.sh")
    stop = os.path.join(agent, "loop-stop.sh")
    results = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok)))
        print("%s %s%s" % ("PASS" if ok else "FAIL", name, (": " + detail) if detail else ""))

    def read(p):
        try:
            with open(p) as f:
                return f.read()
        except OSError:
            return ""

    for s in ("goal-watch.sh", "loop-start.sh", "loop-stop.sh", "loop.sh"):
        r = subprocess.run([BASH, "-n", os.path.join(agent, s)], capture_output=True, text=True)
        check("bash -n %s rc 0" % s, r.returncode == 0, r.stderr.strip()[:200])

    def case(name, stop_text, goals_text, seen_text):
        """Run one GOAL_WATCH_ONCE check; return (started, log, seen, stop_after)."""
        d = tempfile.mkdtemp(prefix="goal-watch-test-")
        loop_dir = os.path.join(d, "loop")
        os.makedirs(loop_dir)
        goals = os.path.join(d, "GOALS.md")
        with open(goals, "w") as f:
            f.write(goals_text)
        if stop_text is not None:
            with open(os.path.join(loop_dir, "STOP"), "w") as f:
                f.write(stop_text)
        if seen_text is not None:
            with open(os.path.join(loop_dir, "goal-watch.seen"), "w") as f:
                f.write(seen_text)
        stub = os.path.join(d, "start-stub.sh")
        with open(stub, "w") as f:
            f.write("#!/bin/bash\necho called >> '%s/calls'\nrm -f '%s/STOP'\necho 'Autonomy loop started pid=4242'\nexit 0\n"
                    % (d, loop_dir))
        os.chmod(stub, 0o700)   # a stub inside this run's temp directory: the owner runs it, nobody else needs to
        env = dict(os.environ, AUTONOMY_LOOP_DIR=loop_dir, AUTONOMY_LOOP_GOALS=goals, GOAL_WATCH_ONCE="true",
                   LOOP_START_BIN=stub)
        r = subprocess.run([BASH, watch], capture_output=True, text=True, env=env, timeout=60)
        started = os.path.exists(os.path.join(d, "calls"))
        out = (name, started, read(os.path.join(loop_dir, "goal-watch.log")), read(os.path.join(loop_dir, "goal-watch.seen")),
               os.path.exists(os.path.join(loop_dir, "STOP")), r.returncode)
        shutil.rmtree(d, ignore_errors=True)
        return out

    goal = "# goals\n- [x] done one\n- [ ] an open goal\n"
    # the sha256 of the open goal line, as goal-watch.sh records it (seen = the goal was there at an earlier check)
    import hashlib
    seen = hashlib.sha256(b"- [ ] an open goal").hexdigest() + "\n"

    n, started, log, seen_after, stop_after, rc = case("own", "loop no-open-goal 2026-11-14T13:24:49Z\n", goal, seen)
    check("self-stopped loop + open goal (already seen) -> start", started and rc == 0, log.strip()[-200:])
    check("  the start is confirmed: STOP gone, the goal in the seen file, START in the log",
          (not stop_after) and seen.strip() in seen_after and "START rc=0" in log, log.strip()[-200:])

    n, started, log, seen_after, stop_after, rc = case("operator", "operator loop-stop.sh 2026-11-14T13:00:00Z\n", goal, "")
    check("paused by loop-stop.sh + open goal (new) -> no start", (not started) and rc == 0 and stop_after, log.strip()[-200:])
    check("  the pause is logged as such", "paused by the operator" in log, log.strip()[-200:])

    n, started, log, seen_after, stop_after, rc = case("none", "loop no-open-goal 2026-11-14T13:24:49Z\n",
                                                        "# goals\n- [x] done one\n", "")
    check("0 open goals -> no start", (not started) and rc == 0 and stop_after, log.strip()[-200:])

    n, started, log, seen_after, stop_after, rc = case("absent", None, goal, seen)
    check("STOP absent, lock free, goal already seen -> start", started and rc == 0, log.strip()[-200:])

    n, started, log, seen_after, stop_after, rc = case("empty", "", goal, seen)
    check("empty STOP (a fire's touch, legacy) counts as the loop's own -> start", started and rc == 0, log.strip()[-200:])

    # loop-start.sh with 0 open goals: exit 3, the message, nothing started
    d = tempfile.mkdtemp(prefix="loop-start-test-")
    loop_dir = os.path.join(d, "loop")
    os.makedirs(loop_dir)
    goals = os.path.join(d, "GOALS.md")
    with open(goals, "w") as f:
        f.write("# goals\n- [x] done\n")
    with open(os.path.join(loop_dir, "STOP"), "w") as f:
        f.write("loop no-open-goal x\n")
    env = dict(os.environ, AUTONOMY_LOOP_DIR=loop_dir, AUTONOMY_LOOP_GOALS=goals, AUTONOMY_LOOP_TMUX_LINEAGE="false")
    r = subprocess.run([BASH, start], capture_output=True, text=True, env=env, timeout=60)
    check("loop-start.sh with 0 open goals exits 3", r.returncode == 3, "rc=%s out=%s" % (r.returncode, r.stdout.strip()[:200]))
    check("  and says 'no open goal in <goals file> - nothing to fire on; the loop stays stopped'",
          "no open goal in %s - nothing to fire on; the loop stays stopped" % goals in r.stdout, r.stdout.strip()[:200])
    check("  and started nothing: STOP kept, no loop.stdout",
          os.path.exists(os.path.join(loop_dir, "STOP")) and not os.path.exists(os.path.join(loop_dir, "loop.stdout")))
    # loop-stop.sh names the operator in the flag
    r = subprocess.run([BASH, stop], capture_output=True, text=True, env=env, timeout=60)
    check("loop-stop.sh (no loop running) writes an 'operator loop-stop.sh <utc>' STOP",
          r.returncode == 0 and read(os.path.join(loop_dir, "STOP")).startswith("operator loop-stop.sh 20"),
          read(os.path.join(loop_dir, "STOP")).strip()[:80])
    shutil.rmtree(d, ignore_errors=True)

    n_ok = sum(1 for _, ok in results if ok)
    print("VERDICT %s %d/%d" % ("PASS" if n_ok == len(results) else "FAIL", n_ok, len(results)))
    return 0 if n_ok == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
