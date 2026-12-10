#!/bin/bash

# Unit test of the doctor's slack row on who may instruct the agent (/agent/doctor.sh --check slack; README.md "Slack
# connectivity", "Setup doctor"; H-4): SLACK_ALLOWED_USERS is the list of people whose messages reach the agent, and the
# watch fails closed - an empty list admits no person (slack-watch.sh, test-slack-permissions.sh ok 4) - so a connected agent
# with the list empty answers nobody. The doctor says so: a proven connection with the list empty is a GAP with the two lines
# that end it, a * reads as every person, ids are counted. Offline and self-contained: SLACK_DOCTOR_BIN points at a stub of
# /agent/slack-doctor.sh that prints the rows of a connected workspace (or one GAP row when told to) and records each call,
# SETUP_DIR is a temporary directory, the token is a planted non-secret, nothing under /wd is touched and no network is used.
# A failed run keeps its trees and names them.
#
# Properties proven (each check FAILS if the property is removed):
#   1. the doctor parses (bash -n, its Python compiles)
#   2. token and channels set, the Slack doctor all PASS, SLACK_ALLOWED_USERS empty -> exit 1, the row "GAP connected, but
#      nobody is allowed to instruct the agent: set SLACK_ALLOWED_USERS (...)"; the remedy carries the ids line, the *
#      alternative as a COMMENT (never a second export, which would win over the ids when the block is pasted whole) and
#      the restart; the facts read allowed_users "none (nobody may instruct the agent)"; the Slack doctor ran once first
#      (the connection is proven before the list is judged)
#   3. SLACK_ALLOWED_USERS=* -> PASS, the row says every person in the channels may instruct the agent, the facts read
#      "everyone in the channels (*)"; "U0ALICE, *" reads the same (a * anywhere, split on commas and blanks as the watch does)
#   4. two ids -> PASS, the row says 2 person(s) may instruct the agent, the facts read "2 id(s)"
#   5. the Slack doctor reports a GAP (the token) with the list empty -> the row is that connection GAP, not the allowlist one
#      (the connection comes first), and the facts still carry the list's state
#   6. no token, the list empty -> "GAP not connected: no SLACK_BOT_TOKEN"; the setup steps carry the SLACK_ALLOWED_USERS
#      line; the Slack doctor never ran
#   7. no intake at all - SLACK_WATCH_ENABLED=false and SLACK_CHAT_ENABLED=false, a post-only deployment - with the list
#      empty -> PASS saying no intake runs and the list is not in use (facts "none (no intake runs: post-only)"); the watch
#      gate off alone (the chat responder runs the watch as its own intake), or the chat gate true, is still the allowlist GAP

D=$(mktemp -d)
BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
AGENT_DIR="${BASE_DIR%/}/agent"
DOCTOR=${AGENT_DIR}/doctor.sh
FAILED=""

