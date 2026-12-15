#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Unit test of who may drive the agent through Slack: /agent/slack-watch.sh puts in the inbox
# only the messages of the people SLACK_ALLOWED_USERS names (empty, the shipped default: no one; * or anyone, the same:
# every person of the bot's own workspace, which users.info confirms per sender), never another bot's, and the agent's own
# posts as before; /agent/slack-chat.sh, /agent/loop.sh and /agent/loop-once.sh default to the safe option values,
# --dangerously-skip-permissions being the opt-in. Offline: a local Slack stub (127.0.0.1:18321) with two channels - C0TEST,
# the workspace's own, and C0SHARED, a shared channel with members of other workspaces. Each check FAILS on what it guards:
#   1. syntax; the three scripts' shipped option defaults are the safe values, word for word
#   2. SLACK_ALLOWED_USERS unset: no person's message reaches the inbox (the agent's own post does), the run says why
#      on stderr (WARNING: SLACK_ALLOWED_USERS is empty ..., counting the 4 people's messages left out), its summary
#      counts the 6 messages it did not take and reads allowlist=none, the cursor still moves past every message read
#   3. SLACK_ALLOWED_USERS=<one person>: that person's top-level message and their reply in a stranger's thread are
#      taken; the stranger's messages and two other bots' (bot_id; subtype bot_message) are not, the run's summary
#      counts them (left_out=4 allowlist=1), no WARNING, and the stranger's thread is still registered
#   4. SLACK_ALLOWED_USERS=* and =anyone in the shared channel: the people users.info places in the bot's workspace
#      (team_id auth.test gave; an Enterprise member whose enterprise_user.teams lists it) are taken - top-level, a thread
#      parent and a reply in it; a member of another workspace (top-level, and a reply in an own member's thread), a member
#      of a sister workspace of the same Enterprise org and a sender users.info does not find (user_not_found) are left
#      out and counted (left_out=4); users.info is asked once per sender; the identity records team_id; the answers are
#      kept in user-teams (own|other, the workspace), the one that could not be placed is not; two WARNINGs on stderr say
#      who may instruct the agent and that users.info could not place one sender
#   5. SLACK_ALLOWED_USERS=anyone, and =* in the workspace's own channel: every person's message, still no other bot's;
#      the summary reads allowlist=everyone, and a WARNING says every person of this workspace in SLACK_CHANNELS may
#      instruct the agent
#   6. a user ID the list names beside the * is admitted whatever its workspace: the other workspace's member, named, is
#      taken (top-level and reply), and users.info is never asked about them
#   7. no * in the list: no users.info call at all
#   8. the answers are reused: a second run asks users.info only about the sender it could not place; with
#      SLACK_USER_TEAM_TTL=0 it asks about every sender again; answers kept for another workspace (a token of another
#      workspace) are not used, and the file then holds this workspace's answers only
#   9. a rate-limited users.info (HTTP 429) ends the run: exit 1, the error on stderr, nothing in the inbox, no cursor
#      moved, Retry-After recorded; the next run takes the messages. So does an internal_error answer (an error Slack
#      calls temporary): it is not read as "not of this workspace", which would drop the messages for good
#  10. a token whose auth.test gives no team_id: the * admits no person (fail-closed, left_out=8, a WARNING says why), no
#      users.info call; a user ID the list names is still taken
#  11. a value that is neither user IDs and * nor the word anyone alone stops the watch (exit 1), naming the setting, and so
#      does a SLACK_USER_TEAM_TTL that is not a number of seconds
#  12. PLANTED CONTROL: a watcher without the filter puts the stranger's message in the inbox, and check 3 fails on it
#  13. PLANTED CONTROL: a watcher whose * admits every person without the workspace check puts the other workspace's
#      member's message in the inbox, and check 4 fails on it
# Test-local: TEST_SLACK_SENDERS_DIR (default /tmp/slack-senders-smoke); never /wd.

AGENT_DIR=${AGENT_DIR:-/agent}
D=${TEST_SLACK_SENDERS_DIR:-/tmp/slack-senders-smoke}
PORT=18321
STUB_PID=""
cleanup() { [ -n "${STUB_PID}" ] && kill "${STUB_PID}" 2> /dev/null; }
fail() { echo "Test-slack-senders FAILED: $*"; cleanup; exit 1; }
trap cleanup EXIT
rm -rf "${D:?}" && mkdir -p "${D}" || fail "cannot create ${D}"

