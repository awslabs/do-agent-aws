#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""fire-deadline-prompt-test.py - offline render test (kb-0198) of loop.sh's fire_deadline (G133, the fire timeouts fix):
the function is cut out of loop.sh and run through `bash -s` with fixture epochs, so the TIME BUDGET sentence both worker
prompts carry (DEADLINE_PROMPT) renders with the kill time, the "<N> s after its start" figure and the persist-by time,
with no unexpanded ${...} left; persist-by = deadline - FIRE_PERSIST_MARGIN (300), or half the budget when the margin would
not fit; the four FIRE_* variables carry the matching epochs and UTC strings; loop.sh passes them into FIRE_ENV and places
${DEADLINE_PROMPT} in both worker prompts (supervisor and serial) and calls fire_deadline for both. Stdlib only, `python3 -I`.

    python3 -I test-lib/fire-deadline-prompt-test.py [--loop /aws-do-agent/Container-Root/agent/loop.sh]

Prints one PASS/FAIL line per check and `VERDICT PASS|FAIL n/m checks`; exit 0 only on PASS.
"""
import argparse
import calendar
import re
import subprocess
import sys
import time

RESULTS = []


def check(name, ok, detail=""):
    RESULTS.append((name, bool(ok)))
    print("%s %s%s" % ("PASS" if ok else "FAIL", name, (" - " + detail) if detail else ""))
    return ok


def utc(epoch):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))


def cut_function(text, name):
    lines = text.splitlines()
    start = next(i for i, l in enumerate(lines) if l.startswith(name + "()"))
    end = next(i for i in range(start, len(lines)) if lines[i] == "}")
    return lines[start:end + 1]


def render(func_lines, begin, timeout, margin):
    script = ["set -u", "AUTONOMY_LOOP_FIRE_TIMEOUT=%d" % timeout, "FIRE_PERSIST_MARGIN=%d" % margin] + func_lines + [
        "fire_deadline %d" % begin,
        'printf \'%s\\n\' "${FIRE_DEADLINE_EPOCH}" "${FIRE_PERSIST_BY_EPOCH}" "${FIRE_DEADLINE_UTC}" "${FIRE_PERSIST_BY_UTC}" "${DEADLINE_PROMPT}"']
    r = subprocess.run(["bash", "-s"], input="\n".join(script) + "\n", capture_output=True, text=True)
    return r.returncode, r.stdout.splitlines(), r.stderr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--loop", default="/aws-do-agent/Container-Root/agent/loop.sh")
    a = ap.parse_args()
    with open(a.loop, encoding="utf-8") as f:
        loop = f.read()
    check("1 loop.sh defines fire_deadline and declares FIRE_PERSIST_MARGIN with the default 300",
          "fire_deadline()" in loop and "FIRE_PERSIST_MARGIN=${FIRE_PERSIST_MARGIN:-300}" in loop)
    func = cut_function(loop, "fire_deadline")
    check("2 the function cut out of loop.sh is syntactically complete (bash -n)",
          subprocess.run(["bash", "-n"], input="\n".join(func) + "\n", capture_output=True, text=True).returncode == 0)

    # ---- fixture A: the shipped budget, 1500 s, margin 300 - a fixed begin epoch so the strings are known
    begin = 1700000000  # 2023-11-14T22:13:20Z
    rc, out, err = render(func, begin, 1500, 300)
    check("3 render A (begin %d, timeout 1500, margin 300): rc 0, no stderr, five lines" % begin, rc == 0 and not err.strip() and len(out) == 5,
          "rc=%d err=%s lines=%d" % (rc, err.strip()[:120], len(out)))
    if len(out) == 5:
        d_ep, p_ep, d_utc, p_utc, prompt = out
        check("4 A: FIRE_DEADLINE_EPOCH = begin + 1500, FIRE_PERSIST_BY_EPOCH = deadline - 300",
              d_ep == str(begin + 1500) and p_ep == str(begin + 1200), "%s %s" % (d_ep, p_ep))
        check("5 A: the UTC strings match the epochs (%s / %s)" % (utc(begin + 1500), utc(begin + 1200)),
              d_utc == utc(begin + 1500) and p_utc == utc(begin + 1200), "%s %s" % (d_utc, p_utc))
        want_head = "TIME BUDGET: this fire is killed at %s (1500 s after its start) and must persist by %s:" % (utc(begin + 1500), utc(begin + 1200))
        check("6 A: DEADLINE_PROMPT starts with the kill time, the 1500 s figure and the persist-by time", prompt.startswith(want_head), prompt[:160])
        check("7 A: the sentence states the rule (records, notes line, goal mark, post before persist-by; a stopped increment ends with the notes line; never a half-written record)",
              all(s in prompt for s in ("records, the notes line, the goal mark and the post land before persist-by",
                                        "ends with the notes line saying where it stopped", "never a half-written record")), prompt[160:420])
        check("8 A: the sentence names the two environment variables a tool can read", "FIRE_DEADLINE_EPOCH" in prompt and "FIRE_PERSIST_BY_EPOCH" in prompt)
        check("9 A: nothing unexpanded - no '${', no '$(' and one line", "${" not in prompt and "$(" not in prompt and "\n" not in prompt)
        check("10 A: the UTC strings in the sentence parse back to the epochs",
              [calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ")) for s in re.findall(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", prompt)] == [begin + 1500, begin + 1200])

    # ---- fixture B: a budget the margin does not fit (200 s): persist-by = begin + half the budget
    rc, out, err = render(func, begin, 200, 300)
    check("11 render B (timeout 200, margin 300): persist-by falls back to begin + 100 (half the budget), deadline = begin + 200",
          rc == 0 and len(out) == 5 and out[0] == str(begin + 200) and out[1] == str(begin + 100) and ("(200 s after its start)" in out[4]),
          "rc=%d out=%s" % (rc, out[:4]))
    # ---- fixture C: the margin exactly equal to the budget is "does not fit" too (persist-by must be after the begin)
    rc, out, err = render(func, begin, 300, 300)
    check("12 render C (timeout 300, margin 300): persist-by = begin + 150, not the begin itself",
          rc == 0 and len(out) == 5 and out[1] == str(begin + 150), "rc=%d out=%s" % (rc, out[:2]))

    # ---- loop.sh wiring: both prompts, both call sites, FIRE_ENV
    check("13 loop.sh places ${DEADLINE_PROMPT} in both worker prompts (supervisor and serial) = 2 occurrences", loop.count("${DEADLINE_PROMPT}") == 2, str(loop.count("${DEADLINE_PROMPT}")))
    check("14 loop.sh calls fire_deadline for the supervisor worker (W_START) and the serial fire (FIRE_START), plus the dry runs",
          'fire_deadline "${W_START[K]}"' in loop and 'fire_deadline "${FIRE_START}"' in loop and loop.count('fire_deadline "$(date +%s)"') == 2,
          "calls=%d" % len(re.findall(r"^\s*fire_deadline ", loop, re.M)))
    check("15 fire_claude passes FIRE_DEADLINE_EPOCH, FIRE_PERSIST_BY_EPOCH, FIRE_DEADLINE_UTC and FIRE_PERSIST_BY_UTC into FIRE_ENV",
          all(('"%s=${%s}"' % (n, n)) in loop for n in ("FIRE_DEADLINE_EPOCH", "FIRE_PERSIST_BY_EPOCH", "FIRE_DEADLINE_UTC", "FIRE_PERSIST_BY_UTC")))
    check("16 both dry-run WOULD FIRE echo lines carry deadline=${FIRE_DEADLINE_UTC} persist_by=${FIRE_PERSIST_BY_UTC}",
          loop.count("deadline=${FIRE_DEADLINE_UTC} persist_by=${FIRE_PERSIST_BY_UTC}") == 4, str(loop.count("deadline=${FIRE_DEADLINE_UTC} persist_by=${FIRE_PERSIST_BY_UTC}")))

    ok = sum(1 for _n, r in RESULTS if r)
    print("VERDICT %s %d/%d checks" % ("PASS" if ok == len(RESULTS) else "FAIL", ok, len(RESULTS)))
    return 0 if ok == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
