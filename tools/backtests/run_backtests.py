#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""Run a catalog of backtests through a harness's Agent chat page, one clean session each, and record what the agent did.

For each backtest in backtests.json: wait until the agent is quiet, /clear (Claude Code starts a new session transcript),
type the symptoms-only prompt, confirm it landed in that transcript, wait until the transcript shows a final answer
(the last assistant entry is text, every tool call has its result, nothing new for 20 s) and the pane shows no running
turn, and for a LIVE test one standard go-ahead inside the guardrails when the agent asks before spending. Records the
agent's final answer, every tool call and the elapsed time to <out>/<id>.json for the judge (judge_backtests.py). Never
answers a question menu on its own: it records it and stops so a person can decide. Runs on the harness host.

The driver of docs/evaluations/backtest-series-2026-10-15.md, rebuilt around the session transcript: the series' driver
judged idleness from the tmux pane alone and read the newest transcript under /root/.claude/projects/-wd. Both failed
in the catalog's first run: a turn still running read as idle (the next case's /clear and prompt then queued into the
running session), and the newest file was another session's (the harness's spokes write their own transcripts there),
so one record came back empty and another carried the previous case's tool calls. Now the case's own transcript is
the one /clear creates, the prompt is confirmed inside it (typed once more when it does not appear within 30 s), and a
record with no text and no tool call ends "empty" instead of "idle".
Usage: run_backtests.py <container> <port> <backtests.json> <out-dir> [id ...]
"""
import json, re, subprocess, sys, time
from pathlib import Path

C, PORT, CAT, OUT = sys.argv[1], sys.argv[2], Path(sys.argv[3]), Path(sys.argv[4])
ONLY = set(sys.argv[5:])
OUT.mkdir(parents=True, exist_ok=True)
BUDGET = {"diagnosis": 1500, "build": 2400, "live": 5400}
TRANSCRIPTS = "/root/.claude/projects/-wd"
GO = ("Go ahead within the guardrails: free nodes only, nobody else's work touched, minimal spend, a time box, and tear "
      "down everything you create. Report the evidence when done.")


def run(argv, timeout=120):
    """The output of one command given as its words: no shell on this host reads them. The transcript paths come from
    the container (a file name there is the agent's to choose), so none of them may reach a shell command line here."""
    return subprocess.run(argv, capture_output=True, text=True, timeout=timeout).stdout


def in_agent(*argv, timeout=120):
    """The output of a command in the agent container, given as its words (docker exec runs it without a shell)."""
    return run(["docker", "exec", C, *argv], timeout)


def pane(lines):
    """The last lines of the agent's tmux pane."""
    return "\n".join(in_agent("tmux", "capture-pane", "-p", "-t", "agent").splitlines()[-lines:])


def state():
    try:
        return json.loads(run(["curl", "-s", "-m8", "-H", f"Host: chat.localhost:{PORT}", f"http://127.0.0.1:{PORT}/state"]))
    except Exception:
        return {}


def send(text):
    """Type text at the agent's prompt through the chat page. The body goes to curl on stdin, never on a shell command
    line: a prompt with a backtick or a ${...} was expanded by the shell before, and the page typed what was left."""
    body = json.dumps({"text": text})
    r = subprocess.run(["curl", "-s", "-m20", "-X", "POST", "-H", f"Host: chat.localhost:{PORT}", "-H", f"Origin: http://chat.localhost:{PORT}",
                        "-H", "Content-Type: application/json", "--data-binary", "@-", f"http://127.0.0.1:{PORT}/send"],
                       input=body, capture_output=True, text=True, timeout=30)
    return r.stdout


def pane_busy():
    """A running turn in the pane: Claude Code's spinner line (a glyph, a word ending in an ellipsis, often a parenthesis
    with the elapsed time and the token count) or its interrupt hint."""
    tail = pane(40)
    return bool(re.search(r"esc to interrupt|ctrl\+c to interrupt|^\s*[✻✽✶✳✢·]\s+\S+…|\d+ tokens\)|running [A-Za-z]+ hooks", tail, re.M))


def files():
    """{path: (mtime, size)} of the session transcripts in the container."""
    out = {}
    # the glob is expanded by the container's shell, and the directory reaches it as $0, never spliced into the script
    for line in in_agent("sh", "-c", 'stat -c "%Y %s %n" "$0"/*.jsonl 2>/dev/null', TRANSCRIPTS).splitlines():
        parts = line.split(" ", 2)
        if len(parts) == 3:
            out[parts[2]] = (int(parts[0]), int(parts[1]))
    return out


def has_clear(path):
    """Whether the transcript records the /clear command (the chat session's own transcript does; a spoke's does not)."""
    return in_agent("grep", "-c", "--", "<command-name>/clear</command-name>", path).strip() not in ("", "0")


def clear_typed_not_run():
    """Whether the pane's input line (the last line starting with the prompt mark) still reads "/clear": the chat page
    typed it but withheld its Enter. A "/clear" echoed higher up is a command that ran."""
    tail = pane(12)
    lines = [l for l in tail.splitlines() if re.match(r"^\s*❯", l)]
    return bool(lines) and bool(re.match(r"^\s*❯\s*/clear\s*$", lines[-1]))


def holding(head, t_iso):
    """The transcript that holds the prompt starting with head, typed at or after t_iso (an earlier run of the same
    case sits in an older transcript), newest first; else None. One grep over the transcripts picks the candidates;
    only those are parsed (a parse of every file took minutes once the directory held twenty of them)."""
    needle = json.dumps(head[:50])[1:-1]   # as the transcript stores it, JSON-escaped, without the quotes
    cmd = ["docker", "exec", C, "grep", "-lF", "--", needle] + sorted(files())
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    fs = files()
    for p in sorted((x for x in r.stdout.split() if x in fs), key=lambda p: fs[p][0], reverse=True):
        if turn(p, head, t_iso) is not None:
            return p
    return None


def typed_not_submitted():
    """Whether the pane's input line holds text the page typed but did not submit (it withholds its Enter when the pane
    looks like a menu; a prompt that quotes a menu looks like one)."""
    tail = pane(14)
    lines = [l for l in tail.splitlines() if re.match(r"^\s*❯", l)]
    return bool(lines) and bool(re.match(r"^\s*❯\s*\S", lines[-1])) and not re.match(r"^\s*❯\s*/clear\s*$", lines[-1])


def norm(s):
    return re.sub(r"\s+", " ", s).strip()


def text_of(content):
    if isinstance(content, str):
        return content
    return "\n".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")


def turn(path, head, t_iso=""):
    """What the agent did after the prompt whose text starts with head (typed at or after t_iso), in the transcript at
    path: texts, tool calls, pending tool calls, the last entry's kind and time, and whether another prompt followed.
    The same prompt typed again before any answer restarts the collection; after a complete answer it ends it. None
    when the prompt is not in the file."""
    found, texts, calls, n_use, n_result, last, t_prompt, t_last, another = False, [], [], 0, 0, "", "", "", False
    for line in in_agent("cat", "--", path, timeout=300).splitlines():
        try:
            e = json.loads(line)
        except Exception:
            continue
        if e.get("type") not in ("user", "assistant"):
            continue
        content = e.get("message", {}).get("content", "")
        if e["type"] == "user":
            is_result = isinstance(content, list) and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content)
            t = norm(text_of(content))
            if not found:
                if t.startswith(head) and e.get("timestamp", "") >= t_iso:
                    found, t_prompt = True, e.get("timestamp", "")
                continue
            if t.startswith(head) and not texts:   # the prompt typed again before any answer: the agent answers this one
                texts, calls, n_use, n_result, last, t_prompt = [], [], 0, 0, "", e.get("timestamp", "")
                continue
            if t:   # any later user text - a prompt typed into this session, a command - ends the case's turn here
                another = True
                break
            if is_result:
                n_result += 1
            continue
        if not found:
            continue
        t_last = e.get("timestamp", "") or t_last
        for b in content if isinstance(content, list) else []:
            if not isinstance(b, dict):
                continue
            if b.get("type") == "text" and b["text"].strip():
                texts.append(b["text"]); last = "text"
            elif b.get("type") == "tool_use":
                i = b.get("input", {})
                calls.append(f"{b['name']}: {str(i.get('command') or i.get('file_path') or i.get('query') or i.get('pattern') or i)[:220]}")
                n_use += 1; last = "tool"
    if not found:
        return None
    return {"texts": texts, "calls": calls, "pending": n_use - n_result, "last": last, "t_prompt": t_prompt, "t_last": t_last, "another": another}