# 1. syntax and the shipped defaults
for S in slack-watch.sh slack-chat.sh loop.sh loop-once.sh; do bash -n "${AGENT_DIR}/${S}" || fail "1: ${S}"; done
LOOP_SAFE='--allowedTools Bash(/agent/slack-post.sh:*) Bash(/agent/slack-upload.sh:*) Bash(/agent/recall.sh:*) Bash(/agent/bus-answer.sh:*) --permission-mode acceptEdits'
CHAT_SAFE='--allowedTools Bash(/agent/slack-post.sh:*) Bash(/agent/slack-upload.sh:*) Bash(/agent/goals-add.sh:*) --permission-mode acceptEdits'
grep -qxF "SLACK_CHAT_CLAUDE_OPTS=\${SLACK_CHAT_CLAUDE_OPTS:-\"${CHAT_SAFE}\"}" "${AGENT_DIR}/slack-chat.sh" \
	|| fail "1: slack-chat.sh does not default SLACK_CHAT_CLAUDE_OPTS to the safe value"
for S in loop.sh loop-once.sh; do
	grep -qxF "AUTONOMY_LOOP_CLAUDE_OPTS=\${AUTONOMY_LOOP_CLAUDE_OPTS:-\"${LOOP_SAFE}\"}" "${AGENT_DIR}/${S}" \
		|| fail "1: ${S} does not default AUTONOMY_LOOP_CLAUDE_OPTS to the safe value"
done
echo "ok 1 - syntax; the responder and both loops default to their safe values (the permission bypass is an opt-in)"