fail()
{
	FAILED=1
	echo "Test-doctor-slack-allowlist FAILED: $1 (the trees are kept under ${D})"
	exit 1
}
cleanup() { [ -n "${FAILED}" ] || rm -rf "${D:?}"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- the Slack doctor stub: the rows of a connected workspace with two channels, each call appended to ${STUB_CALLS};
# with STUB_GAP=token, one GAP row for the token and exit 1 (the shape /agent/slack-doctor.sh prints, read by SLACK_ROW)
cat > "${D}/slack-doctor-stub.sh" << 'STUB'
#!/bin/bash
echo "call${*:+ $*}" >> "${STUB_CALLS}"
printf '%-5s %-22s %s\n' STATE CHECK DETAIL
if [ "${STUB_GAP}" == "token" ]; then
	printf '%-5s %-22s %s\n' GAP token "invalid_auth: the token was revoked (planted)"
	exit 1
fi
printf '%-5s %-22s %s\n' PASS token "bot user U0SELF, team T0TEST (planted)"
printf '%-5s %-22s %s\n' PASS scopes "channels:history channels:read chat:write users:read"
printf '%-5s %-22s %s\n' PASS chat:write "granted"
printf '%-5s %-22s %s\n' PASS channels "2 channel(s) listed"
printf '%-5s %-22s %s\n' PASS "channel C0TESTA" "member"
printf '%-5s %-22s %s\n' PASS "channel C0TESTB" "member"
exit 0
STUB
chmod +x "${D}/slack-doctor-stub.sh"

# --- helpers ---
# tree <name> - a fresh temp tree with a setup/ directory (SETUP_DIR: doctor.json, doctor.txt, the Slack doctor's tmp)
tree() { local T=${D}/$1; mkdir -p "${T}/setup"; : > "${T}/calls"; echo "${T}"; }
# doctor <tree> [VAR=value ...] - /agent/doctor.sh --check slack over <tree>: a planted token and two channels unless the
# variables given say otherwise, the stub as the Slack doctor; stdout in <tree>/out, stderr in <tree>/err, the exit code in RC
doctor()
{
	local T=$1
	shift
	RC=0
	env -u SLACK_ALLOWED_USERS SLACK_BOT_TOKEN=xoxb-planted-not-a-secret SLACK_CHANNELS=C0TESTA,C0TESTB SETUP_DIR="${T}/setup" \
		SLACK_DOCTOR_BIN="${D}/slack-doctor-stub.sh" STUB_CALLS="${T}/calls" DOCTOR_SLACK_WAIT=20 "$@" "${DOCTOR}" --check slack \
		> "${T}/out" 2> "${T}/err" || RC=$?
}
# row <tree> - the slack row of the doctor's text (state and found)
row() { grep -E '^  slack +' "$1/out" | head -1 | sed -E 's/^  slack +//'; }
# fact <tree> - the allowed_users fact of the slack entry of <tree>/setup/doctor.json
fact()
{
	python3 -c 'import json, sys
c = [c for c in json.load(open(sys.argv[1]))["checks"] if c["id"] == "slack"][0]
print(c["facts"].get("allowed_users"))' "$1/setup/doctor.json"
}
calls() { grep -c . "$1/calls" 2>/dev/null || true; }

# --- 1. syntax ---
bash -n "${DOCTOR}" || fail "doctor.sh does not parse"
sed -n "/^exec python3 -I - \"\$@\" << 'PY'\$/,/^PY\$/p" "${DOCTOR}" | sed '1d;$d' | python3 -c 'import ast, sys; ast.parse(sys.stdin.read())' \
	|| fail "the doctor's Python does not compile"
echo "ok 1 - syntax"

# --- 2. connected, the list empty: a GAP naming who may not instruct the agent, with the two lines that end it ---
T=$(tree a)
doctor "${T}" SLACK_ALLOWED_USERS=
[ "${RC}" == "1" ] || fail "connected with the list empty: expected exit 1 (a GAP), got ${RC}: $(row "${T}") $(cat "${T}/err")"
R=$(row "${T}")
echo "${R}" | grep -q "^GAP .*connected, but nobody is allowed to instruct the agent: set SLACK_ALLOWED_USERS (token, scopes and 2 channel(s) proven" \
	|| fail "connected with the list empty: the row reads '${R}'"
grep -qF 'export SLACK_ALLOWED_USERS=<user id>,<user id>' "${T}/out" || fail "connected with the list empty: the remedy lacks the ids line: $(grep -A6 'you run on the host' "${T}/out")"
grep -qF '# or, to admit every person in SLACK_CHANNELS knowingly: export SLACK_ALLOWED_USERS=*' "${T}/out" || fail "connected with the list empty: the remedy lacks the * alternative (as a comment)"
grep -qE '^\s*export SLACK_ALLOWED_USERS=\*' "${T}/out" && fail "connected with the list empty: the remedy offers export SLACK_ALLOWED_USERS=* as a line to paste - pasted after the ids line it would win and open the agent to everyone"
grep -qF './stop.sh && ./run.sh' "${T}/out" || fail "connected with the list empty: the remedy lacks the restart"
F=$(fact "${T}")
[ "${F}" == "none (nobody may instruct the agent)" ] || fail "connected with the list empty: facts.allowed_users is '${F}'"
[ "$(calls "${T}")" == "1" ] || fail "connected with the list empty: the Slack doctor ran $(calls "${T}") time(s), expected once (the connection is proven first)"
# the same with the variable unset altogether (the shipped .env exports it empty; a deployment without the line is the same)
T2=$(tree a-unset)
doctor "${T2}"
[ "${RC}" == "1" ] && row "${T2}" | grep -q "^GAP .*nobody is allowed to instruct the agent" || fail "the variable unset: exit ${RC}, the row reads '$(row "${T2}")'"
echo "ok 2 - connected, SLACK_ALLOWED_USERS empty or unset: ${R}; the ids line, the * alternative as a comment and the restart; facts.allowed_users '${F}'; the Slack doctor ran once first"

# --- 3. a * in the list: every person ---
T=$(tree b)
doctor "${T}" SLACK_ALLOWED_USERS='*'
R=$(row "${T}")
[ "${RC}" == "0" ] || fail "SLACK_ALLOWED_USERS=*: expected PASS (exit 0), got ${RC}: ${R} $(cat "${T}/err")"
echo "${R}" | grep -q "^PASS .*token, scopes and 2 channel(s) proven.*every person in the channels may instruct the agent (SLACK_ALLOWED_USERS=\*)" \
	|| fail "SLACK_ALLOWED_USERS=*: the row reads '${R}'"
F=$(fact "${T}")
[ "${F}" == "everyone in the channels (*)" ] || fail "SLACK_ALLOWED_USERS=*: facts.allowed_users is '${F}'"
T3=$(tree b-mixed)
doctor "${T3}" SLACK_ALLOWED_USERS='U0ALICE, *'
[ "${RC}" == "0" ] && [ "$(fact "${T3}")" == "everyone in the channels (*)" ] && row "${T3}" | grep -q "every person in the channels may instruct the agent" \
	|| fail "SLACK_ALLOWED_USERS='U0ALICE, *': exit ${RC}, facts '$(fact "${T3}")', the row reads '$(row "${T3}")'"
echo "ok 3 - SLACK_ALLOWED_USERS=* (alone, and beside an id): ${R}; facts.allowed_users '${F}'"

# --- 4. ids: counted ---
T=$(tree c)
doctor "${T}" SLACK_ALLOWED_USERS=U0ALICE,U0BOB
R=$(row "${T}")
[ "${RC}" == "0" ] || fail "two ids: expected PASS (exit 0), got ${RC}: ${R} $(cat "${T}/err")"
echo "${R}" | grep -q "^PASS .*2 person(s) may instruct the agent (SLACK_ALLOWED_USERS)" || fail "two ids: the row reads '${R}'"
F=$(fact "${T}")
[ "${F}" == "2 id(s)" ] || fail "two ids: facts.allowed_users is '${F}'"
grep -q "nobody is allowed" "${T}/out" && fail "two ids: the output still says nobody is allowed"
echo "ok 4 - two ids: ${R}; facts.allowed_users '${F}'"

# --- 5. the connection itself is the gap: it comes first ---
T=$(tree d)
doctor "${T}" SLACK_ALLOWED_USERS= STUB_GAP=token
R=$(row "${T}")
[ "${RC}" == "1" ] || fail "a token GAP: expected exit 1, got ${RC}: ${R}"
echo "${R}" | grep -q "^GAP .*slack-doctor.sh token: invalid_auth" || fail "a token GAP with the list empty: the row reads '${R}' (the connection gap must come first)"
echo "${R}" | grep -q "nobody is allowed" && fail "a token GAP with the list empty: the row judges the list before the connection: '${R}'"
[ "$(fact "${T}")" == "none (nobody may instruct the agent)" ] || fail "a token GAP: facts.allowed_users is '$(fact "${T}")' (the list's state is still recorded)"
echo "ok 5 - the Slack doctor's own GAP comes first: ${R}; the facts still carry the list's state"

# --- 6. not connected: the setup steps name the list ---
T=$(tree e)
doctor "${T}" SLACK_BOT_TOKEN= SLACK_ALLOWED_USERS=
R=$(row "${T}")
[ "${RC}" == "1" ] && echo "${R}" | grep -q "^GAP .*not connected: no SLACK_BOT_TOKEN" || fail "no token: exit ${RC}, the row reads '${R}'"
grep -qF 'export SLACK_ALLOWED_USERS=<user id>,<user id>   # who may instruct the agent: empty admits nobody, * every person in the channels' "${T}/out" \
	|| fail "no token: the setup steps lack the SLACK_ALLOWED_USERS line: $(grep -A12 'you run on the host' "${T}/out")"
[ "$(calls "${T}")" == "0" ] || fail "no token: the Slack doctor ran although nothing is configured"
[ "$(fact "${T}")" == "none (nobody may instruct the agent)" ] || fail "no token: facts.allowed_users is '$(fact "${T}")'"
echo "ok 6 - not connected: ${R}; the setup steps carry the SLACK_ALLOWED_USERS line; the Slack doctor never ran"

# --- 7. no intake at all: the one case where an empty list is right ---
T=$(tree f)
doctor "${T}" SLACK_ALLOWED_USERS= SLACK_WATCH_ENABLED=false SLACK_CHAT_ENABLED=false
R=$(row "${T}")
[ "${RC}" == "0" ] || fail "both intake gates off with the list empty: expected PASS (exit 0), got ${RC}: ${R} $(cat "${T}/err")"
echo "${R}" | grep -q "^PASS .*token, scopes and 2 channel(s) proven.*no intake runs (SLACK_WATCH_ENABLED=false, SLACK_CHAT_ENABLED=false): the agent posts only, SLACK_ALLOWED_USERS is not in use" \
	|| fail "both intake gates off with the list empty: the row reads '${R}'"
[ "$(fact "${T}")" == "none (no intake runs: post-only)" ] || fail "both intake gates off: facts.allowed_users is '$(fact "${T}")'"
# the chat responder runs the watch as its own intake: the watch gate off alone is not post-only
T2=$(tree f-watch-only)
doctor "${T2}" SLACK_ALLOWED_USERS= SLACK_WATCH_ENABLED=false
[ "${RC}" == "1" ] && row "${T2}" | grep -q "^GAP .*nobody is allowed to instruct the agent" || fail "the watch gate off alone (the chat gate auto): exit ${RC}, the row reads '$(row "${T2}")' - the responder's intake still runs"
# an explicit true on one gate while the other is off: an intake runs
T3=$(tree f-chat-true)
doctor "${T3}" SLACK_ALLOWED_USERS= SLACK_WATCH_ENABLED=false SLACK_CHAT_ENABLED=true
[ "${RC}" == "1" ] && row "${T3}" | grep -q "^GAP .*nobody is allowed to instruct the agent" || fail "SLACK_CHAT_ENABLED=true with the watch gate off: exit ${RC}, the row reads '$(row "${T3}")'"
echo "ok 7 - both intake gates off (post-only) with the list empty: ${R}; the watch gate off alone, or the chat gate true, is still the allowlist gap"

echo "Test-doctor-slack-allowlist succeeded"