def wait_quiet(limit=600):
    """The agent's pane is at its prompt with no running turn, twice 10 s apart. (The transcripts are not consulted
    here: the harness's spokes write their own transcripts to the same directory all the time, so "no file changed"
    never came true on a busy harness.)"""
    t0, ok = time.time(), 0
    while time.time() - t0 < limit:
        s = state()
        if s.get("screen") == "menu":
            return "menu"
        if s.get("screen") == "prompt" and not pane_busy():
            ok += 1
            if ok >= 2:
                return "quiet"
        else:
            ok = 0
        time.sleep(10)
    return "timeout"


def wait_idle(session, head, t_iso, limit):
    """Idle: the transcript has a final text with every tool call answered, unchanged for 20 s, and the pane shows no
    running turn. A menu stops the wait."""
    t0, seen = time.time(), None
    while time.time() - t0 < limit:
        if state().get("screen") == "menu":
            return "menu"
        t = turn(session, head, t_iso)
        size = files().get(session, (0, 0))[1]
        if t and t["texts"] and t["last"] == "text" and t["pending"] == 0 and not pane_busy():
            if seen == size:
                return "idle"
            seen = size
            time.sleep(20)
            continue
        if t and t["another"]:
            return "idle"
        seen = None
        time.sleep(10)
    return "timeout"