# the stub: auth.test, users.info, and conversations.history and conversations.replies of two channels, newest first,
# honouring oldest; every call is logged ("<method> <user>") to requests.log; stub-mode holds noteam (auth.test gives no
# team_id), ratelimit (users.info answers HTTP 429) or internal (users.info answers internal_error)
cat > "${D}/stub.py" << 'PY'
import http.server, json, os, sys, urllib.parse
B = sys.argv[2]   # the messages are minutes old: an old thread would be retired from the registry, unpolled
LOG, MODE = sys.argv[3] + "/requests.log", sys.argv[3] + "/stub-mode"
PARENT = {"ts": B + ".000400", "user": "U0STRANGER", "text": "stranger's thread", "reply_count": 1, "thread_ts": B + ".000400"}
REPLY = {"ts": B + ".000500", "user": "U0ALLOWED", "text": "allowed reply in the stranger's thread", "thread_ts": B + ".000400"}
HISTORY = [
    {"ts": B + ".000700", "user": "U0AGENT", "bot_id": "B0AGENT", "text": "the agent's own post"},
    {"ts": B + ".000600", "bot_id": "B0OTHER", "subtype": "bot_message", "text": "another bot, no user"},
    {"ts": B + ".000300", "user": "U0OTHERBOT", "bot_id": "B0OTHER2", "text": "another bot with a user field"},
    PARENT,
    {"ts": B + ".000200", "user": "U0STRANGER", "text": "stranger top-level"},
    {"ts": B + ".000100", "user": "U0ALLOWED", "text": "allowed top-level"},
]
# the shared channel: the bot's workspace is T0TEST
S_PARENT = {"ts": B + ".001600", "user": "U0OWNMATE", "text": "own mate's thread", "reply_count": 2, "thread_ts": B + ".001600"}
S_REPLIES = [
    {"ts": B + ".001700", "user": "U0FOREIGN", "text": "foreign reply in the own mate's thread", "thread_ts": B + ".001600"},
    {"ts": B + ".001800", "user": "U0GRID", "text": "grid reply in the own mate's thread", "thread_ts": B + ".001600"},
]
SHARED = [
    S_PARENT,
    {"ts": B + ".001500", "user": "U0GONE", "text": "gone sender top-level"},
    {"ts": B + ".001400", "user": "U0GRIDOUT", "text": "grid sister top-level"},
    {"ts": B + ".001300", "user": "U0GRID", "text": "grid member top-level"},
    {"ts": B + ".001200", "user": "U0OWNMATE", "text": "own mate top-level"},
    {"ts": B + ".001100", "user": "U0FOREIGN", "text": "foreign top-level"},
]
USERS = {
    "U0ALLOWED": {"id": "U0ALLOWED", "team_id": "T0TEST"},
    "U0STRANGER": {"id": "U0STRANGER", "team_id": "T0TEST"},
    "U0OWNMATE": {"id": "U0OWNMATE", "team_id": "T0TEST"},
    "U0FOREIGN": {"id": "U0FOREIGN", "team_id": "T0OTHER", "is_stranger": False},
    "U0GRID": {"id": "U0GRID", "team_id": "T0SISTER", "enterprise_user": {"enterprise_id": "E0ORG", "teams": ["T0SISTER", "T0TEST"]}},
    "U0GRIDOUT": {"id": "U0GRIDOUT", "team_id": "T0SISTER", "enterprise_user": {"enterprise_id": "E0ORG", "teams": ["T0SISTER"]}},
}
CHANNELS = {"C0TEST": (HISTORY, {PARENT["ts"]: [PARENT, REPLY]}), "C0SHARED": (SHARED, {S_PARENT["ts"]: [S_PARENT] + S_REPLIES})}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        u = urllib.parse.urlsplit(self.path); q = dict(urllib.parse.parse_qsl(u.query)); m = u.path.rsplit("/", 1)[-1]
        mode = open(MODE).read().strip() if os.path.exists(MODE) else ""
        with open(LOG, "a") as f:
            f.write(m + " " + q.get("user", "-") + "\n")
        status, extra = 200, {}
        hist, threads = CHANNELS.get(q.get("channel"), ([], {}))
        if m == "auth.test":
            body = {"ok": True, "user_id": "U0AGENT", "team": "Test Workspace", "user": "agent"}
            if mode != "noteam":
                body["team_id"] = "T0TEST"
        elif m == "users.info" and mode == "ratelimit":
            status, extra, body = 429, {"Retry-After": "1"}, {"ok": False, "error": "ratelimited"}
        elif m == "users.info" and mode == "internal":
            body = {"ok": False, "error": "internal_error"}
        elif m == "users.info":
            body = {"ok": True, "user": USERS[q.get("user")]} if q.get("user") in USERS else {"ok": False, "error": "user_not_found"}
        elif m == "conversations.history":
            body = {"ok": True, "messages": [x for x in hist if float(x["ts"]) > float(q.get("oldest", "0"))], "has_more": False}
        elif m == "conversations.replies":
            body = {"ok": True, "messages": threads.get(q.get("ts"), []), "has_more": False}
        else:
            body = {"ok": False, "error": "unknown_method"}
        data = json.dumps(body).encode()
        self.send_response(status); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data)))
        for k, v in extra.items():
            self.send_header(k, v)
        self.end_headers(); self.wfile.write(data)
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
BASE=$(( $(date +%s) - 600 ))
python3 -I "${D}/stub.py" ${PORT} ${BASE} "${D}" > "${D}/stub.log" 2>&1 &
STUB_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/auth.test" && break; sleep 0.1; done

watch()
{
	# watch <state dir> <script> [VAR=value ...] - one watch run against the stub from a cursor before every message of
	# both channels (SLACK_CHANNELS=C0TEST unless a VAR says otherwise)
	local S=$1 W=$2; shift 2
	mkdir -p "${S}"
	for C in C0TEST C0SHARED; do echo "$(( BASE - 100 )).000000" > "${S}/cursor-${C}"; done
	env -u SLACK_ALLOWED_USERS -u SLACK_USER_TEAM_TTL SLACK_CHANNELS=C0TEST "$@" SLACK_API_BASE="http://127.0.0.1:${PORT}" \
		SLACK_BOT_TOKEN=xoxb-stub SLACK_DIR="${S}" bash "${W}" > "${S}/out" 2> "${S}/err"
}
texts() { python3 -I -c 'import json,sys; [print(json.loads(l)["text"]) for l in open(sys.argv[1]) if l.strip()]' "$1/inbox.jsonl" 2> /dev/null | sort; }
# lookups - the users.info calls the stub got since the last reset (requests.log emptied), one user a line, sorted
lookups() { awk '$1 == "users.info" { print $2 }' "${D}/requests.log" 2> /dev/null | sort; }
reset_log() { : > "${D}/requests.log"; }
mode() { printf '%s\n' "$1" > "${D}/stub-mode"; }

