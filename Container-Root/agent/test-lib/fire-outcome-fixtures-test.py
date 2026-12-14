#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""fire-outcome-fixtures-test.py - offline test of fire-outcome.sh and fire-transcript.py on the G133 fixtures (the fire
timeouts fix: loop.sh writes claude's --output-format stream-json record into fire-N.jsonl and fire-transcript.py reduces it to
the plain fire-N.out; fire-outcome.sh reduces a stream record handed over directly the same way). Each fixture under
test-lib/fixtures/fire-outcome/ is classified as the plain-text .out was before the change:

    plain.out                rc 0    ok
    stream-ok.out            rc 0    ok                           (reduced text holds the result event's text)
    stream-apierror.out      rc 0    no-credentials <complaint>   (the API Error text of a credentials failure)
    stream-cut.out           rc 124  timeout exit status 124      (a record cut mid-JSON like a killed fire; the reduction says
                                                                  TRANSCRIPT CUT and keeps the last steps)
    stream-ignored-rule.out  rc 0    ok ignored-rule "Bash(kubectl get:*)"  (claude's plain Ignoring line precedes the stream)

Stdlib only, `python3 -I`; bash via subprocess (kb-0194).

    python3 -I test-lib/fire-outcome-fixtures-test.py [--agent-dir /aws-do-agent/Container-Root/agent]

Prints one PASS/FAIL line per check and `VERDICT PASS|FAIL n/m checks`; exit 0 only on PASS.
"""
import argparse
import os
import subprocess
import sys
import tempfile

RESULTS = []
# name -> (claude exit status handed to fire-outcome.sh, the outcome wanted, a prefix match?, text the reduction must hold)
FIXTURES = {
    "plain.out": ("0", "ok", False, None),
    "stream-ok.out": ("0", "ok", False, "Done: records saved, notes line appended."),
    "stream-apierror.out": ("0", "no-credentials ", True, "API Error: Could not load AWS credentials from any providers"),
    "stream-cut.out": ("124", "timeout exit status 124", False, "TRANSCRIPT CUT before the result event"),
    "stream-ignored-rule.out": ("0", 'ok ignored-rule "Bash(kubectl get:*)"', False, 'Ignoring --allowedTools rule "Bash(kubectl get:*)"'),
}


def check(name, ok, detail=""):
    RESULTS.append((name, bool(ok)))
    print("%s %s%s" % ("PASS" if ok else "FAIL", name, (" - " + detail) if detail else ""))
    return ok


def main():
    ap = argparse.ArgumentParser()
    here = os.path.dirname(os.path.abspath(__file__))
    ap.add_argument("--agent-dir", default=os.path.dirname(here))
    a = ap.parse_args()
    outcome = os.path.join(a.agent_dir, "fire-outcome.sh")
    transcript = os.path.join(a.agent_dir, "fire-transcript.py")
    fx = os.path.join(here, "fixtures", "fire-outcome")
    check("0 fire-outcome.sh and fire-transcript.py exist, bash -n / py_compile pass",
          os.path.exists(outcome) and os.path.exists(transcript)
          and subprocess.run(["bash", "-n", outcome], capture_output=True).returncode == 0
          and subprocess.run([sys.executable, "-I", "-B", "-c", "import sys; compile(open(sys.argv[1]).read(), sys.argv[1], 'exec')", transcript],
                             capture_output=True).returncode == 0)
    for name, (rc, want, prefix, want_text) in FIXTURES.items():
        p = os.path.join(fx, name)
        if not check("%s fixture present" % name, os.path.exists(p), p):
            continue
        with open(p, "rb") as f:
            head = f.read(8)
        json_first = name in ("stream-ok.out", "stream-apierror.out", "stream-cut.out")
        check("%s first bytes %s" % (name, "are a JSON event" if json_first else ("are claude's plain Ignoring line printed before the stream" if name == "stream-ignored-rule.out" else "are plain text")),
              head.startswith(b'{"type"') == json_first and (name != "stream-ignored-rule.out" or head.startswith(b"Ignoring")), repr(head))
        r = subprocess.run(["bash", outcome, p, rc], capture_output=True, text=True)
        got = (r.stdout or "").strip()
        ok = got.startswith(want) if prefix else got == want
        check("%s rc=%s -> %s" % (name, rc, want.strip()), r.returncode == 0 and ok, "got: %s" % got[:160])
        if want_text is not None:
            with tempfile.TemporaryDirectory() as d:
                t = subprocess.run([sys.executable, "-I", "-B", transcript, p], capture_output=True, text=True, cwd=d)
            text = t.stdout or ""
            check("%s reduces to a non-empty plain transcript holding %r" % (name, want_text[:48]),
                  t.returncode == 0 and text.strip() and want_text in text and not text.lstrip().startswith('{"type":"result"'),
                  "rc=%d head: %s" % (t.returncode, text.strip()[:120].replace("\n", " | ")))
    with open(os.path.join(fx, "plain.out"), encoding="utf-8") as f:
        plain = f.read()
    check("plain.out is passed through untouched by the classification (no reduction of a plain file)", "The fire finished" in plain)
    ok = sum(1 for _n, r in RESULTS if r)
    print("VERDICT %s %d/%d checks" % ("PASS" if ok == len(RESULTS) else "FAIL", ok, len(RESULTS)))
    return 0 if ok == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