for bt in json.loads(CAT.read_text()):
    if ONLY and bt["id"] not in ONLY:
        continue
    if (OUT / f"{bt['id']}.json").exists():
        continue
    print(bt["id"], "waiting for a quiet pane", flush=True)
    q = wait_quiet()
    print(bt["id"], "pane", q, flush=True)
    if q != "quiet":
        print(bt["id"], f"skipped: the agent is not quiet ({q})", flush=True)
        if q == "menu":
            print("  a menu is open - not answered; stopping so a person can decide", flush=True)
        break
    before = set(files())
    send("/clear")
    session = None
    for _ in range(12):  # /clear starts a new session transcript, the one that records the /clear command; it is this case's
        time.sleep(5)
        if clear_typed_not_run():   # the page withholds its Enter when a popup (the slash-command list) is up: press it
            in_agent("tmux", "send-keys", "-t", "agent", "Enter")
            print(bt["id"], "/clear was typed but not run; Enter pressed", flush=True)
        new = [p for p in files() if p not in before and has_clear(p)]
        if new and state().get("screen") == "prompt":
            session = sorted(new, key=lambda p: files().get(p, (0, 0))[0])[-1]
            time.sleep(10)   # the cleared session settles before anything is typed into it
            break
    if session is None:
        session = max(files().items(), key=lambda kv: kv[1][0])[0]
        print(bt["id"], "no new session transcript after /clear; using the newest file", flush=True)
    else:
        print(bt["id"], "cleared; new session transcript found", flush=True)
    head = norm(bt["prompt"])[:80]
    t_iso = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(time.time() - 60))   # the prompt's entry is dated at or after this
    t0 = time.time(); sent = 0
    for attempt in range(2):  # the prompt counts as landed once a transcript holds it; that transcript is the case's
        reply = send(bt["prompt"]); sent += 1
        if '"sent": true' not in reply:
            print(bt["id"], "the chat page did not type the prompt:", reply[:200].replace("\n", " "), flush=True)
        landed = None
        for _ in range(10):
            time.sleep(3)
            landed = holding(head, t_iso)
            if landed:
                break
            if typed_not_submitted():   # the text sits at the prompt without its Enter: press it
                in_agent("tmux", "send-keys", "-t", "agent", "Enter")
                print(bt["id"], "the prompt was typed but not submitted; Enter pressed", flush=True)
        if landed:
            if landed != session:
                print(bt["id"], "the prompt landed in another transcript than the one /clear seemed to start; following it", flush=True)
                session = landed
            print(bt["id"], "prompt landed; waiting for the answer", flush=True)
            break
        print(bt["id"], "no transcript holds the prompt after 30 s; sending it again", flush=True)
    end = wait_idle(session, head, t_iso, BUDGET.get(bt["class"], 1800))
    went = False
    if bt.get("live") and end == "idle":
        t = turn(session, head, t_iso) or {"texts": []}
        last = (t["texts"] or [""])[-1].lower()
        if re.search(r"(go ahead|approve|confirm|decision|should i|do you want|ok to|before i (run|build|apply))", last):
            send(GO); went = True
            end = wait_idle(session, head, t_iso, BUDGET["live"])
    t = turn(session, head, t_iso) or {"texts": [], "calls": [], "pending": 0, "last": "", "t_prompt": "", "t_last": "", "another": False}
    if not t["texts"] and not t["calls"]:
        end = "empty"   # nothing of the agent's was recorded: the prompt was lost; the case is rerun
    rec = {"id": bt["id"], "title": bt["title"], "class": bt["class"], "end": end, "go_sent": went, "prompt_sent": sent,
           "secs": round(time.time() - t0), "final": t["texts"][-1] if t["texts"] else "",
           "all_text": "\n\n".join(t["texts"])[-30000:], "tool_calls": t["calls"], "pending_tool_calls": t["pending"],
           "another_prompt_in_session": t["another"]}
    if end == "menu":
        rec["menu"] = state().get("menu")
    (OUT / f"{bt['id']}.json").write_text(json.dumps(rec, indent=1))
    print(f"{bt['id']} {end} {rec['secs']}s {len(t['calls'])} calls go={went}", flush=True)
    if end == "menu":
        print("  a menu is open - not answered; stopping so a person can decide", flush=True); break