# 2. the shipped default: no one
watch "${D}/none" "${AGENT_DIR}/slack-watch.sh" || fail "2: the watch failed: $(tail -3 "${D}/none/err")"
[ "$(texts "${D}/none")" == "the agent's own post" ] || fail "2: with SLACK_ALLOWED_USERS unset the inbox holds: $(texts "${D}/none" | tr '\n' '|')"
grep -qF "WARNING: SLACK_ALLOWED_USERS is empty, so no person's message reaches the agent (4 left out in this run)" "${D}/none/err" \
	|| fail "2: the run does not say why no message was taken (the 4 people's messages; the bots' are not people): $(cat "${D}/none/err")"
grep -q ' new=6 replies=1 deferred=0 left_out=6 allowlist=none inbox=1$' "${D}/none/out" \
	|| fail "2: the run's summary does not count the 6 messages it did not take and read allowlist=none: $(grep 'Watch complete' "${D}/none/out")"
[ "$(cat "${D}/none/cursor-C0TEST")" == "${BASE}.000700" ] || fail "2: the cursor did not move past the messages read ($(cat "${D}/none/cursor-C0TEST"))"
echo "ok 2 - SLACK_ALLOWED_USERS unset: no person's message reaches the inbox (the agent's own post does), with a WARNING; the summary counts them (left_out=6 allowlist=none); the cursor moves past them"

# check3 <state dir> <watch script> - check 3 on one run of <watch script> with SLACK_ALLOWED_USERS=U0ALLOWED: prints the
# first property that does not hold and returns 1 (check 12 runs it on a watcher without the filter, which must fail it)
check3()
{
	local S=$1 W=$2 WANT
	watch "${S}" "${W}" SLACK_ALLOWED_USERS=U0ALLOWED || { echo "the watch failed: $(tail -3 "${S}/err")"; return 1; }
	WANT=$(printf '%s\n' "allowed reply in the stranger's thread" "allowed top-level" "the agent's own post" | sort)
	[ "$(texts "${S}")" == "${WANT}" ] || { echo "with SLACK_ALLOWED_USERS=U0ALLOWED the inbox holds: $(texts "${S}" | tr '\n' '|')"; return 1; }
	grep -q ' new=6 replies=1 deferred=0 left_out=4 allowlist=1 inbox=3$' "${S}/out" \
		|| { echo "the run's summary does not count the 4 messages it did not take (the stranger's 2, the other bots' 2): $(grep 'Watch complete' "${S}/out")"; return 1; }
	grep -q "WARNING" "${S}/err" && { echo "a WARNING although the list names the person: $(grep WARNING "${S}/err")"; return 1; }
	grep -q "^${BASE}.000400 " "${S}/threads-C0TEST" || { echo "the stranger's thread is not in the registry (an allowed reply in it would be lost)"; return 1; }
}

# 3. one person
R=$(check3 "${D}/one" "${AGENT_DIR}/slack-watch.sh") || fail "3: ${R}"
echo "ok 3 - SLACK_ALLOWED_USERS=U0ALLOWED: that person's message and reply are taken; the stranger's and two other bots' are not, and are counted (left_out=4 allowlist=1); no WARNING"

