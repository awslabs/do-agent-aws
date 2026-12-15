#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""goal-watch-test.py - offline test of the goal watcher (goal-watch.sh) and of loop-start.sh's "no open goal" answer
(G139). Stdlib only, `python3 -I`; runs the scripts through bash with GOAL_WATCH_ONCE=true in a temp directory with a
stub LOOP_START_BIN that records each call and removes STOP (as a real start does), and a stub SLACK_GATES_BIN that
prints the loop's autostart gate (on unless a case says off; two cases run the real slack-gates.sh). Never touches the
live loop dir. Exit 0 = every check passed, 1 = a check failed.

    python3 -I test-lib/goal-watch-test.py [--agent-dir DIR]

Cases: (1) STOP written by the loop itself ("loop no-open-goal <utc>") + one open goal -> start; (2) STOP written by
loop-stop.sh (operator Pause) + one open goal -> no start, logged once over two checks; (3) 0 open goals -> no start;
(4) STOP absent, lock free, open goal already SEEN -> start (the seen file no longer gates); (5) the start confirmed:
the seen file holds the goal and the log says START; (6) an EMPTY STOP (a stop by hand: touch /wd/loop/STOP) + an open
goal -> no start, STOP kept, logged as a STOP the loop did not write; (7) a STOP with any other text -> no start;
(8) "fire 3 all goals done", the serial fire's line -> start; (9) the line loop.sh's and loop-once.sh's serial prompt
tells the fire to write (their STOP_STEP, with a fire number) is the same in both and starts the loop - the prompt and
the watcher agree; (10) the autostart gate off -> no start, with a STOP the loop wrote and with none, logged once over
two checks; the real slack-gates.sh read by default: AUTONOMY_LOOP=false -> no start, AUTONOMY_LOOP=true -> start;
(11) PLANTED CONTROLS: a copy of the watcher that takes an empty STOP for the loop's own, and one that does not read
the gate, each restart the loop where (6) and (10) say it must stay stopped; (12) loop-start.sh with 0 open goals exits
3 with the "no open goal" message and starts nothing (no STOP removed, no loop.stdout written); (13) bash -n on
goal-watch.sh, loop-start.sh, loop-stop.sh, loop.sh, loop-once.sh, slack-gates.sh; (14) loop-stop.sh writes an
"operator" STOP in a temp dir with no loop running.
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

    for s in ("goal-watch.sh", "loop-start.sh", "loop-stop.sh", "loop.sh", "loop-once.sh", "slack-gates.sh"):
        r = subprocess.run([BASH, "-n", os.path.join(agent, s)], capture_output=True, text=True)
        check("bash -n %s rc 0" % s, r.returncode == 0, r.stderr.strip()[:200])

    def case(name, stop_text, goals_text, seen_text, gate="on", watcher=None, checks=1, autonomy_loop=None):
        """Run GOAL_WATCH_ONCE checks (`checks` of them, in one loop dir); return (started, log, seen, stop_after, rc).
        gate: "on" or "off" - a stub SLACK_GATES_BIN printing it; "real" - the watcher's default, the agent dir's
        slack-gates.sh, with AUTONOMY_LOOP=autonomy_loop and no Slack settings. watcher: another copy of goal-watch.sh."""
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
        for k in ("SLACK_GATES_BIN", "AUTONOMY_LOOP", "SLACK_BOT_TOKEN", "SLACK_CHANNELS"):
            env.pop(k, None)
        if gate == "real":
            # the watcher's own default path; no Slack and no loaded secrets, so only AUTONOMY_LOOP decides
            env.update(AGENT_DIR=agent, AGENT_SECRETS_ENV_FILE=os.path.join(d, "no-secrets.env"))
            if autonomy_loop is not None:
                env["AUTONOMY_LOOP"] = autonomy_loop
        else:
            gates = os.path.join(d, "gates-stub.sh")
            with open(gates, "w") as f:
                f.write("#!/bin/bash\n[ \"$1\" = loop ] || exit 2\necho %s\n[ %s = on ]\n" % (gate, gate))
            os.chmod(gates, 0o700)
            env["SLACK_GATES_BIN"] = gates
        rc = 0
        for _ in range(checks):
            r = subprocess.run([BASH, watcher or watch], capture_output=True, text=True, env=env, timeout=60)
            rc = rc or r.returncode
        started = os.path.exists(os.path.join(d, "calls"))
        out = (started, read(os.path.join(loop_dir, "goal-watch.log")), read(os.path.join(loop_dir, "goal-watch.seen")),
               os.path.exists(os.path.join(loop_dir, "STOP")), rc)
        shutil.rmtree(d, ignore_errors=True)
        return out

    goal = "# goals\n- [x] done one\n- [ ] an open goal\n"
    # the sha256 of the open goal line, as goal-watch.sh records it (seen = the goal was there at an earlier check)
    import hashlib
    seen = hashlib.sha256(b"- [ ] an open goal").hexdigest() + "\n"

    started, log, seen_after, stop_after, rc = case("own", "loop no-open-goal 2026-11-14T13:24:49Z\n", goal, seen)
    check("self-stopped loop + open goal (already seen) -> start", started and rc == 0, log.strip()[-200:])
    check("  the start is confirmed: STOP gone, the goal in the seen file, START in the log",
          (not stop_after) and seen.strip() in seen_after and "START rc=0" in log, log.strip()[-200:])

    started, log, seen_after, stop_after, rc = case("operator", "operator loop-stop.sh 2026-11-14T13:00:00Z\n", goal, "", checks=2)
    check("paused by loop-stop.sh + open goal (new) -> no start", (not started) and rc == 0 and stop_after, log.strip()[-200:])
    check("  the pause is logged as such, once over two checks", log.count("paused by the operator") == 1, log.strip()[-300:])

    started, log, seen_after, stop_after, rc = case("none", "loop no-open-goal 2026-11-14T13:24:49Z\n",
                                                    "# goals\n- [x] done one\n", "")
    check("0 open goals -> no start", (not started) and rc == 0 and stop_after, log.strip()[-200:])

    started, log, seen_after, stop_after, rc = case("absent", None, goal, seen)
    check("STOP absent, lock free, goal already seen -> start", started and rc == 0, log.strip()[-200:])

    started, log, seen_after, stop_after, rc = case("empty", "", goal, "")
    check("empty STOP (a stop by hand: touch /wd/loop/STOP) + open goal -> no start, STOP kept",
          (not started) and rc == 0 and stop_after, log.strip()[-200:])
    check("  logged as a STOP the loop did not write, with how to resume",
          "stopped by a STOP it did not write" in log and ": empty)" in log and "loop-start.sh resumes it" in log, log.strip()[-300:])

    started, log, seen_after, stop_after, rc = case("other", "maintenance until 14:00 - do not restart\n", goal, "")
    check("STOP with any other text + open goal -> no start, STOP kept", (not started) and rc == 0 and stop_after,
          log.strip()[-200:])
    check("  the log names its first words", "maintenance until 14:00" in log, log.strip()[-300:])

    started, log, seen_after, stop_after, rc = case("fire-line", "fire 3 all goals done\n", goal, seen)
    check("STOP 'fire 3 all goals done' (the serial fire's line) + open goal -> start", started and rc == 0 and not stop_after,
          log.strip()[-200:])

    # the line the serial prompt asks for (STOP_STEP in loop.sh and loop-once.sh) is a line the watcher starts on
    import re
    lines = {}
    for script in ("loop.sh", "loop-once.sh"):
        src = read(os.path.join(agent, script))
        m = re.search(r'^\s*STOP_STEP="If every goal is already complete, create the file \$\{STOP_FLAG\} [^"]*?'
                      r'holding exactly this one line: ([^"]+)"$', src, re.M)
        lines[script] = m.group(1) if m else None
    same = lines["loop.sh"] is not None and lines["loop.sh"] == lines["loop-once.sh"]
    check("the serial stop step of loop.sh and loop-once.sh names one line for STOP, the same in both", same, str(lines))
    if same:
        asked = lines["loop.sh"].replace("${FIRE}", "17")
        started, log, seen_after, stop_after, rc = case("prompt-line", asked + "\n", goal, seen)
        check("  that line ('%s') starts the loop: the prompt and the watcher agree" % asked, started and rc == 0, log.strip()[-200:])

    started, log, seen_after, stop_after, rc = case("gate-off", "loop no-open-goal 2026-11-14T13:24:49Z\n", goal, "",
                                                    gate="off", checks=2)
    check("autostart gate off + self-stopped loop + open goal -> no start", (not started) and rc == 0 and stop_after,
          log.strip()[-200:])
    check("  logged once over two checks, naming the gate", log.count("its autostart gate is off") == 1, log.strip()[-300:])
    started, log, seen_after, stop_after, rc = case("gate-off-absent", None, goal, seen, gate="off")
    check("autostart gate off + STOP absent, lock free + open goal -> no start", (not started) and rc == 0, log.strip()[-200:])
    started, log, seen_after, stop_after, rc = case("gate-false", None, goal, "", gate="real", autonomy_loop="false")
    check("the real slack-gates.sh, AUTONOMY_LOOP=false -> no start", (not started) and rc == 0
          and "its autostart gate is off" in log, log.strip()[-300:])
    started, log, seen_after, stop_after, rc = case("gate-true", None, goal, seen, gate="real", autonomy_loop="true")
    check("the real slack-gates.sh, AUTONOMY_LOOP=true -> start", started and rc == 0, log.strip()[-200:])

    # PLANTED CONTROLS: the watcher as it was on each point restarts the loop where the cases above say it must not
    src = read(watch)
    tmp = tempfile.mkdtemp(prefix="goal-watch-planted-")
    for label, old, new, kind in (
            ("takes an empty STOP for the loop's own", '"") echo empty ;;', '"") echo own ;;', "empty"),
            ("does not read the autostart gate", 'gate=$(bash "${SLACK_GATES_BIN}" loop 2>/dev/null)', "gate=on", "gate")):
        planted = os.path.join(tmp, "goal-watch-%s.sh" % kind)
        with open(planted, "w") as f:
            f.write(src.replace(old, new))
        if src.count(old) != 1:
            check("PLANTED CONTROL: a watcher that %s could be built" % label, False, "the line %r is not in goal-watch.sh once" % old)
            continue
        if kind == "empty":
            started, log, seen_after, stop_after, rc = case("planted-empty", "", goal, "", watcher=planted)
        else:
            started, log, seen_after, stop_after, rc = case("planted-gate", "loop no-open-goal x\n", goal, "", gate="off",
                                                            watcher=planted)
        check("PLANTED CONTROL: a watcher that %s restarts the loop, which the case above refuses" % label, started,
              log.strip()[-200:])
    shutil.rmtree(tmp, ignore_errors=True)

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
