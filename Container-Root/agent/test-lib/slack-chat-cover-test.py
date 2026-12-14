#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""slack-chat-cover-test.py - offline stub test of the chat responder's ONE-SESSION rule (slack-chat.sh, G121 2026-11-13):
consecutive messages of the SAME person in the SAME conversation (a thread, or the channel's top level) are answered by ONE
model session - the first message's prompt lists the follow-ups under "answered by THIS SAME reply", and once that reply
has landed the follow-ups are moved to processed.jsonl with it (CHAT COVERED ts=<follow-up> ... by=<message>), so a series
of pastes gets one answer and one acknowledgement instead of one model call each (SLACK_CHAT_COVER_FOLLOWUPS, default true).

Stdlib only, `python3 -I`, nothing live touched: the responder runs in a temp SLACK_DIR with a fake slack-watch.sh (appends
the fixture lines once, raises the STOP flag once the inbox is empty), a fake claude (saves the prompt it was given and
posts ONE answer through a fake slack-post.sh - or answers on stdout only, the responder's fallback path), a fake
slack-post.sh (records the post, writes a ts into SLACK_POST_RECORD as the real one does) and a fake agent-status.sh.
No SLACK_BOT_TOKEN reaches the responder (every SLACK_* variable of the caller's environment is dropped). Scenarios:
  A  four thread replies by one person + one by the same person in ANOTHER thread + one own post: 2 CHAT MODEL lines (the
     first reply covers the next three; the other thread's message alone), 3 CHAT COVERED, every line in processed.jsonl,
     the first prompt lists exactly the three follow-ups under the "answered by THIS SAME reply" block, no CHAT MSG line for them
  B  a second person in between (U1 U1 U2 U1): the run of the same person stops at the change - 3 model lines, 1 covered;
     the first prompt lists the second person's message and the later one under "each is answered after this one"
  C  SLACK_CHAT_COVER_FOLLOWUPS=false: the behaviour before this change - one model line per message, nothing covered
  D  the model posts nothing (the responder's fallback line answers): the follow-ups are NOT covered - each gets its own
     session, as before (a fallback line answers nobody's follow-up)
  E  --before <shipped slack-chat.sh> (default /agent/slack-chat.sh; skipped when absent): fixture A through the shipped
     copy = one model line per message and no CHAT COVERED line - the controlled pair with scenario A
Exit 0 = every check passed, 1 = a check failed.

    python3 -I test-lib/slack-chat-cover-test.py [--agent-dir DIR] [--before PATH] [--keep]
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

CH = "C0FIXTURE"
T = "1794500000.000100"      # the thread the pastes go to (its root is not in the inbox: already answered)
T2 = "1794400000.000500"     # another thread of the same person
T1, T2_, T3, T4 = "1794500010.000001", "1794500020.000002", "1794500030.000003", "1794500040.000004"
OWN = "1794500045.000009"    # the agent's own post in the thread (skipped, never answered)
T5 = "1794500050.000005"     # the same person in the other thread
ALEX, BOB, BOT = "U0ALEX", "U0BOB", "UBOT"

COVERED_HEAD = "NEWER MESSAGES from the same person in this conversation, answered by THIS SAME reply"
OTHERS_HEAD = "NEWER MESSAGES in this conversation, already here (each is answered after this one; take them into account):"

FAKE_WATCH = """#!/bin/bash
# fake slack-watch.sh (offline test): the first call appends the fixture lines to the inbox, as the watcher's append does;
# later calls raise the STOP flag once the inbox is empty, so the responder ends after handling everything
if [ ! -f "__FAKE__/watch-ran" ]; then
	touch "__FAKE__/watch-ran"
	cat "__FAKE__/fixture.jsonl" >> "__SLACK_DIR__/inbox.jsonl"
	exit 0
fi
if [ ! -s "__SLACK_DIR__/inbox.jsonl" ]; then
	touch "__SLACK_DIR__/chat.STOP"
fi
exit 0
"""

FAKE_POST = """#!/bin/bash
# fake slack-post.sh (offline test): records the post (ts, channel, thread_ts, text) as one JSON line, writes the landed ts
# into SLACK_POST_RECORD as the real script does, prints the ts; never refuses (no newer-message check here)
NODE=${NODE_BIN:-/usr/local/bin/node}
[ -x "${NODE}" ] || NODE=$(command -v node)
N=$(grep -c . "__FAKE__/posts.jsonl" 2>/dev/null)
TS=$(printf '1794600000.%06d' "$(( ${N:-0} + 1 ))")
"${NODE}" -e 'const [out, ch, text, th, ts] = process.argv.slice(1); require("fs").appendFileSync(out, JSON.stringify({ts: ts, channel: ch, thread_ts: th, text: text}) + "\\n");' "__FAKE__/posts.jsonl" "$1" "$2" "${3:-}" "${TS}"
[ -n "${SLACK_POST_RECORD}" ] && echo "${TS}" >> "${SLACK_POST_RECORD}"
echo "Posted and read-back verified channel=$1 ts=${TS}"
exit 0
"""

FAKE_CLAUDE = """#!/bin/bash
# fake claude (offline test): saves the prompt (stdin) as prompt-<n>.txt, then - as the model would - posts ONE answer
# through the fake slack-post.sh in the thread the prompt names (mode file "post"), or answers on stdout only (mode
# "silent": the responder then posts its fallback line itself)
PROMPT=$(cat)
N=$(ls "__FAKE__"/prompt-*.txt 2>/dev/null | wc -l)
printf '%s' "${PROMPT}" > "__FAKE__/prompt-$(( N + 1 )).txt"
MODE=$(cat "__FAKE__/mode" 2>/dev/null)
if [ "${MODE}" = "silent" ]; then
	echo "fake claude: answering on stdout only, no post"
	exit 0
fi
HEAD_LINE=$(printf '%s\\n' "${PROMPT}" | grep -m1 '^MESSAGE: ts=')
TS=$(printf '%s\\n' "${HEAD_LINE}" | sed -n 's/^MESSAGE: ts=\\([0-9.]*\\) .*/\\1/p')
CHAN=$(printf '%s\\n' "${HEAD_LINE}" | sed -n 's/.* channel=\\([^ ]*\\) .*/\\1/p')
RT=$(printf '%s\\n' "${HEAD_LINE}" | sed -n 's/.* reply_thread=\\([^ ]*\\).*/\\1/p')
TEXT="fake answer to ts=${TS}"
if [ -n "${RT}" ] && [ "${RT}" != "none" ]; then
	"__POST__" "${CHAN}" "${TEXT}" "${RT}"
else
	"__POST__" "${CHAN}" "${TEXT}"
fi
"""

FAKE_STATUS = """#!/bin/bash
echo "STATUS fixture (offline test)"
"""


def msg(ts, user, text, thread=T):
    m = {"ts": ts, "channel": CH, "user": user, "text": text}
    if thread:
        m["thread_ts"] = thread
    return m


FIXTURE_A = [
    msg(T1, ALEX, "finding 7: CKV_AWS_111 write access without constraints, static/ava.yaml lines 120-140"),
    msg(T2_, ALEX, "finding 8: CKV_AWS_107 credentials exposure, same file lines 150-160"),
    msg(T3, ALEX, "finding 9: hardcoded account id in static/iam_policy.json"),
    msg(T4, ALEX, "finding 10: wildcard resource in VisualEditor0"),
    msg(OWN, BOT, "[Agent Alex] noted, the loop collects these"),
    msg(T5, ALEX, "unrelated: how is the Nemotron endpoint doing?", thread=T2),
]
FIXTURE_B = [
    msg(T1, ALEX, "finding 7: CKV_AWS_111 ..."),
    msg(T2_, ALEX, "finding 8: CKV_AWS_107 ..."),
    msg(T3, BOB, "I can take the IAM ones if you want"),
    msg(T4, ALEX, "finding 10: wildcard resource ..."),
]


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


def prompt_blocks(prompt):
    """(covered ts list or None when the block is absent, others ts list or None) from one saved prompt."""
    lines = prompt.splitlines()

    def block(head):
        idx = [i for i, l in enumerate(lines) if l.startswith(head)]
        if not idx:
            return None
        out = []
        for l in lines[idx[0] + 1:]:
            m = re.match(r"^ts=([0-9.]+) user=", l)
            if not m:
                break
            out.append(m.group(1))
        return out
    return block(COVERED_HEAD), block(OTHERS_HEAD)


def run_scenario(script, fixture, env_extra=None, mode="post", keep=False, label="x"):
    d = tempfile.mkdtemp(prefix="slack-chat-cover-%s-" % label)
    slack, fake, loop, work = (os.path.join(d, n) for n in ("slack", "fake", "loop", "work"))
    for p in (slack, fake, loop, work):
        os.makedirs(p)
    with open(os.path.join(fake, "fixture.jsonl"), "w", encoding="utf-8") as f:
        for m in fixture:
            f.write(json.dumps(m) + "\n")
    with open(os.path.join(fake, "mode"), "w", encoding="utf-8") as f:
        f.write(mode)
    with open(os.path.join(slack, "identity"), "w", encoding="utf-8") as f:
        f.write("bot_id=B0FAKE user_id=%s team_id=T0FAKE\n" % BOT)
    goals = os.path.join(d, "GOALS.md")
    with open(goals, "w", encoding="utf-8") as f:
        f.write("# Goals\n\n- [ ] Collect the scan findings pasted in thread %s, one file per goal (from Slack %s %s)\n" % (T, CH, T))
    post, claude, watch, status = (os.path.join(fake, n) for n in ("slack-post.sh", "claude", "slack-watch.sh", "agent-status.sh"))

    def sub(t):
        return t.replace("__FAKE__", fake).replace("__SLACK_DIR__", slack).replace("__POST__", post)
    write_exec(watch, sub(FAKE_WATCH))
    write_exec(post, sub(FAKE_POST))
    write_exec(claude, sub(FAKE_CLAUDE))
    write_exec(status, FAKE_STATUS)
    env = {k: v for k, v in os.environ.items()
           if not (k.startswith("SLACK_") or k.startswith("AUTONOMY_LOOP") or k in ("CLAUDE_BIN", "AGENT_STATUS_BIN", "GOALS_ADD_CMD", "IS_SANDBOX"))}
    env.update({
        "SLACK_DIR": slack, "SLACK_CHAT_ENABLED": "true", "SLACK_POST_ENABLED": "true", "SLACK_CHANNELS": CH,
        "SLACK_CHAT_POLL_INTERVAL": "1", "SLACK_CHAT_TIMEOUT": "60",
        "SLACK_WATCH_BIN": watch, "SLACK_POST_BIN": post, "SLACK_POST_CMD": post, "GOALS_ADD_CMD": os.path.join(fake, "goals-add.sh"),
        "CLAUDE_BIN": claude, "AGENT_STATUS_BIN": status,
        "AUTONOMY_LOOP_DIR": loop, "AUTONOMY_LOOP_GOALS": goals, "AUTONOMY_LOOP_WORKDIR": work,
    })
    env.update(env_extra or {})
    t0 = time.time()
    try:
        r = subprocess.run(["bash", script], capture_output=True, text=True, env=env, timeout=150)
        rc, out = r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired as e:
        rc, out = -1, ((e.stdout or "") if isinstance(e.stdout, str) else "") + "\nTIMEOUT after 150 s"
    log = read(os.path.join(slack, "chat.log"))
    prompts = []
    i = 1
    while os.path.exists(os.path.join(fake, "prompt-%d.txt" % i)):
        prompts.append(read(os.path.join(fake, "prompt-%d.txt" % i)))
        i += 1
    posts = [json.loads(l) for l in read(os.path.join(fake, "posts.jsonl")).splitlines() if l.strip()]
    processed = [json.loads(l) for l in read(os.path.join(slack, "processed.jsonl")).splitlines() if l.strip()]
    inbox = [l for l in read(os.path.join(slack, "inbox.jsonl")).splitlines() if l.strip()]
    res = {
        "dir": d, "rc": rc, "seconds": round(time.time() - t0, 1), "out": out, "log": log, "prompts": prompts, "posts": posts,
        "processed": processed, "inbox": inbox, "state": read(os.path.join(slack, "chat.state")).strip(),
        "model": re.findall(r" CHAT MODEL ts=([0-9.]+) rc=(\d+) duration=\d+s posted=(\w+)", log),
        "covered": re.findall(r" CHAT COVERED ts=([0-9.]+) channel=\S+ user=(\S+) by=([0-9.]+)", log),
        "skips": re.findall(r" CHAT SKIP ts=([0-9.]+) channel=\S+ own post", log),
        "msgs": re.findall(r" CHAT MSG ts=([0-9.]+) ", log),
    }
    if not keep:
        shutil.rmtree(d, ignore_errors=True)
        res["dir"] = "(removed; --keep keeps it)"
    return res


def main(argv=None):
    ap = argparse.ArgumentParser(description="offline stub test of slack-chat.sh's one-session rule (SLACK_CHAT_COVER_FOLLOWUPS)")
    here = os.path.dirname(os.path.abspath(__file__))
    ap.add_argument("--agent-dir", default=os.path.dirname(here), help="the directory holding slack-chat.sh and its siblings")
    ap.add_argument("--before", default="/agent/slack-chat.sh", help="the shipped copy for the controlled pair (skipped when absent)")
    ap.add_argument("--keep", action="store_true", help="keep the temp dirs")
    args = ap.parse_args(argv)
    chat_sh = os.path.join(args.agent_dir, "slack-chat.sh")
    results = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok)))
        print("%s %s%s" % ("PASS" if ok else "FAIL", name, (": " + str(detail)[:700]) if detail else ""))

    src = read(chat_sh)
    print("slack-chat.sh %s (%d lines); before = %s (%s)" % (chat_sh, src.count("\n"), args.before, "present" if os.path.exists(args.before) else "absent, scenario E skipped"))
    r = subprocess.run(["bash", "-n", chat_sh], capture_output=True, text=True)
    check("bash -n slack-chat.sh exits 0", r.returncode == 0, r.stderr.strip()[:300])
    check("the source declares SLACK_CHAT_COVER_FOLLOWUPS (default true) and documents it in the header",
          re.search(r"^SLACK_CHAT_COVER_FOLLOWUPS=\$\{SLACK_CHAT_COVER_FOLLOWUPS:-true\}", src, re.M)
          and any(l.startswith("#") and "SLACK_CHAT_COVER_FOLLOWUPS" in l for l in src.splitlines()))
    check("the source logs CHAT COVERED and has the inbox_drop_ts helper under the inbox lock",
          "CHAT COVERED ts=" in src and "inbox_drop_ts()" in src and src.count('8>> "${INBOX_LOCK}"') >= 2)
    check("the prompt keeps rule 1 (ONE short Slack message) and the covered block names the one-acknowledgement rule for pastes",
          "1. Answer with ONE short Slack message" in src and COVERED_HEAD in src and "one acknowledgement" in src)

    # ---- A: the one-session rule on a series of pastes, plus another thread and an own post
    a = run_scenario(chat_sh, FIXTURE_A, keep=args.keep, label="A")
    check("A: the responder ran to the STOP flag (rc 0, CHAT STOPPED) in %ss" % a["seconds"], a["rc"] == 0 and "CHAT STOPPED" in a["log"], a["out"][-400:] if a["rc"] != 0 else "")
    check("A: exactly 2 CHAT MODEL lines - the first paste and the other thread's message - both posted=yes",
          [m[0] for m in a["model"]] == [T1, T5] and all(m[2] == "yes" for m in a["model"]), a["model"])
    check("A: 3 CHAT COVERED lines - the three follow-ups, user U0ALEX, by the first paste",
          sorted(c[0] for c in a["covered"]) == [T2_, T3, T4] and all(c[1] == ALEX and c[2] == T1 for c in a["covered"]), a["covered"])
    check("A: the own post is skipped (CHAT SKIP own post), never answered or covered", a["skips"] == [OWN], a["skips"])
    check("A: processed.jsonl holds all 6 lines, the inbox is empty",
          sorted(m["ts"] for m in a["processed"]) == sorted([T1, T2_, T3, T4, OWN, T5]) and not a["inbox"],
          "processed=%s inbox=%d" % (sorted(m["ts"] for m in a["processed"]), len(a["inbox"])))
    check("A: 2 posts - one in each thread, the model's answers (no fallback)",
          [(p["thread_ts"], p["text"]) for p in a["posts"]] == [(T, "fake answer to ts=" + T1), (T2, "fake answer to ts=" + T5)], a["posts"])
    cov, oth = prompt_blocks(a["prompts"][0]) if a["prompts"] else (None, None)
    check("A: the first prompt lists exactly the three follow-ups under the 'answered by THIS SAME reply' block and no 'others' block",
          cov == [T2_, T3, T4] and oth is None, "covered=%s others=%s prompts=%d" % (cov, oth, len(a["prompts"])))
    check("A: the first prompt names the one-acknowledgement rule for a series the goals file collects, and not the other thread's message",
          bool(a["prompts"]) and "one acknowledgement" in a["prompts"][0] and T5 not in a["prompts"][0])
    cov2, oth2 = prompt_blocks(a["prompts"][1]) if len(a["prompts"]) > 1 else (None, None)
    check("A: the second prompt (the other thread) lists no newer message at all", len(a["prompts"]) == 2 and cov2 is None and oth2 is None, "covered=%s others=%s" % (cov2, oth2))
    check("A: the covered follow-ups were never handled as messages of their own (CHAT MSG lines: the first paste and the other thread's only)",
          a["msgs"] == [T1, T5], a["msgs"])
    check("A: a CHAT REPLY ... ok line for the first paste names the thread", re.search(r"CHAT REPLY ts=%s kind=model ok posted=[0-9.]+ reply_thread=%s" % (re.escape(T1), re.escape(T)), a["log"]) is not None)

    # ---- B: a second person in between stops the run
    b = run_scenario(chat_sh, FIXTURE_B, keep=args.keep, label="B")
    check("B: rc 0, 3 CHAT MODEL lines (U1's first, U2's, U1's last)", b["rc"] == 0 and [m[0] for m in b["model"]] == [T1, T3, T4], b["model"])
    check("B: 1 CHAT COVERED line - the second paste by the first", [(c[0], c[2]) for c in b["covered"]] == [(T2_, T1)], b["covered"])
    covb, othb = prompt_blocks(b["prompts"][0]) if b["prompts"] else (None, None)
    check("B: the first prompt covers the second paste only and lists U2's message and the later one under 'each is answered after this one'",
          covb == [T2_] and othb == [T3, T4], "covered=%s others=%s" % (covb, othb))
    covb2, othb2 = prompt_blocks(b["prompts"][1]) if len(b["prompts"]) > 1 else (None, None)
    check("B: U2's prompt covers nothing (the next message is another person's) and lists it under 'others'", covb2 is None and othb2 == [T4], "covered=%s others=%s" % (covb2, othb2))
    check("B: processed.jsonl holds all 4 lines, 3 posts in the thread", sorted(m["ts"] for m in b["processed"]) == [T1, T2_, T3, T4] and len(b["posts"]) == 3 and all(p["thread_ts"] == T for p in b["posts"]), len(b["posts"]))

    # ---- C: the switch off = one session per message (the behaviour before this change)
    c = run_scenario(chat_sh, FIXTURE_A, env_extra={"SLACK_CHAT_COVER_FOLLOWUPS": "false"}, keep=args.keep, label="C")
    check("C (switch off): rc 0, 5 CHAT MODEL lines, 0 CHAT COVERED", c["rc"] == 0 and [m[0] for m in c["model"]] == [T1, T2_, T3, T4, T5] and not c["covered"], c["model"])
    covc, othc = prompt_blocks(c["prompts"][0]) if c["prompts"] else (None, None)
    check("C: the first prompt lists the follow-ups under 'each is answered after this one' and has no covered block", covc is None and othc == [T2_, T3, T4], "covered=%s others=%s" % (covc, othc))

    # ---- D: the model posts nothing -> the fallback answers the message, the follow-ups are NOT covered
    d_ = run_scenario(chat_sh, FIXTURE_A, mode="silent", keep=args.keep, label="D")
    check("D (model posts nothing): rc 0, 5 CHAT MODEL lines all posted=no, 0 CHAT COVERED - a fallback line covers nobody's follow-up",
          d_["rc"] == 0 and [m[0] for m in d_["model"]] == [T1, T2_, T3, T4, T5] and all(m[2] == "no" for m in d_["model"]) and not d_["covered"], d_["model"])
    check("D: 5 fallback posts (the model's stdout text), every line processed", len(d_["posts"]) == 5 and all("fake claude: answering on stdout only" in p["text"] for p in d_["posts"]) and len(d_["processed"]) == 6, len(d_["posts"]))

    # ---- E: the shipped copy as the BEFORE of the controlled pair
    if os.path.exists(args.before):
        e = run_scenario(args.before, FIXTURE_A, keep=args.keep, label="E")
        check("E (before, %s): rc 0, one CHAT MODEL line per message (5), no CHAT COVERED line, no covered block in the prompt" % args.before,
              e["rc"] == 0 and [m[0] for m in e["model"]] == [T1, T2_, T3, T4, T5] and not e["covered"] and (prompt_blocks(e["prompts"][0])[0] is None if e["prompts"] else False),
              "model=%s covered=%s" % (e["model"], e["covered"]))
        check("E: the pair differs only in the rule under test: same 6 lines processed, same 2 threads posted to",
              sorted(m["ts"] for m in e["processed"]) == sorted(m["ts"] for m in a["processed"]) and sorted(set(p["thread_ts"] for p in e["posts"])) == sorted(set(p["thread_ts"] for p in a["posts"])))
    else:
        print("SKIP E: %s absent (not a failure)" % args.before)

    passed = sum(1 for _n, ok in results if ok)
    print("VERDICT %s %d/%d checks" % ("PASS" if passed == len(results) else "FAIL", passed, len(results)))
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