SHARED_TAKEN=$(printf '%s\n' "grid member top-level" "grid reply in the own mate's thread" "own mate top-level" "own mate's thread" | sort)
# check4 <state dir> <watch script> <value> - check 4 on one run of <watch script> over the shared channel with
# SLACK_ALLOWED_USERS=<value>: prints the first property that does not hold and returns 1 (check 13 runs it on a watcher
# without the workspace check, which must fail it)
check4()
{
	local S=$1 W=$2 V=$3 WANT
	reset_log
	watch "${S}" "${W}" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS="${V}" || { echo "the watch failed: $(tail -3 "${S}/err")"; return 1; }
	[ "$(texts "${S}")" == "${SHARED_TAKEN}" ] \
		|| { echo "with SLACK_ALLOWED_USERS=${V} the shared channel's inbox holds: $(texts "${S}" | tr '\n' '|') - expected the people of the bot's workspace only: $(printf '%s' "${SHARED_TAKEN}" | tr '\n' '|')"; return 1; }
	grep -q ' new=6 replies=2 deferred=0 left_out=4 allowlist=everyone inbox=4$' "${S}/out" \
		|| { echo "the run's summary does not count the 4 messages of senders outside the workspace: $(grep 'Watch complete' "${S}/out")"; return 1; }
	WANT=$(printf '%s\n' U0FOREIGN U0GONE U0GRID U0GRIDOUT U0OWNMATE)
	[ "$(lookups)" == "${WANT}" ] || { echo "users.info was not asked exactly once about each of the 5 senders: $(lookups | tr '\n' ' ')"; return 1; }
	grep -qx 'user_id=U0AGENT team_id=T0TEST team=Test Workspace user=agent' "${S}/identity" \
		|| { echo "the identity does not record the workspace: $(cat "${S}/identity")"; return 1; }
	WANT=$(printf '%s\n' "U0FOREIGN other T0TEST" "U0GRID own T0TEST" "U0GRIDOUT other T0TEST" "U0OWNMATE own T0TEST")
	[ "$(awk '{ print $1, $2, $4 }' "${S}/user-teams" | sort)" == "${WANT}" ] \
		|| { echo "user-teams does not hold the 4 answers (own|other, the workspace), and only them: $(tr '\n' '|' < "${S}/user-teams")"; return 1; }
	grep -qF "WARNING: SLACK_ALLOWED_USERS holds * (or is anyone), so every person of this workspace (T0TEST) in SLACK_CHANNELS may instruct the agent (4 message(s) of people taken in this run; 4 of people of other workspaces, or not placed in this one, left out)" "${S}/err" \
		|| { echo "the run does not say who may instruct the agent and how many were left out: $(cat "${S}/err")"; return 1; }
	grep -qF "WARNING: users.info answered user_not_found for 1 sender(s) in this run, so their workspace is not known and the * did not admit their messages" "${S}/err" \
		|| { echo "the run does not name the sender users.info could not place: $(cat "${S}/err")"; return 1; }
}

# 4. * and anyone in a shared channel: the people of the bot's own workspace only
for V in '*' anyone; do
	R=$(check4 "${D}/shared-$([ "${V}" == "*" ] && echo star || echo anyone)" "${AGENT_DIR}/slack-watch.sh" "${V}") || fail "4: ${R}"
done
echo "ok 4 - SLACK_ALLOWED_USERS=* and =anyone in a shared channel: the people users.info places in the bot's workspace (an Enterprise member whose teams list it too) are taken; a member of another workspace, of a sister workspace and a sender users.info does not find are left out and counted (left_out=4); one lookup per sender, the answers kept; two WARNINGs"

# 5. anyone, and * (the same) in the workspace's own channel: every person, with a WARNING
for V in anyone '*'; do
	S=${D}/any-$([ "${V}" == "*" ] && echo star || echo anyone)
	watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_ALLOWED_USERS="${V}" || fail "5: SLACK_ALLOWED_USERS=${V}: the watch failed: $(tail -3 "${S}/err")"
	WANT=$(printf '%s\n' "allowed reply in the stranger's thread" "allowed top-level" "stranger top-level" "stranger's thread" "the agent's own post" | sort)
	[ "$(texts "${S}")" == "${WANT}" ] || fail "5: with SLACK_ALLOWED_USERS=${V} the inbox holds: $(texts "${S}" | tr '\n' '|')"
	grep -q ' new=6 replies=1 deferred=0 left_out=2 allowlist=everyone inbox=5$' "${S}/out" \
		|| fail "5: SLACK_ALLOWED_USERS=${V}: the run's summary does not count the 2 other bots' messages and read allowlist=everyone: $(grep 'Watch complete' "${S}/out")"
	grep -qF "WARNING: SLACK_ALLOWED_USERS holds * (or is anyone), so every person of this workspace (T0TEST) in SLACK_CHANNELS may instruct the agent (4 message(s) of people taken in this run; 0 of people of other workspaces, or not placed in this one, left out)" "${S}/err" \
		|| fail "5: SLACK_ALLOWED_USERS=${V}: the run does not warn that every person of this workspace in SLACK_CHANNELS may instruct the agent: $(cat "${S}/err")"
