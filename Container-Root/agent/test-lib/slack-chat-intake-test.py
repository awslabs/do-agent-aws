#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""slack-chat-intake-test.py - offline stub test of the chat responder's CONTINUOUS INTAKE (slack-chat.sh, G142 2026-11-14):
with SLACK_CHAT_INTAKE_BACKGROUND=true (the default) slack-watch.sh runs every SLACK_CHAT_POLL_INTERVAL in a background
subshell even while a model call is answering, so a message that arrives mid-answer reaches inbox.jsonl within the poll
interval instead of after the running answer (before this change the one serial process fetched nothing while it answered:
pickup lags of 1059-1293 s on 2026-11-14, /wd/loop/slack-comms/FINDINGS.md).

Stdlib only, `python3 -I`, nothing live touched: the responder runs in a temp SLACK_DIR with a fake slack-watch.sh (its first
call appends message 1; once the fake claude has started answering it appends message 2 - ANOTHER thread - and message 3 -
the SAME thread as message 1 - and records the time; it raises the STOP flag once they landed and the inbox is empty; every
call records its time), a fake claude (records its start and end per message ts, sleeps SLEEP s = several poll intervals,
posts ONE answer through a fake slack-post.sh), a fake slack-post.sh and a fake agent-status.sh. The caller's SLACK_BOT_TOKEN
never reaches the responder (every SLACK_* variable of the caller's environment is dropped); the acknowledgment scenarios
plant a non-secret one (PLANTED_TOKEN) for the fake curl to follow. Scenarios (poll interval 1 s, the fake answer
4 s; 3 messages in 2 threads since the G142 part 3 dispatcher, fire 3264):
  A  background intake on (default), SLACK_CHAT_MAX_SESSIONS default: message 2 is in the inbox within 2 poll intervals of
     the answer's start, the watch ran at least 3 times while the answer ran, all 3 messages answered; the dispatcher answers
     THREADS IN PARALLEL (message 2's answer starts before message 1's ends) and a thread SERIALLY (message 3's answer starts
     only after message 1's ended), CHAT INTAKE line logged, chat-intake.last written, the intake subshell is gone after exit
  B  SLACK_CHAT_INTAKE_BACKGROUND=false: no intake subshell (no CHAT INTAKE line), yet the dispatcher's main loop still runs
     the watch between its passes while a job answers - message 2 reaches the inbox before message 1's answer ended (the
     switch-off no longer reproduces the serial blocking of the shipped copy; that is scenario C's job)
  D  SLACK_CHAT_MAX_SESSIONS=1: one answer at a time - no two answers overlap (message 2's starts only after message 1's
     ended), all 3 answered, message 2 still fetched during the answer - the controlled pair of scenario A's parallelism
  C  --before <shipped slack-chat.sh> (default /agent/slack-chat.sh; skipped when absent): fixture A through the shipped
     copy = messages 2 and 3 appended after the answer ended, answered serially, no CHAT INTAKE line - the pair with A
  R  RESTART (G142 part 4, fire 3268): message 1 alone; the responder is KILLED with its whole process group (SIGKILL, as a
     container or harness restart does) once the fake claude has started answering - the model call dies with the daemon,
     chat.log holds the CHAT MSG line and no CHAT MODEL / CHAT REPLY line for it (the cut-answer shape), the inbox line stays;
     a second start logs exactly one CHAT RESUME line (model=cut), writes the chat/<channel>-<ts>.resumed marker and answers
     the line once more; cut a second time, the third start logs CHAT RESUME-SKIP (resumed once already) and still answers
     it; in the end ONE post, processed.jsonl holds the line once, the inbox is empty
  C-R the shipped copy through the same cut: it re-answers the line (one post) with NO CHAT RESUME line - silently - the pair
  E   the acknowledgment, reply form: one "Got it" thread reply per message through slack-post.sh, never twice, none for the
      bot's own line, no reactions.add call
  E2  the reaction form: reactions.add eyes per message and white_check_mark once its answer landed; the fake curl records
      every command-line word and its stdin, and fails a call whose command line carries the planted token - each call must
      read the token's Authorization header from stdin (curl -K -), as slack-post.sh and slack-watch.sh send it
  E3  the reaction form with the post gate off (SLACK_POST_ENABLED=false): nothing is acknowledged - no reactions.add call,
      no acks.jsonl line - since a reaction is a write to Slack and follows the gate slack-post.sh keeps for every post
Exit 0 = every check passed, 1 = a check failed.

    python3 -I test-lib/slack-chat-intake-test.py [--agent-dir DIR] [--before PATH] [--keep]
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

CH = "C0FIXTURE"
T = "1794500000.000100"       # thread of message 1
T2 = "1794400000.000500"      # thread of message 2 (another conversation: never covered by the answer to message 1)
M1, M2 = "1794500010.000001", "1794500020.000002"
M3 = "1794500030.000003"       # a follow-up in the thread of message 1 (T), arriving while message 1 is being answered
MB = "1794500010.000009"       # the bot's own line in the thread of message 1 (scenario E: never acknowledged)
ALEX, BOT = "U0ALEX", "UBOT"
POLL = 1
SLEEP = 4

FAKE_WATCH = """#!/bin/bash
# fake slack-watch.sh (offline test): call 1 appends message 1; once the fake claude is answering (marker) append messages 2
# (another thread) and 3 (the thread of message 1) ONCE and record the time; raise the STOP flag once they landed and the
# inbox is empty; record every call's time
date +%s.%N >> "__FAKE__/watch-calls.txt"
if [ ! -f "__FAKE__/m1-appended" ]; then
	touch "__FAKE__/m1-appended"
	cat "__FAKE__/m1.jsonl" >> "__SLACK_DIR__/inbox.jsonl"
	exit 0
fi
if [ -f "__FAKE__/answering" ] && [ ! -f "__FAKE__/m2-appended-at" ]; then
	cat "__FAKE__/m2.jsonl" "__FAKE__/m3.jsonl" >> "__SLACK_DIR__/inbox.jsonl"
	date +%s.%N > "__FAKE__/m2-appended-at"
	exit 0
fi
if [ -f "__FAKE__/m2-appended-at" ] && [ ! -s "__SLACK_DIR__/inbox.jsonl" ]; then
	touch "__SLACK_DIR__/chat.STOP"
fi
exit 0
"""

FAKE_WATCH_R = """#!/bin/bash
# fake slack-watch.sh (restart scenario): call 1 appends message 1; nothing else ever arrives - the restart is the event under
# test; once an answer landed (a post exists) and the inbox is empty, raise the STOP flag; record every call's time
date +%s.%N >> "__FAKE__/watch-calls.txt"
if [ ! -f "__FAKE__/m1-appended" ]; then
	touch "__FAKE__/m1-appended"
	cat "__FAKE__/m1.jsonl" >> "__SLACK_DIR__/inbox.jsonl"
	exit 0
fi
if [ -s "__FAKE__/posts.jsonl" ] && [ ! -s "__SLACK_DIR__/inbox.jsonl" ]; then
	touch "__SLACK_DIR__/chat.STOP"
fi
exit 0
"""

FAKE_POST = """#!/bin/bash
# fake slack-post.sh (offline test): records the post as one JSON line, writes the landed ts into SLACK_POST_RECORD as the
# real script does, prints the ts; never refuses
NODE=${NODE_BIN:-/usr/local/bin/node}
[ -x "${NODE}" ] || NODE=$(command -v node)
N=$(grep -c . "__FAKE__/posts.jsonl" 2>/dev/null)
TS=$(printf '1794600000.%06d' "$(( ${N:-0} + 1 ))")
"${NODE}" -e 'const [out, ch, text, th, ts, at] = process.argv.slice(1); require("fs").appendFileSync(out, JSON.stringify({ts: ts, channel: ch, thread_ts: th, text: text, at: Number(at)}) + "\\n");' "__FAKE__/posts.jsonl" "$1" "$2" "${3:-}" "${TS}" "$(date +%s.%N)"
[ -n "${SLACK_POST_RECORD}" ] && echo "${TS}" >> "${SLACK_POST_RECORD}"
echo "Posted and read-back verified channel=$1 ts=${TS}"
exit 0
"""

FAKE_CLAUDE = """#!/bin/bash
# fake claude (offline test): records its start per message ts (start-<ts>; 'answering' = the first start = the answer to
# message 1), sleeps SLEEP s as a long answer would, posts ONE answer through the fake slack-post.sh in the thread the prompt
# names, records its end per ts (end-<ts>; 'answered' = the first end). Parallel jobs key their records by ts, never by count.
PROMPT=$(cat)
HEAD_LINE=$(printf '%s\\n' "${PROMPT}" | grep -m1 '^MESSAGE: ts=')
TS=$(printf '%s\\n' "${HEAD_LINE}" | sed -n 's/^MESSAGE: ts=\\([0-9.]*\\) .*/\\1/p')
CHAN=$(printf '%s\\n' "${HEAD_LINE}" | sed -n 's/.* channel=\\([^ ]*\\) .*/\\1/p')
RT=$(printf '%s\\n' "${HEAD_LINE}" | sed -n 's/.* reply_thread=\\([^ ]*\\).*/\\1/p')
printf '%s' "${PROMPT}" > "__FAKE__/prompt-${TS:-none}.txt"
echo "$$" > "__FAKE__/claude-pid-${TS:-none}"
date +%s.%N > "__FAKE__/start-${TS:-none}"
[ -f "__FAKE__/answering" ] || date +%s.%N > "__FAKE__/answering"
sleep "$(cat "__FAKE__/sleep")"
TEXT="fake answer to ts=${TS}"
if [ -n "${RT}" ] && [ "${RT}" != "none" ]; then
	"__POST__" "${CHAN}" "${TEXT}" "${RT}"
else
	"__POST__" "${CHAN}" "${TEXT}"
fi
date +%s.%N > "__FAKE__/end-${TS:-none}"
[ -f "__FAKE__/answered" ] || date +%s.%N > "__FAKE__/answered"
"""

FAKE_STATUS = """#!/bin/bash
echo "STATUS fixture (offline test)"
"""

FAKE_CURL = """#!/bin/bash
# fake curl (acknowledgment scenarios, G144): the responder's only curl calls are ack_new / ack_done (reactions.add). Every
# call is recorded as one JSON line - its time, EVERY word of its command line as curl got it, and what it read on stdin -
# and answered as Slack would. Like the real curl it reads stdin only for a config given there (-K - or --config -), so it
# never eats the lines the responder's loop reads from the same pipe. A call whose command line carries the planted bot
# token fails (exit 2): every local user can read a command line in ps. A call without the token's Authorization header in
# that config is not_authed, as at Slack
NODE=${NODE_BIN:-/usr/local/bin/node}
[ -x "${NODE}" ] || NODE=$(command -v node)
CONFIG=""
PREV=""
for A in "$@"; do
	if [ "${A}" = "-K-" ] || { [ "${A}" = "-" ] && { [ "${PREV}" = "-K" ] || [ "${PREV}" = "--config" ]; }; }; then
		CONFIG=$(cat)
	fi
	PREV=${A}
done
VERDICT=$(FAKE_TOKEN="__TOKEN__" FAKE_CONFIG="${CONFIG}" "${NODE}" -e '
const [out, at, ...argv] = process.argv.slice(1);
const token = process.env.FAKE_TOKEN, config = process.env.FAKE_CONFIG || "";
const header = config.split("\\n").some(l => l.trim() === "header = \\"Authorization: Bearer " + token + "\\"");
const verdict = argv.some(w => w.includes(token)) ? "token-on-command-line" : header ? "ok" : "not_authed";
require("fs").appendFileSync(out, JSON.stringify({at: Number(at), argv: argv, stdin: config, verdict: verdict}) + "\\n");
process.stdout.write(verdict);' "__FAKE__/curl-calls.jsonl" "$(date +%s.%N)" "$@")
case "${VERDICT}" in
ok) echo '{"ok":true}' ;;
token-on-command-line) echo "curl (fake): the bot token is a word of the command line" >&2; exit 2 ;;
*) echo '{"ok":false,"error":"not_authed"}' ;;
esac
"""

# the bot token the acknowledgment scenarios plant (not a secret, and not the shape of a real token): the fake curl reports
# where it travels - on the command line (a failure) or in the config on stdin (slack-post.sh's rule)
PLANTED_TOKEN = "xoxb-planted-not-a-secret-ack-test"


def msg(ts, user, text, thread):
    return {"ts": ts, "channel": CH, "user": user, "text": text, "thread_ts": thread}


def write_exec(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(path, 0o700)   # a stub inside this run's mkdtemp directory: the owner runs it, nobody else needs to


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def fnum(path):
    t = read(path).strip()
    try:
        return float(t)
    except ValueError:
        return None


def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def run_scenario(script, env_extra=None, keep=False, label="x", ack=None):
    """ack=None: the acknowledgment is OFF (SLACK_CHAT_ACK=off) - the intake / parallelism scenarios. ack="reply" | "reaction"
    (scenario E, G144): SLACK_CHAT_ACK=auto, a planted bot token (PLANTED_TOKEN), a fake curl on PATH records every
    reactions.add call with its whole command line and stdin, the bot's own line sits in the inbox beside message 1, and with
    ack="reaction" a scopes fixture carries reactions:write (else none: the reply form)."""
    d = tempfile.mkdtemp(prefix="slack-chat-intake-%s-" % label)
    slack, fake, loop, work = (os.path.join(d, n) for n in ("slack", "fake", "loop", "work"))
    for p in (slack, fake, loop, work):
        os.makedirs(p)
    with open(os.path.join(fake, "m1.jsonl"), "w", encoding="utf-8") as f:
        f.write(json.dumps(msg(M1, ALEX, "how is the HyperPod cluster doing?", T)) + "\n")
        if ack:
            f.write(json.dumps(msg(MB, BOT, "an earlier post of the bot itself in the thread", T)) + "\n")
    with open(os.path.join(fake, "m2.jsonl"), "w", encoding="utf-8") as f:
        f.write(json.dumps(msg(M2, ALEX, "and the Nemotron endpoint?", T2)) + "\n")
    with open(os.path.join(fake, "m3.jsonl"), "w", encoding="utf-8") as f:
        f.write(json.dumps(msg(M3, ALEX, "also, how many nodes does it have now?", T)) + "\n")
    with open(os.path.join(fake, "sleep"), "w", encoding="utf-8") as f:
        f.write("%d\n" % SLEEP)
    with open(os.path.join(slack, "identity"), "w", encoding="utf-8") as f:
        f.write("bot_id=B0FAKE user_id=%s team_id=T0FAKE\n" % BOT)
    goals = os.path.join(d, "GOALS.md")
    with open(goals, "w", encoding="utf-8") as f:
        f.write("# Goals\n\n- [ ] Monitor the HyperPod cluster (from Slack %s %s)\n" % (CH, T))
    post, claude, watch, status = (os.path.join(fake, n) for n in ("slack-post.sh", "claude", "slack-watch.sh", "agent-status.sh"))

    def sub(t):
        return t.replace("__FAKE__", fake).replace("__SLACK_DIR__", slack).replace("__POST__", post).replace("__TOKEN__", PLANTED_TOKEN)
    write_exec(watch, sub(FAKE_WATCH))
    write_exec(post, sub(FAKE_POST))
    write_exec(claude, sub(FAKE_CLAUDE))
    write_exec(status, FAKE_STATUS)
    env = {k: v for k, v in os.environ.items()
           if not (k.startswith("SLACK_") or k.startswith("AUTONOMY_LOOP") or k in ("CLAUDE_BIN", "AGENT_STATUS_BIN", "GOALS_ADD_CMD", "IS_SANDBOX"))}
    env.update({
        "SLACK_DIR": slack, "SLACK_CHAT_ENABLED": "true", "SLACK_POST_ENABLED": "true", "SLACK_CHANNELS": CH,
        "SLACK_CHAT_POLL_INTERVAL": str(POLL), "SLACK_CHAT_TIMEOUT": "60", "SLACK_CHAT_ACK": "off",
        "SLACK_WATCH_BIN": watch, "SLACK_POST_BIN": post, "SLACK_POST_CMD": post, "GOALS_ADD_CMD": os.path.join(fake, "goals-add.sh"),
        "CLAUDE_BIN": claude, "AGENT_STATUS_BIN": status,
        "AUTONOMY_LOOP_DIR": loop, "AUTONOMY_LOOP_GOALS": goals, "AUTONOMY_LOOP_WORKDIR": work,
    })
    if ack:
        fbin = os.path.join(fake, "bin")
        os.makedirs(fbin)
        write_exec(os.path.join(fbin, "curl"), sub(FAKE_CURL))
        env["PATH"] = fbin + os.pathsep + env.get("PATH", "/usr/bin:/bin")
        env["SLACK_CHAT_ACK"] = "auto"
        env["SLACK_BOT_TOKEN"] = PLANTED_TOKEN
        if ack == "reaction":
            with open(os.path.join(slack, "scopes"), "w", encoding="utf-8") as f:
                f.write("chat:write,channels:history,reactions:write\n")
    env.update(env_extra or {})
    t0 = time.time()
    try:
        r = subprocess.run(["bash", script], capture_output=True, text=True, env=env, timeout=150)
        rc, out = r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired as e:
        rc, out = -1, ((e.stdout or "") if isinstance(e.stdout, str) else "") + "\nTIMEOUT after 150 s"
    log = read(os.path.join(slack, "chat.log"))
    start, end, m2_at = fnum(os.path.join(fake, "answering")), fnum(os.path.join(fake, "answered")), fnum(os.path.join(fake, "m2-appended-at"))
    calls = [float(x) for x in read(os.path.join(fake, "watch-calls.txt")).split() if re.match(r"^[0-9.]+$", x)]
    intake_pid = re.search(r"CHAT INTAKE background watch every \d+s \(pid (\d+)\)", log)
    starts = {ts: fnum(os.path.join(fake, "start-" + ts)) for ts in (M1, M2, M3)}
    ends = {ts: fnum(os.path.join(fake, "end-" + ts)) for ts in (M1, M2, M3)}

    def overlap(x, y):
        # True when the answers to x and y ran at the same time for a moment (both intervals known)
        if None in (starts[x], ends[x], starts[y], ends[y]):
            return None
        return starts[x] < ends[y] and starts[y] < ends[x]
    res = {
        "dir": d, "rc": rc, "seconds": round(time.time() - t0, 1), "out": out, "log": log,
        "start": start, "end": end, "m2_at": m2_at, "starts": starts, "ends": ends,
        "m2_start_after_m1_end": (round(starts[M2] - ends[M1], 2) if (starts[M2] and ends[M1]) else None),
        "m3_start_after_m1_end": (round(starts[M3] - ends[M1], 2) if (starts[M3] and ends[M1]) else None),
        "overlap_12": overlap(M1, M2), "overlap_13": overlap(M1, M3), "overlap_23": overlap(M2, M3),
        "m2_after_start": (round(m2_at - start, 2) if (m2_at and start) else None),
        "m2_after_end": (round(m2_at - end, 2) if (m2_at and end) else None),
        "calls_during_answer": (sum(1 for c in calls if start and end and start <= c <= end) if calls else 0),
        "calls": len(calls),
        "model": re.findall(r" CHAT MODEL ts=([0-9.]+) rc=(\d+) duration=\d+s posted=(\w+)", log),
        "msgs": re.findall(r" CHAT MSG ts=([0-9.]+) ", log),
        "intake_line": intake_pid is not None,
        "intake_pid": int(intake_pid.group(1)) if intake_pid else None,
        "intake_last": read(os.path.join(slack, "chat-intake.last")).strip(),
        "processed": [json.loads(l) for l in read(os.path.join(slack, "processed.jsonl")).splitlines() if l.strip()],
        "inbox": [l for l in read(os.path.join(slack, "inbox.jsonl")).splitlines() if l.strip()],
    }
    all_posts = [json.loads(l) for l in read(os.path.join(fake, "posts.jsonl")).splitlines() if l.strip()]
    # the answers (every scenario) apart from the acknowledgment replies (scenario E, reply form)
    res["posts"] = [p for p in all_posts if not p["text"].startswith("Got it ")]
    res["ack_posts"] = [p for p in all_posts if p["text"].startswith("Got it ")]
    res["acks"] = [json.loads(l) for l in read(os.path.join(slack, "acks.jsonl")).splitlines() if l.strip()]
    res["ack_lines"] = re.findall(r" CHAT ACK ts=([0-9.]+) channel=(\S+) form=(\w+) ahead=(\d+)", log)
    res["ack_failed_lines"] = len(re.findall(r" CHAT ACK FAILED ", log))
    res["ack_done_lines"] = re.findall(r" CHAT ACK DONE ts=([0-9.]+) channel=(\S+) reaction=(\w+)", log)
    curl = []
    for l in read(os.path.join(fake, "curl-calls.jsonl")).splitlines():
        try:
            curl.append(json.loads(l))
        except ValueError:
            pass
    # each call: its time, every command-line word, the URL among them, the --data-urlencode fields, what it read on stdin
    # and the fake's verdict (ok | not_authed | token-on-command-line)
    res["curl_calls"] = [{"at": float(c.get("at") or 0), "argv": c.get("argv") or [], "stdin": c.get("stdin") or "", "verdict": c.get("verdict"),
                          "url": next((w for w in c.get("argv") or [] if re.match(r"^https?://", w)), ""),
                          "data": " ".join(w for p, w in zip([""] + (c.get("argv") or []), c.get("argv") or []) if p == "--data-urlencode")}
                         for c in curl]
    res["reactions"] = [(re.search(r"timestamp=(\S+)", c["data"]).group(1) if re.search(r"timestamp=(\S+)", c["data"]) else "",
                         re.search(r"name=(\S+)", c["data"]).group(1) if re.search(r"name=(\S+)", c["data"]) else "")
                        for c in res["curl_calls"] if c["url"].endswith("/reactions.add")]
    res["arrival_m1"] = calls[0] if calls else None
    res["ack_at"] = {}
    for p in res["ack_posts"]:
        res["ack_at"].setdefault(p["thread_ts"], p.get("at"))
    for c in res["curl_calls"]:
        m = re.search(r"timestamp=(\S+)", c["data"])
        if m and "name=eyes" in c["data"]:
            res["ack_at"].setdefault(m.group(1), c["at"])
    # the reply form acknowledges a thread's follow-up (message 3, thread T) with a second "Got it" post in the SAME thread, so
    # per thread the posting times are kept in order: [0] = message 1's acknowledgment, [1] = message 3's
    res["ack_at_thread"] = {}
    for p in sorted(res["ack_posts"], key=lambda q: q.get("at") or 0):
        res["ack_at_thread"].setdefault(p["thread_ts"], []).append(p.get("at"))
    res["intake_alive_after"] = pid_alive(res["intake_pid"]) if res["intake_pid"] else False
    if not keep:
        shutil.rmtree(d, ignore_errors=True)
        res["dir"] = "(removed; --keep keeps it)"
    return res


def run_restart_scenario(script, cuts=1, keep=False, label="R"):
    """Scenario R: message 1 alone. `cuts` times: start the responder, wait until the fake claude has started answering message 1
    (its start-<ts> record exists, so the CHAT MSG line is already logged - it precedes the model call), then kill the WHOLE
    process group with SIGKILL as a container or harness restart does (daemon, intake subshell, job subshell and model call
    die together: no CHAT MODEL, no CHAT REPLY, the inbox line stays). Then start it once more with a short fake answer and let
    it run to the STOP flag (raised by the fake watch once a post landed and the inbox is empty). Each phase waits for its own
    start record. Returns the whole chat.log, the posts, the .resumed markers and the per-phase facts."""
    d = tempfile.mkdtemp(prefix="slack-chat-restart-%s-" % label)
    slack, fake, loop, work = (os.path.join(d, n) for n in ("slack", "fake", "loop", "work"))
    for p in (slack, fake, loop, work):
        os.makedirs(p)
    with open(os.path.join(fake, "m1.jsonl"), "w", encoding="utf-8") as f:
        f.write(json.dumps(msg(M1, ALEX, "how is the HyperPod cluster doing?", T)) + "\n")
    with open(os.path.join(slack, "identity"), "w", encoding="utf-8") as f:
        f.write("bot_id=B0FAKE user_id=%s team_id=T0FAKE\n" % BOT)
    goals = os.path.join(d, "GOALS.md")
    with open(goals, "w", encoding="utf-8") as f:
        f.write("# Goals\n\n- [ ] Monitor the HyperPod cluster (from Slack %s %s)\n" % (CH, T))
    post, claude, watch, status = (os.path.join(fake, n) for n in ("slack-post.sh", "claude", "slack-watch.sh", "agent-status.sh"))

    def sub(t):
        return t.replace("__FAKE__", fake).replace("__SLACK_DIR__", slack).replace("__POST__", post)
    write_exec(watch, sub(FAKE_WATCH_R))
    write_exec(post, sub(FAKE_POST))
    write_exec(claude, sub(FAKE_CLAUDE))
    write_exec(status, FAKE_STATUS)
    env = {k: v for k, v in os.environ.items()
           if not (k.startswith("SLACK_") or k.startswith("AUTONOMY_LOOP") or k in ("CLAUDE_BIN", "AGENT_STATUS_BIN", "GOALS_ADD_CMD", "IS_SANDBOX"))}
    env.update({
        "SLACK_DIR": slack, "SLACK_CHAT_ENABLED": "true", "SLACK_POST_ENABLED": "true", "SLACK_CHANNELS": CH,
        "SLACK_CHAT_POLL_INTERVAL": str(POLL), "SLACK_CHAT_TIMEOUT": "60",
        # the acknowledgment is OFF here as in run_scenario(ack=None): R counts the posts of the ANSWER (nothing posted after a
        # cut, one post in the end); with the default auto the reply-form "Got it" line is a post too and the counts read 1 and 2
        # (fire 3282 full run: FAIL R x3, posts_after 1 after each cut, 2 posts in the thread). The acknowledgment across a
        # restart (never twice, acks.jsonl) is scenario E's record and a check of its own, not of R.
        "SLACK_CHAT_ACK": "off",
        "SLACK_WATCH_BIN": watch, "SLACK_POST_BIN": post, "SLACK_POST_CMD": post, "GOALS_ADD_CMD": os.path.join(fake, "goals-add.sh"),
        "CLAUDE_BIN": claude, "AGENT_STATUS_BIN": status,
        "AUTONOMY_LOOP_DIR": loop, "AUTONOMY_LOOP_GOALS": goals, "AUTONOMY_LOOP_WORKDIR": work,
    })
    chat_log, inbox, start_rec = os.path.join(slack, "chat.log"), os.path.join(slack, "inbox.jsonl"), os.path.join(fake, "start-" + M1)

    def set_sleep(n):
        with open(os.path.join(fake, "sleep"), "w", encoding="utf-8") as f:
            f.write("%d\n" % n)
        for p in (start_rec, os.path.join(fake, "answering")):
            if os.path.exists(p):
                os.remove(p)

    def inbox_lines():
        return [l for l in read(inbox).splitlines() if l.strip()]

    def log_for(ts):
        return [l for l in read(chat_log).splitlines() if " ts=" + ts in l]
    phases = []
    for i in range(cuts):
        set_sleep(30)
        out = open(os.path.join(d, "cut%d.out" % (i + 1)), "w", encoding="utf-8")
        p = subprocess.Popen(["bash", script], stdout=out, stderr=subprocess.STDOUT, env=env, start_new_session=True)
        t0, started = time.time(), None
        while time.time() - t0 < 25 and p.poll() is None:
            if os.path.exists(start_rec):
                started = round(time.time() - t0, 2)
                break
            time.sleep(0.1)
        time.sleep(0.5)   # the CHAT MSG line is logged before the model call; the JOB START line right after the launch
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        # the model call may sit in its own process group (GNU timeout calls setpgid unless --foreground): a container restart
        # kills it too, so kill the fake claude's group as well - an orphan would hold the inherited single-instance lock fd
        orphan_groups = 0
        cpid = read(os.path.join(fake, "claude-pid-" + M1)).strip()
        if cpid.isdigit():
            try:
                pg = os.getpgid(int(cpid))
                if pg != p.pid:
                    os.killpg(pg, signal.SIGKILL)
                    orphan_groups += 1
            except ProcessLookupError:
                pass
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        out.close()
        time.sleep(0.3)
        lines = log_for(M1)
        phases.append({
            "phase": "cut%d" % (i + 1), "started_after_s": started, "rc": p.returncode, "orphan_groups_killed": orphan_groups,
            "msg_lines": sum(1 for l in lines if " CHAT MSG ts=" in l), "job_start_lines": sum(1 for l in lines if " CHAT JOB START " in l),
            "model_lines": sum(1 for l in lines if " CHAT MODEL ts=" in l), "reply_lines": sum(1 for l in lines if " CHAT REPLY ts=" in l),
            "inbox_after": len(inbox_lines()), "posts_after": len([l for l in read(os.path.join(fake, "posts.jsonl")).splitlines() if l.strip()]),
        })
    set_sleep(2)
    t0 = time.time()
    try:
        r = subprocess.run(["bash", script], capture_output=True, text=True, env=env, timeout=120)
        rc, out_text = r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired as e:
        rc, out_text = -1, ((e.stdout or "") if isinstance(e.stdout, str) else "") + "\nTIMEOUT after 120 s"
    log = read(chat_log)
    markers = sorted(n for n in (os.listdir(os.path.join(slack, "chat")) if os.path.isdir(os.path.join(slack, "chat")) else []) if n.endswith(".resumed"))
    res = {
        "dir": d, "rc": rc, "seconds": round(time.time() - t0, 1), "out": out_text, "log": log, "phases": phases,
        "starts": log.count(" CHAT START "), "msg_lines": sum(1 for l in log_for(M1) if " CHAT MSG ts=" in l),
        "resume": re.findall(r" CHAT RESUME ts=([0-9.]+) channel=(\S+) cut at (\S+) \(model=(\w+)\)", log),
        "resume_skip": re.findall(r" CHAT RESUME-SKIP ts=([0-9.]+) channel=(\S+)", log),
        "markers": markers, "marker_text": read(os.path.join(slack, "chat", markers[0])).strip() if markers else "",
        "model": re.findall(r" CHAT MODEL ts=([0-9.]+) rc=(\d+) duration=\d+s posted=(\w+)", log),
        "posts": [json.loads(l) for l in read(os.path.join(fake, "posts.jsonl")).splitlines() if l.strip()],
        "processed": [json.loads(l) for l in read(os.path.join(slack, "processed.jsonl")).splitlines() if l.strip()],
        "inbox": inbox_lines(), "stopped": "CHAT STOPPED" in log, "log_tail": log[-500:],
    }
    if not keep:
        shutil.rmtree(d, ignore_errors=True)
        res["dir"] = "(removed; --keep keeps it)"
    return res


def main(argv=None):
    ap = argparse.ArgumentParser(description="offline stub test of slack-chat.sh's continuous intake (SLACK_CHAT_INTAKE_BACKGROUND)")
    here = os.path.dirname(os.path.abspath(__file__))
    ap.add_argument("--agent-dir", default=os.path.dirname(here), help="the directory holding slack-chat.sh and its siblings")
    ap.add_argument("--before", default="/agent/slack-chat.sh", help="the shipped copy for the controlled pair (skipped when absent)")
    ap.add_argument("--keep", action="store_true", help="keep the temp dirs")
    ap.add_argument("--only-restart", action="store_true", help="run the source checks and the restart scenarios (R, C-R) only")
    ap.add_argument("--only-ack", action="store_true", help="run the source checks and the acknowledgment scenarios (E reply, E2 reaction, E3 post gate off) only")
    args = ap.parse_args(argv)
    chat_sh = os.path.join(args.agent_dir, "slack-chat.sh")
    results = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok)))
        print("%s %s%s" % ("PASS" if ok else "FAIL", name, (": " + str(detail)[:700]) if detail else ""))

    def restart_scenarios():
        # ---- R: a restart must not restart an answer in silence (G142 part 4) - two cuts, then a run to the STOP flag
        rr = run_restart_scenario(chat_sh, cuts=2, keep=args.keep, label="R")
        p1, p2 = (rr["phases"] + [{}, {}])[:2]
        check("R: cut 1 - the responder was killed (SIGKILL, rc -9) %s s after it started, once the model call had begun" % p1.get("started_after_s"),
              p1.get("started_after_s") is not None and p1.get("rc") == -9, p1)
        check("R: after cut 1 the log holds the CHAT MSG line for message 1 and NO CHAT MODEL / CHAT REPLY line (the cut-answer shape); the inbox line stays, nothing posted",
              p1.get("msg_lines") == 1 and p1.get("model_lines") == 0 and p1.get("reply_lines") == 0 and p1.get("inbox_after") == 1 and p1.get("posts_after") == 0, p1)
        check("R: cut 2 - killed again once the re-answer had begun (rc -9), still nothing posted, the inbox line still there",
              p2.get("started_after_s") is not None and p2.get("rc") == -9 and p2.get("posts_after") == 0 and p2.get("inbox_after") == 1, p2)
        check("R: the second start logged exactly ONE CHAT RESUME line for message 1 with model=cut", len(rr["resume"]) == 1 and rr["resume"][0][0] == M1 and rr["resume"][0][3] == "cut", rr["resume"])
        check("R: the .resumed marker exists in chat/ for the channel and ts, naming the cut and model=cut",
              rr["markers"] == ["%s-%s.resumed" % (CH, M1)] and "model=cut" in rr["marker_text"] and "cut_at=" in rr["marker_text"], (rr["markers"], rr["marker_text"]))
        check("R: the third start logged exactly ONE CHAT RESUME-SKIP line (resumed once already)", len(rr["resume_skip"]) == 1 and rr["resume_skip"][0][0] == M1, rr["resume_skip"])
        check("R: 3 CHAT START lines, 3 CHAT MSG lines for message 1 (one per start) - the answer was begun three times", rr["starts"] == 3 and rr["msg_lines"] == 3, (rr["starts"], rr["msg_lines"]))
        check("R: in the end message 1 is answered ONCE - 1 post in its thread, 1 CHAT MODEL line posted=yes, processed.jsonl holds it once, the inbox is empty, CHAT STOPPED rc 0 (%ss)" % rr["seconds"],
              rr["rc"] == 0 and rr["stopped"] and len(rr["posts"]) == 1 and rr["posts"][0]["thread_ts"] == T and rr["model"] == [(M1, "0", "yes")]
              and [m["ts"] for m in rr["processed"]] == [M1] and not rr["inbox"], (rr["rc"], rr["model"], [p["thread_ts"] for p in rr["posts"]], len(rr["inbox"]), rr["out"][-300:] if rr["rc"] != 0 else ""))
        if os.path.exists(args.before):
            cr = run_restart_scenario(args.before, cuts=1, keep=args.keep, label="CR")
            q1 = (cr["phases"] + [{}])[0]
            check("C-R (before, %s): the same cut (rc -9 after the model call began, no MODEL / REPLY line, the inbox line stays)" % args.before,
                  q1.get("rc") == -9 and q1.get("started_after_s") is not None and q1.get("model_lines") == 0 and q1.get("reply_lines") == 0 and q1.get("inbox_after") == 1, q1)
            check("C-R: the shipped copy re-answered the line (1 post, processed once) with NO CHAT RESUME line and no marker - silently; the pair with R",
                  cr["rc"] == 0 and len(cr["posts"]) == 1 and [m["ts"] for m in cr["processed"]] == [M1] and not cr["resume"] and not cr["markers"] and len(rr["resume"]) == 1,
                  (cr["rc"], len(cr["posts"]), cr["resume"], cr["markers"]))
        else:
            print("SKIP C-R: %s absent (not a failure)" % args.before)

    src = read(chat_sh)
    print("slack-chat.sh %s (%d lines); before = %s (%s); poll %ds, fake answer %ds" % (
        chat_sh, src.count("\n"), args.before, "present" if os.path.exists(args.before) else "absent, scenario C skipped", POLL, SLEEP))
    r = subprocess.run(["bash", "-n", chat_sh], capture_output=True, text=True)
    check("bash -n slack-chat.sh exits 0", r.returncode == 0, r.stderr.strip()[:300])
    check("the source declares SLACK_CHAT_INTAKE_BACKGROUND (default true) and documents it in the header",
          re.search(r"^SLACK_CHAT_INTAKE_BACKGROUND=\$\{SLACK_CHAT_INTAKE_BACKGROUND:-true\}", src, re.M)
          and any(l.startswith("#") and "SLACK_CHAT_INTAKE_BACKGROUND" in l for l in src.splitlines()))
    check("the source has intake_loop (closes fd 9, stops with the flag or its parent) and intake_stop on EXIT (alone or with jobs_stop)",
          "intake_loop()" in src and "exec 9>&-" in src and 'kill -0 "$$"' in src and "intake_stop()" in src
          and re.search(r"trap 'intake_stop(; jobs_stop)?' EXIT", src) is not None)
    check("the source declares SLACK_CHAT_MAX_SESSIONS (default 3) and documents it in the header",
          re.search(r"^SLACK_CHAT_MAX_SESSIONS=\$\{SLACK_CHAT_MAX_SESSIONS:-3\}", src, re.M)
          and any(l.startswith("#") and "SLACK_CHAT_MAX_SESSIONS" in l for l in src.splitlines()))
    ALL3 = [M1, M2, M3]
    THREADS3 = sorted([T, T2, T])

    def answered_all(r):
        return sorted(m[0] for m in r["model"]) == ALL3 and all(m[2] == "yes" for m in r["model"])

    def landed_all(r):
        # the bot's own line MB (scenarios E/E2) is processed too - skipped without a model call - so it is left out here
        return sorted(p["thread_ts"] for p in r["posts"]) == THREADS3 and sorted(m["ts"] for m in r["processed"] if m["ts"] != MB) == ALL3 and not r["inbox"]

    check("the source declares SLACK_CHAT_ACK (default auto) and documents it in the header; ack_new and ack_done exist",
          re.search(r"^SLACK_CHAT_ACK=\$\{SLACK_CHAT_ACK:-auto\}", src, re.M) and any(l.startswith("#") and "SLACK_CHAT_ACK" in l for l in src.splitlines())
          and "ack_new()" in src and "ack_done()" in src)

    def ack_scenarios():
        # ---- E (G144): the acknowledgment, reply form (no scopes file = reactions:write not granted); 4 inbox lines: message 1
        # (ALEX, thread T), the bot's own line (BOT, thread T), then message 2 (ALEX, thread T2) and message 3 (ALEX, a follow-up
        # in T while message 1 is being answered)
        for form, label, hint in (("reply", "E", "reply form, no scopes file"), ("reaction", "E2", "reaction form, scopes fixture with reactions:write")):
            e = run_scenario(chat_sh, keep=args.keep, label=label, ack=form)
            acked = sorted(a["ts"] for a in e["acks"])
            m1_ack = e["ack_at"].get(T) if form == "reply" else e["ack_at"].get(M1)
            after_arrival = (round(m1_ack - e["arrival_m1"], 2) if (m1_ack and e["arrival_m1"]) else None)
            before_start = (round(e["starts"][M1] - m1_ack, 2) if (m1_ack and e["starts"][M1]) else None)
            check("%s (%s): the responder ran to the STOP flag (rc 0), all 3 messages answered, 3 answer posts, the inbox empty, in %ss" % (label, hint, e["seconds"]),
                  e["rc"] == 0 and answered_all(e) and landed_all(e), (e["model"], e["out"][-300:] if e["rc"] != 0 else ""))
            # message 3 (the same user's follow-up in thread T) arrives while message 1 is being answered: it is NOT acknowledged
            # while that job runs (the running-job rule) and, because the fake model folds nothing, it gets its own model call
            # once message 1's answer ends - so it is acknowledged exactly once, between message 1's end and its own start
            m3_ack = ((e["ack_at_thread"].get(T) or [None, None]) + [None])[1] if form == "reply" else e["ack_at"].get(M3)
            m3_after_m1_end = (round(m3_ack - e["ends"][M1], 2) if (m3_ack and e["ends"][M1]) else None)
            m3_before_start = (round(e["starts"][M3] - m3_ack, 2) if (m3_ack and e["starts"][M3]) else None)
            check("%s: acks.jsonl holds exactly ONE line each for messages 1, 2 and 3 (form=%s), none for the bot's own line" % (label, form),
                  acked == sorted(ALL3) and all(a["form"] == form for a in e["acks"]) and MB not in acked, e["acks"])
            check("%s: 3 CHAT ACK lines in chat.log (ts of messages 1, 2 and 3, form=%s, ahead=0), no CHAT ACK FAILED line" % (label, form),
                  sorted(l[0] for l in e["ack_lines"]) == sorted(ALL3) and all(l[2] == form and l[3] == "0" for l in e["ack_lines"]) and e["ack_failed_lines"] == 0, e["ack_lines"])
            check("%s: message 1 was acknowledged %s s after its arrival (within 2 poll intervals = %ds) and %s s BEFORE its model call started" % (label, after_arrival, 2 * POLL, before_start),
                  after_arrival is not None and 0 <= after_arrival <= 2 * POLL and before_start is not None and before_start >= 0,
                  "arrival=%s ack=%s start=%s" % (e["arrival_m1"], m1_ack, e["starts"][M1]))
            check("%s: message 3 (the follow-up in the thread being answered) was acknowledged once, %s s AFTER message 1's answer ended (never while it ran) and %s s BEFORE its own model call started" % (label, m3_after_m1_end, m3_before_start),
                  m3_after_m1_end is not None and m3_after_m1_end >= 0 and m3_before_start is not None and m3_before_start >= 0,
                  "m1_end=%s m3_ack=%s m3_start=%s" % (e["ends"][M1], m3_ack, e["starts"][M3]))
            if form == "reply":
                check("E: the 3 acknowledgments are ONE short thread reply each through slack-post.sh ('Got it HH:MMZ - answering now', in the message's thread - two in thread T, one in T2); no reactions.add call",
                      len(e["ack_posts"]) == 3 and sorted(p["thread_ts"] for p in e["ack_posts"]) == THREADS3
                      and all(re.match(r"^Got it \d\d:\d\dZ - answering now$", p["text"]) for p in e["ack_posts"]) and not e["reactions"],
                      ([(p["thread_ts"], p["text"]) for p in e["ack_posts"]], e["reactions"]))
                check("E: no CHAT ACK DONE line in the reply form (the answer itself closes the loop)", not e["ack_done_lines"], e["ack_done_lines"])
            else:
                check("E2: the 3 acknowledgments are reactions.add name=eyes on messages 1, 2 and 3 (the stub endpoint called), and NO 'Got it' reply was posted",
                      sorted(ts for ts, name in e["reactions"] if name == "eyes") == sorted(ALL3) and not e["ack_posts"], (e["reactions"], e["ack_posts"]))
                check("E2: after each answer landed a white_check_mark reaction was added on messages 1, 2 and 3 (CHAT ACK DONE), none on the bot's own line",
                      sorted(ts for ts, name in e["reactions"] if name == "white_check_mark") == sorted(ALL3)
                      and sorted(l[0] for l in e["ack_done_lines"]) == sorted(ALL3) and all(l[2] == "white_check_mark" for l in e["ack_done_lines"]),
                      (e["reactions"], e["ack_done_lines"]))
                check("E2: every reactions.add call carried the fixture channel and a timestamp",
                      e["curl_calls"] and all(("channel=%s" % CH) in c["data"] and "timestamp=" in c["data"] for c in e["curl_calls"]),
                      [(c["url"], c["data"]) for c in e["curl_calls"][:3]])
                on_line = [c["argv"] for c in e["curl_calls"] if any(PLANTED_TOKEN in w or "Authorization" in w for w in c["argv"])]
                check("E2: no word of any curl command line (%d call(s)) carries the bot token or an Authorization header - a command line is readable by every local user in ps" % len(e["curl_calls"]),
                      e["curl_calls"] and not on_line, on_line[:2])
                want = 'header = "Authorization: Bearer %s"' % PLANTED_TOKEN
                off_stdin = [(c["argv"], c["stdin"], c["verdict"]) for c in e["curl_calls"]
                             if not (any(a in ("-K", "--config") and b == "-" for a, b in zip(c["argv"], c["argv"][1:])) or "-K-" in c["argv"])
                             or want not in [x.strip() for x in c["stdin"].splitlines()] or c["verdict"] != "ok"]
                check("E2: every call read the token's Authorization header from stdin through -K - (curl's config: %s), and the fake answered ok" % want.replace(PLANTED_TOKEN, "<the planted token>"),
                      e["curl_calls"] and not off_stdin, off_stdin[:2])

        # ---- E3: the reaction form with the post gate off (SLACK_POST_ENABLED=false): a reaction is a write to Slack, so it
        # follows the gate slack-post.sh refuses every post behind - nothing is acknowledged; the answers go through the fake
        # slack-post.sh, which (unlike the real one) never refuses, so the run still ends with every message handled
        e = run_scenario(chat_sh, env_extra={"SLACK_POST_ENABLED": "false"}, keep=args.keep, label="E3", ack="reaction")
        check("E3 (reaction form, the post gate off): the responder ran to the STOP flag (rc 0), all 3 messages answered through the fake slack-post.sh, the inbox empty, in %ss" % e["seconds"],
              e["rc"] == 0 and answered_all(e) and landed_all(e), (e["model"], e["out"][-300:] if e["rc"] != 0 else ""))
        check("E3: NOTHING acknowledged with the post gate off - no curl call (no reactions.add), no acks.jsonl line, no CHAT ACK, CHAT ACK FAILED or CHAT ACK DONE line, no 'Got it' post",
              not e["curl_calls"] and not e["acks"] and not e["ack_lines"] and not e["ack_failed_lines"] and not e["ack_done_lines"] and not e["ack_posts"],
              (e["reactions"], e["acks"][:2], e["ack_lines"][:2], e["ack_failed_lines"]))
        check("E3: the CHAT START warning says the post gate is off and that no message is acknowledged",
              re.search(r" CHAT WARNING post gate off \(SLACK_POST_ENABLED=false\) - .*none is acknowledged", e["log"]) is not None,
              [l for l in e["log"].splitlines() if "CHAT WARNING" in l][:2])

    if args.only_ack:
        ack_scenarios()
        passed = sum(1 for _n, ok in results if ok)
        print("VERDICT %s %d/%d checks (acknowledgment scenarios only)" % ("PASS" if passed == len(results) else "FAIL", passed, len(results)))
        return 0 if passed == len(results) else 1
    if args.only_restart:
        restart_scenarios()
        passed = sum(1 for _n, ok in results if ok)
        print("VERDICT %s %d/%d checks (restart scenarios only)" % ("PASS" if passed == len(results) else "FAIL", passed, len(results)))
        return 0 if passed == len(results) else 1
    def timing(r):
        return "m1=%s..%s m2=%s..%s m3=%s..%s" % tuple(None if v is None else round(v - (r["start"] or 0), 2)
                                                       for ts in ALL3 for v in (r["starts"][ts], r["ends"][ts]))

    # ---- A: background intake on (the default), the dispatcher's default cap
    a = run_scenario(chat_sh, keep=args.keep, label="A")
    check("A: the responder ran to the STOP flag (rc 0, CHAT STOPPED) in %ss" % a["seconds"], a["rc"] == 0 and "CHAT STOPPED" in a["log"], a["out"][-400:] if a["rc"] != 0 else "")
    check("A: the CHAT INTAKE background line is logged with the subshell pid", a["intake_line"], a["intake_pid"])
    check("A: message 2 reached the inbox within 2 poll intervals (%ds) of the answer's start: %s s" % (2 * POLL, a["m2_after_start"]),
          a["m2_after_start"] is not None and 0 <= a["m2_after_start"] <= 2 * POLL, "start=%s m2_at=%s end=%s" % (a["start"], a["m2_at"], a["end"]))
    check("A: message 2 arrived BEFORE the answer ended (%s s before)" % (None if a["m2_after_end"] is None else -a["m2_after_end"]),
          a["m2_after_end"] is not None and a["m2_after_end"] < 0)
    check("A: the watch ran at least 3 times while the answer ran (%d of %d calls)" % (a["calls_during_answer"], a["calls"]), a["calls_during_answer"] >= 3)
    check("A: all 3 messages answered, every post landed (posted=yes)", answered_all(a), a["model"])
    check("A: 3 posts in the 2 threads; processed.jsonl holds the 3 lines; the inbox is empty", landed_all(a),
          "posts=%s processed=%s inbox=%d" % ([p["thread_ts"] for p in a["posts"]], sorted(m["ts"] for m in a["processed"]), len(a["inbox"])))
    check("A: THREADS IN PARALLEL - message 2's answer (another thread) started %s s after message 1's ended, i.e. BEFORE it ended" % a["m2_start_after_m1_end"],
          a["m2_start_after_m1_end"] is not None and a["m2_start_after_m1_end"] < 0 and a["overlap_12"] is True, timing(a))
    check("A: A THREAD SERIALLY - message 3's answer (the thread of message 1) started %s s after message 1's ended, never overlapping it" % a["m3_start_after_m1_end"],
          a["m3_start_after_m1_end"] is not None and a["m3_start_after_m1_end"] >= 0 and a["overlap_13"] is False, timing(a))
    check("A: chat-intake.last carries a UTC time", re.match(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$", a["intake_last"] or "") is not None, a["intake_last"])
    check("A: the intake subshell is gone after the responder exited (no orphan holding the lock)", a["intake_pid"] and not a["intake_alive_after"], a["intake_pid"])

    # ---- B: the intake subshell off - the dispatcher's main loop still fetches between its passes while a job answers
    b = run_scenario(chat_sh, env_extra={"SLACK_CHAT_INTAKE_BACKGROUND": "false"}, keep=args.keep, label="B")
    check("B (intake subshell off): rc 0, all 3 answered, no CHAT INTAKE line", b["rc"] == 0 and answered_all(b) and not b["intake_line"], b["model"])
    check("B: the main loop kept fetching while the job answered - message 2 in the inbox %s s before the answer ended, %s watch calls during it (the switch-off no longer blocks the intake)" % (
          None if b["m2_after_end"] is None else -b["m2_after_end"], b["calls_during_answer"]),
          b["m2_after_end"] is not None and b["m2_after_end"] < 0 and b["calls_during_answer"] >= 1, "calls_during_answer=%s" % b["calls_during_answer"])

    # ---- D: SLACK_CHAT_MAX_SESSIONS=1 - one answer at a time, the controlled pair of A's parallelism
    d = run_scenario(chat_sh, env_extra={"SLACK_CHAT_MAX_SESSIONS": "1"}, keep=args.keep, label="D")
    check("D (MAX_SESSIONS=1): rc 0, all 3 answered, every post landed, in %ss" % d["seconds"], d["rc"] == 0 and answered_all(d) and landed_all(d), d["model"])
    check("D: message 2 was still fetched during message 1's answer (%s s before it ended)" % (None if d["m2_after_end"] is None else -d["m2_after_end"]),
          d["m2_after_end"] is not None and d["m2_after_end"] < 0)
    check("D: ONE AT A TIME - message 2's answer started %s s after message 1's ended; no two answers overlapped" % d["m2_start_after_m1_end"],
          d["m2_start_after_m1_end"] is not None and d["m2_start_after_m1_end"] >= 0
          and d["overlap_12"] is False and d["overlap_13"] is False and d["overlap_23"] is False, timing(d))
    check("D vs A: the pair differs only in the cap - same 3 lines processed, same threads posted to; A overlapped, D did not",
          sorted(m["ts"] for m in d["processed"]) == sorted(m["ts"] for m in a["processed"])
          and sorted(p["thread_ts"] for p in d["posts"]) == sorted(p["thread_ts"] for p in a["posts"]) and a["overlap_12"] is True and d["overlap_12"] is False)

    # ---- C: the shipped copy as the BEFORE of the controlled pair
    if os.path.exists(args.before):
        c = run_scenario(args.before, keep=args.keep, label="C")
        check("C (before, %s): rc 0, all 3 answered, messages 2+3 appended AFTER the answer ended (+%s s), no CHAT INTAKE line" % (args.before, c["m2_after_end"]),
              c["rc"] == 0 and answered_all(c) and c["m2_after_end"] is not None and c["m2_after_end"] >= 0 and not c["intake_line"],
              "model=%s calls_during_answer=%s" % (c["model"], c["calls_during_answer"]))
        check("C: the shipped copy answered serially (no overlap) - the pair with A's parallel threads",
              c["overlap_12"] is False and c["overlap_13"] is False and c["overlap_23"] is False and a["overlap_12"] is True, timing(c))
        check("C: the pair differs only in the intake and the sessions: same 3 lines processed, same threads posted to",
              sorted(m["ts"] for m in c["processed"]) == sorted(m["ts"] for m in a["processed"])
              and sorted(p["thread_ts"] for p in c["posts"]) == sorted(p["thread_ts"] for p in a["posts"]))
    else:
        print("SKIP C: %s absent (not a failure)" % args.before)

    ack_scenarios()
    restart_scenarios()

    passed = sum(1 for _n, ok in results if ok)
    print("VERDICT %s %d/%d checks" % ("PASS" if passed == len(results) else "FAIL", passed, len(results)))
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
