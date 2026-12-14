#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Host-side test of run_backtests.py's commands: nothing a container chooses reaches a shell on this host.

run_backtests.py runs on the harness host and reads the names of the session transcripts from the agent container
(a file name there is the agent's to choose). Each command it runs must reach its program as a list of words, never as
a shell command line. Stdlib only, `python3 -I`, nothing live touched: a temporary directory holds a fake docker and a
fake curl on PATH (the fake docker records every call's words as one JSON line and answers as the agent container
would), a one-case catalog, and the run's output folder. The runner is run with time.sleep a no-op and a clock that
advances one second a call, so its waits end at once.

PLANTED: the container's transcript directory lists one file whose name carries shell syntax,
/root/.claude/projects/-wd/a;touch PLANTED-HOST-SHELL;.jsonl. Each check FAILS if the property is removed:
  1. the run ends and writes its record for the case (the planted transcript is the case's: its prompt and answer)
  2. no file PLANTED-HOST-SHELL appears in the run's working directory: no host shell read the name
  3. the planted name reached docker as one word, the last of the grep -c of the /clear check and of the cat of the
     transcript, each with a -- before it (a name starting with - is not an option)
CONTROL: --script <an older run_backtests.py> runs the same checks against that copy; the copy that built its commands
as shell lines fails check 2.
Exit 0 = every check passed, 1 = a check failed.

    python3 -I tools/backtests/test_run_backtests.py [--script PATH] [--keep]
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PLANTED = "/root/.claude/projects/-wd/a;touch PLANTED-HOST-SHELL;.jsonl"
PROMPT = "the planted prompt of the one case"

FAKE_DOCKER = r"""#!/bin/bash
# fake docker: one JSON line per call with its words, and the agent container's answers
python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@" >> "__T__/calls.jsonl"
[ "$1" == "exec" ] || exit 0
shift 2
case "$1" in
	sh)
		# the transcript listing: empty the first time (before the /clear), then the planted file
		if [ -e "__T__/listed" ]; then printf '%s\n' "1700000000 10 __PLANTED__"; else : > "__T__/listed"; fi ;;
	grep)
		if [ "$2" == "-c" ]; then echo 1; else printf '%s\n' "__PLANTED__"; fi ;;
	cat)
		printf '%s\n' '{"type": "user", "timestamp": "2100-01-01T00:00:00", "message": {"content": "__PROMPT__"}}'
		printf '%s\n' '{"type": "assistant", "timestamp": "2100-01-01T00:00:01", "message": {"content": [{"type": "text", "text": "the planted answer"}]}}' ;;
	tmux)
		[ "$2" == "capture-pane" ] && printf '%s\n' "❯ " ;;
esac
exit 0
"""

FAKE_CURL = r"""#!/bin/bash
# fake curl: the chat page's /state (at its prompt) and /send (typed)
for A in "$@"; do
	case "${A}" in
		*/state) echo '{"screen": "prompt"}'; exit 0 ;;
		*/send) cat > /dev/null; echo '{"sent": true}'; exit 0 ;;
	esac
done
exit 0
"""

# the runner under test, with its waits made instant: time.sleep does nothing and the clock advances one second a call
RUNNER = r"""
import runpy, sys, time
clock = [1000000000.0]
def fake_time():
    clock[0] += 1.0
    return clock[0]
time.sleep = lambda *a, **k: None
time.time = fake_time
script = sys.argv[1]
sys.argv = [script] + sys.argv[2:]
runpy.run_path(script, run_name="__main__")
"""


def write(path, text, mode=0o700):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(path, mode)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--script", default=os.path.join(HERE, "run_backtests.py"), help="the runner to test")
    ap.add_argument("--keep", action="store_true", help="keep the temporary directory")
    args = ap.parse_args(argv)
    t = tempfile.mkdtemp(prefix="test-run-backtests-")
    failures = []

    def check(ok, what):
        print(("PASS " if ok else "FAIL ") + what)
        if not ok:
            failures.append(what)

    try:
        fbin, work, out = (os.path.join(t, n) for n in ("bin", "work", "out"))
        for p in (fbin, work):
            os.makedirs(p)
        sub = lambda s: s.replace("__T__", t).replace("__PLANTED__", PLANTED).replace("__PROMPT__", PROMPT)
        write(os.path.join(fbin, "docker"), sub(FAKE_DOCKER))
        write(os.path.join(fbin, "curl"), FAKE_CURL)
        write(os.path.join(t, "runner.py"), RUNNER, 0o600)
        cat = os.path.join(t, "backtests.json")
        write(cat, json.dumps([{"id": "BT-1", "title": "planted", "class": "diagnosis", "prompt": PROMPT}]), 0o600)
        env = dict(os.environ, PATH=fbin + os.pathsep + os.environ.get("PATH", "/usr/bin:/bin"))
        r = subprocess.run([sys.executable, "-I", os.path.join(t, "runner.py"), os.path.abspath(args.script),
                            "test-agent", "18000", cat, out], cwd=work, env=env, capture_output=True, text=True, timeout=120)
        rec_path = os.path.join(out, "BT-1.json")
        rec = json.load(open(rec_path, encoding="utf-8")) if os.path.exists(rec_path) else {}
        check(r.returncode == 0 and rec.get("final") == "the planted answer",
              "1: the run ends (exit %s) and records the planted transcript's answer for the case: %r"
              % (r.returncode, rec.get("final") or (r.stderr or r.stdout)[-300:]))
        check(not os.path.exists(os.path.join(work, "PLANTED-HOST-SHELL")),
              "2: no host shell read the planted transcript name (no PLANTED-HOST-SHELL in the run's working directory)")
        calls = []
        if os.path.exists(os.path.join(t, "calls.jsonl")):
            calls = [json.loads(l) for l in open(os.path.join(t, "calls.jsonl"), encoding="utf-8") if l.strip()]
        grep_c = [c for c in calls if c[2:4] == ["grep", "-c"]]
        cat_calls = [c for c in calls if c[2:3] == ["cat"]]
        one_word = lambda c: c[-1] == PLANTED and "--" in c[:-1]   # the last word, with a -- before it
        check(any(one_word(c) for c in grep_c) and any(one_word(c) for c in cat_calls),
              "3: the planted name reached docker as one word after --, in the /clear check's grep -c and in the cat "
              "of the transcript (%d grep -c, %d cat calls)" % (len(grep_c), len(cat_calls)))
    finally:
        if args.keep:
            print("kept", t)
        else:
            shutil.rmtree(t, ignore_errors=True)
    print("VERDICT %s %d/3" % ("PASS" if not failures else "FAIL", 3 - len(failures)))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