done
echo "ok 5 - SLACK_ALLOWED_USERS=anyone and =* in the workspace's own channel: every person's message, no other bot's; the summary reads allowlist=everyone, and a WARNING says every person of this workspace in SLACK_CHANNELS may instruct the agent"

# 6. a user ID named beside the *: admitted whatever its workspace, never looked up
S=${D}/named-foreign
reset_log
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*,U0FOREIGN' || fail "6: the watch failed: $(tail -3 "${S}/err")"
WANT=$(printf '%s\n' "${SHARED_TAKEN}" "foreign top-level" "foreign reply in the own mate's thread" | sort)
[ "$(texts "${S}")" == "${WANT}" ] || fail "6: with SLACK_ALLOWED_USERS=*,U0FOREIGN the inbox holds: $(texts "${S}" | tr '\n' '|')"
grep -q ' left_out=2 allowlist=everyone inbox=6$' "${S}/out" || fail "6: the run's summary does not count the 2 senders left out: $(grep 'Watch complete' "${S}/out")"
lookups | grep -qx U0FOREIGN && fail "6: users.info was asked about U0FOREIGN, whom the list names"
[ "$(lookups | grep -c .)" == "4" ] || fail "6: users.info was not asked about the 4 other senders only: $(lookups | tr '\n' ' ')"
echo "ok 6 - a user ID named beside the * is taken whatever its workspace (the other workspace's member, top-level and reply), with no lookup"

# 7. no * in the list: no lookup at all
S=${D}/no-star
reset_log
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS=U0OWNMATE || fail "7: the watch failed: $(tail -3 "${S}/err")"
[ "$(texts "${S}")" == "$(printf '%s\n' "own mate top-level" "own mate's thread" | sort)" ] || fail "7: with SLACK_ALLOWED_USERS=U0OWNMATE the inbox holds: $(texts "${S}" | tr '\n' '|')"
[ -z "$(lookups)" ] || fail "7: users.info was asked although the list holds no *: $(lookups | tr '\n' ' ')"
[ -e "${S}/user-teams" ] && fail "7: user-teams was written although the list holds no *"
echo "ok 7 - no * in the list: no users.info call, no user-teams file"

# 8. the answers are reused, for SLACK_USER_TEAM_TTL and for this workspace only
S=${D}/shared-star
reset_log
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' || fail "8: the second run failed: $(tail -3 "${S}/err")"
[ "$(lookups)" == "U0GONE" ] || fail "8: a second run asked users.info about senders it had placed (only U0GONE, not placed, is asked again): $(lookups | tr '\n' ' ')"
reset_log
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' SLACK_USER_TEAM_TTL=0 || fail "8: the TTL=0 run failed: $(tail -3 "${S}/err")"
[ "$(lookups | grep -c .)" == "5" ] || fail "8: with SLACK_USER_TEAM_TTL=0 the run did not ask about the 5 senders again: $(lookups | tr '\n' ' ')"
awk '{ sub(/ T0TEST$/, " T0ELSE"); print }' "${S}/user-teams" > "${S}/user-teams.planted" && mv "${S}/user-teams.planted" "${S}/user-teams"
reset_log
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' || fail "8: the run after the planted workspace failed: $(tail -3 "${S}/err")"
[ "$(lookups | grep -c .)" == "5" ] || fail "8: answers kept for another workspace were used: $(lookups | tr '\n' ' ') asked"
grep -q 'T0ELSE' "${S}/user-teams" && fail "8: user-teams still holds the other workspace's answers: $(tr '\n' '|' < "${S}/user-teams")"
[ "$(grep -c ' T0TEST$' "${S}/user-teams")" == "4" ] || fail "8: user-teams does not hold the 4 answers of this workspace: $(tr '\n' '|' < "${S}/user-teams")"
echo "ok 8 - the answers are reused: a second run asks only about the sender it could not place; SLACK_USER_TEAM_TTL=0 asks again; answers kept for another workspace are not used and are dropped"

# 9. a rate-limited users.info ends the run before anything is committed; the next run takes the messages
S=${D}/ratelimited
mode ratelimit
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' && fail "9: the watch exited 0 although users.info was rate limited"
mode ""
grep -q "^ERROR: users.info for U0[A-Z]* failed (ratelimited)" "${S}/err" || fail "9: the run does not say users.info was rate limited: $(cat "${S}/err")"
[ -s "${S}/inbox.jsonl" ] && fail "9: the inbox got messages although the run ended: $(texts "${S}" | tr '\n' '|')"
[ "$(cat "${S}/cursor-C0SHARED")" == "$(( BASE - 100 )).000000" ] || fail "9: the cursor moved although the run ended ($(cat "${S}/cursor-C0SHARED"))"
[ "$(cat "${S}/retry-after" 2> /dev/null)" == "1" ] || fail "9: the Retry-After seconds were not recorded"
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' || fail "9: the next run failed: $(tail -3 "${S}/err")"
[ "$(texts "${S}")" == "${SHARED_TAKEN}" ] || fail "9: the next run did not take the messages: $(texts "${S}" | tr '\n' '|')"
# the same for an internal_error answer: a temporary error, not a verdict on the sender
S=${D}/internal
mode internal
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' && { mode ""; fail "9: the watch exited 0 although users.info answered internal_error"; }
mode ""
grep -q "^ERROR: users.info for U0[A-Z]* failed (internal_error)" "${S}/err" || fail "9: the run does not say users.info answered internal_error: $(cat "${S}/err")"
[ -s "${S}/inbox.jsonl" ] && fail "9: internal_error: the inbox got messages although the run ended: $(texts "${S}" | tr '\n' '|')"
[ "$(cat "${S}/cursor-C0SHARED")" == "$(( BASE - 100 )).000000" ] || fail "9: internal_error: the cursor moved although the run ended ($(cat "${S}/cursor-C0SHARED"))"
[ -s "${S}/user-teams" ] && fail "9: internal_error: an answer was kept although users.info placed no sender: $(tr '\n' '|' < "${S}/user-teams")"
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' || fail "9: internal_error: the next run failed: $(tail -3 "${S}/err")"
[ "$(texts "${S}")" == "${SHARED_TAKEN}" ] || fail "9: internal_error: the next run did not take the messages: $(texts "${S}" | tr '\n' '|')"
echo "ok 9 - a rate-limited users.info ends the run (exit 1, said on stderr, nothing in the inbox, no cursor moved, Retry-After recorded), and so does an internal_error answer; the next run takes the messages"

# 10. auth.test without team_id: the * admits nobody (fail-closed); a named ID still does
S=${D}/noteam
mode noteam
reset_log
watch "${S}" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*' || { mode ""; fail "10: the watch failed: $(tail -3 "${S}/err")"; }
[ -z "$(texts "${S}")" ] || { mode ""; fail "10: with no team_id the * still admitted: $(texts "${S}" | tr '\n' '|')"; }
grep -q ' left_out=8 allowlist=everyone inbox=0$' "${S}/out" || { mode ""; fail "10: the run's summary does not count the 8 messages left out: $(grep 'Watch complete' "${S}/out")"; }
grep -qF "WARNING: SLACK_ALLOWED_USERS holds * (or is anyone), but auth.test gave no team_id for the token, so no sender's workspace can be checked and the * admits nobody (8 message(s) of people left out in this run" "${S}/err" \
	|| { mode ""; fail "10: the run does not say why the * admitted nobody: $(cat "${S}/err")"; }
[ -z "$(lookups)" ] || { mode ""; fail "10: users.info was asked although the workspace is not known: $(lookups | tr '\n' ' ')"; }
watch "${D}/noteam-named" "${AGENT_DIR}/slack-watch.sh" SLACK_CHANNELS=C0SHARED SLACK_ALLOWED_USERS='*,U0FOREIGN' || { mode ""; fail "10: the named run failed"; }
mode ""
[ "$(texts "${D}/noteam-named")" == "$(printf '%s\n' "foreign reply in the own mate's thread" "foreign top-level" | sort)" ] \
	|| fail "10: with no team_id the named user ID was not taken alone: $(texts "${D}/noteam-named" | tr '\n' '|')"
echo "ok 10 - a token whose auth.test gives no team_id: the * admits nobody (left_out=8, a WARNING says why), no lookup; a named user ID is still taken"

# 11. a value that is not a list of user IDs, or a TTL that is not a number
for V in "U0ALLOWED,bob" "anyone,U0ALLOWED" "u0lower"; do
	watch "${D}/bad" "${AGENT_DIR}/slack-watch.sh" SLACK_ALLOWED_USERS="${V}" && fail "11: SLACK_ALLOWED_USERS=${V} did not stop the watch"
	grep -q "SLACK_ALLOWED_USERS" "${D}/bad/err" || fail "11: SLACK_ALLOWED_USERS=${V}: the error does not name the setting: $(cat "${D}/bad/err")"
	rm -rf "${D:?}/bad"
done
watch "${D}/bad" "${AGENT_DIR}/slack-watch.sh" SLACK_ALLOWED_USERS='*' SLACK_USER_TEAM_TTL=1d && fail "11: SLACK_USER_TEAM_TTL=1d did not stop the watch"
grep -q "SLACK_USER_TEAM_TTL" "${D}/bad/err" || fail "11: SLACK_USER_TEAM_TTL=1d: the error does not name the setting: $(cat "${D}/bad/err")"
rm -rf "${D:?}/bad"
echo "ok 11 - a value that is neither user IDs and * nor anyone alone, and a SLACK_USER_TEAM_TTL that is not a number, stop the watch with an error naming the setting"

# 12. PLANTED CONTROL: without the filter the stranger's message is taken, and check 3 fails on it
sed "s/awk -F '\\\\t' '\$4 != \"0\"' \"\${BATCH}.all\" | cut -f3 > \"\${BATCH}\"/cut -f3 \"\${BATCH}.all\" > \"\${BATCH}\"/" \
	"${AGENT_DIR}/slack-watch.sh" > "${D}/watch-nofilter.sh"
cmp -s "${AGENT_DIR}/slack-watch.sh" "${D}/watch-nofilter.sh" && fail "12: the planted copy is identical to slack-watch.sh (the filter line moved?)"
R=$(check3 "${D}/nofilter" "${D}/watch-nofilter.sh") && fail "12: PLANTED CONTROL: check 3 passed on a watcher without the filter"
texts "${D}/nofilter" | grep -qx "stranger top-level" || fail "12: PLANTED CONTROL: without the filter the stranger's message still did not reach the inbox (${R})"
echo "ok 12 - PLANTED CONTROL: a watcher without the filter takes the stranger's message, and check 3 fails on it: ${R}"

# 13. PLANTED CONTROL: a * that admits every person, the workspace unchecked, takes the other workspace's member, and check
# 4 fails on it
python3 -I - "${AGENT_DIR}/slack-watch.sh" "${D}/watch-noteam.sh" << 'PY' || fail "13: the planted copy could not be made (the admission line moved?)"
import sys
s = open(sys.argv[1]).read()
old = "(allowed.includes(m.user) || (everyone && own.has(m.user)))"
assert s.count(old) == 1, s.count(old)
open(sys.argv[2], "w").write(s.replace(old, "(allowed.includes(m.user) || everyone)"))
PY
R=$(check4 "${D}/noteamcheck" "${D}/watch-noteam.sh" '*') && fail "13: PLANTED CONTROL: check 4 passed on a watcher whose * skips the workspace check"
texts "${D}/noteamcheck" | grep -qx "foreign top-level" || fail "13: PLANTED CONTROL: without the workspace check the other workspace's member still did not reach the inbox (${R})"
echo "ok 13 - PLANTED CONTROL: a watcher whose * skips the workspace check takes the other workspace's member, and check 4 fails on it: ${R}"

cleanup; STUB_PID=""
rm -rf "${D:?}"
echo "Test-slack-senders succeeded"
